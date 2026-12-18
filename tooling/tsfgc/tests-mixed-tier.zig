// SPDX-License-Identifier: MIT
//! S4 Unit Tests for `.tpkg` `executionTier: "aot" | "vm"`, manifest emit overrides,
//! cache invalidation keys, and Caller-Tier Monomorphization VM-tier dependency directives.
const std = @import("std");
const rt = @import("tsfg_runtime");
const args_mod = @import("args.zig");
const aot_profile = @import("aot-profile.zig");
const opt_tbc = @import("cmd-optimize-tbc.zig");
const opt_passes = @import("optimize-tbc-passes.zig");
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

test "S4 Regression: appendVmTierDirectivesForDep emits path-qualified non-generic .tmeta entries and filters __ generics" {
    const alloc = std.testing.allocator;
    const src_a = try alloc.dupe(u8, "src/a.ts");
    const src_b = try alloc.dupe(u8, "src/b.ts");
    const body = try alloc.dupe(u8, "");
    const body2 = try alloc.dupe(u8, "");
    var mods = [_]pkg_deps.SourceModule{
        .{ .path = src_a, .content = body },
        .{ .path = src_b, .content = body2 },
    };
    defer {
        for (&mods) |*m| m.deinit(alloc);
    }

    // 1. Core IR .tmeta with two same-named helpers in different files, a non-@interpreted generic id__i32,
    //    and an @interpreted generic interp__i32.
    const tmeta_json =
        \\{"family":"tsfg.unified-tmeta","functions":[
        \\  {"index":0,"name":"helper","kind":"function","modulePath":"/abs/pkg/src/a.ts","executionTier":"aot","markers":[]},
        \\  {"index":1,"name":"helper","kind":"function","modulePath":"/abs/pkg/src/b.ts","executionTier":"aot","markers":[]},
        \\  {"index":2,"name":"id__i32","kind":"function","modulePath":"/abs/pkg/src/a.ts","executionTier":"aot","markers":[]},
        \\  {"index":3,"name":"interp__i32","kind":"function","modulePath":"/abs/pkg/src/a.ts","executionTier":"vm","markers":["interpreted"]}
        \\]}
    ;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);
    try pkg_mod.appendVmTierDirectivesForDep(alloc, "vm-lib", tmeta_json, "", &mods, &out);

    try std.testing.expect(std.mem.indexOf(u8, out.items, "@vm-pkg:/node_modules/vm-lib/") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "@vm-fn:/node_modules/vm-lib/:src/a.ts:helper") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "@vm-fn:/node_modules/vm-lib/:src/b.ts:helper") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "id__i32") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "@vm-fn:/node_modules/vm-lib/:src/a.ts:interp__i32") != null);

    // 2. Fallback to .tbc + TSFGDBG1 when .tmeta has empty functions:[]
    var fid0 = [_]u8{0} ** 32;
    fid0[0] = 0x31;
    var fid1 = [_]u8{0} ** 32;
    fid1[0] = 0x32;
    const ops = [_]rt.bytecode.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 1 },
        .{ .op = .ret, .a = 0 },
    };
    const dbg = [_]rt.bytecode.DebugLineEntry{.{ .pc = 0, .file_id = 0, .line = 1, .column = 1 }};
    const bc_bytes = try rt.bytecode.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x47} ** 32,
        .abi_hash = [_]u8{0x48} ** 32,
        .static_schema_hash = [_]u8{0x49} ** 32,
        .debug_files = &.{"/pkg/src/a.ts"},
        .functions = &.{
            .{ .function_id = fid0, .param_count = 0, .reg_count = 1, .is_exported = true, .name = "concreteFn", .ops = &ops, .debug_lines = &dbg },
            .{ .function_id = fid1, .param_count = 0, .reg_count = 1, .is_exported = true, .name = "genFn__f64", .ops = &ops, .debug_lines = &dbg },
        },
    });
    defer alloc.free(bc_bytes);

    var out_fb: std.ArrayListUnmanaged(u8) = .empty;
    defer out_fb.deinit(alloc);
    try pkg_mod.appendVmTierDirectivesForDep(alloc, "vm-lib", "{\"functions\":[]}", bc_bytes, &mods, &out_fb);
    try std.testing.expect(std.mem.indexOf(u8, out_fb.items, "@vm-fn:/node_modules/vm-lib/:src/a.ts:concreteFn") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_fb.items, "genFn__f64") == null);
}

test "S11 Regression: explicit CLI --profile release overrides manifest aotProfile: release-lto" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const parsed_implicit = try args_mod.parseArgs(arena.allocator(), &.{"build"});
    const parsed_explicit = try args_mod.parseArgs(arena.allocator(), &.{ "build", "--profile", "release" });

    try std.testing.expect(!parsed_implicit.build.profile_explicit);
    try std.testing.expect(parsed_explicit.build.profile_explicit);

    const mf_parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"name\":\"app\",\"aotProfile\":\"release-lto\"}", .{});
    defer mf_parsed.deinit();
    const mf = mf_parsed.value.object;

    // Without --profile: manifest aotProfile wins
    try std.testing.expectEqual(
        aot_profile.AotProfile.release_lto,
        try aot_profile.resolveProfileFromManifestWithExplicit(mf, parsed_implicit.build.profile, parsed_implicit.build.profile_explicit),
    );
    // With explicit --profile release: CLI wins in BOTH explicit and single-project wrapper paths!
    try std.testing.expectEqual(
        aot_profile.AotProfile.release_patchable,
        try aot_profile.resolveProfileFromManifestWithExplicit(mf, parsed_explicit.build.profile, parsed_explicit.build.profile_explicit),
    );
    try std.testing.expectEqual(
        aot_profile.AotProfile.release_patchable,
        try aot_profile.resolveProfileFromManifest(mf, parsed_explicit.build.profile),
    );
}

test "S9/S10 Regression: optimize-tbc Pass 1 local const_undef reset, call_vtable/call_direct guards, Pass 2 aliasing & Pattern G, vcol compaction, Pass 4 ref_reg_mask" {
    const alloc = std.testing.allocator;
    const bc = rt.bytecode;
    const core_rt = try rt.core_rt.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer core_rt.destroy();

    // 1. Pass 1 inlining: callee conditionally initializes non-param local r1 ONLY when arg0 == 1;
    //    when called in a loop (iter 0: arg=1 -> returns 7; iter 1: arg=0 -> r1 MUST be undefined, NOT stale 7!)
    var fid_caller = [_]u8{0} ** 32;
    fid_caller[0] = 0x81;
    var fid_callee = [_]u8{0} ** 32;
    fid_callee[0] = 0x82;
    var fid_vmethod = [_]u8{0} ** 32;
    fid_vmethod[0] = 0x83;
    var fid_vcaller = [_]u8{0} ** 32;
    fid_vcaller[0] = 0x84;

    const callee_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .cond_br, .a = 0, .imm32 = 3 }, // if arg0 != 0 -> pc 3 (set r1 = 7)
        .{ .op = .br, .imm32 = 4 }, // else skip setting r1 (must remain undefined!)
        .{ .op = .const_i32, .dst = 1, .imm32 = 7 },
        .{ .op = .typeof_op, .dst = 2, .a = 1 }, // returns "undefined" if r1 was reset, "number" if leaked!
        .{ .op = .ret, .a = 2 },
    };
    const caller_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 0 }, // i = 0
        .{ .op = .const_i32, .dst = 1, .imm32 = 2 }, // n = 2
        .{ .op = .const_i32, .dst = 2, .imm32 = 1 }, // k1 = 1
        .{ .op = .fuel, .a = 2 }, // pc 4: loop header
        .{ .op = .sub_i32, .dst = 3, .a = 2, .b = 0 }, // arg = 1 - i (1 on iter 0, 0 on iter 1)
        .{ .op = .call_direct, .dst = 4, .a = 3, .b = 1, .imm32 = 1 }, // pc 6: single hot call site!
        .{ .op = .add_i32, .dst = 0, .a = 0, .b = 2 }, // i += 1
        .{ .op = .lt_i32, .dst = 5, .a = 0, .b = 1 }, // i < 2
        .{ .op = .cond_br, .a = 5, .imm32 = 4 }, // loop back
        .{ .op = .ret, .a = 4 }, // returns iter 1 result ("undefined")
    };
    const vmethod_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 11 },
        .{ .op = .ret, .a = 1 },
    };
    const vcaller_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .b = 0, .imm32 = 100 },
        .{ .op = .call_vtable, .dst = 1, .a = 0, .b = 1, .imm32 = 0 },
        .{ .op = .ret, .a = 1 },
    };
    const vtable_fns = [_]u32{2};
    const in_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x88} ** 32,
        .abi_hash = [_]u8{0x89} ** 32,
        .static_schema_hash = [_]u8{0x8A} ** 32,
        .type_table = &.{.{ .numeric_type_id = 100, .kind = .class, .scalar_fields = 0, .ref_fields = 0, .vtable_fn_indices = &vtable_fns }},
        .functions = &.{
            .{ .function_id = fid_caller, .param_count = 0, .reg_count = 6, .is_exported = true, .name = "caller", .ops = &caller_ops },
            .{ .function_id = fid_callee, .param_count = 1, .reg_count = 3, .is_exported = false, .name = "callee", .ops = &callee_ops },
            .{ .function_id = fid_vmethod, .param_count = 1, .reg_count = 2, .is_exported = false, .name = "vmethod", .ops = &vmethod_ops },
            .{ .function_id = fid_vcaller, .param_count = 0, .reg_count = 2, .is_exported = true, .name = "vcaller", .ops = &vcaller_ops },
        },
    });
    defer alloc.free(in_bytes);

    var base_mod = try bc.verifyAndPredecode(alloc, in_bytes, null);
    defer base_mod.deinit();
    var prof = try rt.vm.profiler_pgo.PgoProfiler.init(alloc, &base_mod);
    defer prof.deinit();
    for (0..6) |_| {
        const r1 = rt.vm.eval_bytecode(core_rt, &base_mod, fid_caller, &.{}, &core_rt.capabilities, .{ .pgo_profiler = &prof });
        try std.testing.expectEqual(rt.vm.OutcomeStatus.ok, r1.status);
        const r2 = rt.vm.eval_bytecode(core_rt, &base_mod, fid_vcaller, &.{}, &core_rt.capabilities, .{ .pgo_profiler = &prof });
        try std.testing.expectEqual(rt.vm.OutcomeStatus.ok, r2.status);
    }
    const tprof = try prof.encodeAlloc(alloc);
    defer alloc.free(tprof);

    var opt_res = try opt_tbc.optimizeTbcBytes(alloc, in_bytes, tprof, .{ .min_hot_count = 4 });
    defer opt_res.deinit();
    try std.testing.expectEqual(@as(u32, 2), opt_res.stats.calls_inlined);

    var opt_mod = try bc.verifyAndPredecode(alloc, opt_res.bytes, null);
    defer opt_mod.deinit();

    // Verify call_vtable inlining emitted guard_fn_id(.vtable_type_id), NOT guard_shape!
    var saw_vtable_guard = false;
    for (opt_mod.functions[3].unfused_ops) |d| {
        if (d.op == @intFromEnum(bc.Op.guard_fn_id) and d.b == @intFromEnum(bc.GuardFnMode.vtable_type_id)) {
            saw_vtable_guard = true;
        }
        try std.testing.expect(d.op != @intFromEnum(bc.Op.guard_shape));
    }
    try std.testing.expect(saw_vtable_guard);

    // Verify call_direct inlining emitted guard_fn_id(.direct_fn_unpatched) AND const_undef prevented stale local leak!
    var saw_direct_guard = false;
    for (opt_mod.functions[0].unfused_ops) |d| {
        if (d.op == @intFromEnum(bc.Op.guard_fn_id) and d.b == @intFromEnum(bc.GuardFnMode.direct_fn_unpatched)) {
            saw_direct_guard = true;
        }
    }
    try std.testing.expect(saw_direct_guard);

    var base_str: std.ArrayListUnmanaged(u8) = .empty;
    defer base_str.deinit(alloc);
    var opt_str: std.ArrayListUnmanaged(u8) = .empty;
    defer opt_str.deinit(alloc);
    const b_inst = try rt.vm.VmInstance.create(core_rt, &base_mod, &core_rt.capabilities, .{});
    defer b_inst.destroy();
    const o_inst = try rt.vm.VmInstance.create(core_rt, &opt_mod, &core_rt.capabilities, .{});
    defer o_inst.destroy();
    _ = b_inst.callFunction(fid_caller, &.{}, .{}, &base_str);
    _ = o_inst.callFunction(fid_caller, &.{}, .{}, &opt_str);
    try std.testing.expectEqualStrings("undefined", base_str.items);
    try std.testing.expectEqualStrings(base_str.items, opt_str.items);

    // Hot-patch vmethod (fn 2) from 11 -> 99 and confirm guarded vcaller deopts to 99!
    const vmethod_v2 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 99 },
        .{ .op = .ret, .a = 1 },
    };
    const vpatch_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x88} ** 32,
        .abi_hash = [_]u8{0x89} ** 32,
        .static_schema_hash = [_]u8{0x8A} ** 32,
        .functions = &.{.{ .function_id = fid_vmethod, .param_count = 1, .reg_count = 2, .ops = &vmethod_v2 }},
    });
    defer alloc.free(vpatch_bytes);
    const vr_before = o_inst.callFunction(fid_vcaller, &.{}, .{}, null);
    try std.testing.expectEqual(@as(i32, 11), vr_before.value.asI32());
    const v_abi = rt.r04_identity.formatDigest(opt_mod.abi_hash);
    const v_schema = rt.r04_identity.formatDigest(opt_mod.static_schema_hash);
    const v_sig = rt.r04_identity.formatDigest(opt_mod.functions[2].sig_hash);
    const v_eff = rt.r04_identity.formatDigest(opt_mod.functions[2].effect_hash);
    const v_cap = rt.r04_identity.formatDigest(opt_mod.functions[2].capture_layout_hash);
    try o_inst.patchFunctionBytecode(2, vpatch_bytes, 0, .{
        .target_triple = rt.platform.TARGET_NAME,
        .abi_hash = &v_abi,
        .static_schema_hash = &v_schema,
        .sig_hash = &v_sig,
        .effect_hash = &v_eff,
        .capture_layout_hash = &v_cap,
    }, 2);
    const vr_after = o_inst.callFunction(fid_vcaller, &.{}, .{}, null);
    try std.testing.expectEqual(@as(i32, 99), vr_after.value.asI32());

    // 2. Pass 2 aliasing guards (Pattern A & C) + Pattern G imm32 == 8 skip
    {
        var ops_c: std.ArrayListUnmanaged(opt_passes.OptOp) = .empty;
        defer ops_c.deinit(alloc);
        // Pattern C aliased: r1 = obj.f0; r1 = obj.f1; r2 = r1 + r1 -> MUST NOT collapse!
        try ops_c.appendSlice(alloc, &.{
            .{ .op = .fuel, .a = 1 },
            .{ .op = .field_get, .dst = 1, .a = 0, .b = 0 },
            .{ .op = .field_get, .dst = 1, .a = 0, .b = 1 },
            .{ .op = .add_i32, .dst = 2, .a = 1, .b = 1 },
            // Pattern G with i8 shift limit (imm32 == 8) -> MUST NOT collapse!
            .{ .op = .shl_i32, .dst = 3, .a = 2, .b = 1, .imm32 = 8 },
            .{ .op = .add_i32, .dst = 4, .a = 3, .b = 2 },
            // Pattern A aliased: o0.dst == o1.dst -> MUST NOT collapse!
            .{ .op = .ecs_col_get, .dst = 5, .a = 0, .b = 1, .imm32 = 0 },
            .{ .op = .ecs_col_get, .dst = 5, .a = 0, .b = 1, .imm32 = 1 },
            .{ .op = .mul_f32, .dst = 6, .a = 5, .b = 2 },
            .{ .op = .add_f32, .dst = 7, .a = 5, .b = 6 },
            .{ .op = .ecs_col_set, .dst = 7, .a = 0, .b = 1, .imm32 = 0 },
            .{ .op = .ret, .a = 4 },
        });
        var cnt = opt_passes.PassCounters{};
        try opt_passes.runPass2MacroCollapse(alloc, &ops_c, &.{}, &cnt);
        for (ops_c.items) |op| {
            try std.testing.expect(op.op != .macro_soa_ecs);
            try std.testing.expect(op.op != .macro_field_ic);
            try std.testing.expect(op.op != .macro_arith_i32);
        }
    }

    // 3. Pass 4 compaction: ecs_chunk_len (b==0 preserved) + vcol_* (packed dst preserved) + ref_reg_mask recompute from >= 64 -> < 64
    {
        const packed_dst = bc.packVcolDst(1, 2, false);
        var ops_p4 = [_]opt_passes.OptOp{
            .{ .op = .fuel, .a = 1 },
            .{ .op = .ecs_chunk_len, .dst = 70, .a = 0, .b = 0, .imm32 = 0 },
            .{ .op = .vcol_scale_add_f32, .dst = packed_dst, .a = 0, .b = 70, .imm32 = bc.packVcolSrc(1, 2, 0, 0) },
            .{ .op = .new_obj, .dst = 71, .b = 0, .imm32 = 100 }, // ref reg >= 64 compacted into < 64!
            .{ .op = .ret, .a = 71 },
        };
        var rc: u16 = 72;
        var rmask: u64 = 0; // bit 71 cannot fit in initial u64!
        var cnt = opt_passes.PassCounters{};
        opt_passes.runPass4LocalRegCompaction(&ops_p4, 1, &rc, &rmask, &cnt);

        try std.testing.expect(rc <= 4);
        // ecs_chunk_len MUST keep b == 0
        try std.testing.expectEqual(@as(u16, 0), ops_p4[1].b);
        // vcol_scale_add_f32 MUST keep packed dst untouched AND remap scalar reg b to compacted dst of ecs_chunk_len
        try std.testing.expectEqual(packed_dst, ops_p4[2].dst);
        try std.testing.expectEqual(ops_p4[1].dst, ops_p4[2].b);
        // new_obj compacted reg MUST have its bit set in ref_reg_mask!
        const compacted_ref_reg = ops_p4[3].dst;
        try std.testing.expect(compacted_ref_reg < rc and compacted_ref_reg < 64);
        try std.testing.expect(((rmask >> @intCast(compacted_ref_reg)) & 1) == 1);
    }
}
