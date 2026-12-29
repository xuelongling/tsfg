// SPDX-License-Identifier: MIT
//! Core R09 Hot-Reload unit, cross-tier, class vtable, live closure, rollback,
//! stackmap deferral, and multi-thread concurrency tests.
const std = @import("std");
const proto = @import("../protocols.zig");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const types = @import("types.zig");
const manager = @import("manager.zig");

const HotReloadRuntime = manager.HotReloadRuntime;
const Tier = types.Tier;
const TsfgVal = types.TsfgVal;
const HOT_CALL_CAP_ID = types.HOT_CALL_CAP_ID;
const R09RtCallbacks = types.R09RtCallbacks;
const NativeI32Fn = types.NativeI32Fn;
const FunctionContract = types.FunctionContract;
const HotClosure = types.HotClosure;
const copyDigest71 = types.copyDigest71;

pub fn mockNativeV1(_: *anyopaque, _: *const R09RtCallbacks, a: i32, b: i32) callconv(.c) i32 {
    return a + b + 100;
}

pub fn mockNativeV2(_: *anyopaque, _: *const R09RtCallbacks, a: i32, b: i32) callconv(.c) i32 {
    return a * 2 + b + 200;
}

fn mockRecursiveV1(raw: *anyopaque, cbs: *const R09RtCallbacks, n: i32, _: i32) callconv(.c) i32 {
    if (n <= 0) return 1;
    return n + cbs.call_hot_i32(raw, 2, n - 1);
}

fn mockRecursiveV2(raw: *anyopaque, cbs: *const R09RtCallbacks, n: i32, _: i32) callconv(.c) i32 {
    if (n <= 0) return 10;
    return n * 2 + cbs.call_hot_i32(raw, 2, n - 1);
}

pub fn migrateAddSlot(old: []const i64, allocator: std.mem.Allocator) ![]i64 {
    const out = try allocator.alloc(i64, old.len + 1);
    @memcpy(out[0..old.len], old);
    out[old.len] = 999;
    return out;
}

fn migrateFail(_: []const i64, _: std.mem.Allocator) ![]i64 {
    return error.SimulatedMigrationFailure;
}

// Unified TsfgHotNativeFn test fixtures (sharing ONE R06Runtime / GenGc / StaticStateBlock!)
pub fn hotNativeLeafV1(eng: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    const hr: *HotReloadRuntime = @ptrCast(@alignCast(eng orelse return 1));
    const x: i32 = if (argc > 0 and args != null) args.?[0].asI32() else 0;
    const bonus: i32 = @intCast(hr.getStaticI64(0));
    out_val.* = TsfgVal.fromI32(x + 10 + bonus);
    return 0;
}

pub fn hotNativeLeafV3(eng: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    const hr: *HotReloadRuntime = @ptrCast(@alignCast(eng orelse return 1));
    const x: i32 = if (argc > 0 and args != null) args.?[0].asI32() else 0;
    const bonus: i32 = @intCast(hr.getStaticI64(0));
    // Allocate a young object on the SAME shared GenGc heap and read its field!
    const obj = hr.rt.gc.alloc(77, .class_instance, 1, 0) catch return 12;
    obj.scalars[0] = @intCast(x * 3 + bonus);
    out_val.* = TsfgVal.fromI32(@intCast(@as(i64, @bitCast(obj.scalars[0]))));
    return 0;
}

fn hotNativeCallerToCallee(eng: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    // Calls FunctionCell 10 (whether 10 is Bytecode OR Native!) via callHotC!
    var sub_out = TsfgVal.undef();
    const rc = HotReloadRuntime.callHotC(eng, 10, null, args, argc, &sub_out);
    if (rc != 0) return rc;
    out_val.* = TsfgVal.fromI32(sub_out.asI32() * 2);
    return 0;
}

fn hotNativeF64Double(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    const x: f64 = if (argc > 0 and args != null) args.?[0].asF64() else 0.0;
    out_val.* = TsfgVal.fromF64(x * 2.5 + 1.25);
    return 0;
}

// Class method / override / getter / setter / static method fixtures (TsfgHotNativeFn!)
fn hotAnimalSpeakV1(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    if (argc < 2 or args == null) return 2;
    const recv = args.?[0].asObj() orelse return 3;
    const delta = args.?[1].asI32();
    const base_hp: i32 = @intCast(@as(i64, @bitCast(recv.scalars[0])));
    out_val.* = TsfgVal.fromI32(base_hp + delta);
    return 0;
}

fn hotDogSpeakV1(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    if (argc < 2 or args == null) return 2;
    const recv = args.?[0].asObj() orelse return 3;
    const delta = args.?[1].asI32();
    const base_hp: i32 = @intCast(@as(i64, @bitCast(recv.scalars[0])));
    out_val.* = TsfgVal.fromI32(base_hp * 2 + delta);
    return 0;
}

fn hotDogSpeakV3(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    if (argc < 2 or args == null) return 2;
    const recv = args.?[0].asObj() orelse return 3;
    const delta = args.?[1].asI32();
    const base_hp: i32 = @intCast(@as(i64, @bitCast(recv.scalars[0])));
    out_val.* = TsfgVal.fromI32(base_hp * 10 + delta);
    return 0;
}

fn hotGetHp(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    if (argc < 1 or args == null) return 2;
    const recv = args.?[0].asObj() orelse return 3;
    out_val.* = TsfgVal.fromI32(@intCast(@as(i64, @bitCast(recv.scalars[0]))));
    return 0;
}

fn hotSetHpV1(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    if (argc < 2 or args == null) return 2;
    const recv = args.?[0].asObj() orelse return 3;
    recv.scalars[0] = @bitCast(@as(i64, args.?[1].asI32()));
    out_val.* = TsfgVal.undef();
    return 0;
}

fn hotSetHpV2(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    if (argc < 2 or args == null) return 2;
    const recv = args.?[0].asObj() orelse return 3;
    // Hot-reloaded setter clamps minimum HP at 100!
    const v = @max(args.?[1].asI32(), 100);
    recv.scalars[0] = @bitCast(@as(i64, v));
    out_val.* = TsfgVal.undef();
    return 0;
}

fn hotStaticMakeV1(_: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out_val: *TsfgVal) callconv(.c) i32 {
    out_val.* = TsfgVal.fromI32(42);
    return 0;
}

fn hotStaticMakeV2(_: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out_val: *TsfgVal) callconv(.c) i32 {
    out_val.* = TsfgVal.fromI32(84);
    return 0;
}

// Live closure body fixtures operating directly on GC-managed `env_obj`!
fn hotClosureNativeV1(_: ?*anyopaque, env_raw: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    const env: *gc_mod.GcObject = @ptrCast(@alignCast(env_raw orelse return 4));
    const x: i32 = if (argc > 0 and args != null) args.?[0].asI32() else 0;
    const cur: i32 = @intCast(@as(i64, @bitCast(env.scalars[0])));
    // Mutate captured env slot: cur += x
    const next = cur + x;
    env.scalars[0] = @bitCast(@as(i64, next));
    out_val.* = TsfgVal.fromI32(next);
    return 0;
}

fn hotClosureNativeV3(_: ?*anyopaque, env_raw: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    const env: *gc_mod.GcObject = @ptrCast(@alignCast(env_raw orelse return 4));
    const x: i32 = if (argc > 0 and args != null) args.?[0].asI32() else 0;
    const cur: i32 = @intCast(@as(i64, @bitCast(env.scalars[0])));
    // Hot-reloaded v3 body: cur += x * 10
    const next = cur + x * 10;
    env.scalars[0] = @bitCast(@as(i64, next));
    out_val.* = TsfgVal.fromI32(next);
    return 0;
}

fn makeHelperBytecode(allocator: std.mem.Allocator, fn_id: [32]u8, add_imm: i32) ![]u8 {
    return bc.encodeModule(allocator, .{
        .module_id = @as([32]u8, @splat(1)),
        .abi_hash = @as([32]u8, @splat(2)),
        .static_schema_hash = @as([32]u8, @splat(3)),
        .functions = &.{
            .{
                .function_id = fn_id,
                .param_count = 1,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = add_imm },
                    .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
}

fn makeVmCallerBytecode(allocator: std.mem.Allocator, fn_id: [32]u8, target_cell_id: i32) ![]u8 {
    return bc.encodeModule(allocator, .{
        .module_id = @as([32]u8, @splat(4)),
        .abi_hash = @as([32]u8, @splat(2)),
        .static_schema_hash = @as([32]u8, @splat(3)),
        .functions = &.{
            .{
                .function_id = fn_id,
                .param_count = 1,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = target_cell_id },
                    .{ .op = .host_call, .dst = 2, .a = 1, .b = 0, .imm32 = @bitCast(HOT_CALL_CAP_ID) },
                    .{ .op = .const_i32, .dst = 3, .imm32 = 1 },
                    .{ .op = .add_i32, .dst = 2, .a = 2, .b = 3 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
}

fn makeClosureBytecode(allocator: std.mem.Allocator, fn_id: [32]u8, mult_imm: i32) ![]u8 {
    // param0 = env_obj (*GcObject), param1 = x (i32)
    // Reads field 0 of env_obj (using r05-vm field layout: scalars[1+2*0] tag, scalars[1+2*0+1] payload)
    // Adds x * mult_imm, stores back into field 0, and returns new value!
    return bc.encodeModule(allocator, .{
        .module_id = @as([32]u8, @splat(5)),
        .abi_hash = @as([32]u8, @splat(2)),
        .static_schema_hash = @as([32]u8, @splat(3)),
        .functions = &.{
            .{
                .function_id = fn_id,
                .param_count = 2,
                .reg_count = 6,
                .ref_reg_mask = 1, // reg 0 is env_obj ref!
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .field_get, .dst = 2, .a = 0, .b = 0, .imm32 = 0 },
                    .{ .op = .const_i32, .dst = 3, .imm32 = mult_imm },
                    .{ .op = .mul_i32, .dst = 4, .a = 1, .b = 3 },
                    .{ .op = .add_i32, .dst = 5, .a = 2, .b = 4 },
                    .{ .op = .field_set, .a = 0, .b = 0, .dst = 5, .imm32 = 0 },
                    .{ .op = .ret, .a = 5 },
                },
            },
        },
    });
}

test "R09 FunctionCell delayed lease protection, closure indirection, compatibility rejections, and module reload rollback/commit" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 2 * 1024 * 1024, 65536);
    defer rt.destroy();

    const sig1 = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
    const sig2 = "sha256:2222222222222222222222222222222222222222222222222222222222222222";
    const eff1 = "sha256:3333333333333333333333333333333333333333333333333333333333333333";
    const eff2 = "sha256:4444444444444444444444444444444444444444444444444444444444444444";
    const cap1 = "sha256:5555555555555555555555555555555555555555555555555555555555555555";
    const cap2 = "sha256:6666666666666666666666666666666666666666666666666666666666666666";
    const sch1 = "sha256:7777777777777777777777777777777777777777777777777777777777777777";
    const sch2 = "sha256:8888888888888888888888888888888888888888888888888888888888888888";

    const contract = FunctionContract{
        .signature_hash = sig1,
        .effect_hash = eff1,
        .capture_layout_hash = cap1,
        .static_schema_hash = sch1,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, sch1, &.{ 10, 20 });
    defer hr.deinit();

    try hr.registerInProcessNative(1, 1, contract, &mockNativeV1);
    try hr.registerInProcessNative(2, 1, contract, &mockRecursiveV1);

    // Closure stores stable FunctionId=1 + GC env object (captures 5), NEVER raw code address!
    const env_obj = try rt.gc.alloc(1, .closure_env, 1, 0);
    env_obj.scalars[0] = 5;
    const closure = HotClosure{
        .function_id = 1,
        .env_obj = env_obj,
        .capture_layout_hash = try copyDigest71(cap1),
    };
    const c1 = try hr.invokeClosureI32(closure, 7);
    try std.testing.expectEqual(@as(i32, 112), c1.value); // 7 + 5 + 100

    // Recursive v1: 3 + 2 + 1 + 1 = 7
    const r1 = try hr.invokeI32(2, 3, 0);
    try std.testing.expectEqual(@as(i32, 7), r1.value);

    // Acquire a DELAYED lease on v1 BEFORE publishing v2!
    var delayed_v1 = try hr.acquireLease(1);

    // Reject all incompatible upgrades while keeping v1 live!
    try std.testing.expectError(error.StaleCodeVersion, hr.publishInProcessNative(1, 1, contract, &mockNativeV2));
    try std.testing.expectError(error.SignatureMismatch, hr.publishInProcessNative(1, 2, .{
        .signature_hash = sig2,
        .effect_hash = eff1,
        .capture_layout_hash = cap1,
        .static_schema_hash = sch1,
    }, &mockNativeV2));
    try std.testing.expectError(error.EffectContractMismatch, hr.publishInProcessNative(1, 2, .{
        .signature_hash = sig1,
        .effect_hash = eff2,
        .capture_layout_hash = cap1,
        .static_schema_hash = sch1,
    }, &mockNativeV2));
    try std.testing.expectError(error.CaptureLayoutMismatch, hr.publishInProcessNative(1, 2, .{
        .signature_hash = sig1,
        .effect_hash = eff1,
        .capture_layout_hash = cap2,
        .static_schema_hash = sch1,
    }, &mockNativeV2));
    try std.testing.expectError(error.DataMigrationForbidden, hr.publishInProcessNative(1, 2, .{
        .signature_hash = sig1,
        .effect_hash = eff1,
        .capture_layout_hash = cap1,
        .static_schema_hash = sch2,
    }, &mockNativeV2));

    // Publish valid v2 for both functions
    try hr.publishInProcessNative(1, 2, contract, &mockNativeV2);
    try hr.publishInProcessNative(2, 2, contract, &mockRecursiveV2);

    // Reclaim attempt while delayed_v1 is STILL ACTIVE must defer v1!
    const s1 = hr.reclaimRetired();
    try std.testing.expectEqual(@as(u64, 1), s1.reclaimed_descriptors); // fn 2 v1 reclaimed
    try std.testing.expectEqual(@as(u64, 1), s1.deferred_active); // fn 1 v1 still pinned!

    // New closure invocation immediately hits v2 WITHOUT rebuilding the closure!
    const c2 = try hr.invokeClosureI32(closure, 7);
    try std.testing.expectEqual(@as(i32, 219), c2.value); // 7*2 + 5 + 200
    try std.testing.expectEqual(@as(u64, 2), c2.code_version);

    // Delayed v1 lease STILL executes v1 safely!
    const d1 = hr.invokeWithLease(delayed_v1, 7, 5);
    try std.testing.expectEqual(@as(i32, 112), d1.value);
    try std.testing.expectEqual(@as(u64, 1), d1.code_version);
    delayed_v1.release();

    // Now v1 is cleanly reclaimed!
    const s2 = hr.reclaimRetired();
    try std.testing.expectEqual(@as(u64, 1), s2.reclaimed_descriptors);
    try std.testing.expectEqual(@as(u64, 0), s2.deferred_active);

    // Recursive v2: 6 + 4 + 2 + 10 = 22
    const r2 = try hr.invokeI32(2, 3, 0);
    try std.testing.expectEqual(@as(i32, 22), r2.value);

    // Explicit Module Reload Transaction: failed transform rolls back cleanly preserving [10, 20]
    try hr.beginModuleReload(sch2, 2);
    try std.testing.expectError(error.MigrationTransformFailed, hr.stageModuleMigration(&migrateFail));
    try std.testing.expectEqual(@as(u64, 1), hr.static_state.epoch);
    try std.testing.expectEqual(@as(usize, 2), hr.static_state.values.len);

    // Explicit Module Reload Transaction: commit migrates state [10, 20] -> [10, 20, 999]
    try hr.beginModuleReload(sch2, 2);
    try hr.stageModuleMigration(&migrateAddSlot);
    try hr.commitModuleReload();
    try std.testing.expectEqual(@as(u64, 2), hr.static_state.epoch);
    try std.testing.expectEqual(@as(usize, 3), hr.static_state.values.len);
    try std.testing.expectEqual(@as(i64, 999), hr.static_state.values[2]);
}

test "R09 ALL 4 Cross-Tier Directions (VM->VM, VM->Native, Native->VM, Native->Native) + 3-Phase Hot Reload on ONE Shared GenGc Heap" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const sig = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
    const eff = "sha256:3333333333333333333333333333333333333333333333333333333333333333";
    const cap = "sha256:5555555555555555555555555555555555555555555555555555555555555555";
    const sch = "sha256:7777777777777777777777777777777777777777777777777777777777777777";
    const contract = FunctionContract{
        .signature_hash = sig,
        .effect_hash = eff,
        .capture_layout_hash = cap,
        .static_schema_hash = sch,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, sch, &.{5});
    defer hr.deinit();

    // Cell 10 (non-exported internal helper): starts on Native v1 (x + 10 + static[0]=5)
    try hr.registerHotNative(10, 1, .internal_helper, false, "helper_leaf", contract, &hotNativeLeafV1);
    // Cell 20 (exported VM caller): calls Cell 10 via HOT_CALL_CAP_ID and adds 1
    const vm_caller_fid: [32]u8 = @splat(0x20);
    const vm_caller_bc = try makeVmCallerBytecode(allocator, vm_caller_fid, 10);
    defer allocator.free(vm_caller_bc);
    try hr.publishBytecodeEx(20, 1, .function, true, "vm_caller", contract, vm_caller_bc, vm_caller_fid);
    // Cell 30 (exported Native caller): calls Cell 10 via callHotC and multiplies by 2
    try hr.registerHotNative(30, 1, .function, true, "native_caller", contract, &hotNativeCallerToCallee);
    // Cell 40 (f64 typed signature proving arbitrary TsfgVal signatures beyond i32!)
    try hr.registerHotNative(40, 1, .function, true, "f64_scale", contract, &hotNativeF64Double);

    // Direction 1: VM -> Native (Cell 20 Bytecode -> Cell 10 Native v1): (7 + 10 + 5) + 1 = 23
    const vm_to_nat = try hr.invokeVal(20, null, &.{TsfgVal.fromI32(7)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, vm_to_nat.status);
    try std.testing.expectEqual(@as(i32, 23), vm_to_nat.value.asI32());
    try std.testing.expectEqual(Tier.bytecode, vm_to_nat.tier);

    // Direction 2: Native -> Native (Cell 30 Native -> Cell 10 Native v1): (7 + 10 + 5) * 2 = 44
    const nat_to_nat1 = try hr.invokeVal(30, null, &.{TsfgVal.fromI32(7)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, nat_to_nat1.status);
    try std.testing.expectEqual(@as(i32, 44), nat_to_nat1.value.asI32());
    try std.testing.expectEqual(Tier.native, nat_to_nat1.tier);

    // Typed f64 TsfgVal invocation: 4.0 * 2.5 + 1.25 = 11.25
    const f64_res = try hr.invokeVal(40, null, &.{TsfgVal.fromF64(4.0)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, f64_res.status);
    try std.testing.expectEqual(@as(f64, 11.25), f64_res.value.asF64());

    // Phase 2: Hot-reload internal helper Cell 10 from Native v1 -> Verified R05 Bytecode v2 (x + 100)!
    const leaf_bc_fid: [32]u8 = @splat(0x10);
    const leaf_bc = try makeHelperBytecode(allocator, leaf_bc_fid, 100);
    defer allocator.free(leaf_bc);
    try hr.publishBytecodeEx(10, 2, .internal_helper, false, "helper_leaf", contract, leaf_bc, leaf_bc_fid);

    // Direction 3: VM -> VM (Cell 20 Bytecode -> Cell 10 Bytecode v2): (7 + 100) + 1 = 108
    const vm_to_vm = try hr.invokeVal(20, null, &.{TsfgVal.fromI32(7)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, vm_to_vm.status);
    try std.testing.expectEqual(@as(i32, 108), vm_to_vm.value.asI32());

    // Direction 4: Native -> VM (Cell 30 Native -> Cell 10 Bytecode v2): (7 + 100) * 2 = 214
    const nat_to_vm = try hr.invokeVal(30, null, &.{TsfgVal.fromI32(7)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, nat_to_vm.status);
    try std.testing.expectEqual(@as(i32, 214), nat_to_vm.value.asI32());

    // Phase 3: Hot-reload internal helper Cell 10 from Bytecode v2 -> New Native v3 (allocates on SAME GenGc heap!)
    const young_before = rt.gc.stats.young_count;
    try hr.publishHotNative(10, 3, contract, &hotNativeLeafV3);

    // Both VM -> New Native AND Native -> New Native share StaticStateBlock (5) & GenGc heap!
    const vm_to_nat3 = try hr.invokeVal(20, null, &.{TsfgVal.fromI32(7)}); // (7*3 + 5) + 1 = 27
    try std.testing.expectEqual(@as(i32, 27), vm_to_nat3.value.asI32());
    const nat_to_nat3 = try hr.invokeVal(30, null, &.{TsfgVal.fromI32(7)}); // (7*3 + 5) * 2 = 52
    try std.testing.expectEqual(@as(i32, 52), nat_to_nat3.value.asI32());
    try std.testing.expect(rt.gc.stats.young_count >= young_before + 2);

    const rec = hr.reclaimRetired();
    try std.testing.expectEqual(@as(u64, 2), rec.reclaimed_descriptors);
    try std.testing.expectEqual(@as(usize, 0), hr.retired.items.len);
}

test "R09 Class Method, Override, Getter/Setter, Static Method VTable Hot-Reload + Live Closure Across Moving Minor GC" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const sig = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
    const eff = "sha256:3333333333333333333333333333333333333333333333333333333333333333";
    const cap = "sha256:5555555555555555555555555555555555555555555555555555555555555555";
    const cap_bad = "sha256:6666666666666666666666666666666666666666666666666666666666666666";
    const sch = "sha256:7777777777777777777777777777777777777777777777777777777777777777";
    const contract = FunctionContract{
        .signature_hash = sig,
        .effect_hash = eff,
        .capture_layout_hash = cap,
        .static_schema_hash = sch,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, sch, &.{});
    defer hr.deinit();

    // Register Class VTable FunctionCells:
    //   100 = Animal#speak, 101 = Dog#speak (override), 102 = Animal#get_hp, 103 = Animal#set_hp, 104 = Animal.make (static)
    try hr.registerHotNative(100, 1, .method, false, "Animal#speak", contract, &hotAnimalSpeakV1);
    try hr.registerHotNative(101, 1, .method, false, "Dog#speak", contract, &hotDogSpeakV1);
    try hr.registerHotNative(102, 1, .getter, false, "Animal#hp.get", contract, &hotGetHp);
    try hr.registerHotNative(103, 1, .setter, false, "Animal#hp.set", contract, &hotSetHpV1);
    try hr.registerHotNative(104, 1, .static_method, false, "Animal.make", contract, &hotStaticMakeV1);

    // Animal (type_id = 1000) vtable: [0]=speak(100), [1]=get_hp(102), [2]=set_hp(103)
    try hr.registerClassVTable(1000, &.{ 100, 102, 103 });
    // Dog extends Animal (type_id = 1001) vtable: [0]=Dog#speak(101), [1]=inherited get_hp(102), [2]=inherited set_hp(103)
    try hr.registerClassVTable(1001, &.{ 101, 102, 103 });

    // Allocate live Animal and Dog instances on GenGc heap & hold via static_typed so minor GC relocates them!
    const animal = try rt.gc.alloc(1000, .class_instance, 1, 0);
    animal.scalars[0] = 50;
    const dog = try rt.gc.alloc(1001, .class_instance, 1, 0);
    dog.scalars[0] = 50;
    try hr.setStaticVal(0, TsfgVal.fromObj(animal));
    try hr.setStaticVal(1, TsfgVal.fromObj(dog));

    // v1 dispatch: Animal#speak(5) = 55, Dog#speak(5) = 105, Animal.make() = 42
    try std.testing.expectEqual(@as(i32, 55), (try hr.invokeMethodVal(hr.getStaticVal(0).asObj().?, 0, &.{TsfgVal.fromI32(5)})).value.asI32());
    try std.testing.expectEqual(@as(i32, 105), (try hr.invokeMethodVal(hr.getStaticVal(1).asObj().?, 0, &.{TsfgVal.fromI32(5)})).value.asI32());
    try std.testing.expectEqual(@as(i32, 42), (try hr.invokeVal(104, null, &.{})).value.asI32());

    // Trigger moving minor GC -> physical addresses of live animal & dog relocate!
    const dog_addr_before = @intFromPtr(dog);
    try rt.gc.collectMinor();
    const dog_after_gc = hr.getStaticVal(1).asObj().?;
    try std.testing.expect(@intFromPtr(dog_after_gc) != dog_addr_before);

    // Hot-reload Dog#speak override (v1 -> v3), Animal#set_hp setter (v1 -> v2 clamping >= 100), and Animal.make static method (v1 -> v2)!
    try hr.publishHotNative(101, 2, contract, &hotDogSpeakV3);
    try hr.publishHotNative(103, 2, contract, &hotSetHpV2);
    try hr.publishHotNative(104, 2, contract, &hotStaticMakeV2);

    // Existing relocated `dog` immediately executes hot-reloaded setter (clamps 20 -> 100) + getter (100) + Dog#speak v3 (100*10+5 = 1005)!
    _ = try hr.invokeMethodVal(dog_after_gc, 2, &.{TsfgVal.fromI32(20)});
    try std.testing.expectEqual(@as(i32, 100), (try hr.invokeMethodVal(dog_after_gc, 1, &.{})).value.asI32());
    try std.testing.expectEqual(@as(i32, 1005), (try hr.invokeMethodVal(dog_after_gc, 0, &.{TsfgVal.fromI32(5)})).value.asI32());
    try std.testing.expectEqual(@as(i32, 84), (try hr.invokeVal(104, null, &.{})).value.asI32());

    // Now test LIVE CLOSURE 3-phase hot-reload (Native v1 -> Bytecode v2 -> Native v3) across moving minor GC!
    try hr.registerHotNative(200, 1, .closure, false, "closure_acc", contract, &hotClosureNativeV1);
    const cl_env = try rt.gc.alloc(99, .closure_env, 1, 0);
    cl_env.scalars[0] = 10;
    const cl_env_addr_v1 = @intFromPtr(cl_env);
    const cl_id = try hr.createClosure(200, cl_env, cap);

    // Call v1: 10 + 3 = 13
    const r_cl1 = try hr.invokeClosureById(cl_id, &.{TsfgVal.fromI32(3)});
    try std.testing.expectEqual(@as(i32, 13), r_cl1.value.asI32());

    // Moving minor GC relocates cl_env to a NEW physical address!
    try rt.gc.collectMinor();
    const relocated_env = (try hr.getClosureEnv(cl_id)).?;
    try std.testing.expect(@intFromPtr(relocated_env) != cl_env_addr_v1);
    try std.testing.expectEqual(@as(i64, 13), @as(i64, @bitCast(relocated_env.scalars[0])));

    // Reject capture layout mismatch cleanly!
    try std.testing.expectError(error.CaptureLayoutMismatch, hr.publishHotNative(200, 2, .{
        .signature_hash = sig,
        .effect_hash = eff,
        .capture_layout_hash = cap_bad,
        .static_schema_hash = sch,
    }, &hotClosureNativeV3));

    // Hot-reload closure body to v3 (cur += x * 10) — existing live closure routes automatically!
    try hr.publishHotNative(200, 2, contract, &hotClosureNativeV3);
    const r_cl2 = try hr.invokeClosureById(cl_id, &.{TsfgVal.fromI32(4)});
    try std.testing.expectEqual(@as(i32, 53), r_cl2.value.asI32()); // 13 + 4*10 = 53!

    // Bytecode-tier live closure preserving VM field-layout env_obj across moving minor GC!
    const bc_cl_fid1: [32]u8 = @splat(0xC1);
    const bc_cl_fid2: [32]u8 = @splat(0xC2);
    const bc_cl_v1 = try makeClosureBytecode(allocator, bc_cl_fid1, 2);
    defer allocator.free(bc_cl_v1);
    const bc_cl_v2 = try makeClosureBytecode(allocator, bc_cl_fid2, 10);
    defer allocator.free(bc_cl_v2);
    try hr.publishBytecodeEx(201, 1, .closure, false, "bc_closure", contract, bc_cl_v1, bc_cl_fid1);
    const vm_cl_env = try rt.gc.alloc(100, .closure_env, 3, 1);
    vm_cl_env.scalars[1] = @intFromEnum(bc.ValTag.i32);
    vm_cl_env.scalars[2] = 7;
    const vm_cl_id = try hr.createClosure(201, vm_cl_env, cap);
    // v1: 7 + 3*2 = 13
    try std.testing.expectEqual(@as(i32, 13), (try hr.invokeClosureById(vm_cl_id, &.{TsfgVal.fromI32(3)})).value.asI32());
    // Force minor GC relocating vm_cl_env, then hot-reload closure body to v2 (*10)!
    try rt.gc.collectMinor();
    try hr.publishBytecodeEx(201, 2, .closure, false, "bc_closure", contract, bc_cl_v2, bc_cl_fid2);
    // v2: 13 + 3*10 = 43 on the EXACT SAME relocated env_obj!
    try std.testing.expectEqual(@as(i32, 43), (try hr.invokeClosureById(vm_cl_id, &.{TsfgVal.fromI32(3)})).value.asI32());
}

test "R09 SlotLease Deferred AOT StackMap Unregistration, Monotonic Rollback, and Clean Stop" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const sig = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
    const eff = "sha256:3333333333333333333333333333333333333333333333333333333333333333";
    const cap = "sha256:5555555555555555555555555555555555555555555555555555555555555555";
    const sch = "sha256:7777777777777777777777777777777777777777777777777777777777777777";
    const contract = FunctionContract{
        .signature_hash = sig,
        .effect_hash = eff,
        .capture_layout_hash = cap,
        .static_schema_hash = sch,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, sch, &.{0});
    defer hr.deinit();
    hr.setRollbackHistoryDepth(4);

    // Publish v1 Native, v2 Native WITH AOT StackMap, v3 Bytecode
    try hr.registerHotNative(1, 1, .function, true, "f", contract, &hotNativeLeafV1);
    const roots_arr = [_]proto.RootEntry{.{ .kind = "live_ref", .slotOffset = 0, .tagOffset = -1 }};
    const sm_arr = [_]proto.SafepointEntry{.{ .frameSize = 16, .pcOffset = 32, .roots = &roots_arr }};
    try hr.publishHotNativeWithStackMap(1, 2, contract, &hotNativeLeafV3, &sm_arr);
    try std.testing.expectEqual(@as(usize, 1), rt.gc.aot_stackmaps.count());

    // Pin a SlotLease on v2 BEFORE rolling back!
    var v2_lease = try hr.acquireLease(1);
    try std.testing.expectEqual(@as(u64, 2), v2_lease.codeVersion());

    // Roll back from v2 -> v1 (monotonic codeVersion becomes 3!)
    // Because v2_lease is STILL ACTIVE, v2's AOT StackMap MUST NOT be unregistered yet!
    const rb1 = try hr.rollbackFunction(1);
    try std.testing.expectEqual(@as(u64, 3), rb1.code_version);
    try std.testing.expectEqual(@as(u64, 1), rb1.reclaim.deferred_active);
    try std.testing.expectEqual(@as(usize, 1), rt.gc.aot_stackmaps.count());

    // Live calls immediately execute restored v1 (7 + 10 = 17), while pinned lease still runs v2 (7 * 3 = 21)!
    try std.testing.expectEqual(@as(i32, 17), (try hr.invokeVal(1, null, &.{TsfgVal.fromI32(7)})).value.asI32());
    try std.testing.expectEqual(@as(i32, 21), hr.invokeWithLeaseVal(v2_lease, null, &.{TsfgVal.fromI32(7)}, .{}, null).value.asI32());

    // Release v2 lease -> reclaimRetired() unregisters v2's AOT StackMap cleanly!
    v2_lease.release();
    const rec = hr.reclaimRetired();
    try std.testing.expectEqual(@as(u64, 1), rec.reclaimed_descriptors);
    try std.testing.expectEqual(@as(u64, 0), rec.deferred_active);
    try std.testing.expectEqual(@as(usize, 0), rt.gc.aot_stackmaps.count());

    // Rolling back again with empty history fails cleanly
    try std.testing.expectError(error.NoRollbackHistory, hr.rollbackFunction(1));

    hr.stop();
    try std.testing.expect(hr.stopped);
}

test "R09 4-thread concurrent callers interleaved with 20 rapid hot-reload publishes and epoch reclamation" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 2 * 1024 * 1024, 65536);
    defer rt.destroy();

    const sig1 = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
    const eff1 = "sha256:3333333333333333333333333333333333333333333333333333333333333333";
    const cap1 = "sha256:5555555555555555555555555555555555555555555555555555555555555555";
    const sch1 = "sha256:7777777777777777777777777777777777777777777777777777777777777777";
    const contract = FunctionContract{
        .signature_hash = sig1,
        .effect_hash = eff1,
        .capture_layout_hash = cap1,
        .static_schema_hash = sch1,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, sch1, &.{1});
    defer hr.deinit();
    try hr.registerInProcessNative(1, 1, contract, &mockNativeV1);

    const WorkerCtx = struct {
        hr: *HotReloadRuntime,
        done: *std.atomic.Value(bool),
        started: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        calls: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
        bad: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

        fn run(ctx: *@This()) void {
            _ = ctx.started.fetchAdd(1, .acq_rel);
            while (!ctx.done.load(.acquire)) {
                const out = ctx.hr.invokeI32(1, 4, 3) catch {
                    _ = ctx.bad.fetchAdd(1, .monotonic);
                    continue;
                };
                // Must NEVER observe torn version/result!
                // Odd versions run mockNativeV1 (4+3+100 = 107), even versions run mockNativeV2 (8+3+200 = 211)
                const expected: i32 = if ((out.code_version % 2) == 1) 107 else 211;
                if (out.status != .ok or out.value != expected) {
                    _ = ctx.bad.fetchAdd(1, .monotonic);
                }
                _ = ctx.calls.fetchAdd(1, .monotonic);
            }
        }
    };

    var done = std.atomic.Value(bool).init(false);
    var ctx = WorkerCtx{ .hr = &hr, .done = &done };
    var threads: [3]std.Thread = undefined;
    for (0..3) |i| {
        threads[i] = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctx});
    }
    while (ctx.started.load(.acquire) < 3) {
        std.atomic.spinLoopHint();
    }

    // 20 rapid alternating hot-reload publishes while 3 threads hammer FunctionCell 1!
    for (2..22) |ver| {
        const before_calls = ctx.calls.load(.acquire);
        const target_fn: NativeI32Fn = if ((ver % 2) == 1) &mockNativeV1 else &mockNativeV2;
        try hr.publishInProcessNative(1, @intCast(ver), contract, target_fn);
        _ = hr.reclaimRetired();
        while (ctx.calls.load(.acquire) < before_calls + 25) {
            std.atomic.spinLoopHint();
        }
    }

    done.store(true, .release);
    for (0..3) |i| threads[i].join();

    _ = hr.reclaimRetired();
    try std.testing.expectEqual(@as(u64, 0), ctx.bad.load(.acquire));
    try std.testing.expect(ctx.calls.load(.acquire) > 100);
    try std.testing.expectEqual(@as(usize, 0), hr.retired.items.len);
}
