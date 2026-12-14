// SPDX-License-Identifier: MIT
//! S4 Unit Tests for `.tpkg` `executionTier: "aot" | "vm"`, manifest emit overrides,
//! cache invalidation keys, and Caller-Tier Monomorphization VM-tier dependency directives.
const std = @import("std");
const rt = @import("tsfg_runtime");
const pkg_mod = @import("pkg-manager.zig");
const pkg_deps = @import("pkg-deps.zig");
const ws_manifest = @import("workspace-manifest.zig");
const ws_cache = @import("workspace-cache.zig");

fn buildMultiFnSampleTbc(allocator: std.mem.Allocator) ![]u8 {
    var fid0: [32]u8 = [_]u8{0} ** 32;
    fid0[0] = 0x11;
    var fid1: [32]u8 = [_]u8{0} ** 32;
    fid1[0] = 0x22;
    const ops0 = [_]rt.bytecode.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1, .start = 5, .end = 10 },
        .{ .op = .ret, .a = 2, .start = 11, .end = 15 },
    };
    const ops1 = [_]rt.bytecode.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 7, .start = 5, .end = 10 },
        .{ .op = .ret, .a = 0, .start = 11, .end = 15 },
    };
    const fns = [_]rt.bytecode.RawFnSpec{
        .{
            .function_id = fid0,
            .param_count = 2,
            .reg_count = 3,
            .is_exported = true,
            .name = "vmAdd",
            .ops = &ops0,
        },
        .{
            .function_id = fid1,
            .param_count = 0,
            .reg_count = 2,
            .is_exported = false,
            .name = "$moduleInit",
            .ops = &ops1,
        },
    };
    return rt.bytecode.encodeModule(allocator, .{
        .module_id = [_]u8{0x44} ** 32,
        .abi_hash = [_]u8{0x55} ** 32,
        .static_schema_hash = [_]u8{0x66} ** 32,
        .functions = &fns,
        .force_v3 = true,
    });
}

test "S4 ExecutionTier: manifest parsing defaults to aot, accepts vm, and rejects invalid values" {
    const alloc = std.testing.allocator;

    const p_def = try std.json.parseFromSlice(std.json.Value, alloc, "{\"name\":\"a\"}", .{});
    defer p_def.deinit();
    try std.testing.expectEqual(pkg_mod.ExecutionTier.aot, try pkg_mod.parseManifestExecutionTier(p_def.value.object));

    const p_vm = try std.json.parseFromSlice(std.json.Value, alloc, "{\"name\":\"b\",\"executionTier\":\"vm\"}", .{});
    defer p_vm.deinit();
    try std.testing.expectEqual(pkg_mod.ExecutionTier.vm, try pkg_mod.parseManifestExecutionTier(p_vm.value.object));

    const p_aot = try std.json.parseFromSlice(std.json.Value, alloc, "{\"name\":\"c\",\"executionTier\":\"aot\"}", .{});
    defer p_aot.deinit();
    try std.testing.expectEqual(pkg_mod.ExecutionTier.aot, try pkg_mod.parseManifestExecutionTier(p_aot.value.object));

    const p_bad = try std.json.parseFromSlice(std.json.Value, alloc, "{\"name\":\"d\",\"executionTier\":\"jit\"}", .{});
    defer p_bad.deinit();
    try std.testing.expectError(error.InvalidExecutionTier, pkg_mod.parseManifestExecutionTier(p_bad.value.object));
}

test "S4 .tpkg executionTier seal/verify/inspect round-trip for aot and vm tiers" {
    const alloc = std.testing.allocator;
    const bc_bytes = try buildMultiFnSampleTbc(alloc);
    defer alloc.free(bc_bytes);

    const abi_env = try pkg_mod.buildCanonicalAbiEnvelopeAlloc(alloc, "vm-lib");
    defer alloc.free(abi_env.bytes);
    defer alloc.free(abi_env.abi_hash);

    const srcs = [_]pkg_deps.SourceModuleRef{
        .{ .path = "src/index.ts", .content = "export function vmAdd(a: i32, b: i32): i32 { return a + b; }\nexport function id<T>(x: T): T { return x; }\n" },
    };
    const exports = [_][]const u8{"vmAdd"};

    const sealed_vm = try pkg_mod.sealTpkgFullAlloc(
        alloc,
        "vm-lib",
        "1.0.0",
        abi_env.abi_hash,
        abi_env.bytes,
        "{}",
        bc_bytes,
        &exports,
        "export declare function vmAdd(a: i32, b: i32): i32;\n",
        "",
        "src/index.ts",
        &srcs,
        .vm,
    );
    defer alloc.free(sealed_vm.bytes);
    defer alloc.free(sealed_vm.digest);

    var loaded_vm = try pkg_mod.loadAndVerifyTpkg(alloc, sealed_vm.bytes, abi_env.abi_hash, rt.r04_identity.CURRENT_CONTRACT_SET_ID);
    defer loaded_vm.deinit();
    try std.testing.expectEqual(pkg_mod.ExecutionTier.vm, loaded_vm.execution_tier);
    try std.testing.expectEqualStrings("vm-lib", loaded_vm.name);

    const info_vm = try pkg_mod.inspectTpkgAlloc(alloc, sealed_vm.bytes, null, null);
    defer alloc.free(info_vm);
    try std.testing.expect(std.mem.indexOf(u8, info_vm, "\"executionTier\":\"vm\"") != null);

    // Default sealTpkgAlloc seals as "aot" and produces a distinct digest from "vm"!
    const sealed_aot = try pkg_mod.sealTpkgFullAlloc(
        alloc,
        "vm-lib",
        "1.0.0",
        abi_env.abi_hash,
        abi_env.bytes,
        "{}",
        bc_bytes,
        &exports,
        "export declare function vmAdd(a: i32, b: i32): i32;\n",
        "",
        "src/index.ts",
        &srcs,
        .aot,
    );
    defer alloc.free(sealed_aot.bytes);
    defer alloc.free(sealed_aot.digest);
    try std.testing.expect(!std.mem.eql(u8, sealed_vm.digest, sealed_aot.digest));

    var loaded_aot = try pkg_mod.loadAndVerifyTpkg(alloc, sealed_aot.bytes, null, null);
    defer loaded_aot.deinit();
    try std.testing.expectEqual(pkg_mod.ExecutionTier.aot, loaded_aot.execution_tier);
}

test "S4 workspace manifest emit override suppresses AOT for executionTier:vm even under workspace --aot" {
    const alloc = std.testing.allocator;
    const p_vm = try std.json.parseFromSlice(std.json.Value, alloc, "{\"name\":\"vm-lib\",\"executionTier\":\"vm\"}", .{});
    defer p_vm.deinit();
    const ov_vm = ws_manifest.parseManifestEmitOverride(p_vm.value.object, true, true, true, "hot-so");
    try std.testing.expect(ov_vm.emit_tbc);
    try std.testing.expect(!ov_vm.emit_aot);

    const p_aot = try std.json.parseFromSlice(std.json.Value, alloc, "{\"name\":\"aot-app\",\"executionTier\":\"aot\"}", .{});
    defer p_aot.deinit();
    const ov_aot = ws_manifest.parseManifestEmitOverride(p_aot.value.object, true, true, true, "hot-so");
    try std.testing.expect(ov_aot.emit_tbc);
    try std.testing.expect(ov_aot.emit_aot);
    try std.testing.expectEqualStrings("hot-so", ov_aot.aot_mode);
}

test "S4 cache key invalidates cleanly when executionTier or vm_tier_directives change" {
    const alloc = std.testing.allocator;
    const k1 = try ws_cache.computeBuildKeyAlloc(alloc, "{}", "full", "aot", "", true, true, "linux-x86_64-gnu", "exe", "release", &.{}, &.{});
    defer alloc.free(k1.prefixed);
    const k2 = try ws_cache.computeBuildKeyAlloc(alloc, "{}", "full", "vm", "", true, false, "linux-x86_64-gnu", "exe", "release", &.{}, &.{});
    defer alloc.free(k2.prefixed);
    const k3 = try ws_cache.computeBuildKeyAlloc(alloc, "{}", "full", "aot", "@vm-pkg:/node_modules/vm-lib/", true, true, "linux-x86_64-gnu", "exe", "release", &.{}, &.{});
    defer alloc.free(k3.prefixed);
    try std.testing.expect(!std.mem.eql(u8, k1.prefixed, k2.prefixed));
    try std.testing.expect(!std.mem.eql(u8, k1.prefixed, k3.prefixed));
}
