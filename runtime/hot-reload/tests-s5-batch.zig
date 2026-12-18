// SPDX-License-Identifier: MIT
//! Phase 3 S5 Unit & Integration Tests:
//!   - Single-verify 15-function VM batch sharing ONE refcounted `OwnedBcModule`
//!   - 3-module / 12-function multi-module batch & 60 FPS zero-tearing frame-end commit
//!   - All-or-Nothing rollback when function #12 fails contract/arity validation
//!   - Non-quiescent / active-lease reentrancy guard (`error.ExecutionBusy`, preserves pending batch)
//!   - Fail-closed ECS migration hook sequencing at frame-end commit
//!   - `VmInstance` `patchFunctionsBytecodeBatch` single-module sharing & rollback
//!   - C-ABI roundtrip (`tsfg_engine_{has_pending,stage_batch,commit_pending,discard_pending}_hot_reload`)
//!     including ECS active-borrow busy guard (`TSFG_HOT_RELOAD_ERR_BUSY`) and 60-round leak stress.
const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const vm = @import("../tsfg-vm.zig");
const r04_id = @import("../identity.zig");
const platform = @import("../tsfg-platform.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const c_eng = @import("../c-abi/engine.zig");
const hot_abi = @import("../c-abi/hot-reload-abi.zig");
const host_types = @import("../core/host-types.zig");
const types = @import("types.zig");
const manager = @import("manager.zig");

const HotReloadRuntime = manager.HotReloadRuntime;
const FunctionContract = types.FunctionContract;
const BatchFnSpec = types.BatchFnSpec;
const BytecodeModuleBatchInput = types.BytecodeModuleBatchInput;
const TsfgVal = types.TsfgVal;

const SCHEMA_A = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const SIG_1 = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
const SIG_BAD = "sha256:9999999999999999999999999999999999999999999999999999999999999999";
const EFF_1 = "sha256:2222222222222222222222222222222222222222222222222222222222222222";
const CAP_1 = "sha256:3333333333333333333333333333333333333333333333333333333333333333";

fn makeBatchTbcAlloc(
    allocator: std.mem.Allocator,
    fn_count: usize,
    base_offset: i32,
    abi_byte: u8,
    schema_bytes: [32]u8,
    arity_override_idx: ?usize,
) ![]u8 {
    const fn_specs = try allocator.alloc(bc.RawFnSpec, fn_count);
    defer allocator.free(fn_specs);
    const ops_all = try allocator.alloc([3]bc.RawOpSpec, fn_count);
    defer allocator.free(ops_all);
    const names = try allocator.alloc([16]u8, fn_count);
    defer allocator.free(names);

    for (0..fn_count) |i| {
        var fid: [32]u8 = [_]u8{0} ** 32;
        fid[0] = @intCast(i + 1);
        fid[1] = 0x55;
        ops_all[i] = .{
            .{ .op = .fuel, .a = 1 },
            .{ .op = .const_i32, .dst = 1, .imm32 = base_offset + @as(i32, @intCast(i)) },
            .{ .op = .ret, .a = 1 },
        };
        const n_slice = std.fmt.bufPrint(&names[i], "f{d}", .{i}) catch "fn";
        const pcnt: u16 = if (arity_override_idx != null and arity_override_idx.? == i) 2 else 1;
        fn_specs[i] = .{
            .function_id = fid,
            .param_count = pcnt,
            .reg_count = 3,
            .is_exported = true,
            .name = n_slice,
            .ops = &ops_all[i],
        };
    }

    return bc.encodeModule(allocator, .{
        .module_id = [_]u8{0x10} ** 32,
        .abi_hash = [_]u8{abi_byte} ** 32,
        .static_schema_hash = schema_bytes,
        .functions = fn_specs,
        .force_v3 = true,
    });
}

fn hotNativeAdd10(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    const x: i32 = if (argc > 0 and args != null) args.?[0].asI32() else 0;
    out_val.* = TsfgVal.fromI32(x + 10);
    return 0;
}

fn hotNativeAdd100(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    const x: i32 = if (argc > 0 and args != null) args.?[0].asI32() else 0;
    out_val.* = TsfgVal.fromI32(x + 100);
    return 0;
}

fn hotNativeAdd200(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    const x: i32 = if (argc > 0 and args != null) args.?[0].asI32() else 0;
    out_val.* = TsfgVal.fromI32(x + 200);
    return 0;
}

test "S5: 15-function VM batch verifies .tbc ONCE, shares ONE refcounted OwnedBcModule, and commits atomically at frame end" {
    const alloc = std.testing.allocator;
    const schema_raw: [32]u8 = [_]u8{0xaa} ** 32;
    const abi_raw: [32]u8 = [_]u8{0x22} ** 32;
    const abi_str = r04_id.formatDigest(abi_raw);

    const base_bc = try makeBatchTbcAlloc(alloc, 15, 100, 0x22, schema_raw, null);
    defer alloc.free(base_bc);
    const patch_v2_bc = try makeBatchTbcAlloc(alloc, 15, 2000, 0x22, schema_raw, null);
    defer alloc.free(patch_v2_bc);
    const patch_v3_bc = try makeBatchTbcAlloc(alloc, 15, 3000, 0x22, schema_raw, null);
    defer alloc.free(patch_v3_bc);

    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 65536);
    defer rt.destroy();
    var base_mod = try bc.verifyAndPredecode(alloc, base_bc, null);
    defer base_mod.deinit();
    const vm_inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
    defer vm_inst.destroy();

    var hr = try HotReloadRuntime.init(alloc, rt, SCHEMA_A, &.{});
    defer hr.deinit();
    try hr.attachVmInstance(vm_inst, &abi_str);

    const contract = FunctionContract{
        .signature_hash = SIG_1,
        .effect_hash = EFF_1,
        .capture_layout_hash = CAP_1,
        .static_schema_hash = SCHEMA_A,
    };
    var specs_v2: [15]BatchFnSpec = undefined;
    var specs_v3: [15]BatchFnSpec = undefined;
    for (0..15) |i| {
        const fid: u32 = @intCast(i);
        try hr.registerVmBaseFunction(fid, .function, true, "fn", contract);
        specs_v2[i] = .{ .function_id = fid, .patch_fn_idx = fid, .code_version = 2, .contract = contract };
        specs_v3[i] = .{ .function_id = fid, .patch_fn_idx = fid, .code_version = 3, .contract = contract };
    }

    // Stage 15-function v2 batch: MUST verify .tbc EXACTLY ONCE!
    try std.testing.expect(!hr.hasPendingBatch());
    const bid2 = try hr.stageBytecodeBatch(patch_v2_bc, &specs_v2, &abi_str, platform.TARGET_NAME, 2, null);
    try std.testing.expectEqual(@as(u64, 1), bid2);
    try std.testing.expect(hr.hasPendingBatch());
    try std.testing.expectEqual(@as(u64, 1), hr.total_bc_verifies);

    // Mid-frame check BEFORE commit: ALL 15 functions MUST still execute v1 (zero tearing)!
    for (0..15) |i| {
        const out = try hr.invokeVal(@intCast(i), null, &.{TsfgVal.fromI32(0)});
        try std.testing.expectEqual(@as(i32, 100 + @as(i32, @intCast(i))), out.value.asI32());
        try std.testing.expectEqual(@as(u64, 1), out.code_version);
    }

    // Frame-end quiescent commit flips ALL 15 functions in ONE epoch!
    const stats2 = try hr.commitPendingBatch(true);
    try std.testing.expect(!hr.hasPendingBatch());
    try std.testing.expectEqual(@as(u64, 1), stats2.batch_id);
    try std.testing.expectEqual(stats2.epoch_before + 1, stats2.epoch_after);
    try std.testing.expectEqual(@as(u32, 15), stats2.functions_committed);

    // Every cell shares the EXACT SAME OwnedBcModule pointer with refcount == 15!
    const shared_ptr = hr.cells.get(0).?.current.load(.acquire).bc_module_owned.?;
    try std.testing.expectEqual(@as(u32, 15), shared_ptr.refcount.load(.acquire));
    for (0..15) |i| {
        const desc = hr.cells.get(@intCast(i)).?.current.load(.acquire);
        try std.testing.expectEqual(shared_ptr, desc.bc_module_owned.?);
        const out = try hr.invokeVal(@intCast(i), null, &.{TsfgVal.fromI32(0)});
        try std.testing.expectEqual(@as(i32, 2000 + @as(i32, @intCast(i))), out.value.asI32());
        try std.testing.expectEqual(@as(u64, 2), out.code_version);
    }

    // Second 15-function batch (v3) replaces v2 -> old shared OwnedBcModule refcount drops 15 -> 0 & frees cleanly!
    _ = try hr.stageBytecodeBatch(patch_v3_bc, &specs_v3, &abi_str, platform.TARGET_NAME, 3, null);
    try std.testing.expectEqual(@as(u64, 2), hr.total_bc_verifies);
    const stats3 = try hr.commitPendingBatch(true);
    try std.testing.expectEqual(@as(u32, 15), stats3.functions_committed);
    try std.testing.expectEqual(@as(u64, 15), stats3.reclaimed_descriptors);
    for (0..15) |i| {
        const out = try hr.invokeVal(@intCast(i), null, &.{TsfgVal.fromI32(0)});
        try std.testing.expectEqual(@as(i32, 3000 + @as(i32, @intCast(i))), out.value.asI32());
    }
}

test "S5: 3-module 12-function batch All-or-Nothing rollback on 12th function conflict and 60 FPS zero-tearing" {
    const alloc = std.testing.allocator;
    const schema_raw: [32]u8 = [_]u8{0xaa} ** 32;
    const abi_raw: [32]u8 = [_]u8{0x33} ** 32;
    const abi_str = r04_id.formatDigest(abi_raw);

    const base_bc = try makeBatchTbcAlloc(alloc, 12, 10, 0x33, schema_raw, null);
    defer alloc.free(base_bc);
    const mod1_bc = try makeBatchTbcAlloc(alloc, 4, 1000, 0x33, schema_raw, null);
    defer alloc.free(mod1_bc);
    const mod2_bc = try makeBatchTbcAlloc(alloc, 4, 2000, 0x33, schema_raw, null);
    defer alloc.free(mod2_bc);
    const mod3_bc = try makeBatchTbcAlloc(alloc, 4, 3000, 0x33, schema_raw, null);
    defer alloc.free(mod3_bc);
    // Bad module 3: 4th function (12th overall) has mismatched arity (param_count=2 instead of 1)
    const mod3_bad_arity = try makeBatchTbcAlloc(alloc, 4, 9000, 0x33, schema_raw, 3);
    defer alloc.free(mod3_bad_arity);

    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 65536);
    defer rt.destroy();
    var base_mod = try bc.verifyAndPredecode(alloc, base_bc, null);
    defer base_mod.deinit();
    const vm_inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
    defer vm_inst.destroy();

    var hr = try HotReloadRuntime.init(alloc, rt, SCHEMA_A, &.{});
    defer hr.deinit();
    try hr.attachVmInstance(vm_inst, &abi_str);

    const good_contract = FunctionContract{
        .signature_hash = SIG_1,
        .effect_hash = EFF_1,
        .capture_layout_hash = CAP_1,
        .static_schema_hash = SCHEMA_A,
    };
    const bad_sig_contract = FunctionContract{
        .signature_hash = SIG_BAD,
        .effect_hash = EFF_1,
        .capture_layout_hash = CAP_1,
        .static_schema_hash = SCHEMA_A,
    };
    for (0..12) |i| {
        try hr.registerVmBaseFunction(@intCast(i), .function, true, "fn", good_contract);
    }

    var m1_specs: [4]BatchFnSpec = undefined;
    var m2_specs: [4]BatchFnSpec = undefined;
    var m3_specs_bad_sig: [4]BatchFnSpec = undefined;
    var m3_specs_good: [4]BatchFnSpec = undefined;
    for (0..4) |i| {
        const k: u32 = @intCast(i);
        m1_specs[i] = .{ .function_id = k, .patch_fn_idx = k, .code_version = 2, .contract = good_contract };
        m2_specs[i] = .{ .function_id = 4 + k, .patch_fn_idx = k, .code_version = 2, .contract = good_contract };
        m3_specs_good[i] = .{ .function_id = 8 + k, .patch_fn_idx = k, .code_version = 2, .contract = good_contract };
        m3_specs_bad_sig[i] = .{
            .function_id = 8 + k,
            .patch_fn_idx = k,
            .code_version = 2,
            .contract = if (i == 3) bad_sig_contract else good_contract,
        };
    }

    // 1. 12th function has SignatureMismatch -> ENTIRE 3-module batch rejected all-or-nothing!
    const bad_sig_mods = [_]BytecodeModuleBatchInput{
        .{ .bytecode_bytes = mod1_bc, .specs = &m1_specs },
        .{ .bytecode_bytes = mod2_bc, .specs = &m2_specs },
        .{ .bytecode_bytes = mod3_bc, .specs = &m3_specs_bad_sig },
    };
    try std.testing.expectError(
        error.SignatureMismatch,
        hr.stageMultiModuleBytecodeBatch(&bad_sig_mods, &abi_str, platform.TARGET_NAME, 2, null, &.{}),
    );
    try std.testing.expect(!hr.hasPendingBatch());
    try std.testing.expectEqual(@as(u64, 0), hr.total_bc_verifies); // caught before even verifying bytecode!

    // 2. 12th function has ArityMismatch in module 3 bytecode -> modules 1 & 2 rolled back cleanly, zero live changes!
    const bad_arity_mods = [_]BytecodeModuleBatchInput{
        .{ .bytecode_bytes = mod1_bc, .specs = &m1_specs },
        .{ .bytecode_bytes = mod2_bc, .specs = &m2_specs },
        .{ .bytecode_bytes = mod3_bad_arity, .specs = &m3_specs_good },
    };
    try std.testing.expectError(
        error.ArityMismatch,
        hr.stageMultiModuleBytecodeBatch(&bad_arity_mods, &abi_str, platform.TARGET_NAME, 2, null, &.{}),
    );
    try std.testing.expect(!hr.hasPendingBatch());
    for (0..12) |i| {
        const out = try hr.invokeVal(@intCast(i), null, &.{TsfgVal.fromI32(0)});
        try std.testing.expectEqual(@as(i32, 10 + @as(i32, @intCast(i))), out.value.asI32());
        try std.testing.expectEqual(@as(u64, 1), out.code_version);
    }

    // 3. Valid 3-module 12-function batch during simulated 60 FPS loop:
    //    Frames 0..29 see 100% v1, batch staged mid-frame 29, frame-end commit at frame 29 end,
    //    Frames 30..59 see 100% v2 (ZERO intra-frame version skew!).
    const good_mods = [_]BytecodeModuleBatchInput{
        .{ .bytecode_bytes = mod1_bc, .specs = &m1_specs },
        .{ .bytecode_bytes = mod2_bc, .specs = &m2_specs },
        .{ .bytecode_bytes = mod3_bc, .specs = &m3_specs_good },
    };

    for (0..60) |frame| {
        if (frame == 29) {
            _ = try hr.stageMultiModuleBytecodeBatch(&good_mods, &abi_str, platform.TARGET_NAME, 2, null, &.{});
            try std.testing.expect(hr.hasPendingBatch());
        }
        // Within any single frame, ALL 12 functions MUST report the exact same code_version!
        const first_res = try hr.invokeVal(0, null, &.{TsfgVal.fromI32(0)});
        const frame_ver = first_res.code_version;
        for (1..12) |fi| {
            const r = try hr.invokeVal(@intCast(fi), null, &.{TsfgVal.fromI32(0)});
            try std.testing.expectEqual(frame_ver, r.code_version);
        }
        // Frame-end quiescent commit (fast-path no-op on 59 frames, atomic 12-fn flip on frame 29!)
        const cs = try hr.commitPendingBatch(true);
        if (frame == 29) {
            try std.testing.expectEqual(@as(u32, 12), cs.functions_committed);
            try std.testing.expectEqual(@as(u32, 3), cs.modules_committed);
        } else {
            try std.testing.expectEqual(@as(u32, 0), cs.functions_committed);
        }
    }
}

test "S5: non-quiescent commit returns ExecutionBusy preserving pending batch + fail-closed ECS migration hook" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 65536);
    defer rt.destroy();
    var hr = try HotReloadRuntime.init(alloc, rt, SCHEMA_A, &.{});
    defer hr.deinit();

    const contract = FunctionContract{
        .signature_hash = SIG_1,
        .effect_hash = EFF_1,
        .capture_layout_hash = CAP_1,
        .static_schema_hash = SCHEMA_A,
    };
    try hr.registerHotNative(0, 1, .function, true, "f0", contract, &hotNativeAdd10);
    try hr.registerHotNative(1, 1, .function, true, "f1", contract, &hotNativeAdd10);

    const HookCtx = struct {
        should_fail: bool = true,
        calls: u32 = 0,
        last_batch_id: u64 = 0,
        fn run(raw: ?*anyopaque, batch_id: u64, tmeta: []const u8) types.HotReloadError!u32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            self.last_batch_id = batch_id;
            if (tmeta.len == 0 or self.should_fail) return error.SchemaMigrationFailed;
            return 3;
        }
    };
    var hook_ctx = HookCtx{};
    hr.setEcsMigrationHook(.{ .ctx = &hook_ctx, .migrate_fn = &HookCtx.run });

    const specs = [_]BatchFnSpec{
        .{ .function_id = 0, .native_entry = &hotNativeAdd100, .code_version = 2, .contract = contract },
        .{ .function_id = 1, .native_entry = &hotNativeAdd200, .code_version = 2, .contract = contract },
    };
    const bid = try hr.stageInProcessNativeBatch(&specs, 2, 1, "{\"components\":[]}");

    // 1. Caller reports non-quiescent -> ExecutionBusy, pending batch preserved!
    try std.testing.expectError(error.ExecutionBusy, hr.commitPendingBatch(false));
    try std.testing.expect(hr.hasPendingBatch());

    // 2. Active lease on function 0 -> ExecutionBusy, pending batch preserved!
    {
        var lease = try hr.acquireLease(0);
        defer lease.release();
        try std.testing.expectError(error.ExecutionBusy, hr.commitPendingBatch(true));
        try std.testing.expect(hr.hasPendingBatch());
    }

    // 3. ECS migration hook fails -> SchemaMigrationFailed, live cells STILL v1, pending batch preserved!
    try std.testing.expectError(error.SchemaMigrationFailed, hr.commitPendingBatch(true));
    try std.testing.expectEqual(@as(u32, 1), hook_ctx.calls);
    try std.testing.expect(hr.hasPendingBatch());
    try std.testing.expectEqual(@as(i32, 15), (try hr.invokeVal(0, null, &.{TsfgVal.fromI32(5)})).value.asI32());
    try std.testing.expectEqual(@as(i32, 15), (try hr.invokeVal(1, null, &.{TsfgVal.fromI32(5)})).value.asI32());

    // 4. ECS migration hook succeeds -> atomic commit flips BOTH cells & reports ecs_components_migrated == 3!
    hook_ctx.should_fail = false;
    const cs = try hr.commitPendingBatch(true);
    try std.testing.expectEqual(bid, cs.batch_id);
    try std.testing.expectEqual(@as(u32, 2), cs.functions_committed);
    try std.testing.expectEqual(@as(u32, 3), cs.ecs_components_migrated);
    try std.testing.expectEqual(@as(i32, 105), (try hr.invokeVal(0, null, &.{TsfgVal.fromI32(5)})).value.asI32());
    try std.testing.expectEqual(@as(i32, 205), (try hr.invokeVal(1, null, &.{TsfgVal.fromI32(5)})).value.asI32());
}

test "S5: VmInstance patchFunctionsBytecodeBatch shares ONE OwnedPatchMod and rejects atomically on Nth failure" {
    const alloc = std.testing.allocator;
    const schema_raw: [32]u8 = [_]u8{0xaa} ** 32;
    const abi_raw: [32]u8 = [_]u8{0x44} ** 32;
    const abi_str = r04_id.formatDigest(abi_raw);

    const base_bc = try makeBatchTbcAlloc(alloc, 8, 10, 0x44, schema_raw, null);
    defer alloc.free(base_bc);
    const patch_bc = try makeBatchTbcAlloc(alloc, 8, 500, 0x44, schema_raw, null);
    defer alloc.free(patch_bc);
    const bad_bc = try makeBatchTbcAlloc(alloc, 8, 900, 0x44, schema_raw, 7);
    defer alloc.free(bad_bc);

    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 65536);
    defer rt.destroy();
    var base_mod = try bc.verifyAndPredecode(alloc, base_bc, null);
    defer base_mod.deinit();
    const inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
    defer inst.destroy();

    const contract = vm.PatchContract{
        .sig_hash = SIG_1,
        .effect_hash = EFF_1,
        .capture_layout_hash = CAP_1,
        .static_schema_hash = SCHEMA_A,
        .abi_hash = &abi_str,
        .target_triple = platform.TARGET_NAME,
    };
    var targets: [8]vm.patch_manager.BatchBytecodeTarget = undefined;
    for (0..8) |i| {
        targets[i] = .{ .fn_idx = @intCast(i), .patch_fn_idx = @intCast(i), .contract = contract };
    }

    // 8th function arity mismatch -> entire batch rejected, owned_patch_mods stays 0!
    try std.testing.expectError(
        error.ArityMismatch,
        vm.patch_manager.patchFunctionsBytecodeBatch(inst, bad_bc, &targets, 2),
    );
    try std.testing.expectEqual(@as(usize, 0), inst.owned_patch_mods.items.len);

    // Valid 8-function batch -> ONE OwnedPatchMod shared across all 8 hot_slots!
    try vm.patch_manager.patchFunctionsBytecodeBatch(inst, patch_bc, &targets, 2);
    try std.testing.expectEqual(@as(usize, 1), inst.owned_patch_mods.items.len);
    const shared_mod = inst.owned_patch_mods.items[0].mod_ptr;
    for (0..8) |i| {
        try std.testing.expectEqual(shared_mod, inst.hot_slots[i].current.patch_mod.?);
        const out = inst.callFunction(base_mod.functions[i].function_id, &.{vm.TypedVal.fromI32(0)}, .{}, null);
        try std.testing.expectEqual(@as(i32, 500 + @as(i32, @intCast(i))), out.value.asI32());
    }
}

test "S5 C-ABI: tsfg_engine_{has_pending,stage_batch,commit_pending,discard_pending}_hot_reload + ECS borrow busy guard + 60-round leak stress" {
    const alloc = std.testing.allocator;
    const eng = try c_eng.TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, SCHEMA_A);
    defer eng.destroy();

    const contract = FunctionContract{
        .signature_hash = SIG_1,
        .effect_hash = EFF_1,
        .capture_layout_hash = CAP_1,
        .static_schema_hash = SCHEMA_A,
    };
    try eng.hot.registerHotNative(0, 1, .function, true, "f0", contract, &hotNativeAdd10);
    try eng.hot.registerHotNative(1, 1, .function, true, "f1", contract, &hotNativeAdd10);

    // Steady-state: no pending batch -> has_pending == 0, commit returns 0 with committed == 0
    try std.testing.expectEqual(@as(i32, 0), hot_abi.tsfg_engine_has_pending_hot_reload(eng));
    var idle_stats = host_types.TsfgHotReloadCommitStats{};
    try std.testing.expectEqual(host_types.TSFG_HOT_RELOAD_OK, hot_abi.tsfg_engine_commit_pending_hot_reload(eng, &idle_stats));
    try std.testing.expectEqual(@as(u32, 0), idle_stats.committed);

    // Register an ECS component + entity to verify active ECS column borrow triggers TSFG_HOT_RELOAD_ERR_BUSY (-7)
    const comp_id = try eng.dynamic_world.registerComponent("Pos", 8, 4);
    const ent = try eng.dynamic_world.spawn(@as(u64, 1) << @intCast(comp_id));
    _ = ent;
    const chunk = eng.dynamic_world.archetypes.items[0].chunks.items[0];
    const col = chunk.findColumn(comp_id).?;

    // Stage native batch via C-ABI
    const entries = [_]host_types.TsfgHotReloadFnEntry{
        .{
            .function_id = 0,
            .native_fn = @ptrCast(&hotNativeAdd100),
            .signature_hash = SIG_1,
            .effect_hash = EFF_1,
            .capture_layout_hash = CAP_1,
            .static_schema_hash = SCHEMA_A,
        },
        .{
            .function_id = 1,
            .native_fn = @ptrCast(&hotNativeAdd200),
            .signature_hash = SIG_1,
            .effect_hash = EFF_1,
            .capture_layout_hash = CAP_1,
            .static_schema_hash = SCHEMA_A,
        },
    };
    const desc = host_types.TsfgHotReloadBatchDesc{
        .tier = host_types.TSFG_HOT_RELOAD_TIER_NATIVE,
        .function_count = 2,
        .module_count = 1,
        .functions = &entries,
    };
    var bid: u64 = 0;
    try std.testing.expectEqual(host_types.TSFG_HOT_RELOAD_OK, hot_abi.tsfg_engine_stage_batch_reload(eng, &desc, &bid));
    try std.testing.expectEqual(@as(u64, 1), bid);
    try std.testing.expectEqual(@as(i32, 1), hot_abi.tsfg_engine_has_pending_hot_reload(eng));

    // Active ECS column read borrow -> MUST reject commit with TSFG_HOT_RELOAD_ERR_BUSY (-7) and keep batch staged!
    try col.acquireRead();
    var busy_stats = host_types.TsfgHotReloadCommitStats{};
    try std.testing.expectEqual(host_types.TSFG_HOT_RELOAD_ERR_BUSY, hot_abi.tsfg_engine_commit_pending_hot_reload(eng, &busy_stats));
    try std.testing.expectEqual(@as(i32, 1), hot_abi.tsfg_engine_has_pending_hot_reload(eng));
    col.releaseRead();

    // Quiescent frame end -> commit succeeds atomically!
    var cstats = host_types.TsfgHotReloadCommitStats{};
    try std.testing.expectEqual(host_types.TSFG_HOT_RELOAD_OK, hot_abi.tsfg_engine_commit_pending_hot_reload(eng, &cstats));
    try std.testing.expectEqual(@as(u32, 1), cstats.committed);
    try std.testing.expectEqual(@as(u32, 2), cstats.functions_committed);
    try std.testing.expectEqual(@as(i32, 0), hot_abi.tsfg_engine_has_pending_hot_reload(eng));

    // Discard test: stage then discard cleanly
    try std.testing.expectEqual(host_types.TSFG_HOT_RELOAD_OK, hot_abi.tsfg_engine_stage_batch_reload(eng, &desc, &bid));
    try std.testing.expectEqual(@as(i32, 1), hot_abi.tsfg_engine_has_pending_hot_reload(eng));
    try std.testing.expectEqual(host_types.TSFG_HOT_RELOAD_OK, hot_abi.tsfg_engine_discard_pending_hot_reload(eng));
    try std.testing.expectEqual(@as(i32, 0), hot_abi.tsfg_engine_has_pending_hot_reload(eng));

    // 60-round zero-leak batch stage + commit stress (std.testing.allocator asserts 0 leaked bytes!)
    for (0..60) |_| {
        try std.testing.expectEqual(host_types.TSFG_HOT_RELOAD_OK, hot_abi.tsfg_engine_stage_batch_reload(eng, &desc, null));
        try std.testing.expectEqual(host_types.TSFG_HOT_RELOAD_OK, hot_abi.tsfg_engine_commit_pending_hot_reload(eng, null));
    }
    try std.testing.expectEqual(@as(usize, 0), eng.hot.retired.items.len);
}

test "S5 + S6 Joint C-ABI: frame-end commit executes real DynamicEcsWorld SoA+AoS migration atomically before flipping functions" {
    const alloc = std.testing.allocator;
    const eng = try c_eng.TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, SCHEMA_A);
    defer eng.destroy();

    const contract = FunctionContract{
        .signature_hash = SIG_1,
        .effect_hash = EFF_1,
        .capture_layout_hash = CAP_1,
        .static_schema_hash = SCHEMA_A,
    };
    try eng.hot.registerHotNative(0, 1, .function, true, "f0", contract, &hotNativeAdd10);
    try eng.hot.registerHotNative(1, 1, .function, true, "f1", contract, &hotNativeAdd10);

    // Register live ECS component `Velocity { vx: f32, vy: f32 }` and populate an entity!
    const vel_id = try eng.dynamic_world.registerComponentSchema("Velocity", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });
    const ent = try eng.dynamic_world.spawn(@as(u64, 1) << @intCast(vel_id));
    _ = ent;
    const chunk = eng.dynamic_world.archetypes.items[0].chunks.items[0];
    const col = chunk.findColumn(vel_id).?;
    (try col.fieldSliceF32(0, 1))[0] = 3.5;
    (try col.fieldSliceF32(1, 1))[0] = -2.25;
    col.syncRowToPacked(0);

    // Stage batch with updated `.tmeta` widening `vy: f32 -> f64` and adding `vz: f32 = 9.0`!
    const v2_tmeta =
        \\{"components":[{"name":"Velocity","fields":[{"name":"vx","type":"f32"},{"name":"vy","type":"f64"},{"name":"vz","type":"f32","defaultVal":9.0}]}]}
    ;
    const entries = [_]host_types.TsfgHotReloadFnEntry{
        .{
            .function_id = 0,
            .native_fn = @ptrCast(&hotNativeAdd100),
            .signature_hash = SIG_1,
            .effect_hash = EFF_1,
            .capture_layout_hash = CAP_1,
            .static_schema_hash = SCHEMA_A,
        },
        .{
            .function_id = 1,
            .native_fn = @ptrCast(&hotNativeAdd200),
            .signature_hash = SIG_1,
            .effect_hash = EFF_1,
            .capture_layout_hash = CAP_1,
            .static_schema_hash = SCHEMA_A,
        },
    };
    const desc = host_types.TsfgHotReloadBatchDesc{
        .tier = host_types.TSFG_HOT_RELOAD_TIER_NATIVE,
        .function_count = 2,
        .module_count = 1,
        .functions = &entries,
        .tmeta_json_ptr = v2_tmeta.ptr,
        .tmeta_json_len = v2_tmeta.len,
    };

    try std.testing.expectEqual(host_types.TSFG_HOT_RELOAD_OK, hot_abi.tsfg_engine_stage_batch_reload(eng, &desc, null));
    var stats = host_types.TsfgHotReloadCommitStats{};
    try std.testing.expectEqual(host_types.TSFG_HOT_RELOAD_OK, hot_abi.tsfg_engine_commit_pending_hot_reload(eng, &stats));
    try std.testing.expectEqual(@as(u32, 1), stats.committed);
    try std.testing.expectEqual(@as(u32, 2), stats.functions_committed);
    try std.testing.expectEqual(@as(u32, 1), stats.ecs_components_migrated);

    // Verify SoA fields preserved `vx`, losslessly widened `vy` to `f64`, and initialized `vz = 9.0`!
    const migrated_col = eng.dynamic_world.archetypes.items[0].chunks.items[0].findColumn(vel_id).?;
    try std.testing.expectEqual(@as(f32, 3.5), (try migrated_col.fieldSliceF32(0, 1))[0]);
    try std.testing.expectEqual(@as(f64, -2.25), (try migrated_col.fieldSliceF64(1, 1))[0]);
    try std.testing.expectEqual(@as(f32, 9.0), (try migrated_col.fieldSliceF32(2, 1))[0]);
    // And verify BOTH functions flipped atomically in the exact same quiescent commit!
    try std.testing.expectEqual(@as(i32, 105), (try eng.hot.invokeVal(0, null, &.{TsfgVal.fromI32(5)})).value.asI32());
    try std.testing.expectEqual(@as(i32, 205), (try eng.hot.invokeVal(1, null, &.{TsfgVal.fromI32(5)})).value.asI32());
}

fn lockProbingEcsHook(ctx: ?*anyopaque, _: u64, _: []const u8) types.HotReloadError!u32 {
    const hr: *HotReloadRuntime = @ptrCast(@alignCast(ctx orelse return 0));
    // Must NOT deadlock: `commitPendingBatch` MUST call `ecs_migration_hook` outside `publish_lock`!
    hr.publish_lock.lock();
    hr.publish_lock.unlock();
    return 3;
}

test "S5 regressions: rollback depth shrinkage eviction, ecs_migration_hook outside publish_lock, empty abi_hash fail-closed, and stale batch auto-clear" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    var hr = try HotReloadRuntime.init(allocator, rt, SCHEMA_A, &.{});
    defer hr.deinit();

    const contract = FunctionContract{
        .signature_hash = SIG_1,
        .effect_hash = EFF_1,
        .capture_layout_hash = CAP_1,
        .static_schema_hash = SCHEMA_A,
    };
    try hr.registerHotNative(0, 1, .function, true, "f0", contract, &hotNativeAdd10);

    // 1. Shrink `max_rollback_depth` from 5 -> 1 after filling history to 5, then commit -> exact eviction capacity (0 OOB!)
    hr.setRollbackHistoryDepth(5);
    var v: u64 = 2;
    while (v <= 6) : (v += 1) {
        const specs = [_]BatchFnSpec{.{ .function_id = 0, .native_entry = &hotNativeAdd100, .code_version = v, .contract = contract }};
        _ = try hr.stageInProcessNativeBatch(&specs, v, 1, null);
        _ = try hr.commitPendingBatch(true);
    }
    try std.testing.expectEqual(@as(usize, 5), hr.cells.get(0).?.history.items.len);
    hr.setRollbackHistoryDepth(1);
    hr.setEcsMigrationHook(.{ .ctx = &hr, .migrate_fn = &lockProbingEcsHook });
    {
        const specs = [_]BatchFnSpec{.{ .function_id = 0, .native_entry = &hotNativeAdd200, .code_version = 7, .contract = contract }};
        _ = try hr.stageInProcessNativeBatch(&specs, 7, 1, "{\"components\":[]}");
        const cstats = try hr.commitPendingBatch(true);
        try std.testing.expectEqual(@as(u32, 3), cstats.ecs_components_migrated);
        try std.testing.expectEqual(@as(usize, 1), hr.cells.get(0).?.history.items.len);
        try std.testing.expect(cstats.reclaimed_descriptors >= 5);
    }

    // 2. Stale pending_batch auto-clears on `StaleCodeVersion` instead of wedging permanently!
    {
        const specs_stale = [_]BatchFnSpec{.{ .function_id = 0, .native_entry = &hotNativeAdd100, .code_version = 8, .contract = contract }};
        _ = try hr.stageInProcessNativeBatch(&specs_stale, 8, 1, null);
        // Advance cell 0 directly to v9 so pending batch (expecting v7) becomes stale
        try hr.publishHotNative(0, 9, contract, &hotNativeAdd10);
        try std.testing.expectError(error.StaleCodeVersion, hr.commitPendingBatch(true));
        try std.testing.expect(!hr.hasPendingBatch());
        // Next idle commit succeeds cleanly with 0 functions committed
        const idle = try hr.commitPendingBatch(true);
        try std.testing.expectEqual(@as(u32, 0), idle.functions_committed);
    }

    // 3. Empty `abi_hash` rejected fail-closed when `has_attached_abi == true`!
    const base_bc = try makeBatchTbcAlloc(allocator, 1, 10, 0x22, [_]u8{0xaa} ** 32, null);
    defer allocator.free(base_bc);
    var vmod = try bc.verifyAndPredecode(allocator, base_bc, null);
    defer vmod.deinit();
    const vm_inst = try vm.VmInstance.create(rt, &vmod, &rt.capabilities, .{});
    defer vm_inst.destroy();
    const abi_str = r04_id.formatDigest(vmod.abi_hash);
    try hr.attachVmInstance(vm_inst, &abi_str);
    const empty_abi_specs = [_]BatchFnSpec{.{ .function_id = 0, .patch_fn_idx = 0, .code_version = 10, .contract = contract }};
    try std.testing.expectError(
        error.AbiHandshakeMismatch,
        hr.stageBytecodeBatch(base_bc, &empty_abi_specs, "", platform.TARGET_NAME, 10, null),
    );
}

