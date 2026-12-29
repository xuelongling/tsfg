// SPDX-License-Identifier: MIT
// Unified Zig 0.17.1 build graph for the tsfg zero-compiler-dependency runtime.
// Targets:
//   - `tsfg_runtime` static library (`tsfg_runtime.lib` / `libtsfg_runtime.a`)
//   - `tsfg_runtime` shared library (`tsfg_runtime.dll` + `tsfg_runtime.dll.lib` / `libtsfg_runtime.so`)
//   - `tsfg-runtime` CLI executable (`tsfg-runtime.exe` / `tsfg-runtime`)
//   - `tsfg-vm` CLI executable (`tsfg-vm.exe` / `tsfg-vm`)
//   - `zig build test`: full runtime unit test suite across all subsystems.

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
    const release_opt = b.option(bool, "release", "optimize for end users");
    const optimize: std.lang.Optimize = switch (b.graph.release_mode) {
        .fast => .fast,
        .safe => .safe,
        .small => .small,
        .any => .safe,
        .off => if (release_opt orelse false) .safe else .debug,
    };
    const flat = b.option(
        bool,
        "flat",
        "Install binaries and libraries directly into the prefix root (matching build-root layout)",
    ) orelse false;
    const lib_only = b.option(
        bool,
        "lib-only",
        "Build and install only the static libtsfg_runtime.a / tsfg_runtime.lib archive (for cross-platform matrix targets)",
    ) orelse false;

    const is_wasm = target.result.cpu.arch == .wasm32;
    const is_windows = !is_wasm and target.result.os.tag == .windows;
    const is_linux = !is_wasm and target.result.os.tag == .linux;
    const is_posix = !is_windows and !is_wasm;
    const wasm_has_atomics = is_wasm and std.Target.wasm.featureSetHas(target.result.cpu.features, .atomics);
    const link_libc: ?bool = if (is_posix) true else null;
    const omit_fp: ?bool = if (optimize == .fast) true else null;

    // 1. Static runtime library (`tsfg_runtime.lib` / `libtsfg_runtime.a`)
    const static_mod = b.createModule(.{
        .root_source_file = b.path("tsfg-runtime.zig"),
        .target = target,
        .optimize = optimize,
        .pic = if (is_posix) true else null,
        .link_libc = link_libc,
        .single_threaded = if (is_wasm) !wasm_has_atomics else null,
            .omit_frame_pointer = omit_fp,
    });
    const rt_static = b.addLibrary(.{
        .linkage = .static,
        .name = "tsfg_runtime",
        .root_module = static_mod,
    });
    rt_static.lto = .none;
    rt_static.bundle_compiler_rt = true;

    if (lib_only or is_wasm) {
        if (flat) {
            b.getInstallStep().dependOn(&b.addInstallArtifact(rt_static, .{
                .dest_dir = .{ .override = .prefix },
                .pdb_dir = .disabled,
            }).step);
        } else {
            b.installArtifact(rt_static);
        }
        if (is_wasm and !lib_only) {
            const wasm_obj_mod = b.createModule(.{
                .root_source_file = b.path("tsfg-runtime.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = null,
                .single_threaded = !wasm_has_atomics,
            });
            const wasm_obj = b.addObject(.{
                .name = if (wasm_has_atomics) "tsfg-runtime.shared" else "tsfg-runtime.single",
                .root_module = wasm_obj_mod,
            });
            wasm_obj.bundle_compiler_rt = true;
            const install_obj = b.addInstallFileWithDir(
                wasm_obj.getEmittedBin(),
                if (flat) .prefix else .lib,
                if (wasm_has_atomics) "tsfg-runtime.shared.o" else "tsfg-runtime.single.o",
            );
            b.getInstallStep().dependOn(&install_obj.step);
        }
    } else {
        // 2. Dynamic runtime library (`tsfg_runtime.dll` + `tsfg_runtime.dll.lib` / `libtsfg_runtime.so` / `libtsfg_runtime.dylib`)
        const shared_mod = b.createModule(.{
            .root_source_file = b.path("tsfg-runtime.zig"),
            .target = target,
            .optimize = optimize,
            .pic = if (is_posix) true else null,
            .link_libc = link_libc,
            .omit_frame_pointer = omit_fp,
        });
        const rt_shared = b.addLibrary(.{
            .linkage = .dynamic,
            .name = "tsfg_runtime",
            .root_module = shared_mod,
        });
        rt_shared.lto = .none;

        // 3. Unified runtime CLI (`tsfg-runtime.exe` / `tsfg-runtime`)
        const rt_cli_mod = b.createModule(.{
            .root_source_file = b.path("tsfg-runtime-cli.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = link_libc,
            .omit_frame_pointer = omit_fp,
        });
        const rt_exe = b.addExecutable(.{
            .name = "tsfg-runtime",
            .root_module = rt_cli_mod,
        });
        rt_exe.lto = .none;

        // 4. Standalone VM CLI (`tsfg-vm.exe` / `tsfg-vm`)
        const vm_cli_mod = b.createModule(.{
            .root_source_file = b.path("tsfg-vm-cli.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = link_libc,
            .omit_frame_pointer = omit_fp,
        });
        const vm_exe = b.addExecutable(.{
            .name = "tsfg-vm",
            .root_module = vm_cli_mod,
        });
        vm_exe.lto = .none;

        if (flat) {
            b.getInstallStep().dependOn(&b.addInstallArtifact(rt_static, .{
                .dest_dir = .{ .override = .prefix },
                .pdb_dir = .disabled,
            }).step);
            b.getInstallStep().dependOn(&b.addInstallArtifact(rt_shared, .{
                .dest_dir = .{ .override = .prefix },
                .implib_dir = .disabled,
                .pdb_dir = .disabled,
            }).step);
            if (is_windows) {
                b.getInstallStep().dependOn(&b.addInstallFileWithDir(
                    rt_shared.getEmittedImplib(),
                    .prefix,
                    "tsfg_runtime.dll.lib",
                ).step);
            }
            b.getInstallStep().dependOn(&b.addInstallArtifact(rt_exe, .{
                .dest_dir = .{ .override = .prefix },
                .pdb_dir = .disabled,
            }).step);
            b.getInstallStep().dependOn(&b.addInstallArtifact(vm_exe, .{
                .dest_dir = .{ .override = .prefix },
                .pdb_dir = .disabled,
            }).step);
        } else {
            b.installArtifact(rt_static);
            b.getInstallStep().dependOn(&b.addInstallArtifact(rt_shared, .{
                .implib_dir = .disabled,
            }).step);
            if (is_windows) {
                b.getInstallStep().dependOn(&b.addInstallFileWithDir(
                    rt_shared.getEmittedImplib(),
                    .lib,
                    "tsfg_runtime.dll.lib",
                ).step);
            }
            b.installArtifact(rt_exe);
            b.installArtifact(vm_exe);
        }
    }
    _ = is_linux;

    // Convenience wasm32-freestanding object build steps (`zig build wasm-single` / `zig build wasm-shared`)
    // Strictly pinned to `mvp+simd128+bulk_memory+sign_ext+nontrapping_fptoint+mutable_globals` (+ `atomics` for shared).
    {
        const wasm_single_features = std.Target.wasm.featureSet(&.{
            .simd128,
            .bulk_memory,
            .sign_ext,
            .nontrapping_fptoint,
            .mutable_globals,
        });
        const wasm_single_target = b.resolveTargetQuery(.{
            .cpu_arch = .wasm32,
            .os_tag = .freestanding,
            .abi = .none,
            .cpu_model = .{ .explicit = &std.Target.wasm.cpu.mvp },
            .cpu_features_add = wasm_single_features,
        });
        const wasm_single_mod = b.createModule(.{
            .root_source_file = b.path("tsfg-runtime.zig"),
            .target = wasm_single_target,
            .optimize = optimize,
            .link_libc = null,
            .single_threaded = true,
        });
        const wasm_single_obj = b.addObject(.{
            .name = "tsfg-runtime.single",
            .root_module = wasm_single_mod,
        });
        wasm_single_obj.bundle_compiler_rt = true;
        const install_single = b.addInstallFileWithDir(
            wasm_single_obj.getEmittedBin(),
            if (flat) .prefix else .lib,
            "tsfg-runtime.single.o",
        );
        const wasm_single_step = b.step("wasm-single", "Build wasm32-freestanding single-threaded runtime object (MVP + SIMD128)");
        wasm_single_step.dependOn(&install_single.step);

        const wasm_shared_features = std.Target.wasm.featureSet(&.{
            .simd128,
            .bulk_memory,
            .sign_ext,
            .nontrapping_fptoint,
            .mutable_globals,
            .atomics,
        });
        const wasm_shared_target = b.resolveTargetQuery(.{
            .cpu_arch = .wasm32,
            .os_tag = .freestanding,
            .abi = .none,
            .cpu_model = .{ .explicit = &std.Target.wasm.cpu.mvp },
            .cpu_features_add = wasm_shared_features,
        });
        const wasm_shared_mod = b.createModule(.{
            .root_source_file = b.path("tsfg-runtime.zig"),
            .target = wasm_shared_target,
            .optimize = optimize,
            .link_libc = null,
            .single_threaded = false,
        });
        const wasm_shared_obj = b.addObject(.{
            .name = "tsfg-runtime.shared",
            .root_module = wasm_shared_mod,
        });
        wasm_shared_obj.bundle_compiler_rt = true;
        const install_shared = b.addInstallFileWithDir(
            wasm_shared_obj.getEmittedBin(),
            if (flat) .prefix else .lib,
            "tsfg-runtime.shared.o",
        );
        const wasm_shared_step = b.step("wasm-shared", "Build wasm32-freestanding shared-memory runtime object (MVP + SIMD128 + Atomics)");
        wasm_shared_step.dependOn(&install_shared.step);
    }

    // Registered VM predecode, GPU Compute v2 & WebAssembly production modules:
    //   - vm/dispatch-super.zig, vm/predecode.zig, vm/superinstructions.zig
    //   - gpu/shared-atomics.zig, gpu/ecs-gpu-bridge.zig
    //   - web-host.zig, web-exports.zig
    const registered_runtime_sources = [_][]const u8{
        "c-abi/compartment-abi.zig",
        "c-abi/compartment.zig",
        "c-abi/ecs-abi.zig",
        "c-abi/hot-reload-abi.zig",
        "c-abi/vec-binary-abi.zig",
        "core/binary-codec.zig",
        "core/det-math.zig",
        "core/fixed-point.zig",
        "core/prng.zig",
        "core/vec-math.zig",
        "cross-tier/module-globals.zig",
        "cross-tier/registry.zig",
        "cross-tier/thunks.zig",
        "ecs/command-buffer.zig",
        "ecs/coro-scheduler.zig",
        "ecs/event-bus.zig",
        "ecs/fixed-blob-storage.zig",
        "ecs/lookup-api.zig",
        "ecs/net-delta-codec.zig",
        "ecs/prefab-loader.zig",
        "ecs/query-filters.zig",
        "ecs/relations-hierarchy.zig",
        "ecs/schema-migrate.zig",
        "ecs/stage-scheduler.zig",
        "ecs/world-snapshot-cow.zig",
        "ecs/accumulate-channel.zig",
        "ecs/spatial-grid.zig",
        "ecs/static-bvh.zig",
        "ecs/spatial-builtins.zig",
        "gpu/ecs-gpu-bridge.zig",
        "gpu/external-device.zig",
        "gpu/mirror-columns.zig",
        "gpu/shared-atomics.zig",
        "gpu/vulkan-backend-vtable.zig",
        "hot-reload/batch-publish.zig",
        "hot-reload/coroutine-migrate.zig",
        "hot-reload/serve-rpc.zig",
        "hot-reload/tpak-loader.zig",
        "hot-reload/tpak-wire.zig",
        "vm/dispatch-macro.zig",
        "vm/dispatch-scratch-vec.zig",
        "vm/dispatch-simd.zig",
        "vm/dispatch-super.zig",
        "vm/dispatch-tile-simd.zig",
        "vm/predecode.zig",
        "vm/profiler-pgo.zig",
        "vm/superinstructions.zig",
        "web-exports.zig",
        "web-host.zig",
    };
    for (registered_runtime_sources) |rel| {
        _ = b.path(rel);
    }

    // 5. Unit & integration test suite (`zig build test`)
    const test_step = b.step("test", "Run all tsfg runtime Zig unit and integration tests");
    const host_target = b.graph.host;
    const host_is_posix = host_target.result.os.tag != .windows;
    const test_entries = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "test-core-runtime", .path = "tsfg-core-runtime-test.zig" },
        .{ .name = "test-vm", .path = "tsfg-vm-test.zig" },
        .{ .name = "test-vm-predecode-super", .path = "tsfg-vm.zig" },
        .{ .name = "test-ecs", .path = "ecs-jobs.zig" },
        .{ .name = "test-gpu", .path = "vulkan-gpu.zig" },
        .{ .name = "test-hot-reload", .path = "hot-reload.zig" },
        .{ .name = "test-cross-tier", .path = "cross-tier-test.zig" },
        .{ .name = "test-runtime", .path = "tsfg-runtime.zig" },
    };
    for (test_entries) |entry| {
        const test_mod = b.createModule(.{
            .root_source_file = b.path(entry.path),
            .target = host_target,
            .optimize = .debug,
            .link_libc = if (host_is_posix) true else null,
        });
        const unit_tests = b.addTest(.{
            .name = entry.name,
            .root_module = test_mod,
            .use_llvm = if (host_is_posix and host_target.result.cpu.arch == .x86_64) true else null,
        });
        const run_tests = b.addRunArtifact(unit_tests);
        test_step.dependOn(&run_tests.step);
    }
}
