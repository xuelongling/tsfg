// SPDX-License-Identifier: MIT
//! VM-attached transactional module migration and R09 regression tests
//! (C1, H1, H2, M1, M2, R2, Critical-1, and Critical-2).
const std = @import("std");
const r04_id = @import("../identity.zig");
const bc = @import("../tsfg-bytecode.zig");
const vm = @import("../tsfg-vm.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const platform = @import("../tsfg-platform.zig");
const types = @import("types.zig");
const manager = @import("manager.zig");
const core_tests = @import("tests-core.zig");

const HotReloadRuntime = manager.HotReloadRuntime;
const TsfgVal = types.TsfgVal;
const HOT_CALL_CAP_ID = types.HOT_CALL_CAP_ID;
const FunctionContract = types.FunctionContract;
const ZERO_DIGEST = types.ZERO_DIGEST;

test "R09 VM-Attached Transactional ModuleReloadTx (invalid stage auto-rollback, explicit rollback, and live GC object + global preservation on commit)" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const abi_bytes: [32]u8 = @splat(0xAA);
    const sch1_bytes: [32]u8 = @splat(0x11);
    const sch2_bytes: [32]u8 = @splat(0x22);
    const sch1_str = r04_id.formatDigest(sch1_bytes);
    const sch2_str = r04_id.formatDigest(sch2_bytes);

    // Module v1: 1 global (g[0] = counter i32), fn0 = init (g[0] = 10), fn1 = add(x) { g[0] += x; return g[0]; }
    const fid_init1: [32]u8 = @splat(0xA1);
    const fid_add1: [32]u8 = @splat(0xA2);
    const bc_v1 = try bc.encodeModule(allocator, .{
        .module_id = @as([32]u8, @splat(1)),
        .abi_hash = abi_bytes,
        .static_schema_hash = sch1_bytes,
        .global_count = 1,
        .functions = &.{
            .{
                .function_id = fid_init1,
                .param_count = 0,
                .reg_count = 2,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 0, .imm32 = 10 },
                    .{ .op = .global_set, .a = 0, .imm32 = 0 },
                    .{ .op = .ret, .a = 0xFFFF },
                },
            },
            .{
                .function_id = fid_add1,
                .param_count = 1,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .global_get, .dst = 1, .imm32 = 0 },
                    .{ .op = .add_i32, .dst = 2, .a = 1, .b = 0 },
                    .{ .op = .global_set, .a = 2, .imm32 = 0 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
    defer allocator.free(bc_v1);

    // Module v2: 2 globals (g[0] = counter preserved, g[1] = multiplier initialized to 3),
    // fn0 = init (g[0] = 10; g[1] = 3), fn1 = add(x) { g[0] += x * g[1]; return g[0]; }
    const fid_init2: [32]u8 = @splat(0xB1);
    const fid_add2: [32]u8 = @splat(0xB2);
    const bc_v2 = try bc.encodeModule(allocator, .{
        .module_id = @as([32]u8, @splat(2)),
        .abi_hash = abi_bytes,
        .static_schema_hash = sch2_bytes,
        .global_count = 2,
        .functions = &.{
            .{
                .function_id = fid_init2,
                .param_count = 0,
                .reg_count = 2,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 0, .imm32 = 10 },
                    .{ .op = .global_set, .a = 0, .imm32 = 0 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 3 },
                    .{ .op = .global_set, .a = 1, .imm32 = 1 },
                    .{ .op = .ret, .a = 0xFFFF },
                },
            },
            .{
                .function_id = fid_add2,
                .param_count = 1,
                .reg_count = 5,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .global_get, .dst = 1, .imm32 = 0 },
                    .{ .op = .global_get, .dst = 2, .imm32 = 1 },
                    .{ .op = .mul_i32, .dst = 3, .a = 0, .b = 2 },
                    .{ .op = .add_i32, .dst = 4, .a = 1, .b = 3 },
                    .{ .op = .global_set, .a = 4, .imm32 = 0 },
                    .{ .op = .ret, .a = 4 },
                },
            },
        },
    });
    defer allocator.free(bc_v2);

    var base_mod = try bc.verifyAndPredecode(allocator, bc_v1, abi_bytes);
    defer base_mod.deinit();
    const vm_inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
    defer vm_inst.destroy();

    var hr = try HotReloadRuntime.init(allocator, rt, &sch1_str, &.{});
    defer hr.deinit();
    try hr.attachVmInstance(vm_inst, null);
    try hr.registerVmBaseFunction(0, .module_init, false, "$moduleInit", .{
        .signature_hash = &ZERO_DIGEST,
        .effect_hash = &ZERO_DIGEST,
        .capture_layout_hash = &ZERO_DIGEST,
        .static_schema_hash = &sch1_str,
    });
    try hr.registerVmBaseFunction(1, .function, true, "add", .{
        .signature_hash = &ZERO_DIGEST,
        .effect_hash = &ZERO_DIGEST,
        .capture_layout_hash = &ZERO_DIGEST,
        .static_schema_hash = &sch1_str,
    });

    // Run init & add(5): counter goes 10 -> 15
    _ = try hr.invokeVmFunction(0, &.{}, .{}, null);
    const r1 = try hr.invokeVmFunction(1, &.{vm.TypedVal.fromI32(5)}, .{}, null);
    try std.testing.expectEqual(@as(i32, 15), r1.value.asI32());

    // 1. Invalid stage (out-of-bounds preserve slot) auto-rolls back and preserves epoch=1 and counter=15!
    try hr.beginModuleReload(&sch2_str, 2);
    try std.testing.expectError(
        error.MigrationTransformFailed,
        hr.stageVmModuleMigration(bc_v2, &.{.{ .from_slot = 99, .to_slot = 0 }}, &.{}, &.{0}, false),
    );
    try std.testing.expect(hr.active_tx == null);
    try std.testing.expectEqual(@as(u64, 1), hr.static_state.epoch);
    try std.testing.expectEqual(@as(i32, 20), (try hr.invokeVmFunction(1, &.{vm.TypedVal.fromI32(5)}, .{}, null)).value.asI32());

    // 2. Valid stage followed by explicit rollback preserves epoch=1 and counter=20!
    try hr.beginModuleReload(&sch2_str, 2);
    const staged_cnt = try hr.stageVmModuleMigration(bc_v2, &.{.{ .from_slot = 0, .to_slot = 0 }}, &.{}, &.{0}, false);
    try std.testing.expectEqual(@as(usize, 2), staged_cnt);
    try hr.rollbackModuleReload();
    try std.testing.expectEqual(@as(u64, 1), hr.static_state.epoch);
    try std.testing.expectEqual(@as(i32, 22), (try hr.invokeVmFunction(1, &.{vm.TypedVal.fromI32(2)}, .{}, null)).value.asI32());

    // 3. Valid stage + commit migrates preserving counter=22 and initializing multiplier=3!
    try hr.beginModuleReload(&sch2_str, 2);
    _ = try hr.stageVmModuleMigration(bc_v2, &.{.{ .from_slot = 0, .to_slot = 0 }}, &.{}, &.{0}, false);
    _ = try hr.commitVmModuleMigration();
    try std.testing.expectEqual(@as(u64, 2), hr.static_state.epoch);
    try std.testing.expect(std.mem.eql(u8, &hr.static_state.schema_hash, &sch2_str));
    // Now add(5) runs v2: 22 + 5 * 3 = 37!
    const r_after = try hr.invokeVmFunction(1, &.{vm.TypedVal.fromI32(5)}, .{}, null);
    try std.testing.expectEqual(@as(i32, 37), r_after.value.asI32());
}

fn c1GcTriggeringClosureArgFn(
    eng: ?*anyopaque,
    _: ?*anyopaque,
    args: ?[*]const TsfgVal,
    argc: u32,
    out_val: *TsfgVal,
) callconv(.c) i32 {
    const hr: *HotReloadRuntime = @ptrCast(@alignCast(eng orelse return 1));
    if (argc < 1 or args == null) return 2;
    // Force a moving minor GC WHILE `args[0]` holds a young closure env (tag == 6)!
    hr.rt.gc.collectMinor() catch return 12;
    const relocated_env = args.?[0].asObj() orelse return 3;
    const val: i32 = @intCast(@as(i64, @bitCast(relocated_env.scalars[0])));
    out_val.* = TsfgVal.fromI32(val + 1);
    return 0;
}

test "R09 C1 Regression: GC roots & in-place relocation for closure (tag=6) and all managed TsfgVal tags (5,6,7,8,9,14,15)" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const s1 = r04_id.sha256Parts(&.{"r09-c1-schema"});
    const sig = r04_id.sha256Parts(&.{"r09-c1-sig"});
    const eff = r04_id.sha256Parts(&.{"r09-c1-eff"});
    const cap = r04_id.sha256Parts(&.{"r09-c1-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig,
        .effect_hash = &eff,
        .capture_layout_hash = &cap,
        .static_schema_hash = &s1,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, &s1, &.{});
    defer hr.deinit();

    // Verify TsfgVal.isManaged() covers ALL managed tags 5,6,7,8,9,14,15 and excludes scalars
    for ([_]u16{ 5, 6, 7, 8, 9, 14, 15 }) |t| {
        try std.testing.expect((TsfgVal{ .tag = t, .payload = 0 }).isManaged());
    }
    for ([_]u16{ 0, 1, 2, 3, 4, 10, 11, 12, 13 }) |t| {
        try std.testing.expect(!(TsfgVal{ .tag = t, .payload = 0 }).isManaged());
    }

    // 1. Store managed tag=6 (closure), tag=7 (array), tag=9 (heap string) in static_typed, trigger minor GC, deref!
    const env_obj = try rt.gc.alloc(601, .closure_env, 1, 0);
    env_obj.scalars[0] = 777;
    const arr_obj = try rt.gc.alloc(602, .array_backing, 1, 0);
    arr_obj.scalars[0] = 888;
    const str_obj = try rt.gc.alloc(603, .string_obj, 1, 0);
    str_obj.scalars[0] = 999;

    try hr.setStaticVal(0, TsfgVal.fromClosure(99, env_obj));
    try hr.setStaticVal(1, .{ .tag = 7, .payload = @intFromPtr(arr_obj) });
    try hr.setStaticVal(2, .{ .tag = 9, .payload = @intFromPtr(str_obj) });

    try rt.gc.collectMinor();
    try std.testing.expectEqual(@as(u64, 777), hr.getStaticVal(0).asObj().?.scalars[0]);
    try std.testing.expectEqual(@as(u64, 888), hr.getStaticVal(1).asObj().?.scalars[0]);
    try std.testing.expectEqual(@as(u64, 999), hr.getStaticVal(2).asObj().?.scalars[0]);

    // 2. Pass young closure (tag=6) to invokeVal -> callee triggers collectMinor() -> derefs relocated args[0]!
    try hr.registerHotNative(1, 1, .function, true, "c1Fn", contract, &c1GcTriggeringClosureArgFn);
    const young_env2 = try rt.gc.alloc(604, .closure_env, 1, 0);
    young_env2.scalars[0] = 12345;
    const out = try hr.invokeVal(1, null, &.{TsfgVal.fromClosure(99, young_env2)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, out.status);
    try std.testing.expectEqual(@as(i32, 12346), out.value.asI32());
}

test "R09 H1 Regression: attached_vm delayed SlotLease executes pinned descriptor & invokeClosureById prepends env_obj" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const abi_bytes: [32]u8 = @splat(0x55);
    const abi_str = r04_id.formatDigest(abi_bytes);
    const sch_bytes: [32]u8 = @splat(0x66);
    const sch_str = r04_id.formatDigest(sch_bytes);
    const sig_v = r04_id.sha256Parts(&.{"r09-h1-sig"});
    const eff_v = r04_id.sha256Parts(&.{"r09-h1-eff"});
    const cap_v = r04_id.sha256Parts(&.{"r09-h1-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig_v,
        .effect_hash = &eff_v,
        .capture_layout_hash = &cap_v,
        .static_schema_hash = &sch_str,
    };

    const fid0: [32]u8 = @splat(0x11);
    const fid1: [32]u8 = @splat(0x22);
    // Base module:
    //   fn0(x): return x + 100
    //   fn1(env_obj, x): return field_get(env_obj, 0) + x
    const base_bytes = try bc.encodeModule(allocator, .{
        .module_id = @as([32]u8, @splat(1)),
        .abi_hash = abi_bytes,
        .static_schema_hash = sch_bytes,
        .global_count = 0,
        .functions = &.{
            .{
                .function_id = fid0,
                .param_count = 1,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 100 },
                    .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
            .{
                .function_id = fid1,
                .param_count = 2,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .field_get, .dst = 2, .a = 0, .b = 0, .imm32 = 0 },
                    .{ .op = .add_i32, .dst = 3, .a = 2, .b = 1 },
                    .{ .op = .ret, .a = 3 },
                },
            },
        },
    });
    defer allocator.free(base_bytes);

    // Patch module v2 for fn0: return x + 200
    const patch_bytes = try bc.encodeModule(allocator, .{
        .module_id = @as([32]u8, @splat(2)),
        .abi_hash = abi_bytes,
        .static_schema_hash = sch_bytes,
        .global_count = 0,
        .functions = &.{
            .{
                .function_id = fid0,
                .param_count = 1,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 200 },
                    .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
    defer allocator.free(patch_bytes);

    var base_mod = try bc.verifyAndPredecode(allocator, base_bytes, abi_bytes);
    defer base_mod.deinit();
    const vm_inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
    defer vm_inst.destroy();

    var hr = try HotReloadRuntime.init(allocator, rt, &sch_str, &.{});
    defer hr.deinit();
    try hr.attachVmInstance(vm_inst, &abi_str);
    try hr.registerVmBaseFunction(0, .function, true, "fn0", contract);
    try hr.registerVmBaseFunction(1, .closure, false, "cl1", contract);

    // Acquire delayed lease on v1 BEFORE publishing v2!
    var v1_lease = try hr.acquireLease(0);
    try hr.publishVmBytecodePatch(0, patch_bytes, 0, contract, &abi_str, platform.TARGET_NAME, 2);

    // Delayed v1_lease MUST execute v1 (105), NOT v2 (205), even with attached_vm != null!
    const delayed_out = hr.invokeWithLeaseVal(v1_lease, null, &.{TsfgVal.fromI32(5)}, .{}, null);
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, delayed_out.status);
    try std.testing.expectEqual(@as(i32, 105), delayed_out.value.asI32());
    try std.testing.expectEqual(@as(u64, 1), delayed_out.code_version);
    v1_lease.release();
    _ = hr.reclaimRetired();

    // Fresh call executes v2 (205)!
    const fresh_out = try hr.invokeVmFunction(0, &.{vm.TypedVal.fromI32(5)}, .{}, null);
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, fresh_out.status);
    try std.testing.expectEqual(@as(i32, 205), fresh_out.value.asI32());

    // Closure with env_obj != null on attached_vm MUST prepend env_obj and survive minor GC!
    const env_obj = try rt.gc.alloc(701, .closure_env, 3, 1);
    env_obj.scalars[1] = @intFromEnum(bc.ValTag.i32);
    env_obj.scalars[2] = 40;
    const cid = try hr.createClosure(1, env_obj, &cap_v);
    try rt.gc.collectMinor();
    const cl_out = try hr.invokeClosureById(cid, &.{TsfgVal.fromI32(7)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, cl_out.status);
    try std.testing.expectEqual(@as(i32, 47), cl_out.value.asI32());
}

fn h2TrappingHotNativeFn(_: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, _: *TsfgVal) callconv(.c) i32 {
    return 42;
}

test "R09 H2 Regression: vmHostCallHotCallback propagates callee trap and managed_exception to VM caller" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const s1 = r04_id.sha256Parts(&.{"r09-h2-schema"});
    const sig = r04_id.sha256Parts(&.{"r09-h2-sig"});
    const eff = r04_id.sha256Parts(&.{"r09-h2-eff"});
    const cap = r04_id.sha256Parts(&.{"r09-h2-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig,
        .effect_hash = &eff,
        .capture_layout_hash = &cap,
        .static_schema_hash = &s1,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, &s1, &.{});
    defer hr.deinit();

    // Cell 20: trapping native TsfgHotNativeFn returning trap_code = 42
    try hr.registerHotNative(20, 1, .function, true, "trapLeaf", contract, &h2TrappingHotNativeFn);

    // Cell 21: VM bytecode caller invoking Cell 20 via HOT_CALL_CAP_ID
    const fid_caller1: [32]u8 = @splat(0x31);
    const bc_caller1 = try bc.encodeModule(allocator, .{
        .module_id = @as([32]u8, @splat(0x31)),
        .abi_hash = @as([32]u8, @splat(0x31)),
        .static_schema_hash = @as([32]u8, @splat(0x31)),
        .global_count = 0,
        .functions = &.{.{
            .function_id = fid_caller1,
            .param_count = 1,
            .reg_count = 3,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 1, .imm32 = 20 },
                .{ .op = .host_call, .dst = 2, .a = 1, .b = 0, .imm32 = @intCast(HOT_CALL_CAP_ID) },
                .{ .op = .ret, .a = 2 },
            },
        }},
    });
    defer allocator.free(bc_caller1);
    try hr.publishBytecodeEx(21, 1, .function, true, "vmCallsTrap", contract, bc_caller1, fid_caller1);

    const trap_res = try hr.invokeVal(21, null, &.{TsfgVal.fromI32(9)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.trap, trap_res.status);
    try std.testing.expectEqual(@as(i32, 42), trap_res.trap_code);

    // Cell 22: VM bytecode throwing managed exception (i32 999); Cell 23 calls Cell 22 via HOT_CALL_CAP_ID
    const fid_throw: [32]u8 = @splat(0x32);
    const bc_throw = try bc.encodeModule(allocator, .{
        .module_id = @as([32]u8, @splat(0x32)),
        .abi_hash = @as([32]u8, @splat(0x32)),
        .static_schema_hash = @as([32]u8, @splat(0x32)),
        .global_count = 0,
        .functions = &.{.{
            .function_id = fid_throw,
            .param_count = 1,
            .reg_count = 2,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 1, .imm32 = 999 },
                .{ .op = .throw_exc, .a = 1 },
            },
        }},
    });
    defer allocator.free(bc_throw);
    try hr.publishBytecodeEx(22, 1, .function, true, "throwLeaf", contract, bc_throw, fid_throw);

    const fid_caller2: [32]u8 = @splat(0x33);
    const bc_caller2 = try bc.encodeModule(allocator, .{
        .module_id = @as([32]u8, @splat(0x33)),
        .abi_hash = @as([32]u8, @splat(0x33)),
        .static_schema_hash = @as([32]u8, @splat(0x33)),
        .global_count = 0,
        .functions = &.{.{
            .function_id = fid_caller2,
            .param_count = 1,
            .reg_count = 3,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 1, .imm32 = 22 },
                .{ .op = .host_call, .dst = 2, .a = 1, .b = 0, .imm32 = @intCast(HOT_CALL_CAP_ID) },
                .{ .op = .ret, .a = 2 },
            },
        }},
    });
    defer allocator.free(bc_caller2);
    try hr.publishBytecodeEx(23, 1, .function, true, "vmCallsThrow", contract, bc_caller2, fid_caller2);

    const exc_res = try hr.invokeVal(23, null, &.{TsfgVal.fromI32(1)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.managed_exception, exc_res.status);
    try std.testing.expectEqual(@as(i32, 999), exc_res.value.asI32());
}

fn m1UnifiedScale10(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    const x: i32 = if (argc > 0 and args != null) args.?[0].asI32() else 0;
    out_val.* = TsfgVal.fromI32(x * 10);
    return 0;
}

test "R09 M1 Regression: unified_val cell mirrored on attached_vm with zero split-brain" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const abi_bytes: [32]u8 = @splat(0x77);
    const abi_str = r04_id.formatDigest(abi_bytes);
    const sch_bytes: [32]u8 = @splat(0x88);
    const sch_str = r04_id.formatDigest(sch_bytes);
    const sig_v = r04_id.sha256Parts(&.{"r09-m1-sig"});
    const eff_v = r04_id.sha256Parts(&.{"r09-m1-eff"});
    const cap_v = r04_id.sha256Parts(&.{"r09-m1-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig_v,
        .effect_hash = &eff_v,
        .capture_layout_hash = &cap_v,
        .static_schema_hash = &sch_str,
    };

    const fid0: [32]u8 = @splat(0x41);
    const fid1: [32]u8 = @splat(0x42);
    // fn0(x) = call_direct fn1(x) + 1; fn1(x) = x * 2
    const base_bytes = try bc.encodeModule(allocator, .{
        .module_id = @as([32]u8, @splat(0x41)),
        .abi_hash = abi_bytes,
        .static_schema_hash = sch_bytes,
        .global_count = 0,
        .functions = &.{
            .{
                .function_id = fid0,
                .param_count = 1,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 1 },
                    .{ .op = .const_i32, .dst = 2, .imm32 = 1 },
                    .{ .op = .add_i32, .dst = 3, .a = 1, .b = 2 },
                    .{ .op = .ret, .a = 3 },
                },
            },
            .{
                .function_id = fid1,
                .param_count = 1,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 2 },
                    .{ .op = .mul_i32, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
    defer allocator.free(base_bytes);

    var base_mod = try bc.verifyAndPredecode(allocator, base_bytes, abi_bytes);
    defer base_mod.deinit();
    const vm_inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
    defer vm_inst.destroy();

    var hr = try HotReloadRuntime.init(allocator, rt, &sch_str, &.{});
    defer hr.deinit();
    try hr.attachVmInstance(vm_inst, &abi_str);
    try hr.registerVmBaseFunction(0, .function, true, "caller", contract);
    try hr.registerVmBaseFunction(1, .internal_helper, false, "callee", contract);

    // Base bytecode: fn0(5) = 5*2 + 1 = 11
    try std.testing.expectEqual(@as(i32, 11), (try hr.invokeVmFunction(0, &.{vm.TypedVal.fromI32(5)}, .{}, null)).value.asI32());

    // Publish .unified_val TsfgHotNativeFn into fn1: both direct call & intra-VM call_direct see 5*10 = 50 / 51!
    try hr.publishHotNative(1, 2, contract, &m1UnifiedScale10);
    try std.testing.expectEqual(@as(i32, 50), (try hr.invokeVmFunction(1, &.{vm.TypedVal.fromI32(5)}, .{}, null)).value.asI32());
    try std.testing.expectEqual(@as(i32, 51), (try hr.invokeVmFunction(0, &.{vm.TypedVal.fromI32(5)}, .{}, null)).value.asI32());

    // Trapping .unified_val callee invoked via intra-VM call_direct MUST propagate trap!
    try hr.publishHotNative(1, 3, contract, &h2TrappingHotNativeFn);
    const tr = try hr.invokeVmFunction(0, &.{vm.TypedVal.fromI32(5)}, .{}, null);
    try std.testing.expectEqual(rt_mod.BoundaryStatus.trap, tr.status);
}

test "R09 M2 Regression: stop() enforces error.RuntimeStopped across publish, register, rollback, and migration" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const s1 = r04_id.sha256Parts(&.{"r09-m2-schema1"});
    const s2 = r04_id.sha256Parts(&.{"r09-m2-schema2"});
    const sig = r04_id.sha256Parts(&.{"r09-m2-sig"});
    const eff = r04_id.sha256Parts(&.{"r09-m2-eff"});
    const cap = r04_id.sha256Parts(&.{"r09-m2-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig,
        .effect_hash = &eff,
        .capture_layout_hash = &cap,
        .static_schema_hash = &s1,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, &s1, &.{10});
    defer hr.deinit();
    hr.setRollbackHistoryDepth(4);
    try hr.registerHotNative(1, 1, .function, true, "f1", contract, &core_tests.hotNativeLeafV1);
    try hr.publishHotNative(1, 2, contract, &core_tests.hotNativeLeafV3);

    hr.stop();

    try std.testing.expectError(error.RuntimeStopped, hr.registerHotNative(2, 1, .function, true, "f2", contract, &core_tests.hotNativeLeafV1));
    try std.testing.expectError(error.RuntimeStopped, hr.publishHotNative(1, 3, contract, &core_tests.hotNativeLeafV1));
    try std.testing.expectError(error.RuntimeStopped, hr.registerInProcessNative(3, 1, contract, &core_tests.mockNativeV1));
    try std.testing.expectError(error.RuntimeStopped, hr.publishInProcessNative(1, 3, contract, &core_tests.mockNativeV2));
    try std.testing.expectError(error.RuntimeStopped, hr.rollbackFunction(1));
    try std.testing.expectError(error.RuntimeStopped, hr.beginModuleReload(&s2, 2));
    try std.testing.expectError(error.RuntimeStopped, hr.stageModuleMigration(&core_tests.migrateAddSlot));
    try std.testing.expectError(error.RuntimeStopped, hr.commitModuleReload());
    try std.testing.expectError(error.RuntimeStopped, hr.rollbackModuleReload());
    try std.testing.expectError(error.RuntimeStopped, hr.registerClassVTable(100, &.{1}));
}

test "R09 R2 Regression: vmHostCallHotCallback halts VM immediately on callee failure (zero post-trap global_set/field_set & unconditional failure precedence)" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const abi_bytes: [32]u8 = @splat(0x91);
    const abi_str = r04_id.formatDigest(abi_bytes);
    const sch_bytes: [32]u8 = @splat(0x92);
    const sch_str = r04_id.formatDigest(sch_bytes);
    const sig = r04_id.sha256Parts(&.{"r09-r2-halt-sig"});
    const eff = r04_id.sha256Parts(&.{"r09-r2-halt-eff"});
    const cap = r04_id.sha256Parts(&.{"r09-r2-halt-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig,
        .effect_hash = &eff,
        .capture_layout_hash = &cap,
        .static_schema_hash = &sch_str,
    };

    // Callee cell 22: throws managed_exception(999)
    const fid_throw: [32]u8 = @splat(0x93);
    const bc_throw = try bc.encodeModule(allocator, .{
        .module_id = @as([32]u8, @splat(0x93)),
        .abi_hash = abi_bytes,
        .static_schema_hash = sch_bytes,
        .global_count = 0,
        .functions = &.{.{
            .function_id = fid_throw,
            .param_count = 1,
            .reg_count = 2,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 1, .imm32 = 999 },
                .{ .op = .throw_exc, .a = 1 },
            },
        }},
    });
    defer allocator.free(bc_throw);

    // Caller (r0 = target obj, r1 = arg x):
    //   r2 = host_call(HOT_CALL_CAP_ID, 22, r1)   // callee throws managed_exception(999) -> VM MUST halt immediately!
    //   r3 = 777
    //   global_set g[0] = r3                      // MUST NOT execute!
    //   field_set r0.f0 = r3                      // MUST NOT execute!
    //   r4 = 100
    //   r5 = r4 / r2                              // div-by-zero MUST NOT execute or mask managed_exception(999)!
    //   ret r5
    const fid_caller: [32]u8 = @splat(0x94);
    const bc_caller = try bc.encodeModule(allocator, .{
        .module_id = @as([32]u8, @splat(0x94)),
        .abi_hash = abi_bytes,
        .static_schema_hash = sch_bytes,
        .global_count = 1,
        .functions = &.{.{
            .function_id = fid_caller,
            .param_count = 2,
            .reg_count = 7,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 6, .imm32 = 22 },
                .{ .op = .host_call, .dst = 2, .a = 6, .b = 1, .imm32 = @intCast(HOT_CALL_CAP_ID) },
                .{ .op = .const_i32, .dst = 3, .imm32 = 777 },
                .{ .op = .global_set, .a = 3, .imm32 = 0 },
                .{ .op = .field_set, .a = 0, .b = 0, .dst = 3, .imm32 = 0 },
                .{ .op = .const_i32, .dst = 4, .imm32 = 100 },
                .{ .op = .div_i32, .dst = 5, .a = 4, .b = 2 },
                .{ .op = .ret, .a = 5 },
            },
        }},
    });
    defer allocator.free(bc_caller);

    // Part A: Standalone (unattached) bytecode path
    {
        var hr = try HotReloadRuntime.init(allocator, rt, &sch_str, &.{});
        defer hr.deinit();
        try hr.publishBytecodeEx(22, 1, .function, true, "throw999", contract, bc_throw, fid_throw);
        try hr.publishBytecodeEx(0, 1, .function, true, "caller", contract, bc_caller, fid_caller);

        const obj = try rt.gc.alloc(801, .class_instance, 3, 1);
        obj.scalars[1] = @intFromEnum(bc.ValTag.i32);
        obj.scalars[2] = 111;

        const out = try hr.invokeVal(0, null, &.{ TsfgVal.fromObj(obj), TsfgVal.fromI32(1) });
        try std.testing.expectEqual(rt_mod.BoundaryStatus.managed_exception, out.status);
        try std.testing.expectEqual(@as(i32, 999), out.value.asI32());
        // Post-trap field_set MUST NOT have run!
        try std.testing.expectEqual(@as(u64, 111), obj.scalars[2]);
    }

    // Part B: Attached VmInstance path (verifies BOTH global_set and field_set did NOT execute!)
    {
        var base_mod = try bc.verifyAndPredecode(allocator, bc_caller, abi_bytes);
        defer base_mod.deinit();
        const vm_inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
        defer vm_inst.destroy();

        var hr = try HotReloadRuntime.init(allocator, rt, &sch_str, &.{});
        defer hr.deinit();
        try hr.attachVmInstance(vm_inst, &abi_str);
        try hr.registerVmBaseFunction(0, .function, true, "caller", contract);
        try hr.publishBytecodeEx(22, 1, .function, true, "throw999", contract, bc_throw, fid_throw);

        const obj = try rt.gc.alloc(802, .class_instance, 3, 1);
        obj.scalars[1] = @intFromEnum(bc.ValTag.i32);
        obj.scalars[2] = 222;

        const out = try hr.invokeVal(0, null, &.{ TsfgVal.fromObj(obj), TsfgVal.fromI32(1) });
        try std.testing.expectEqual(rt_mod.BoundaryStatus.managed_exception, out.status);
        try std.testing.expectEqual(@as(i32, 999), out.value.asI32());
        // Post-trap global_set & field_set MUST NOT have run!
        try std.testing.expectEqual(false, vm_inst.global_init[0]);
        try std.testing.expectEqual(@as(u64, 222), obj.scalars[2]);
    }
}

fn reentrantNativeMidFn(
    eng_raw: ?*anyopaque,
    _: ?*anyopaque,
    args: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32 {
    const x: i32 = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
    const hr: *HotReloadRuntime = @ptrCast(@alignCast(eng_raw orelse return 13));
    const inner_args = [_]TsfgVal{TsfgVal.fromI32(x + 5)};
    var inner_out = TsfgVal.undef();
    // Re-enters attached_vm bytecode cell 2 while outer VM bytecode cell 0 is active (depth=1)!
    const rc = hr.callHot(2, null, &inner_args, &inner_out);
    if (rc != 0) return rc;
    if (out_val) |o| o.* = TsfgVal.fromI32(inner_out.asI32() * 2);
    return 0;
}

test "R09 Final R1 Regression (Critical-2): Re-entrant VM -> Native unified_val -> VM bytecode preserves depth & fuel without underflow" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const abi_bytes: [32]u8 = @splat(0xA1);
    const abi_str = r04_id.formatDigest(abi_bytes);
    const sch_bytes: [32]u8 = @splat(0xA2);
    const sch_str = r04_id.formatDigest(sch_bytes);
    const sig = r04_id.sha256Parts(&.{"r09-reentrant-sig"});
    const eff = r04_id.sha256Parts(&.{"r09-reentrant-eff"});
    const cap = r04_id.sha256Parts(&.{"r09-reentrant-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig,
        .effect_hash = &eff,
        .capture_layout_hash = &cap,
        .static_schema_hash = &sch_str,
    };

    const fid0: [32]u8 = @splat(0xA3);
    const fid1: [32]u8 = @splat(0xA4);
    const fid2: [32]u8 = @splat(0xA5);
    // fn 0 (bytecode outer): calls fn 1 (patched to unified_val native), returns res + 1
    // fn 1 (base bytecode, patched to native `reentrantNativeMidFn`): calls fn 2 (bytecode leaf)
    // fn 2 (bytecode leaf): returns x * 3
    const bc_mod = try bc.encodeModule(allocator, .{
        .module_id = @as([32]u8, @splat(0xA6)),
        .abi_hash = abi_bytes,
        .static_schema_hash = sch_bytes,
        .global_count = 0,
        .functions = &.{
            .{
                .function_id = fid0,
                .param_count = 1,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 1 },
                    .{ .op = .const_i32, .dst = 2, .imm32 = 1 },
                    .{ .op = .add_i32, .dst = 3, .a = 1, .b = 2 },
                    .{ .op = .ret, .a = 3 },
                },
            },
            .{
                .function_id = fid1,
                .param_count = 1,
                .reg_count = 2,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .ret, .a = 0 },
                },
            },
            .{
                .function_id = fid2,
                .param_count = 1,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 3 },
                    .{ .op = .mul_i32, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
    defer allocator.free(bc_mod);

    var base_mod = try bc.verifyAndPredecode(allocator, bc_mod, abi_bytes);
    defer base_mod.deinit();
    const vm_inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
    defer vm_inst.destroy();

    var hr = try HotReloadRuntime.init(allocator, rt, &sch_str, &.{});
    defer hr.deinit();
    try hr.attachVmInstance(vm_inst, &abi_str);
    try hr.registerVmBaseFunction(0, .function, true, "outer", contract);
    try hr.registerVmBaseFunction(1, .internal_helper, false, "mid", contract);
    try hr.registerVmBaseFunction(2, .internal_helper, false, "leaf", contract);

    // Patch cell 1 to unified_val native that re-enters VM bytecode cell 2!
    try hr.publishHotNative(1, 2, contract, &reentrantNativeMidFn);

    // outer(10) -> mid(10) [native] -> leaf(15) [re-entrant bytecode] = 45 -> *2 = 90 -> +1 = 91!
    const out = try hr.invokeVmFunction(0, &.{vm.TypedVal.fromI32(10)}, .{ .semantic_fuel = 100, .call_depth = 16 }, null);
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, out.status);
    try std.testing.expectEqual(@as(i32, 91), out.value.asI32());
    try std.testing.expectEqual(@as(u32, 0), vm_inst.depth);
    // Fuel from BOTH outer (1) and re-entrant leaf (1) was deducted!
    try std.testing.expect(vm_inst.fuel <= 98);
}

fn nestedTrapOuterNative(
    eng_raw: ?*anyopaque,
    _: ?*anyopaque,
    args: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32 {
    const x: i32 = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
    const hr: *HotReloadRuntime = @ptrCast(@alignCast(eng_raw orelse return 13));
    const inner_args = [_]TsfgVal{TsfgVal.fromI32(x)};
    var inner_out = TsfgVal.undef();
    const rc = hr.callHot(1, null, &inner_args, &inner_out);
    if (rc != 0) return rc;
    if (out_val) |o| o.* = TsfgVal.fromI32(inner_out.asI32() + 1);
    return 0;
}

fn nestedTrapInnerNative(
    _: ?*anyopaque,
    _: ?*anyopaque,
    args: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32 {
    const x: i32 = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
    if (x == 0) return 3; // divide-by-zero trap!
    if (out_val) |o| o.* = TsfgVal.fromI32(x * 10);
    return 0;
}

test "R09 Final R2 Regression (Critical-1): Nested Native -> VM -> Native (trap) unwinds cleanly without depth underflow" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const abi_bytes: [32]u8 = @splat(0xB1);
    const abi_str = r04_id.formatDigest(abi_bytes);
    const sch_bytes: [32]u8 = @splat(0xB2);
    const sch_str = r04_id.formatDigest(sch_bytes);
    const sig = r04_id.sha256Parts(&.{"r09-r2-nested-trap-sig"});
    const eff = r04_id.sha256Parts(&.{"r09-r2-nested-trap-eff"});
    const cap = r04_id.sha256Parts(&.{"r09-r2-nested-trap-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig,
        .effect_hash = &eff,
        .capture_layout_hash = &cap,
        .static_schema_hash = &sch_str,
    };

    const fid0: [32]u8 = @splat(0xB3);
    const fid1: [32]u8 = @splat(0xB4);
    const fid2: [32]u8 = @splat(0xB5);
    const bc_mod = try bc.encodeModule(allocator, .{
        .module_id = @as([32]u8, @splat(0xB6)),
        .abi_hash = abi_bytes,
        .static_schema_hash = sch_bytes,
        .global_count = 0,
        .functions = &.{
            .{
                .function_id = fid0,
                .param_count = 1,
                .reg_count = 2,
                .ops = &.{ .{ .op = .fuel, .a = 1 }, .{ .op = .ret, .a = 0 } },
            },
            .{
                .function_id = fid1,
                .param_count = 1,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 2 },
                    .{ .op = .ret, .a = 1 },
                },
            },
            .{
                .function_id = fid2,
                .param_count = 1,
                .reg_count = 2,
                .ops = &.{ .{ .op = .fuel, .a = 1 }, .{ .op = .ret, .a = 0 } },
            },
        },
    });
    defer allocator.free(bc_mod);

    var base_mod = try bc.verifyAndPredecode(allocator, bc_mod, abi_bytes);
    defer base_mod.deinit();
    const vm_inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
    defer vm_inst.destroy();

    var hr = try HotReloadRuntime.init(allocator, rt, &sch_str, &.{});
    defer hr.deinit();
    try hr.attachVmInstance(vm_inst, &abi_str);
    try hr.registerVmBaseFunction(0, .function, true, "outer", contract);
    try hr.registerVmBaseFunction(1, .internal_helper, false, "vmMid", contract);
    try hr.registerVmBaseFunction(2, .internal_helper, false, "inner", contract);

    try hr.publishHotNative(0, 2, contract, &nestedTrapOuterNative);
    try hr.publishHotNative(2, 2, contract, &nestedTrapInnerNative);

    // Trapping nested call MUST unwind cleanly (no panic) and leave depth == 0!
    const trapped = try hr.invokeVmFunction(0, &.{vm.TypedVal.fromI32(0)}, .{ .semantic_fuel = 100, .call_depth = 16 }, null);
    try std.testing.expectEqual(rt_mod.BoundaryStatus.trap, trapped.status);
    try std.testing.expectEqual(@as(u32, 0), vm_inst.depth);
    try std.testing.expectEqual(@as(u32, 0), hr.unified_call_depth);

    // Subsequent normal call MUST still succeed!
    const ok = try hr.invokeVmFunction(0, &.{vm.TypedVal.fromI32(5)}, .{ .semantic_fuel = 100, .call_depth = 16 }, null);
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, ok.status);
    try std.testing.expectEqual(@as(i32, 51), ok.value.asI32());
}
