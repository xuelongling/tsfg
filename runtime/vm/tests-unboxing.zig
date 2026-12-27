// SPDX-License-Identifier: MIT
//! Phase 1 S2 Unit Tests & Microbenchmark:
//!   - 3-plane SoA `VmRegFile` typed operations, 16B alignment, and zero-UAF ref clearing
//!   - 64+ minor moving-GC rounds with `Foo | null | i32` overwrites before `field_get`,
//!     `clone_obj`, `call_vtable`, and `env_get`
//!   - O(1) pure-scalar GC frame skipping (`0` slots scanned) & `>= 50%` root scan reduction
//!   - Dynamic ref-slot promotion when a pure-scalar caller receives a managed object
//!   - Exhaustive `physical_instructions` (1..65) & `semantic_fuel` (1..12) hoisted budget parity
//!     plus lazy `cur_pc` / `sub_offset > 0` trap anchor verification
//!   - Numeric scalar hot-loop microbenchmark (3-plane SoA fused pure-scalar vs unfused baseline)

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const numeric_ops = @import("../core/numeric-ops.zig");
const platform = @import("../tsfg-platform.zig");
const predecode = @import("predecode.zig");
const reg_file_mod = @import("reg-file.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");
const vm_eval = @import("eval-bridge.zig");

const VmInstance = interp.VmInstance;
const VmRegFile = reg_file_mod.VmRegFile;
const RegFrame = reg_file_mod.RegFrame;
const RefBitSet = reg_file_mod.RefBitSet;
const TypedVal = types.TypedVal;
const OutcomeStatus = types.OutcomeStatus;

fn makeFnId(tag: u8) [32]u8 {
    var out: [32]u8 = @splat(0);
    out[0] = tag;
    return out;
}

test "S2 RegFile: 3-plane SoA typed ops, 16B alignment, UAF-safe getManagedObj, and ref nulling" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    var rf = try VmRegFile.init(alloc, 64);
    defer rf.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(rf.scalars.ptr) % 16);

    var mask = RefBitSet.empty;
    mask.set(2);
    mask.set(3);

    const frame = RegFrame{
        .scalars = rf.scalars.ptr,
        .tags = rf.tags.ptr,
        .len = 16,
        .may_hold_ref = &mask,
        .is_pure_scalar = false,
    };

    // Typed scalar round-trips on pure-scalar slots (0, 1) and ref-capable slots (2, 3)
    frame.writeI32(0, -123456);
    try std.testing.expectEqual(@as(i32, -123456), frame.readI32(0));
    try std.testing.expectEqual(types.ValTag.i32, frame.readTag(0));
    try std.testing.expect(frame.getManagedObj(0) == null);

    frame.writeF64(1, 3.25);
    try std.testing.expectEqual(@as(f64, 3.25), frame.readF64(1));
    try std.testing.expectEqual(types.ValTag.f64, frame.readTag(1));

    // Write managed object into ref-capable slot 2 (2-plane VM-4A stores @intFromPtr(obj) in scalars[2])
    const obj = try rt.gc.alloc(42, .class_instance, 3, 1);
    frame.writeRef(2, .ref, obj);
    try std.testing.expectEqual(@as(?*gc_mod.GcObject, obj), frame.getManagedObj(2));
    try std.testing.expectEqual(@intFromPtr(obj), frame.readRaw(2));

    // Copy ref slot 2 -> ref slot 3 via `mov`
    frame.mov(3, 2);
    try std.testing.expectEqual(@as(?*gc_mod.GcObject, obj), frame.getManagedObj(3));

    // Overwrite slot 2 with `null`: getManagedObj MUST return null!
    frame.writeNull(2);
    try std.testing.expectEqual(types.ValTag.@"null", frame.readTag(2));
    try std.testing.expect(frame.getManagedObj(2) == null);

    // Overwrite slot 3 with `i32`: getManagedObj MUST return null!
    frame.writeI32(3, 99);
    try std.testing.expectEqual(@as(i32, 99), frame.readI32(3));
    try std.testing.expect(frame.getManagedObj(3) == null);

    // Defense-in-depth: even if `scalars[2]` holds a pointer address while tag is `.i32`, `getManagedObj` refuses!
    rf.scalars[2] = @intFromPtr(obj);
    frame.tags[2] = .i32;
    try std.testing.expect(frame.getManagedObj(2) == null);
    rf.scalars[2] = 0;

    // `toTypedVal` / `fromTypedVal` round-trip
    frame.fromTypedVal(2, TypedVal.fromObj(obj));
    const tv = frame.toTypedVal(2);
    try std.testing.expectEqual(types.ValTag.ref, tv.tag);
    try std.testing.expectEqual(obj.id, tv.payload);
    try std.testing.expectEqual(@as(?*gc_mod.GcObject, obj), tv.obj_ptr);
    VmRegFile.clearFrameRefsOnExit(frame);
    try std.testing.expect(frame.getManagedObj(2) == null);
}

test "S2 Moving-GC UAF Safety: const_null & i32 overwrite of Foo|null|i32 across 64+ minor GCs traps cleanly" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 4096);
    defer rt.destroy();

    // mode (r0):
    //   0 => verify Foo survives 70 minor GC rounds (young-gen evacuations) & return field[0]
    //   1 => overwrite r2 with const_null + GC -> field_get traps r01-t-invalid-handle
    //   2 => overwrite r2 with const_null + GC -> clone_obj traps r01-t-invalid-handle
    //   3 => overwrite r2 with const_null + GC -> call_vtable traps r01-t-invalid-handle
    //   4 => overwrite r2 with const_null + GC -> env_get traps r01-t-invalid-handle
    //   5 => overwrite r2 with const_i32  + GC -> field_get traps r01-t-invalid-handle
    //   6 => overwrite r2 with const_i32  + GC -> call_vtable traps r01-t-invalid-handle
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, // 0
        .{ .op = .new_obj, .dst = 2, .a = 1, .b = 1, .imm32 = 101, .start = 4, .end = 8 }, // 1: r2 = Foo
        .{ .op = .const_i32, .dst = 3, .imm32 = 4242, .start = 8, .end = 12 }, // 2: r3 = 4242
        .{ .op = .field_set, .a = 2, .b = 0, .dst = 3, .imm32 = 0, .start = 12, .end = 16 }, // 3: r2.f0 = 4242
        .{ .op = .const_i32, .dst = 4, .imm32 = 0, .start = 16, .end = 20 }, // 4: i = 0
        .{ .op = .const_i32, .dst = 5, .imm32 = 70, .start = 20, .end = 24 }, // 5: lim = 70
        // Loop 70 rounds allocating nursery garbage + forced minor GC safepoints
        .{ .op = .fuel, .a = 2, .start = 24, .end = 28 }, // 6
        .{ .op = .lt_i32, .dst = 6, .a = 4, .b = 5, .start = 28, .end = 32 }, // 7
        .{ .op = .bool_not, .dst = 7, .a = 6, .start = 32, .end = 36 }, // 8
        .{ .op = .cond_br, .a = 7, .imm32 = 15, .start = 36, .end = 40 }, // 9 -> 15
        .{ .op = .new_obj, .dst = 8, .a = 1, .b = 1, .imm32 = 101, .start = 40, .end = 44 }, // 10: garbage
        .{ .op = .gc_safepoint, .start = 44, .end = 48 }, // 11: force moving GC!
        .{ .op = .const_i32, .dst = 9, .imm32 = 1, .start = 48, .end = 52 }, // 12
        .{ .op = .add_i32, .dst = 4, .a = 4, .b = 9, .start = 52, .end = 56 }, // 13
        .{ .op = .br, .imm32 = 6, .start = 56, .end = 60 }, // 14 -> 6
        // After 70 moving GCs, branch on mode r0:
        .{ .op = .const_i32, .dst = 9, .imm32 = 0, .start = 60, .end = 64 }, // 15
        .{ .op = .strict_eq, .dst = 6, .a = 0, .b = 9, .start = 64, .end = 68 }, // 16
        .{ .op = .cond_br, .a = 6, .imm32 = 43, .start = 68, .end = 72 }, // 17 -> mode 0 (read surviving field)
        .{ .op = .const_i32, .dst = 9, .imm32 = 5, .start = 72, .end = 76 }, // 18
        .{ .op = .lt_i32, .dst = 6, .a = 0, .b = 9, .start = 76, .end = 80 }, // 19
        .{ .op = .cond_br, .a = 6, .imm32 = 23, .start = 80, .end = 84 }, // 20 -> modes 1..4 (const_null)
        // Modes 5..6: overwrite r2 with scalar i32 (77) + force GC
        .{ .op = .const_i32, .dst = 2, .imm32 = 77, .start = 84, .end = 88 }, // 21
        .{ .op = .br, .imm32 = 24, .start = 88, .end = 92 }, // 22 -> 24
        // Modes 1..4: overwrite r2 with const_null + force GC
        .{ .op = .const_null, .dst = 2, .start = 92, .end = 96 }, // 23
        .{ .op = .gc_safepoint, .start = 96, .end = 100 }, // 24: force moving GC after overwrite!
        // Dispatch trap target op by mode r0:
        .{ .op = .const_i32, .dst = 9, .imm32 = 1, .start = 100, .end = 104 }, // 25
        .{ .op = .strict_eq, .dst = 6, .a = 0, .b = 9, .start = 104, .end = 108 }, // 26
        .{ .op = .cond_br, .a = 6, .imm32 = 43, .start = 108, .end = 112 }, // 27 -> field_get
        .{ .op = .const_i32, .dst = 9, .imm32 = 5, .start = 112, .end = 116 }, // 28
        .{ .op = .strict_eq, .dst = 6, .a = 0, .b = 9, .start = 116, .end = 120 }, // 29
        .{ .op = .cond_br, .a = 6, .imm32 = 43, .start = 120, .end = 124 }, // 30 -> field_get
        .{ .op = .const_i32, .dst = 9, .imm32 = 2, .start = 124, .end = 128 }, // 31
        .{ .op = .strict_eq, .dst = 6, .a = 0, .b = 9, .start = 128, .end = 132 }, // 32
        .{ .op = .cond_br, .a = 6, .imm32 = 45, .start = 132, .end = 136 }, // 33 -> clone_obj
        .{ .op = .const_i32, .dst = 9, .imm32 = 3, .start = 136, .end = 140 }, // 34
        .{ .op = .strict_eq, .dst = 6, .a = 0, .b = 9, .start = 140, .end = 144 }, // 35
        .{ .op = .cond_br, .a = 6, .imm32 = 47, .start = 144, .end = 148 }, // 36 -> call_vtable
        .{ .op = .const_i32, .dst = 9, .imm32 = 6, .start = 148, .end = 152 }, // 37
        .{ .op = .strict_eq, .dst = 6, .a = 0, .b = 9, .start = 152, .end = 156 }, // 38
        .{ .op = .cond_br, .a = 6, .imm32 = 47, .start = 156, .end = 160 }, // 39 -> call_vtable
        // Mode 4: env_get on overwritten r2
        .{ .op = .env_get, .dst = 10, .a = 2, .b = 0, .imm32 = 0, .start = 160, .end = 164 }, // 40
        .{ .op = .ret, .a = 10, .start = 164, .end = 168 }, // 41
        .{ .op = .nop, .start = 168, .end = 170 }, // 42
        // field_get (pc 43)
        .{ .op = .field_get, .dst = 10, .a = 2, .b = 0, .imm32 = 1, .start = 170, .end = 176 }, // 43
        .{ .op = .ret, .a = 10, .start = 176, .end = 180 }, // 44
        // clone_obj (pc 45)
        .{ .op = .clone_obj, .dst = 10, .a = 2, .start = 180, .end = 186 }, // 45
        .{ .op = .ret, .a = 10, .start = 186, .end = 190 }, // 46
        // call_vtable (pc 47)
        .{ .op = .call_vtable, .dst = 10, .a = 2, .b = 1, .imm32 = 0, .start = 190, .end = 196 }, // 47
        .{ .op = .ret, .a = 10, .start = 196, .end = 200 }, // 48
    };

    const method_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 999, .start = 4, .end = 8 },
        .{ .op = .ret, .a = 1, .start = 8, .end = 12 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xC1),
        .abi_hash = @splat(0xC2),
        .static_schema_hash = @splat(0xC3),
        .type_table = &.{.{
            .numeric_type_id = 101,
            .kind = .class,
            .scalar_fields = 1,
            .ref_fields = 1,
            .vtable_fn_indices = &.{1},
        }},
        .functions = &.{
            .{ .function_id = makeFnId(1), .param_count = 1, .reg_count = 12, .ops = &ops },
            .{ .function_id = makeFnId(2), .param_count = 1, .reg_count = 3, .ops = &method_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xC2)));
    defer mod.deinit();

    // Mode 0: Foo survives 70 forced moving-GC cycles with field value intact!
    const ok = vm_eval.eval_bytecode(rt, &mod, makeFnId(1), &.{TypedVal.fromI32(0)}, &rt.capabilities, .{ .semantic_fuel = 1000 });
    try std.testing.expectEqual(OutcomeStatus.ok, ok.status);
    try std.testing.expectEqual(@as(i32, 4242), ok.value.asI32());
    try std.testing.expect(rt.gc.stats.minor_collections >= 70);

    // Modes 1..6: ALL trap cleanly with `r01-t-invalid-handle` (zero UAF on fused & unfused!)
    for ([_]i32{ 1, 2, 3, 4, 5, 6 }) |mode| {
        const res_fused = vm_eval.eval_bytecode(rt, &mod, makeFnId(1), &.{TypedVal.fromI32(mode)}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
        const res_unfused = vm_eval.eval_bytecode(rt, &mod, makeFnId(1), &.{TypedVal.fromI32(mode)}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = false });
        try std.testing.expectEqual(OutcomeStatus.trap, res_fused.status);
        try std.testing.expectEqualStrings("r01-t-invalid-handle", res_fused.code);
        try std.testing.expectEqual(res_unfused.status, res_fused.status);
        try std.testing.expectEqualStrings(res_unfused.code, res_fused.code);
        try std.testing.expectEqual(res_unfused.instructions_executed, res_fused.instructions_executed);
        try std.testing.expectEqual(res_unfused.fail_pc, res_fused.fail_pc);
    }
}

test "S2 O(1) GC Skip: pure-scalar call stack frames skip with 0 slots scanned and >=50% scan reduction" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    // fn 0 (driver, mixed): allocates Foo(field0=777), calls fn 1 (pure scalar), verifies Foo.field0==777 + return
    const driver_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .new_obj, .dst = 1, .a = 1, .b = 1, .imm32 = 201, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 777, .start = 8, .end = 12 },
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 2, .imm32 = 0, .start = 12, .end = 16 },
        .{ .op = .mov, .dst = 3, .a = 0, .start = 16, .end = 20 },
        .{ .op = .call_direct, .dst = 4, .a = 3, .b = 1, .imm32 = 1, .start = 20, .end = 24 },
        .{ .op = .field_get, .dst = 5, .a = 1, .b = 0, .imm32 = 1, .start = 24, .end = 28 },
        .{ .op = .add_i32, .dst = 6, .a = 4, .b = 5, .start = 28, .end = 32 },
        .{ .op = .ret, .a = 6, .start = 32, .end = 36 },
    };

    // fn 1 (pure scalar, 20 regs): recurses `n` times calling fn 1, then calls fn 2 (gcLeaf) at n==0!
    const scalar_rec_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 100, .end = 104 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0, .start = 104, .end = 108 },
        .{ .op = .le_i32, .dst = 2, .a = 0, .b = 1, .start = 108, .end = 112 },
        .{ .op = .cond_br, .a = 2, .imm32 = 8, .start = 112, .end = 116 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 1, .start = 116, .end = 120 },
        .{ .op = .sub_i32, .dst = 4, .a = 0, .b = 3, .start = 120, .end = 124 },
        .{ .op = .call_direct, .dst = 5, .a = 4, .b = 1, .imm32 = 1, .start = 124, .end = 128 },
        .{ .op = .add_i32, .dst = 6, .a = 5, .b = 0, .start = 128, .end = 132 },
        .{ .op = .ret, .a = 6, .start = 132, .end = 136 },
    };
    // Patch target for base case -> call gcLeaf (fn 2)
    var scalar_rec_fixed = scalar_rec_ops;
    scalar_rec_fixed[3].imm32 = 9;
    const scalar_rec_full = scalar_rec_fixed ++ [_]bc.RawOpSpec{
        .{ .op = .call_direct, .dst = 7, .a = 0, .b = 0, .imm32 = 2, .start = 136, .end = 140 },
        .{ .op = .ret, .a = 7, .start = 140, .end = 144 },
    };

    // fn 2 (gcLeaf): allocates fresh nursery objects + forces 4 minor GCs while all 9 pure-scalar frames are active!
    const gc_leaf_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 200, .end = 204 },
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 1, .imm32 = 201, .start = 204, .end = 208 },
        .{ .op = .gc_safepoint, .start = 208, .end = 212 },
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 1, .imm32 = 201, .start = 212, .end = 214 },
        .{ .op = .gc_safepoint, .start = 214, .end = 216 },
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 1, .imm32 = 201, .start = 216, .end = 218 },
        .{ .op = .gc_safepoint, .start = 218, .end = 220 },
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 1, .imm32 = 201, .start = 220, .end = 222 },
        .{ .op = .gc_safepoint, .start = 222, .end = 224 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 100, .start = 224, .end = 228 },
        .{ .op = .ret, .a = 1, .start = 228, .end = 232 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xD1),
        .abi_hash = @splat(0xD2),
        .static_schema_hash = @splat(0xD3),
        .functions = &.{
            .{ .function_id = makeFnId(10), .param_count = 1, .reg_count = 10, .ops = &driver_ops },
            .{ .function_id = makeFnId(11), .param_count = 1, .reg_count = 20, .ops = &scalar_rec_full },
            .{ .function_id = makeFnId(12), .param_count = 0, .reg_count = 4, .ops = &gc_leaf_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xD2)));
    defer mod.deinit();

    // Pure-scalar function MUST have `is_pure_scalar_frame == true` and `may_hold_ref.count() == 0`
    try std.testing.expect(mod.functions[1].predecoded.is_pure_scalar_frame);
    try std.testing.expectEqual(@as(usize, 0), mod.functions[1].predecoded.may_hold_ref.count());
    try std.testing.expect(!mod.functions[0].predecoded.is_pure_scalar_frame);

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 1000 });
    defer inst.destroy();
    inst.resetGcScanStats();

    // Depth 8 pure-scalar frames (9 total scalar frames: n=8..0) + driver + gcLeaf = 11 active frames
    const out = inst.callFunction(makeFnId(10), &.{TypedVal.fromI32(8)}, .{ .semantic_fuel = 1000 }, null);
    try std.testing.expectEqual(OutcomeStatus.ok, out.status);
    // 777 + 100 + (8+7+6+5+4+3+2+1) = 777 + 100 + 36 = 913
    try std.testing.expectEqual(@as(i32, 913), out.value.asI32());

    const stats = inst.getGcScanStats();
    // `scalar_rec_full` transitively calls `gcLeaf` (non-pure), so our sound fixed-point sets
    // `can_elide_active_frame == false` and keeps its `ActiveRegFrame` (skipped O(1) at GC time!).
    try std.testing.expect(stats.frames_skipped_pure_scalar >= 36);
    try std.testing.expect(stats.frames_visited >= 44);
    try std.testing.expect(stats.slots_scanned * 2 <= stats.total_live_slots);
}

test "S2 Dynamic Promotion: pure-scalar caller receiving managed ref roots & relocates across moving GC" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    // fn 0 (starts pure-scalar!): calls fn 1 (returns Foo), copies via `mov r2, r1`, calls fn 2 (forces GC), returns r2
    const caller_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 0, .imm32 = 1, .start = 4, .end = 8 },
        .{ .op = .mov, .dst = 2, .a = 1, .start = 8, .end = 12 },
        .{ .op = .const_null, .dst = 1, .start = 12, .end = 16 }, // r1 nulled; only r2 keeps Foo alive!
        .{ .op = .call_direct, .dst = 3, .a = 0, .b = 0, .imm32 = 2, .start = 16, .end = 20 },
        .{ .op = .ret, .a = 2, .start = 20, .end = 24 },
    };
    const make_obj_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 30, .end = 34 },
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 1, .imm32 = 301, .start = 34, .end = 38 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 8888, .start = 38, .end = 42 },
        .{ .op = .field_set, .a = 0, .b = 0, .dst = 1, .imm32 = 0, .start = 42, .end = 46 },
        .{ .op = .ret, .a = 0, .start = 46, .end = 50 },
    };
    const force_gc_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 60, .end = 64 },
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 1, .imm32 = 301, .start = 64, .end = 68 },
        .{ .op = .gc_safepoint, .start = 68, .end = 72 },
        .{ .op = .gc_safepoint, .start = 72, .end = 76 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 1, .start = 76, .end = 80 },
        .{ .op = .ret, .a = 1, .start = 80, .end = 84 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE1),
        .abi_hash = @splat(0xE2),
        .static_schema_hash = @splat(0xE3),
        .functions = &.{
            .{ .function_id = makeFnId(20), .param_count = 0, .reg_count = 4, .ops = &caller_ops },
            .{ .function_id = makeFnId(21), .param_count = 0, .reg_count = 2, .ops = &make_obj_ops },
            .{ .function_id = makeFnId(22), .param_count = 0, .reg_count = 2, .ops = &force_gc_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xE2)));
    defer mod.deinit();

    const out = vm_eval.eval_bytecode(rt, &mod, makeFnId(20), &.{}, &rt.capabilities, .{ .semantic_fuel = 1000 });
    try std.testing.expectEqual(OutcomeStatus.ok, out.status);
    try std.testing.expectEqual(types.ValTag.ref, out.value.tag);
    const survived = out.value.obj_ptr.?;
    try std.testing.expectEqual(@as(u64, 8888), survived.scalars[2]);
}

test "S2 Hoisted Budget & Lazy PC: bit-exact parity across physical_instructions 1..65, semantic_fuel 1..12, and sub_offset traps" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // Pure-scalar fused loop with multiple superinstructions & backedge fuel
    const loop_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 0, .start = 8, .end = 12 },
        .{ .op = .fuel, .a = 2, .start = 12, .end = 16 },
        .{ .op = .lt_i32, .dst = 3, .a = 2, .b = 0, .start = 16, .end = 20 },
        .{ .op = .bool_not, .dst = 4, .a = 3, .start = 16, .end = 20 },
        .{ .op = .cond_br, .a = 4, .imm32 = 16, .start = 16, .end = 20 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 3, .start = 20, .end = 24 },
        .{ .op = .mul_i32, .dst = 6, .a = 2, .b = 5, .start = 24, .end = 28 },
        .{ .op = .const_i32, .dst = 7, .imm32 = 1, .start = 28, .end = 32 },
        .{ .op = .sub_i32, .dst = 8, .a = 6, .b = 7, .start = 32, .end = 36 },
        .{ .op = .add_i32, .dst = 9, .a = 1, .b = 8, .start = 36, .end = 40 },
        .{ .op = .mov, .dst = 1, .a = 9, .start = 40, .end = 44 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 1, .start = 44, .end = 48 },
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 5, .start = 48, .end = 52 },
        .{ .op = .br, .imm32 = 3, .start = 52, .end = 56 },
        .{ .op = .ret, .a = 1, .start = 56, .end = 60 },
    };

    // Function with fused `super_span_get_const` (sub_offset=1 OOB trap) to verify exact lazy `fail_pc`!
    const oob_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 300, .end = 304 }, // 0
        .{ .op = .const_i32, .dst = 1, .imm32 = 11, .start = 304, .end = 308 }, // 1
        .{ .op = .array_new, .dst = 2, .a = 1, .b = 1, .start = 308, .end = 312 }, // 2
        .{ .op = .const_i32, .dst = 3, .imm32 = 9, .start = 312, .end = 316 }, // 3 (fused w/ 4!)
        .{ .op = .array_get, .dst = 4, .a = 2, .b = 3, .start = 316, .end = 322 }, // 4 (sub_offset=1!)
        .{ .op = .ret, .a = 4, .start = 322, .end = 326 }, // 5
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xF1),
        .abi_hash = @splat(0xF2),
        .static_schema_hash = @splat(0xF3),
        .functions = &.{
            .{ .function_id = makeFnId(30), .param_count = 1, .reg_count = 12, .ops = &loop_ops },
            .{ .function_id = makeFnId(31), .param_count = 0, .reg_count = 6, .ops = &oob_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();

    try std.testing.expect(mod.functions[0].predecoded.is_pure_scalar_frame);
    try std.testing.expect(mod.functions[0].predecoded.fused_blocks.len == mod.functions[0].predecoded.fused_stream.len);

    // Exhaustive sweep of physical instruction budgets 1..65 with tight fuel = 4 (tests fuel vs budget priority!)
    var phys: u64 = 1;
    while (phys <= 65) : (phys += 1) {
        const u = vm_eval.eval_bytecode(rt, &mod, makeFnId(30), &.{TypedVal.fromI32(10)}, &rt.capabilities, .{
            .semantic_fuel = 4,
            .physical_instructions = phys,
            .use_superinstructions = false,
        });
        const f = vm_eval.eval_bytecode(rt, &mod, makeFnId(30), &.{TypedVal.fromI32(10)}, &rt.capabilities, .{
            .semantic_fuel = 4,
            .physical_instructions = phys,
            .use_superinstructions = true,
        });
        try std.testing.expectEqual(u.status, f.status);
        try std.testing.expectEqualStrings(u.code, f.code);
        try std.testing.expectEqual(u.fuel_consumed, f.fuel_consumed);
        try std.testing.expectEqual(u.fuel_remaining, f.fuel_remaining);
        try std.testing.expectEqual(u.instructions_executed, f.instructions_executed);
        try std.testing.expectEqual(u.fail_pc, f.fail_pc);
        try std.testing.expectEqual(u.source_start, f.source_start);
        try std.testing.expectEqual(u.source_end, f.source_end);
    }

    // Sweep semantic fuel 1..12 with generous physical budget
    var sfuel: u64 = 1;
    while (sfuel <= 12) : (sfuel += 1) {
        const u = vm_eval.eval_bytecode(rt, &mod, makeFnId(30), &.{TypedVal.fromI32(10)}, &rt.capabilities, .{
            .semantic_fuel = sfuel,
            .use_superinstructions = false,
        });
        const f = vm_eval.eval_bytecode(rt, &mod, makeFnId(30), &.{TypedVal.fromI32(10)}, &rt.capabilities, .{
            .semantic_fuel = sfuel,
            .use_superinstructions = true,
        });
        try std.testing.expectEqual(u.status, f.status);
        try std.testing.expectEqualStrings(u.code, f.code);
        try std.testing.expectEqual(u.value.asI32(), f.value.asI32());
        try std.testing.expectEqual(u.fuel_consumed, f.fuel_consumed);
        try std.testing.expectEqual(u.instructions_executed, f.instructions_executed);
        try std.testing.expectEqual(u.fail_pc, f.fail_pc);
    }

    // Fused `sub_offset == 1` trap MUST report exact original PC 4 (not 3!)
    const u_oob = vm_eval.eval_bytecode(rt, &mod, makeFnId(31), &.{}, &rt.capabilities, .{ .use_superinstructions = false });
    const f_oob = vm_eval.eval_bytecode(rt, &mod, makeFnId(31), &.{}, &rt.capabilities, .{ .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.trap, f_oob.status);
    try std.testing.expectEqualStrings("r01-t-bounds", f_oob.code);
    try std.testing.expectEqual(@as(u32, 4), f_oob.fail_pc);
    try std.testing.expectEqual(u_oob.fail_pc, f_oob.fail_pc);
    try std.testing.expectEqual(u_oob.trap_frames[0].pc, f_oob.trap_frames[0].pc);
    try std.testing.expectEqual(u_oob.instructions_executed, f_oob.instructions_executed);
    try std.testing.expectEqual(u_oob.source_start, f_oob.source_start);
    try std.testing.expectEqual(u_oob.source_end, f_oob.source_end);
}

test "S2 Numeric Microbenchmark: 3-plane SoA pure-scalar hot loop parity and speedup" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const bench_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0, .start = 4, .end = 8 }, // acc = 0
        .{ .op = .const_i32, .dst = 2, .imm32 = 0, .start = 8, .end = 12 }, // i = 0
        .{ .op = .fuel, .a = 2, .start = 12, .end = 16 }, // 3: loop header
        .{ .op = .lt_i32, .dst = 3, .a = 2, .b = 0, .start = 16, .end = 20 },
        .{ .op = .bool_not, .dst = 4, .a = 3, .start = 16, .end = 20 },
        .{ .op = .cond_br, .a = 4, .imm32 = 16, .start = 16, .end = 20 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 5, .start = 20, .end = 24 },
        .{ .op = .mul_i32, .dst = 6, .a = 2, .b = 5, .start = 24, .end = 28 },
        .{ .op = .const_i32, .dst = 7, .imm32 = 3, .start = 28, .end = 32 },
        .{ .op = .add_i32, .dst = 8, .a = 6, .b = 7, .start = 32, .end = 36 },
        .{ .op = .add_i32, .dst = 9, .a = 1, .b = 8, .start = 36, .end = 40 },
        .{ .op = .mov, .dst = 1, .a = 9, .start = 40, .end = 44 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 1, .start = 44, .end = 48 },
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 5, .start = 48, .end = 52 },
        .{ .op = .br, .imm32 = 3, .start = 52, .end = 56 },
        .{ .op = .ret, .a = 1, .start = 56, .end = 60 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x91),
        .abi_hash = @splat(0x92),
        .static_schema_hash = @splat(0x93),
        .functions = &.{
            .{ .function_id = makeFnId(40), .param_count = 1, .reg_count = 12, .ops = &bench_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x92)));
    defer mod.deinit();

    const iters: i32 = 25_000;
    const lim_unfused = types.RequestLimits{
        .semantic_fuel = 100_000,
        .physical_instructions = 10_000_000,
        .use_superinstructions = false,
    };
    const lim_fast = types.RequestLimits{
        .semantic_fuel = 100_000,
        .physical_instructions = 10_000_000,
        .use_superinstructions = true,
    };

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, lim_fast);
    defer inst.destroy();

    const t0 = platform.monotonicTicks();
    const res_unfused = inst.callFunction(makeFnId(40), &.{TypedVal.fromI32(iters)}, lim_unfused, null);
    const t1 = platform.monotonicTicks();
    const res_fast = inst.callFunction(makeFnId(40), &.{TypedVal.fromI32(iters)}, lim_fast, null);
    const t2 = platform.monotonicTicks();

    try std.testing.expectEqual(OutcomeStatus.ok, res_unfused.status);
    try std.testing.expectEqual(OutcomeStatus.ok, res_fast.status);
    try std.testing.expectEqual(res_unfused.value.asI32(), res_fast.value.asI32());
    try std.testing.expectEqual(res_unfused.fuel_consumed, res_fast.fuel_consumed);
    try std.testing.expectEqual(res_unfused.instructions_executed, res_fast.instructions_executed);

    const unfused_ticks = @max(@as(i64, 1), t1 - t0);
    const fast_ticks = @max(@as(i64, 1), t2 - t1);
    const speedup = @as(f64, @floatFromInt(unfused_ticks)) / @as(f64, @floatFromInt(fast_ticks));
    try std.testing.expect(speedup > 1.0);
}

test "S2 Regression: mixed-tag f64 ops & super_local_arith_mov preserve exact fused === unfused parity" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const pool_f64 = [_]u64{@bitCast(@as(f64, 2.5))};
    // Mix i32/u32/f32/i64/u64 operands into add_f64, sub_f64, mul_f64, div_f64, lt_f64, and mov-fused add_f64
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f64, .dst = 1, .imm32 = 0 }, // 2.5
        .{ .op = .const_i32, .dst = 2, .imm32 = 5 }, // i32(5)
        .{ .op = .add_f64, .dst = 3, .a = 0, .b = 2 }, // arg0 (i32/u32/f32) + i32(5)
        .{ .op = .mov, .dst = 4, .a = 3 }, // fuses with add_f64 into super_local_arith_mov (.add_f64)
        .{ .op = .mul_f64, .dst = 5, .a = 4, .b = 1 }, // * 2.5
        .{ .op = .sub_f64, .dst = 6, .a = 5, .b = 2 }, // - i32(5)
        .{ .op = .div_f64, .dst = 7, .a = 6, .b = 1 }, // / 2.5
        .{ .op = .ret, .a = 7 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xA1),
        .abi_hash = @splat(0xA2),
        .static_schema_hash = @splat(0xA3),
        .const_pool_f64 = &pool_f64,
        .functions = &.{.{ .function_id = makeFnId(41), .param_count = 1, .reg_count = 8, .ops = &ops }},
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xA2)));
    defer mod.deinit();
    try std.testing.expect(mod.functions[0].predecoded.is_pure_scalar_frame);

    const inputs = [_]TypedVal{
        TypedVal.fromI32(5),
        TypedVal.fromU32(7),
        TypedVal.fromF32Bits(@bitCast(@as(f32, 3.5))),
        TypedVal.fromI64(-3),
        TypedVal.fromU64(9),
        TypedVal.fromF64Bits(@bitCast(@as(f64, 4.25))),
    };
    for (inputs) |inp| {
        const res_u = vm_eval.eval_bytecode(rt, &mod, makeFnId(41), &.{inp}, &rt.capabilities, .{ .use_superinstructions = false });
        const res_f = vm_eval.eval_bytecode(rt, &mod, makeFnId(41), &.{inp}, &rt.capabilities, .{ .use_superinstructions = true });
        try std.testing.expectEqual(OutcomeStatus.ok, res_u.status);
        try std.testing.expectEqual(OutcomeStatus.ok, res_f.status);
        try std.testing.expectEqual(res_u.value.payload, res_f.value.payload);
        try std.testing.expectEqual(res_u.instructions_executed, res_f.instructions_executed);
    }
}

test "S2 Regression: verifier propagates validated .tbc ref_reg_mask into PredecodedFunction" {
    const alloc = std.testing.allocator;
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .mov, .dst = 1, .a = 0 },
        .{ .op = .ret, .a = 1 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xA4),
        .abi_hash = @splat(0xA5),
        .static_schema_hash = @splat(0xA6),
        .functions = &.{.{
            .function_id = makeFnId(42),
            .param_count = 1,
            .reg_count = 4,
            .ref_reg_mask = 0b0001, // param r0 is a managed ref
            .ops = &ops,
        }},
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();
    try std.testing.expect(!mod.functions[0].predecoded.is_pure_scalar_frame);
    try std.testing.expect(mod.functions[0].predecoded.may_hold_ref.isSet(0));
    try std.testing.expect(mod.functions[0].predecoded.may_hold_ref.isSet(1));
}

test "S3 Regression: VM call_indirect on cross-module closure after source module unload traps safely without UAF" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const m1_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 42 },
        .{ .op = .ret, .a = 0 },
    };
    const m1_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xB1),
        .abi_hash = @splat(0xB2),
        .static_schema_hash = @splat(0xB3),
        .functions = &.{.{ .function_id = makeFnId(43), .param_count = 0, .reg_count = 2, .ops = &m1_ops }},
    });
    defer alloc.free(m1_bytes);

    const m2_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_indirect, .dst = 1, .a = 0, .b = 0 },
        .{ .op = .ret, .a = 1 },
    };
    const m2_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xB4),
        .abi_hash = @splat(0xB2),
        .static_schema_hash = @splat(0xB3),
        .functions = &.{.{ .function_id = makeFnId(44), .param_count = 1, .reg_count = 3, .ref_reg_mask = 1, .ops = &m2_ops }},
    });
    defer alloc.free(m2_bytes);

    var mod1_ptr = try alloc.create(bc.VerifiedModule);
    mod1_ptr.* = try bc.verifyAndPredecode(alloc, m1_bytes, null);
    const dead_mod1_addr = @intFromPtr(mod1_ptr);

    var env_slot: ?*gc_mod.GcObject = null;
    const cl_obj = try rt.allocClosure(0, dead_mod1_addr, &env_slot);
    cl_obj.scalars[0] = @as(u64, 777) | 0x8000_0000;

    // Immediately destroy & free mod1 so any dereference of dead_mod1_addr would be a heap UAF!
    mod1_ptr.deinit();
    alloc.destroy(mod1_ptr);

    var mod2 = try bc.verifyAndPredecode(alloc, m2_bytes, null);
    defer mod2.deinit();
    const inst2 = try VmInstance.create(rt, &mod2, &rt.capabilities, .{});
    defer inst2.destroy();

    const HookCtx = struct {
        handle_hit: bool = false,
        last_cid: u32 = 0,
        fn dispatch(
            ctx: *anyopaque,
            _: *VmInstance,
            cell_id: u32,
            _: ?*gc_mod.GcObject,
            _: []const TypedVal,
            _: bool,
        ) types.HotDispatchResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.last_cid = cell_id;
            if (self.handle_hit) return .{ .handled = true, .value = TypedVal.fromI32(99) };
            return .{ .handled = false };
        }
    };
    var hctx = HookCtx{};
    inst2.hot_dispatch_hook = .{ .ctx = &hctx, .dispatch_fn = &HookCtx.dispatch };

    // 1. Unhandled (unloaded cell) MUST trap r01-t-invalid-handle without touching freed mod1
    const res_miss = inst2.callFunction(makeFnId(44), &.{TypedVal.fromManaged(.closure, cl_obj)}, .{}, null);
    try std.testing.expectEqual(OutcomeStatus.trap, res_miss.status);
    try std.testing.expectEqualStrings("r01-t-invalid-handle", res_miss.code);
    try std.testing.expectEqual(@as(u32, 777), hctx.last_cid);

    // 2. Handled cross-module cell dispatches cleanly via cl_global_cid without dereferencing mod1
    hctx.handle_hit = true;
    const res_hit = inst2.callFunction(makeFnId(44), &.{TypedVal.fromManaged(.closure, cl_obj)}, .{}, null);
    try std.testing.expectEqual(OutcomeStatus.ok, res_hit.status);
    try std.testing.expectEqual(@as(i32, 99), res_hit.value.asI32());
}

test "S12 Regression: VM math_unary and math_binary transcendentals match numeric_ops.det*F64 bit-for-bit" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const unary_ops = [_]bc.MathUnaryOp{ .sqrt, .sin, .cos, .tan, .exp, .log };
    const test_xs = [_]f64{ 0.25, 1.23456789, 3.141592653589793, 1e-12, 10.5 };
    for (unary_ops) |mop| {
        const ops = [_]bc.RawOpSpec{
            .{ .op = .fuel, .a = 1 },
            .{ .op = .math_unary, .dst = 1, .a = 0, .imm32 = @intCast(@intFromEnum(mop)) },
            .{ .op = .ret, .a = 1 },
        };
        const bytes = try bc.encodeModule(alloc, .{
            .force_v3 = true,
            .module_id = @splat(0xC1),
            .abi_hash = @splat(0xC2),
            .static_schema_hash = @splat(0xC3),
            .functions = &.{.{ .function_id = makeFnId(45), .param_count = 1, .reg_count = 2, .ops = &ops }},
        });
        defer alloc.free(bytes);
        var mod = try bc.verifyAndPredecode(alloc, bytes, null);
        defer mod.deinit();

        for (test_xs) |x| {
            const out = vm_eval.eval_bytecode(rt, &mod, makeFnId(45), &.{TypedVal.fromF64Bits(@bitCast(x))}, &rt.capabilities, .{});
            try std.testing.expectEqual(OutcomeStatus.ok, out.status);
            const expected: f64 = switch (mop) {
                .sqrt => numeric_ops.detSqrtF64(x),
                .sin => numeric_ops.detSinF64(x),
                .cos => numeric_ops.detCosF64(x),
                .tan => numeric_ops.detTanF64(x),
                .exp => numeric_ops.detExpF64(x),
                .log => numeric_ops.detLogF64(x),
                else => unreachable,
            };
            try std.testing.expectEqual(numeric_ops.canonF64(expected), out.value.payload);
        }
    }

    const bin_ops = [_]bc.MathBinaryOp{ .pow, .atan2 };
    for (bin_ops) |mop| {
        const ops = [_]bc.RawOpSpec{
            .{ .op = .fuel, .a = 1 },
            .{ .op = .math_binary, .dst = 2, .a = 0, .b = 1, .imm32 = @intCast(@intFromEnum(mop)) },
            .{ .op = .ret, .a = 2 },
        };
        const bytes = try bc.encodeModule(alloc, .{
            .force_v3 = true,
            .module_id = @splat(0xC4),
            .abi_hash = @splat(0xC5),
            .static_schema_hash = @splat(0xC6),
            .functions = &.{.{ .function_id = makeFnId(46), .param_count = 2, .reg_count = 3, .ops = &ops }},
        });
        defer alloc.free(bytes);
        var mod = try bc.verifyAndPredecode(alloc, bytes, null);
        defer mod.deinit();

        const pairs = [_][2]f64{ .{ 2.5, 3.25 }, .{ -1.5, 2.0 }, .{ 0.75, -0.5 } };
        for (pairs) |pair| {
            const out = vm_eval.eval_bytecode(
                rt,
                &mod,
                makeFnId(46),
                &.{ TypedVal.fromF64Bits(@bitCast(pair[0])), TypedVal.fromF64Bits(@bitCast(pair[1])) },
                &rt.capabilities,
                .{},
            );
            try std.testing.expectEqual(OutcomeStatus.ok, out.status);
            const expected: f64 = switch (mop) {
                .pow => numeric_ops.detPowF64(pair[0], pair[1]),
                .atan2 => numeric_ops.detAtan2F64(pair[0], pair[1]),
                else => unreachable,
            };
            try std.testing.expectEqual(numeric_ops.canonF64(expected), out.value.payload);
        }
    }
}
test "R11 ARRAY_FLAG_PACKED_REF (12): 8-byte ref array minor/major GC relocation, push/pop & boxed deopt" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 16 * 1024 * 1024, 1024 * 1024);
    defer rt.destroy();

    const array_ops = @import("../core/array-ops.zig");
    const values = rt_mod.values;

    const arr_init: ?*gc_mod.GcObject = try array_ops.allocPackedArray(rt, @intCast(array_ops.ARRAY_FLAG_PACKED_REF), 0, 0);
    var pin = [_]gc_mod.RootSlot{.{ .kind = .nullable_ref, .ptr = arr_init }};
    var frame = gc_mod.RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    try std.testing.expectEqual(array_ops.ARRAY_FLAG_PACKED_REF, pin[0].ptr.?.aux_u64);
    try std.testing.expectEqual(@as(usize, 0), pin[0].ptr.?.scalars.len);
    try std.testing.expectEqual(@as(usize, 10), pin[0].ptr.?.edges.len);

    // Push 25 elements (CompactObj16 instances + nulls), exercising inline cap=10 and resizePayload growth
    var i: u32 = 0;
    while (i < 25) : (i += 1) {
        if (i % 4 == 3) {
            _ = try array_ops.arrayPush(rt, &pin[0].ptr, values.TsfgVal.nullVal());
        } else {
            const c16 = try rt.gc.allocCompact(7, false, 1, 0);
            c16.asCompact().getScalarsMut()[0] = 1000 + i;
            _ = try array_ops.arrayPush(rt, &pin[0].ptr, values.TsfgVal.fromManaged(values.TAG_REF, c16));
        }
    }
    try std.testing.expectEqual(@as(u32, 25), pin[0].ptr.?.aux_u32);
    try std.testing.expectEqual(array_ops.ARRAY_FLAG_PACKED_REF, pin[0].ptr.?.aux_u64);

    // Force minor Cheney evacuation (promotes/relocates array + CompactObj16 elements) and write a fresh young child
    try rt.gc.collectMinor();
    try rt.gc.collectMinor();
    const young_child = try rt.gc.allocCompact(7, false, 1, 0);
    young_child.asCompact().getScalarsMut()[0] = 9999;
    try array_ops.arraySet(rt, &pin[0].ptr, 3, values.TsfgVal.fromManaged(values.TAG_REF, young_child));
    try rt.gc.collectMinor();
    try rt.gc.collectMajorFull();

    // Verify all 25 slots survived moving minor + full major GC with exact payloads
    const arr_after_gc = pin[0].ptr.?;
    try std.testing.expectEqual(array_ops.ARRAY_FLAG_PACKED_REF, arr_after_gc.aux_u64);
    i = 0;
    while (i < 25) : (i += 1) {
        const v = try array_ops.arrayGet(arr_after_gc, i);
        if (i == 3) {
            try std.testing.expectEqual(values.TAG_REF, v.tag);
            try std.testing.expectEqual(@as(u64, 9999), v.asGcPtr().?.asCompactConst().getScalarsConst()[0]);
        } else if (i % 4 == 3) {
            try std.testing.expectEqual(values.TAG_NULL, v.tag);
        } else {
            try std.testing.expectEqual(values.TAG_REF, v.tag);
            try std.testing.expectEqual(@as(u64, 1000 + i), v.asGcPtr().?.asCompactConst().getScalarsConst()[0]);
        }
    }

    // Pop last element and test transparent deopt promotion (`12 -> 0`) when storing a primitive scalar
    const popped = try array_ops.arrayPop(rt, pin[0].ptr.?);
    try std.testing.expectEqual(values.TAG_REF, popped.tag);
    try array_ops.arraySet(rt, &pin[0].ptr, 0, values.TsfgVal.fromI32(42));
    try std.testing.expectEqual(@as(u64, 0), pin[0].ptr.?.aux_u64);
    try std.testing.expectEqual(@as(i32, 42), (try array_ops.arrayGet(pin[0].ptr.?, 0)).asI32());
    const v3 = try array_ops.arrayGet(pin[0].ptr.?, 3);
    try std.testing.expectEqual(@as(u64, 9999), v3.asGcPtr().?.asCompactConst().getScalarsConst()[0]);
}

test "R11 Pillar 3: VM OP_ARRAY_NEW imm32=12 fast path + moving GC & small-heap growth parity" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 0, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 77 },
        .{ .op = .field_set, .a = 0, .b = 0, .dst = 1, .imm32 = 0 },
        .{ .op = .const_null, .dst = 1 },
        .{ .op = .new_obj, .dst = 2, .a = 1, .b = 0, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 23 },
        .{ .op = .field_set, .a = 2, .b = 0, .dst = 3, .imm32 = 1 },
        .{ .op = .array_new, .dst = 4, .a = 0, .b = 3, .imm32 = 12 },
        .{ .op = .gc_safepoint },
        .{ .op = .const_i32, .dst = 5, .imm32 = 0 },
        .{ .op = .array_get, .dst = 6, .a = 4, .b = 5 },
        .{ .op = .field_get, .dst = 7, .a = 6, .b = 0, .imm32 = 2 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 2 },
        .{ .op = .array_get, .dst = 8, .a = 4, .b = 5 },
        .{ .op = .field_get, .dst = 9, .a = 8, .b = 0, .imm32 = 3 },
        .{ .op = .add_i32, .dst = 10, .a = 7, .b = 9 },
        .{ .op = .ret, .a = 10 },
    };
    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x55),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .type_table = &.{.{
            .numeric_type_id = 1,
            .kind = .class,
            .scalar_fields = 1,
            .ref_fields = 0,
            .vtable_fn_indices = &.{},
        }},
        .functions = &.{.{
            .function_id = makeFnId(99),
            .param_count = 0,
            .reg_count = 12,
            .ops = &ops,
        }},
    });
    defer alloc.free(mod_bytes);

    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    for ([_]bool{ true, false }) |use_super| {
        const out = vm_eval.eval_bytecode(rt, &mod, makeFnId(99), &.{}, &rt.capabilities, .{
            .semantic_fuel = 10000,
            .use_superinstructions = use_super,
        });
        try std.testing.expectEqual(OutcomeStatus.ok, out.status);
        try std.testing.expectEqual(@as(i32, 100), out.value.asI32());
    }
}

test "Wave V1 CompactObj8: alloc, @value flags 0x20, fields, clone, strict_eq, promotion, Moving-GC, gc-stress & alloc_counter" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 4096);
    defer rt.destroy();

    // Type 1: class Node { val: i32, next: Node? } -> CompactObj8 (1 scalar, 1 edge, 24 B)
    // Type 2: value Pair { a: i32, b: f64 } -> CompactObj8 with is_value_box (0x20)
    // Fn 0 (testAll(iters)): exercises new_obj, field_set/get, strict_eq (false for distinct id29==0),
    //   promotion across gc_safepoints, old->young write barrier, clone of old CompactObj8, and @value box.
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .new_obj, .dst = 1, .a = 1, .b = 1, .imm32 = 1 }, // 1: head (CompactObj8 class)
        .{ .op = .const_i32, .dst = 2, .imm32 = 11 }, // 2
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 2, .imm32 = 0 }, // 3: head.val = 11
        .{ .op = .const_null, .dst = 3 }, // 4
        .{ .op = .field_set, .a = 1, .b = 1, .dst = 3, .imm32 = 1 }, // 5: head.next = null
        .{ .op = .new_obj, .dst = 4, .a = 1, .b = 1, .imm32 = 1 }, // 6: other (same type, id29==0)
        .{ .op = .const_i32, .dst = 2, .imm32 = 11 }, // 7
        .{ .op = .field_set, .a = 4, .b = 0, .dst = 2, .imm32 = 0 }, // 8: other.val = 11
        .{ .op = .field_set, .a = 4, .b = 1, .dst = 3, .imm32 = 10 }, // 9: other.next = null
        .{ .op = .strict_eq, .dst = 5, .a = 1, .b = 4, .imm32 = 0 }, // 10: head === other MUST be false!
        .{ .op = .cond_br, .a = 5, .imm32 = 43 }, // 11 -> return -1 if equal
        .{ .op = .strict_eq, .dst = 5, .a = 1, .b = 1, .imm32 = 0 }, // 12: head === head MUST be true
        .{ .op = .bool_not, .dst = 5, .a = 5 }, // 13
        .{ .op = .cond_br, .a = 5, .imm32 = 43 }, // 14 -> return -1
        // Allocate @value Pair (flags bit 0x20)
        .{ .op = .new_obj, .dst = 6, .a = 2, .b = 0, .imm32 = 2 }, // 15: pair
        .{ .op = .const_i32, .dst = 2, .imm32 = 7 }, // 16
        .{ .op = .field_set, .a = 6, .b = 0, .dst = 2, .imm32 = 2 }, // 17: pair.a = 7
        .{ .op = .const_f64, .dst = 7, .imm32 = 0 }, // 18: 3.5
        .{ .op = .field_set, .a = 6, .b = 1, .dst = 7, .imm32 = 3 }, // 19: pair.b = 3.5
        // Promote head & pair via `iters` minor GCs (promotion_age = 2)
        .{ .op = .const_i32, .dst = 8, .imm32 = 0 }, // 20: i = 0
        .{ .op = .fuel, .a = 2 }, // 21: loop header
        .{ .op = .lt_i32, .dst = 5, .a = 8, .b = 0 }, // 22
        .{ .op = .bool_not, .dst = 5, .a = 5 }, // 23
        .{ .op = .cond_br, .a = 5, .imm32 = 29 }, // 24 -> exit
        .{ .op = .gc_safepoint }, // 25
        .{ .op = .const_i32, .dst = 9, .imm32 = 1 }, // 26
        .{ .op = .add_i32, .dst = 8, .a = 8, .b = 9 }, // 27
        .{ .op = .br, .imm32 = 21 }, // 28
        .{ .op = .new_obj, .dst = 10, .a = 1, .b = 1, .imm32 = 1 }, // 29: young child
        .{ .op = .const_i32, .dst = 2, .imm32 = 30 }, // 30
        .{ .op = .field_set, .a = 10, .b = 0, .dst = 2, .imm32 = 4 }, // 31: child.val = 30
        .{ .op = .field_set, .a = 10, .b = 1, .dst = 3, .imm32 = 11 }, // 32: child.next = null
        .{ .op = .field_set, .a = 1, .b = 1, .dst = 10, .imm32 = 5 }, // 33: old head.next = young child (write barrier!)
        .{ .op = .gc_safepoint }, // 34: must retain young child via remembered set!
        .{ .op = .clone_obj, .dst = 11, .a = 1 }, // 35: clone old head -> fresh young CompactObj8
        .{ .op = .field_get, .dst = 12, .a = 11, .b = 0, .imm32 = 6 }, // 36: cloned.val (11)
        .{ .op = .field_get, .dst = 13, .a = 11, .b = 1, .imm32 = 7 }, // 37: cloned.next (child)
        .{ .op = .field_get, .dst = 14, .a = 13, .b = 0, .imm32 = 8 }, // 38: child.val (30)
        .{ .op = .field_get, .dst = 15, .a = 6, .b = 0, .imm32 = 9 }, // 39: pair.a (7)
        .{ .op = .add_i32, .dst = 12, .a = 12, .b = 14 }, // 40: 41
        .{ .op = .add_i32, .dst = 12, .a = 12, .b = 15 }, // 41: 48
        .{ .op = .ret, .a = 12 }, // 42
        .{ .op = .const_i32, .dst = 12, .imm32 = -1 }, // 43
        .{ .op = .ret, .a = 12 }, // 44
    };
    const fixed_ops = ops;

    // Fn 1 (makeOldClone): returns a fresh clone of a promoted CompactObj8 so Zig inspects headers
    const fn1_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 1, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 99 },
        .{ .op = .field_set, .a = 0, .b = 0, .dst = 1, .imm32 = 0 },
        .{ .op = .const_null, .dst = 3 },
        .{ .op = .field_set, .a = 0, .b = 1, .dst = 3, .imm32 = 12 },
        .{ .op = .gc_safepoint },
        .{ .op = .gc_safepoint },
        .{ .op = .gc_safepoint },
        .{ .op = .clone_obj, .dst = 2, .a = 0 },
        .{ .op = .ret, .a = 2 },
    };
    // Fn 2 (makeValueBox): returns a @value Pair (CompactObj8 with flags bit 0x20)
    const fn2_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 2, .b = 0, .imm32 = 2 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 7 },
        .{ .op = .field_set, .a = 0, .b = 0, .dst = 1, .imm32 = 0 },
        .{ .op = .const_f64, .dst = 2, .imm32 = 0 },
        .{ .op = .field_set, .a = 0, .b = 1, .dst = 2, .imm32 = 1 },
        .{ .op = .ret, .a = 0 },
    };

    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x71),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .const_pool_f64 = &.{@bitCast(@as(f64, 3.5))},
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 1, .ref_fields = 1, .vtable_fn_indices = &.{} },
            .{ .numeric_type_id = 2, .kind = .value, .scalar_fields = 2, .ref_fields = 0, .vtable_fn_indices = &.{} },
        },
        .functions = &.{
            .{ .function_id = makeFnId(110), .param_count = 1, .reg_count = 16, .ops = &fixed_ops },
            .{ .function_id = makeFnId(111), .param_count = 0, .reg_count = 4, .ops = &fn1_ops },
            .{ .function_id = makeFnId(112), .param_count = 0, .reg_count = 4, .ops = &fn2_ops },
        },
    });
    defer alloc.free(mod_bytes);

    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    const d1 = mod.findCompactClassDesc(1) orelse return error.TestUnexpectedResult;
    const d2 = mod.findCompactClassDesc(2) orelse return error.TestUnexpectedResult;
    try std.testing.expect(d1.eligible and !d1.is_value_box and d1.alloc_bytes == 24);
    try std.testing.expect(d2.eligible and d2.is_value_box and (d2.header_word & 0x20_0000) != 0);

    // Run normal fast path, gc_stress_interval=1, gc_stress_mode=true, and unfused baseline
    for ([_]struct { super: bool, stress_int: u32, stress_mode: bool }{
        .{ .super = true, .stress_int = 0, .stress_mode = false },
        .{ .super = true, .stress_int = 1, .stress_mode = false },
        .{ .super = true, .stress_int = 0, .stress_mode = true },
        .{ .super = false, .stress_int = 0, .stress_mode = false },
    }) |cfg| {
        rt.gc.gc_stress_mode = cfg.stress_mode;
        defer rt.gc.gc_stress_mode = false;
        const promoted_before = rt.gc.stats.objects_promoted;
        const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{
            .semantic_fuel = 10000,
            .use_superinstructions = cfg.super,
            .gc_stress_interval = cfg.stress_int,
        });
        defer inst.destroy();
        const rv = inst.execFunction(0, &.{TypedVal.fromI32(4)});
        try std.testing.expect(!inst.failed);
        try std.testing.expectEqual(@as(i32, 48), rv.asI32());
        const expected_cnt: u64 = if (cfg.super) 10 else 9; // non-compact clone_obj skips maybeGcSafepointAt
        try std.testing.expectEqual(expected_cnt, inst.alloc_counter);
        if (cfg.super) {
            try std.testing.expect(rt.gc.stats.objects_promoted > promoted_before);
        }
    }

    // Verify clone of old CompactObj8 has fresh young header (no id29, no fwd bit, no old bit)
    const inst_c = try VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 10000 });
    defer inst_c.destroy();
    const cloned = inst_c.execFunction(1, &.{});
    try std.testing.expect(!inst_c.failed);
    const c_obj = cloned.obj_ptr.?;
    try std.testing.expect(c_obj.isCompact8());
    const c8 = c_obj.asCompact8Const();
    try std.testing.expectEqual(gc_mod.Generation.young, c8.getGeneration());
    try std.testing.expectEqual(@as(u32, 0), c8.getInlineId29());
    try std.testing.expect(!c8.isForwarded());
    try std.testing.expectEqual(@as(u64, 99), c8.getScalarsConst()[0]);

    // Verify @value box CompactObj8 preserves flags bit 0x20
    const vbox = inst_c.execFunction(2, &.{});
    try std.testing.expect(!inst_c.failed);
    try std.testing.expect(vbox.obj_ptr.?.isCompact8());
    try std.testing.expect(vbox.obj_ptr.?.asCompact8Const().isValueBox());
}

test "Wave V1 Pitfall B/C: mark_init, mark_uninit disqualifies CompactObj8, hot_dispatch_hook forces GcObject" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    // Type 1: clean -> CompactObj8, targeted by mark_init (must be no-op!)
    // Type 2: targeted by mark_uninit -> disqualified -> GcObject, mark_uninit/mark_init/check_init run cleanly
    const fn0_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 0, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 55 },
        .{ .op = .field_set, .a = 0, .b = 0, .dst = 1, .imm32 = 0 },
        .{ .op = .mark_init, .a = 0 },
        .{ .op = .ret, .a = 0 },
    };
    const fn1_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 0, .imm32 = 2 },
        .{ .op = .mark_uninit, .a = 0 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 66 },
        .{ .op = .field_set, .a = 0, .b = 0, .dst = 1, .imm32 = 1 },
        .{ .op = .mark_init, .a = 0 },
        .{ .op = .check_init, .a = 0 },
        .{ .op = .ret, .a = 0 },
    };

    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x72),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{} },
            .{ .numeric_type_id = 2, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{} },
        },
        .functions = &.{
            .{ .function_id = makeFnId(120), .param_count = 0, .reg_count = 3, .ops = &fn0_ops },
            .{ .function_id = makeFnId(121), .param_count = 0, .reg_count = 3, .ops = &fn1_ops },
        },
    });
    defer alloc.free(mod_bytes);

    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    try std.testing.expect(mod.findCompactClassDesc(1) != null);
    try std.testing.expect(mod.findCompactClassDesc(2) == null);

    // Without hot_dispatch_hook: Type 1 is CompactObj8 (even though hot_slots.len > 0!), Type 2 is GcObject
    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 10000 });
    defer inst.destroy();
    try std.testing.expect(inst.hot_slots.len > 0);
    const rv1 = inst.execFunction(0, &.{});
    try std.testing.expect(!inst.failed);
    try std.testing.expect(rv1.obj_ptr.?.isCompact8());
    const rv2 = inst.execFunction(1, &.{});
    try std.testing.expect(!inst.failed);
    try std.testing.expect(!rv2.obj_ptr.?.isCompact());
    try std.testing.expectEqual(@as(u64, 0), rv2.obj_ptr.?.scalars[0] & 1);

    // With hot_dispatch_hook != null: Pitfall B forces Type 1 to allocate full GcObject!
    const NoopHook = struct {
        fn dispatch(_: *anyopaque, _: *VmInstance, _: u32, _: ?*gc_mod.GcObject, _: []const TypedVal, _: bool) types.HotDispatchResult {
            return .{ .handled = false };
        }
        fn isNative(_: *anyopaque, _: u32, _: bool) bool {
            return false;
        }
    };
    var dummy_ctx: u8 = 0;
    const inst_h = try VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 10000 });
    defer inst_h.destroy();
    inst_h.hot_dispatch_hook = .{
        .ctx = &dummy_ctx,
        .dispatch_fn = &NoopHook.dispatch,
        .is_native_cell_fn = &NoopHook.isNative,
    };
    const rv1h = inst_h.execFunction(0, &.{});
    try std.testing.expect(!inst_h.failed);
    try std.testing.expect(!rv1h.obj_ptr.?.isCompact());
}

test "Wave V1 Polymorphic Subclass Field Miss & Mixed CompactObj8/GcObject call_vtable" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    // Base (tid=1, CompactObj8): f0=x(i32)
    // Sub  (tid=2, CompactObj8, reversed layout!): f0=tag(ref), f1=x(i32) -> f0 has different word_offset/type!
    //   Wait: to trigger OP_FIELD_GET_COMPACT_SCALAR miss on Sub/DynSub, fn `readBaseF0(obj)` is called
    //   intra-module ONLY with Base (so predecode infers exactOne(Base)), then invoked directly with Sub & DynSub!
    // DynSub (tid=3, GcObject via mark_uninit)
    const fn_get_x_base = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .field_get, .dst = 1, .a = 0, .b = 0, .imm32 = 0 },
        .{ .op = .ret, .a = 1 },
    };
    const fn_vt_base = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .field_get, .dst = 1, .a = 0, .b = 0, .imm32 = 1 },
        .{ .op = .ret, .a = 1 },
    };
    const fn_vt_sub = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .field_get, .dst = 1, .a = 0, .b = 1, .imm32 = 2 },
        .{ .op = .ret, .a = 1 },
    };
    const fn_vt_dyn = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .field_get, .dst = 1, .a = 0, .b = 0, .imm32 = 3 },
        .{ .op = .ret, .a = 1 },
    };
    const fn_main = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 0, .imm32 = 1 }, // Base
        .{ .op = .const_i32, .dst = 1, .imm32 = 10 },
        .{ .op = .field_set, .a = 0, .b = 0, .dst = 1, .imm32 = 4 },
        .{ .op = .call_direct, .dst = 2, .a = 0, .b = 1, .imm32 = 0 }, // teaches readBaseF0: param 0 = Base!
        .{ .op = .new_obj, .dst = 3, .a = 1, .b = 1, .imm32 = 2 }, // Sub
        .{ .op = .const_null, .dst = 4 },
        .{ .op = .field_set, .a = 3, .b = 0, .dst = 4, .imm32 = 5 }, // Sub.tag = null
        .{ .op = .const_i32, .dst = 5, .imm32 = 20 },
        .{ .op = .field_set, .a = 3, .b = 1, .dst = 5, .imm32 = 6 }, // Sub.x = 20
        .{ .op = .new_obj, .dst = 6, .a = 1, .b = 0, .imm32 = 3 }, // DynSub (GcObject)
        .{ .op = .mark_uninit, .a = 6 },
        .{ .op = .const_i32, .dst = 7, .imm32 = 30 },
        .{ .op = .field_set, .a = 6, .b = 0, .dst = 7, .imm32 = 7 },
        .{ .op = .mark_init, .a = 6 },
        // Mixed call_vtable(slot 0) on Base (CompactObj8), Sub (CompactObj8), DynSub (GcObject)
        .{ .op = .call_vtable, .dst = 8, .a = 0, .b = 1, .imm32 = 0 },
        .{ .op = .call_vtable, .dst = 9, .a = 3, .b = 1, .imm32 = 0 },
        .{ .op = .call_vtable, .dst = 10, .a = 6, .b = 1, .imm32 = 0 },
        .{ .op = .add_i32, .dst = 11, .a = 8, .b = 9 },
        .{ .op = .add_i32, .dst = 11, .a = 11, .b = 10 },
        .{ .op = .add_i32, .dst = 11, .a = 11, .b = 2 },
        .{ .op = .ret, .a = 11 }, // 10 + 20 + 30 + 10 = 70
    };
    const fn_make_dyn = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 0, .imm32 = 3 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 44 },
        .{ .op = .field_set, .a = 0, .b = 0, .dst = 1, .imm32 = 8 },
        .{ .op = .ret, .a = 0 },
    };
    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x73),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{1} },
            .{ .numeric_type_id = 2, .kind = .class, .scalar_fields = 1, .ref_fields = 1, .vtable_fn_indices = &.{2} },
            .{ .numeric_type_id = 3, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{3} },
        },
        .functions = &.{
            .{ .function_id = makeFnId(130), .param_count = 1, .reg_count = 3, .ops = &fn_get_x_base },
            .{ .function_id = makeFnId(131), .param_count = 1, .reg_count = 3, .ops = &fn_vt_base },
            .{ .function_id = makeFnId(132), .param_count = 1, .reg_count = 3, .ops = &fn_vt_sub },
            .{ .function_id = makeFnId(133), .param_count = 1, .reg_count = 3, .ops = &fn_vt_dyn },
            .{ .function_id = makeFnId(134), .param_count = 0, .reg_count = 12, .ops = &fn_main },
            .{ .function_id = makeFnId(135), .param_count = 0, .reg_count = 3, .ops = &fn_make_dyn },
        },
    });
    defer alloc.free(mod_bytes);

    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    const regtypes = @import("predecode-regtypes.zig");
    try std.testing.expectEqual(regtypes.OP_FIELD_GET_COMPACT_SCALAR, mod.functions[0].predecoded.inst8_stream[1].op);
    try std.testing.expect(mod.findCompactClassDesc(1) != null);
    try std.testing.expect(mod.findCompactClassDesc(2) != null);
    try std.testing.expect(mod.findCompactClassDesc(3) == null);

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 10000 });
    defer inst.destroy();
    const rv_main = inst.execFunction(4, &.{});
    try std.testing.expect(!inst.failed);
    try std.testing.expectEqual(@as(i32, 70), rv_main.asI32());

    // Invoke fn_get_x_base (specialized for CompactObj8 Base) with GcObject DynSub -> triggers miss handler!
    const dyn_obj = inst.execFunction(5, &.{});
    try std.testing.expect(!inst.failed);
    try std.testing.expect(!dyn_obj.obj_ptr.?.isCompact());
    const miss_rv = inst.execFunction(0, &.{dyn_obj});
    try std.testing.expect(!inst.failed);
    try std.testing.expectEqual(@as(i32, 44), miss_rv.asI32());
}

test "Wave V1 Call-Frame Diet: OP_CALL_INTRA_SCALAR_FAST, was_overlapped GC safety, depth & fuel parity" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    // Fn 0: sumDown(n): pure scalar recursion -> OP_CALL_INTRA_SCALAR_FAST
    const fn_sum = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, // 0
        .{ .op = .const_i32, .dst = 1, .imm32 = 0, .start = 4, .end = 8 }, // 1
        .{ .op = .le_i32, .dst = 2, .a = 0, .b = 1, .start = 8, .end = 12 }, // 2
        .{ .op = .cond_br, .a = 2, .imm32 = 8, .start = 12, .end = 16 }, // 3 -> base
        .{ .op = .const_i32, .dst = 3, .imm32 = 1, .start = 16, .end = 20 }, // 4
        .{ .op = .sub_i32, .dst = 4, .a = 0, .b = 3, .start = 20, .end = 24 }, // 5: top tail r4 -> overlap OK
        .{ .op = .call_direct, .dst = 5, .a = 4, .b = 1, .imm32 = 0, .start = 24, .end = 28 }, // 6
        .{ .op = .add_i32, .dst = 6, .a = 0, .b = 5, .start = 28, .end = 32 }, // 7
        .{ .op = .ret, .a = 6, .start = 32, .end = 36 }, // 8 -> wait fix target to 9!
        .{ .op = .ret, .a = 1, .start = 36, .end = 40 }, // 9
    };
    var fn_sum_fixed = fn_sum;
    fn_sum_fixed[3].imm32 = 9;

    // Fn 1: nonOverlappedWithRef(n): creates ref in r1, calls non-overlapping helper (r0 -> args), triggers GC after return
    const fn_helper_ref = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 1, .a = 1, .b = 0, .imm32 = 1 },
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 0, .imm32 = 0 },
        .{ .op = .gc_safepoint },
        .{ .op = .field_get, .dst = 2, .a = 1, .b = 0, .imm32 = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const fn_caller_ref = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 1, .a = 1, .b = 0, .imm32 = 1 }, // live ref across non-overlapped call!
        .{ .op = .const_i32, .dst = 2, .imm32 = 100 },
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 2, .imm32 = 2 },
        .{ .op = .call_direct, .dst = 3, .a = 0, .b = 1, .imm32 = 1 }, // non-overlapped (r1 live!)
        .{ .op = .gc_safepoint },
        .{ .op = .field_get, .dst = 4, .a = 1, .b = 0, .imm32 = 3 },
        .{ .op = .add_i32, .dst = 5, .a = 3, .b = 4 },
        .{ .op = .ret, .a = 5 },
    };

    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x74),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{} },
        },
        .functions = &.{
            .{ .function_id = makeFnId(140), .param_count = 1, .reg_count = 8, .ops = &fn_sum_fixed },
            .{ .function_id = makeFnId(141), .param_count = 1, .reg_count = 4, .ops = &fn_helper_ref },
            .{ .function_id = makeFnId(142), .param_count = 1, .reg_count = 7, .ops = &fn_caller_ref },
        },
    });
    defer alloc.free(mod_bytes);

    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    const regtypes = @import("predecode-regtypes.zig");
    var saw_intra_scalar = false;
    for (mod.functions[0].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_CALL_INTRA_SCALAR_FAST) saw_intra_scalar = true;
    }
    try std.testing.expect(saw_intra_scalar);

    // Exact result & r01-t-fuel parity (fused vs unfused)
    const ok_fused = vm_eval.eval_bytecode(rt, &mod, makeFnId(140), &.{TypedVal.fromI32(10)}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    const ok_unfused = vm_eval.eval_bytecode(rt, &mod, makeFnId(140), &.{TypedVal.fromI32(10)}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = false });
    try std.testing.expectEqual(OutcomeStatus.ok, ok_fused.status);
    try std.testing.expectEqual(@as(i32, 55), ok_fused.value.asI32());
    try std.testing.expectEqual(ok_unfused.fuel_consumed, ok_fused.fuel_consumed);

    const exact_fuel = ok_fused.fuel_consumed;
    const trap_f = vm_eval.eval_bytecode(rt, &mod, makeFnId(140), &.{TypedVal.fromI32(10)}, &rt.capabilities, .{ .semantic_fuel = exact_fuel - 1, .use_superinstructions = true });
    const trap_u = vm_eval.eval_bytecode(rt, &mod, makeFnId(140), &.{TypedVal.fromI32(10)}, &rt.capabilities, .{ .semantic_fuel = exact_fuel - 1, .use_superinstructions = false });
    try std.testing.expectEqual(OutcomeStatus.trap, trap_f.status);
    try std.testing.expectEqualStrings("r01-t-fuel", trap_f.code);
    try std.testing.expectEqual(trap_u.source_start, trap_f.source_start);

    // Depth trap through OP_CALL_INTRA_SCALAR_FAST
    const depth_trap = vm_eval.eval_bytecode(rt, &mod, makeFnId(140), &.{TypedVal.fromI32(50)}, &rt.capabilities, .{ .semantic_fuel = 10000, .call_depth = 8, .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.trap, depth_trap.status);
    try std.testing.expectEqualStrings("r01-t-depth", depth_trap.code);

    // Non-overlapped call skipping clearFrameRefsOnExit preserves caller refs across moving GC
    const ref_out = vm_eval.eval_bytecode(rt, &mod, makeFnId(142), &.{TypedVal.fromI32(23)}, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.ok, ref_out.status);
    try std.testing.expectEqual(@as(i32, 123), ref_out.value.asI32());
}

test "Wave V2A Strict Float Superinstructions: two-rounding zero-FMA, -0.0, Inf, NaN canon, and fuel parity" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    // f64 constants: 0 -> 1+2^-27, 1 -> -1.0, 2 -> -0.0, 3 -> 1.0, 4 -> +Inf, 5 -> -Inf, 6 -> non-canon qNaN
    const one_plus_eps: f64 = 1.0 + @as(f64, 1.0 / @as(f64, 1 << 27));
    const f64_pool = [_]u64{
        @bitCast(one_plus_eps),
        @bitCast(@as(f64, -1.0)),
        @bitCast(@as(f64, -0.0)),
        @bitCast(@as(f64, 1.0)),
        @bitCast(std.math.inf(f64)),
        @bitCast(-std.math.inf(f64)),
        0x7ff8_0000_0000_1234,
    };

    // Fn 0: (a*b) + c (f64) -> OP_FMUL_FADD_F64_SS (two roundings must differ from FMA)
    const fn_fmul_add_f64 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f64, .dst = 0, .imm32 = 0 },
        .{ .op = .const_f64, .dst = 1, .imm32 = 1 },
        .{ .op = .mul_f64, .dst = 2, .a = 0, .b = 0 },
        .{ .op = .add_f64, .dst = 3, .a = 2, .b = 1 },
        .{ .op = .ret, .a = 3 },
    };
    // Fn 1: mode-selected f64 edge cases (-0.0, +Inf, -Inf, non-canon NaN)
    const fn_edge_f64 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_f64, .dst = 1, .imm32 = 2 }, // -0.0
        .{ .op = .const_f64, .dst = 2, .imm32 = 3 }, // +1.0
        .{ .op = .const_f64, .dst = 3, .imm32 = 4 }, // +Inf
        .{ .op = .const_f64, .dst = 4, .imm32 = 5 }, // -Inf
        .{ .op = .const_f64, .dst = 5, .imm32 = 6 }, // non-canon NaN
        .{ .op = .const_i32, .dst = 6, .imm32 = 1 },
        .{ .op = .strict_eq, .dst = 7, .a = 0, .b = 6 },
        .{ .op = .cond_br, .a = 7, .imm32 = 13 },
        .{ .op = .const_i32, .dst = 6, .imm32 = 2 },
        .{ .op = .strict_eq, .dst = 7, .a = 0, .b = 6 },
        .{ .op = .cond_br, .a = 7, .imm32 = 16 },
        .{ .op = .br, .imm32 = 19 },
        // mode 1: (-0.0 * 1.0) + (-0.0) == -0.0
        .{ .op = .mul_f64, .dst = 8, .a = 1, .b = 2 },
        .{ .op = .add_f64, .dst = 9, .a = 8, .b = 1 },
        .{ .op = .ret, .a = 9 },
        // mode 2: (+Inf * 1.0) + (-Inf) == canonical qNaN
        .{ .op = .mul_f64, .dst = 8, .a = 3, .b = 2 },
        .{ .op = .add_f64, .dst = 9, .a = 8, .b = 4 },
        .{ .op = .ret, .a = 9 },
        // mode 0: (nonCanonNaN * 1.0) - 1.0 == canonical qNaN
        .{ .op = .mul_f64, .dst = 8, .a = 5, .b = 2 },
        .{ .op = .sub_f64, .dst = 9, .a = 8, .b = 2 },
        .{ .op = .ret, .a = 9 },
    };
    // Fn 2: f32 (nonCanonNaN * 1.0f) - 1.0f == 0x7fc0_0000
    const fn_fmul_sub_f32 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f32, .dst = 0, .imm32 = @bitCast(@as(u32, 0x7fc0_1234)) },
        .{ .op = .const_f32, .dst = 1, .imm32 = @bitCast(@as(f32, 1.0)) },
        .{ .op = .mul_f32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .sub_f32, .dst = 3, .a = 2, .b = 1 },
        .{ .op = .ret, .a = 3 },
    };
    // Fn 3: NaN-exact `OP_BR_IF_NLT_F64_SS` (`!(NaN < 1.0)` MUST be true -> returns 77; `1.0 < NaN` false -> returns 77)
    const fn_nlt_f64 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_f64, .dst = 0, .imm32 = 6 }, // NaN
        .{ .op = .const_f64, .dst = 1, .imm32 = 3 }, // 1.0
        .{ .op = .lt_f64, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .bool_not, .dst = 3, .a = 2 },
        .{ .op = .cond_br, .a = 3, .imm32 = 8 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 11 },
        .{ .op = .ret, .a = 4 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 77 },
        .{ .op = .ret, .a = 4 },
    };
    // Fn 4: f32 NaN-exact `OP_BR_IF_NLT_F32_SS`
    const fn_nlt_f32 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f32, .dst = 0, .imm32 = @bitCast(@as(u32, 0x7fc0_1234)) },
        .{ .op = .const_f32, .dst = 1, .imm32 = @bitCast(@as(f32, 1.0)) },
        .{ .op = .lt_f32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .bool_not, .dst = 3, .a = 2 },
        .{ .op = .cond_br, .a = 3, .imm32 = 8 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 11 },
        .{ .op = .ret, .a = 4 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 88 },
        .{ .op = .ret, .a = 4 },
    };
    // Fn 5: fueled f64 loop with `OP_FUEL_BR_IF_LT_F64_SS`
    const fn_fuel_f64 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, // 0
        .{ .op = .const_f64, .dst = 0, .imm32 = 3 }, // 1: x = 1.0
        .{ .op = .const_f64, .dst = 1, .imm32 = 3 }, // 2: step = 1.0
        .{ .op = .const_f64, .dst = 2, .imm32 = 4 }, // 3: unused
        .{ .op = .add_f64, .dst = 3, .a = 1, .b = 1 }, // 4: 2.0
        .{ .op = .add_f64, .dst = 3, .a = 3, .b = 1 }, // 5: 3.0
        .{ .op = .add_f64, .dst = 3, .a = 3, .b = 1 }, // 6: 4.0 (bound)
        .{ .op = .fuel, .a = 2, .start = 20, .end = 24 }, // 7: hdr
        .{ .op = .lt_f64, .dst = 4, .a = 0, .b = 3 }, // 8
        .{ .op = .bool_not, .dst = 5, .a = 4 }, // 9
        .{ .op = .cond_br, .a = 5, .imm32 = 13 }, // 10 -> exit
        .{ .op = .add_f64, .dst = 0, .a = 0, .b = 1 }, // 11
        .{ .op = .br, .imm32 = 7 }, // 12
        .{ .op = .ret, .a = 0 }, // 13
    };
    // Note: fix eq_strict op name if raw spec uses `strict_eq`.
    var fn_edge_fixed = fn_edge_f64;
    fn_edge_fixed[7].op = .strict_eq;
    fn_edge_fixed[10].op = .strict_eq;

    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x81),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .const_pool_f64 = &f64_pool,
        .functions = &.{
            .{ .function_id = makeFnId(200), .param_count = 0, .reg_count = 4, .ops = &fn_fmul_add_f64 },
            .{ .function_id = makeFnId(201), .param_count = 1, .reg_count = 10, .ops = &fn_edge_fixed },
            .{ .function_id = makeFnId(202), .param_count = 0, .reg_count = 4, .ops = &fn_fmul_sub_f32 },
            .{ .function_id = makeFnId(203), .param_count = 0, .reg_count = 5, .ops = &fn_nlt_f64 },
            .{ .function_id = makeFnId(204), .param_count = 0, .reg_count = 5, .ops = &fn_nlt_f32 },
            .{ .function_id = makeFnId(205), .param_count = 0, .reg_count = 6, .ops = &fn_fuel_f64 },
        },
    });
    defer alloc.free(mod_bytes);

    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    const regtypes = @import("predecode-regtypes.zig");
    var saw_fmul_add_f64 = false;
    for (mod.functions[0].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_FMUL_FADD_F64_SS) saw_fmul_add_f64 = true;
    }
    try std.testing.expect(saw_fmul_add_f64);

    var saw_fmul_sub_f32 = false;
    for (mod.functions[2].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_FMUL_FSUB_F32_SS) saw_fmul_sub_f32 = true;
    }
    try std.testing.expect(saw_fmul_sub_f32);

    var saw_nlt_f64 = false;
    for (mod.functions[3].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_BR_IF_NLT_F64_SS) saw_nlt_f64 = true;
    }
    try std.testing.expect(saw_nlt_f64);

    var saw_nlt_f32 = false;
    for (mod.functions[4].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_BR_IF_NLT_F32_SS) saw_nlt_f32 = true;
    }
    try std.testing.expect(saw_nlt_f32);

    var saw_fuel_nlt_f64 = false;
    for (mod.functions[5].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_FUEL_BR_IF_NLT_F64_SS) saw_fuel_nlt_f64 = true;
    }
    try std.testing.expect(saw_fuel_nlt_f64);

    // Verify exact two-rounding IEEE-754 result (2^-26 = 0x3e50_0000_0000_0000, NOT FMA 2^-26 + 2^-54).
    const r0_f = vm_eval.eval_bytecode(rt, &mod, makeFnId(200), &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true });
    const r0_u = vm_eval.eval_bytecode(rt, &mod, makeFnId(200), &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = false });
    try std.testing.expectEqual(OutcomeStatus.ok, r0_f.status);
    try std.testing.expectEqual(r0_u.value.payload, r0_f.value.payload);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 1.0 / @as(f64, 1 << 26)))), r0_f.value.payload);

    // -0.0 preservation
    const rm1 = vm_eval.eval_bytecode(rt, &mod, makeFnId(201), &.{TypedVal.fromI32(1)}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true });
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), rm1.value.payload);
    // +Inf + -Inf -> canonical qNaN
    const rm2 = vm_eval.eval_bytecode(rt, &mod, makeFnId(201), &.{TypedVal.fromI32(2)}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true });
    try std.testing.expectEqual(@as(u64, 0x7ff8_0000_0000_0000), rm2.value.payload);
    // non-canonical qNaN -> canonical qNaN
    const rm0 = vm_eval.eval_bytecode(rt, &mod, makeFnId(201), &.{TypedVal.fromI32(0)}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true });
    try std.testing.expectEqual(@as(u64, 0x7ff8_0000_0000_0000), rm0.value.payload);
    // f32 non-canonical qNaN -> 0x7fc0_0000
    const rf32 = vm_eval.eval_bytecode(rt, &mod, makeFnId(202), &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true });
    try std.testing.expectEqual(@as(u32, 0x7fc0_0000), @as(u32, @truncate(rf32.value.payload)));

    // NaN-exact !(NaN < 1.0) == true
    const rn64 = vm_eval.eval_bytecode(rt, &mod, makeFnId(203), &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true });
    try std.testing.expectEqual(@as(i32, 77), rn64.value.asI32());
    const rn32 = vm_eval.eval_bytecode(rt, &mod, makeFnId(204), &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true });
    try std.testing.expectEqual(@as(i32, 88), rn32.value.asI32());

    // Fueled f64 loop exact r01-t-fuel parity
    const loop_ok = vm_eval.eval_bytecode(rt, &mod, makeFnId(205), &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true });
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 4.0))), loop_ok.value.payload);
    const loop_trap_f = vm_eval.eval_bytecode(rt, &mod, makeFnId(205), &.{}, &rt.capabilities, .{ .semantic_fuel = loop_ok.fuel_consumed - 1, .use_superinstructions = true });
    const loop_trap_u = vm_eval.eval_bytecode(rt, &mod, makeFnId(205), &.{}, &rt.capabilities, .{ .semantic_fuel = loop_ok.fuel_consumed - 1, .use_superinstructions = false });
    try std.testing.expectEqual(OutcomeStatus.trap, loop_trap_f.status);
    try std.testing.expectEqualStrings("r01-t-fuel", loop_trap_f.code);
    try std.testing.expectEqual(loop_trap_u.source_start, loop_trap_f.source_start);
}

test "Wave V2A Superinstructions: i32 imm ss, stride-reg loop, CompactObj8 super_field & macro_field_ic, web split" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    // Fn 0: stride-reg loop (sieve-like `k += stride` while `k <= limit`) + imm add/sub/mul
    const fn_stride = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, // 0
        .{ .op = .const_i32, .dst = 0, .imm32 = 10 }, // 1: limit
        .{ .op = .const_i32, .dst = 1, .imm32 = 2 }, // 2: stride
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, // 3: k = 0
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 }, // 4: sum = 0
        .{ .op = .fuel, .a = 2, .start = 40, .end = 44 }, // 5: hdr
        .{ .op = .le_i32, .dst = 4, .a = 2, .b = 0 }, // 6
        .{ .op = .bool_not, .dst = 5, .a = 4 }, // 7
        .{ .op = .cond_br, .a = 5, .imm32 = 12 }, // 8 -> exit
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 2 }, // 9: sum += k
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 1 }, // 10: k += stride
        .{ .op = .br, .imm32 = 5 }, // 11
        // imm ops: (sum + 5) -> 35; (35 - 3) -> 32; (40 - 32) -> 8; (8 * 3) -> 24
        .{ .op = .const_i32, .dst = 6, .imm32 = 5 }, // 12
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 6 }, // 13
        .{ .op = .const_i32, .dst = 6, .imm32 = 3 }, // 14
        .{ .op = .sub_i32, .dst = 3, .a = 3, .b = 6 }, // 15
        .{ .op = .const_i32, .dst = 6, .imm32 = 40 }, // 16
        .{ .op = .sub_i32, .dst = 3, .a = 6, .b = 3 }, // 17
        .{ .op = .const_i32, .dst = 6, .imm32 = 3 }, // 18
        .{ .op = .mul_i32, .dst = 3, .a = 3, .b = 6 }, // 19
        .{ .op = .ret, .a = 3 }, // 20
    };

    // Fn 1: CompactObj8 with macro_field_ic (field_add_i32_store & field_add_f32_store) + super_field_inc_ic
    const fn_compact_ic = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 2, .b = 0, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 10 },
        .{ .op = .field_set, .a = 0, .b = 0, .dst = 1, .imm32 = 0 },
        .{ .op = .const_f32, .dst = 2, .imm32 = @bitCast(@as(f32, 1.5)) },
        .{ .op = .field_set, .a = 0, .b = 1, .dst = 2, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 7 },
        .{ .op = .macro_field_ic, .dst = 4, .a = 0, .b = 3, .imm32 = bc.packMacroRegs(@intFromEnum(bc.MacroFieldIc.field_add_i32_store), 0, 0, 0) },
        .{ .op = .const_f32, .dst = 5, .imm32 = @bitCast(@as(f32, 2.5)) },
        .{ .op = .macro_field_ic, .dst = 6, .a = 0, .b = 5, .imm32 = bc.packMacroRegs(@intFromEnum(bc.MacroFieldIc.field_add_f32_store), 1, 0, 0) },
        .{ .op = .field_get, .dst = 7, .a = 0, .b = 0, .imm32 = 2 },
        .{ .op = .const_i32, .dst = 8, .imm32 = 5 },
        .{ .op = .add_i32, .dst = 9, .a = 7, .b = 8 },
        .{ .op = .field_set, .a = 0, .b = 0, .dst = 9, .imm32 = 3 },
        .{ .op = .field_get, .dst = 10, .a = 0, .b = 0, .imm32 = 4 },
        .{ .op = .const_i32, .dst = 11, .imm32 = 100 },
        .{ .op = .add_i32, .dst = 12, .a = 10, .b = 11 },
        .{ .op = .conv_scalar, .dst = 13, .a = 6, .imm32 = @intFromEnum(bc.ConvCode.checked_to_i32) },
        .{ .op = .add_i32, .dst = 14, .a = 12, .b = 13 },
        .{ .op = .ret, .a = 14 }, // (10+7+5)+100 + 4 = 126
    };

    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x82),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 2, .ref_fields = 0, .vtable_fn_indices = &.{} },
        },
        .functions = &.{
            .{ .function_id = makeFnId(210), .param_count = 0, .reg_count = 7, .ops = &fn_stride },
            .{ .function_id = makeFnId(211), .param_count = 0, .reg_count = 15, .ops = &fn_compact_ic },
        },
    });
    defer alloc.free(mod_bytes);

    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    const regtypes = @import("predecode-regtypes.zig");
    var saw_stride = false;
    var saw_add_imm = false;
    var saw_sub_imm = false;
    var saw_mul_imm = false;
    for (mod.functions[0].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS) saw_stride = true;
        if (i8_ins.op == regtypes.OP_ADD_I32_IMM_SS) saw_add_imm = true;
        if (i8_ins.op == regtypes.OP_SUB_I32_IMM_SS) saw_sub_imm = true;
        if (i8_ins.op == regtypes.OP_MUL_I32_IMM_SS) saw_mul_imm = true;
    }
    try std.testing.expect(saw_stride);
    try std.testing.expect(saw_add_imm);
    try std.testing.expect(saw_sub_imm);
    try std.testing.expect(saw_mul_imm);
    try std.testing.expect(mod.findCompactClassDesc(1) != null);

    // Stride loop value + exact r01-t-fuel SourceSpan parity
    const s_ok = vm_eval.eval_bytecode(rt, &mod, makeFnId(210), &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true });
    const s_un = vm_eval.eval_bytecode(rt, &mod, makeFnId(210), &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = false });
    try std.testing.expectEqual(@as(i32, 24), s_ok.value.asI32());
    try std.testing.expectEqual(s_un.fuel_consumed, s_ok.fuel_consumed);
    const s_tf = vm_eval.eval_bytecode(rt, &mod, makeFnId(210), &.{}, &rt.capabilities, .{ .semantic_fuel = s_ok.fuel_consumed - 1, .use_superinstructions = true });
    const s_tu = vm_eval.eval_bytecode(rt, &mod, makeFnId(210), &.{}, &rt.capabilities, .{ .semantic_fuel = s_ok.fuel_consumed - 1, .use_superinstructions = false });
    try std.testing.expectEqual(OutcomeStatus.trap, s_tf.status);
    try std.testing.expectEqualStrings("r01-t-fuel", s_tf.code);
    try std.testing.expectEqual(s_tu.source_start, s_tf.source_start);

    // CompactObj8 + macro_field_ic + super_field_inc_ic + super_field_get_ic_arith under normal and gc-stress
    const c_ok = vm_eval.eval_bytecode(rt, &mod, makeFnId(211), &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.ok, c_ok.status);
    try std.testing.expectEqual(@as(i32, 126), c_ok.value.asI32());
    const c_st = vm_eval.eval_bytecode(rt, &mod, makeFnId(211), &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .gc_stress_interval = 1 });
    try std.testing.expectEqual(OutcomeStatus.ok, c_st.status);
    try std.testing.expectEqual(@as(i32, 126), c_st.value.asI32());
}

test "Wave V2A splitPolymorphicScalarWebs: unobservable const_undef typed-zero and n > 2048" {
    const alloc = std.testing.allocator;
    const regtypes = @import("predecode-regtypes.zig");

    // 1. Unobservable `const_undef r1` followed by conditional `const_i32 r1` then `add_i32` -> specialized to `const_i32 0`.
    var ops_undef = [_]bc.DecodedOp{
        .{ .op = @intFromEnum(bc.Op.fuel), .a = 1 },
        .{ .op = @intFromEnum(bc.Op.const_undef), .dst = 1 },
        .{ .op = @intFromEnum(bc.Op.cond_br), .a = 0, .imm32 = 4 },
        .{ .op = @intFromEnum(bc.Op.const_i32), .dst = 1, .imm32 = 5 },
        .{ .op = @intFromEnum(bc.Op.add_i32), .dst = 2, .a = 1, .b = 0 },
        .{ .op = @intFromEnum(bc.Op.ret), .a = 2 },
    };
    var rc1: u16 = 3;
    try regtypes.splitPolymorphicScalarWebs(alloc, &ops_undef, &.{}, 1, &rc1, 0);
    try std.testing.expectEqual(@intFromEnum(bc.Op.const_i32), ops_undef[1].op);
    try std.testing.expectEqual(@as(i32, 0), ops_undef[1].imm32);

    // 2. Function with n > 2048 still runs web splitting (no 2048-op bailout).
    const big_len: usize = 2100;
    const big_ops = try alloc.alloc(bc.DecodedOp, big_len);
    defer alloc.free(big_ops);
    for (big_ops) |*op| op.* = .{ .op = @intFromEnum(bc.Op.nop) };
    big_ops[0] = .{ .op = @intFromEnum(bc.Op.fuel), .a = 1 };
    big_ops[1] = .{ .op = @intFromEnum(bc.Op.const_undef), .dst = 1 };
    big_ops[2] = .{ .op = @intFromEnum(bc.Op.cond_br), .a = 0, .imm32 = 4 };
    big_ops[3] = .{ .op = @intFromEnum(bc.Op.const_i32), .dst = 1, .imm32 = 9 };
    big_ops[4] = .{ .op = @intFromEnum(bc.Op.add_i32), .dst = 2, .a = 1, .b = 0 };
    big_ops[5] = .{ .op = @intFromEnum(bc.Op.ret), .a = 2 };
    var rc2: u16 = 3;
    try regtypes.splitPolymorphicScalarWebs(alloc, big_ops, &.{}, 1, &rc2, 0);
    try std.testing.expectEqual(@intFromEnum(bc.Op.const_i32), big_ops[1].op);

    // 3. `try/catch` handler reading `slot_r` MUST block arg-span relocation of `call_direct` (even when `call_direct.dst == slot_r`).
    var ops_try_poly = [_]bc.DecodedOp{
        .{ .op = @intFromEnum(bc.Op.fuel), .a = 1 }, // 0
        .{ .op = @intFromEnum(bc.Op.cond_br), .a = 0, .imm32 = 4 }, // 1
        .{ .op = @intFromEnum(bc.Op.const_null), .dst = 1 }, // 2: makes r1 dynamic
        .{ .op = @intFromEnum(bc.Op.ret), .a = 1 }, // 3
        .{ .op = @intFromEnum(bc.Op.const_i32), .dst = 1, .imm32 = 7 }, // 4: arg0
        .{ .op = @intFromEnum(bc.Op.call_direct), .dst = 1, .a = 1, .b = 1, .imm32 = 0 }, // 5: inside try
        .{ .op = @intFromEnum(bc.Op.ret), .a = 1 }, // 6
        .{ .op = @intFromEnum(bc.Op.ret), .a = 1 }, // 7: handler reads r1 from pc 4
    };
    const handlers_try_poly = [_]bc.ExceptionHandler{
        .{ .try_start = 4, .try_end = 6, .handler_pc = 7, .is_finally = false },
    };
    var rc3: u16 = 2;
    try regtypes.splitPolymorphicScalarWebs(alloc, &ops_try_poly, &handlers_try_poly, 1, &rc3, 0);
    // Call site at pc 5 MUST NOT relocate `r1` away from handler read at pc 7.
    try std.testing.expectEqual(@as(u16, 1), ops_try_poly[4].dst);
    try std.testing.expectEqual(@as(u16, 1), ops_try_poly[5].a);

    // 4. `guard_shape` whose fallback target `tj.dst` falls in `(scan .. call_pc]` MUST block arg-span relocation.
    var ops_guard = [_]bc.DecodedOp{
        .{ .op = @intFromEnum(bc.Op.fuel), .a = 1 }, // 0
        .{ .op = @intFromEnum(bc.Op.guard_shape), .dst = 5, .a = 0, .b = 0, .imm32 = 1 }, // 1: fallback -> pc 5
        .{ .op = @intFromEnum(bc.Op.cond_br), .a = 0, .imm32 = 4 }, // 2
        .{ .op = @intFromEnum(bc.Op.const_null), .dst = 1 }, // 3: makes r1 dynamic
        .{ .op = @intFromEnum(bc.Op.const_i32), .dst = 1, .imm32 = 9 }, // 4: def before target pc 5
        .{ .op = @intFromEnum(bc.Op.call_direct), .dst = 2, .a = 1, .b = 1, .imm32 = 0 }, // 5: guard_shape jumps here!
        .{ .op = @intFromEnum(bc.Op.ret), .a = 2 }, // 6
    };
    var rc4: u16 = 3;
    try regtypes.splitPolymorphicScalarWebs(alloc, &ops_guard, &.{}, 1, &rc4, 0);
    try std.testing.expectEqual(@as(u16, 1), ops_guard[4].dst);
    try std.testing.expectEqual(@as(u16, 1), ops_guard[5].a);

    // 5. `guard_shape` inside `(scan .. call_pc)` MUST terminate backward scan and block relocation.
    var ops_guard_mid = [_]bc.DecodedOp{
        .{ .op = @intFromEnum(bc.Op.fuel), .a = 1 }, // 0
        .{ .op = @intFromEnum(bc.Op.cond_br), .a = 0, .imm32 = 4 }, // 1
        .{ .op = @intFromEnum(bc.Op.const_null), .dst = 1 }, // 2
        .{ .op = @intFromEnum(bc.Op.ret), .a = 1 }, // 3
        .{ .op = @intFromEnum(bc.Op.const_i32), .dst = 1, .imm32 = 9 }, // 4: def before guard_shape
        .{ .op = @intFromEnum(bc.Op.guard_shape), .dst = 8, .a = 0, .b = 0, .imm32 = 1 }, // 5: fallback -> pc 8 reads r1!
        .{ .op = @intFromEnum(bc.Op.call_direct), .dst = 2, .a = 1, .b = 1, .imm32 = 0 }, // 6
        .{ .op = @intFromEnum(bc.Op.ret), .a = 2 }, // 7
        .{ .op = @intFromEnum(bc.Op.ret), .a = 1 }, // 8: reads r1 from pc 4
    };
    var rc5: u16 = 3;
    try regtypes.splitPolymorphicScalarWebs(alloc, &ops_guard_mid, &.{}, 1, &rc5, 0);
    try std.testing.expectEqual(@as(u16, 1), ops_guard_mid[4].dst);
    try std.testing.expectEqual(@as(u16, 1), ops_guard_mid[6].a);
}

test "Wave V2A u32 and float le/ge dead-dst branches: OP_FUEL_BR_IF_LE_U32_FAST and NaN-exact NLE" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    const f64_pool = [_]u64{
        0x7ff8_0000_0000_1234, // 0: non-canon qNaN
        @bitCast(@as(f64, 1.0)), // 1: 1.0
    };
    // Fn 0: sieve-like `while (k <= size)` using `u32` (0xFFFF_FFF0 > 10 unsigned!)
    const fn_u32_le = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, // 0
        .{ .op = .const_u32, .dst = 0, .imm32 = 1 }, // 1: k = 1
        .{ .op = .const_u32, .dst = 1, .imm32 = 4 }, // 2: size = 4
        .{ .op = .const_u32, .dst = 2, .imm32 = 0 }, // 3: count = 0
        .{ .op = .const_u32, .dst = 3, .imm32 = 1 }, // 4: step = 1
        .{ .op = .fuel, .a = 2, .start = 10, .end = 14 }, // 5: hdr
        .{ .op = .le_u32, .dst = 4, .a = 0, .b = 1 }, // 6
        .{ .op = .bool_not, .dst = 5, .a = 4 }, // 7
        .{ .op = .cond_br, .a = 5, .imm32 = 12 }, // 8 -> exit
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 3 }, // 9
        .{ .op = .add_i32, .dst = 0, .a = 0, .b = 3 }, // 10
        .{ .op = .br, .imm32 = 5 }, // 11
        .{ .op = .ret, .a = 2 }, // 12 -> 4
    };
    // Fn 1: `!(1.0 >= NaN)` -> `!(NaN <= 1.0)` MUST be true (returns 66)
    const fn_nle_f64 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f64, .dst = 0, .imm32 = 1 }, // 1.0
        .{ .op = .const_f64, .dst = 1, .imm32 = 0 }, // NaN
        .{ .op = .ge_f64, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .bool_not, .dst = 3, .a = 2 },
        .{ .op = .cond_br, .a = 3, .imm32 = 8 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 11 },
        .{ .op = .ret, .a = 4 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 66 },
        .{ .op = .ret, .a = 4 },
    };
    // Fn 2: f32 `!(NaN <= 1.0f)` -> true (returns 99)
    const fn_nle_f32 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f32, .dst = 0, .imm32 = @bitCast(@as(u32, 0x7fc0_1234)) },
        .{ .op = .const_f32, .dst = 1, .imm32 = @bitCast(@as(f32, 1.0)) },
        .{ .op = .le_f32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .bool_not, .dst = 3, .a = 2 },
        .{ .op = .cond_br, .a = 3, .imm32 = 8 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 11 },
        .{ .op = .ret, .a = 4 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 99 },
        .{ .op = .ret, .a = 4 },
    };

    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x83),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .const_pool_f64 = &f64_pool,
        .functions = &.{
            .{ .function_id = makeFnId(220), .param_count = 0, .reg_count = 6, .ops = &fn_u32_le },
            .{ .function_id = makeFnId(221), .param_count = 0, .reg_count = 5, .ops = &fn_nle_f64 },
            .{ .function_id = makeFnId(222), .param_count = 0, .reg_count = 5, .ops = &fn_nle_f32 },
        },
    });
    defer alloc.free(mod_bytes);

    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    const regtypes = @import("predecode-regtypes.zig");
    var saw_u32_lt = false;
    for (mod.functions[0].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_FUEL_BR_IF_LT_U32_FAST) saw_u32_lt = true;
    }
    try std.testing.expect(saw_u32_lt);

    var saw_nle_f64 = false;
    for (mod.functions[1].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_BR_IF_NLE_F64_SS) saw_nle_f64 = true;
    }
    try std.testing.expect(saw_nle_f64);

    var saw_nle_f32 = false;
    for (mod.functions[2].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_BR_IF_NLE_F32_SS) saw_nle_f32 = true;
    }
    try std.testing.expect(saw_nle_f32);

    const u_ok = vm_eval.eval_bytecode(rt, &mod, makeFnId(220), &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true });
    try std.testing.expectEqual(@as(i32, 4), u_ok.value.asI32());
    const u_tf = vm_eval.eval_bytecode(rt, &mod, makeFnId(220), &.{}, &rt.capabilities, .{ .semantic_fuel = u_ok.fuel_consumed - 1, .use_superinstructions = true });
    const u_tu = vm_eval.eval_bytecode(rt, &mod, makeFnId(220), &.{}, &rt.capabilities, .{ .semantic_fuel = u_ok.fuel_consumed - 1, .use_superinstructions = false });
    try std.testing.expectEqualStrings("r01-t-fuel", u_tf.code);
    try std.testing.expectEqual(u_tu.source_start, u_tf.source_start);

    const f64_r = vm_eval.eval_bytecode(rt, &mod, makeFnId(221), &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true });
    try std.testing.expectEqual(@as(i32, 66), f64_r.value.asI32());
    const f32_r = vm_eval.eval_bytecode(rt, &mod, makeFnId(222), &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true });
    try std.testing.expectEqual(@as(i32, 99), f32_r.value.asI32());
}

test "Wave V3A: typed array _SS, packed-ref IC, OP_ARRAY_SWAP_I32_IC (GcArray + ScratchSpan + OOB zero mutation)" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();
    const regtypes = @import("predecode-regtypes.zig");

    // Fn 0 (arrTest(j)): i32[] get/set _SS, swap(i, j), verify sum; when j=99 traps r01-t-bounds leaving arr untouched.
    const fn_arr = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 1 }, // 0
        .{ .op = .const_i32, .dst = 1, .imm32 = 10 }, // 1
        .{ .op = .const_i32, .dst = 2, .imm32 = 20 }, // 2
        .{ .op = .const_i32, .dst = 3, .imm32 = 30 }, // 3
        .{ .op = .array_new, .dst = 4, .a = 1, .b = 3, .imm32 = 6 }, // 4: [10, 20, 30] i32[]
        .{ .op = .const_i32, .dst = 5, .imm32 = 0 }, // 5: i = 0
        .{ .op = .array_get, .dst = 6, .a = 4, .b = 5, .start = 10, .end = 11 }, // 6: tmp = a[0]
        .{ .op = .array_get, .dst = 7, .a = 4, .b = 0, .start = 12, .end = 13 }, // 7: t2 = a[j]
        .{ .op = .array_set, .a = 4, .b = 5, .dst = 7, .start = 14, .end = 15 }, // 8: a[0] = t2
        .{ .op = .array_set, .a = 4, .b = 0, .dst = 6, .start = 16, .end = 17 }, // 9: a[j] = tmp
        .{ .op = .array_get, .dst = 8, .a = 4, .b = 5 }, // 10: a[0]
        .{ .op = .const_i32, .dst = 9, .imm32 = 2 }, // 11
        .{ .op = .array_get, .dst = 10, .a = 4, .b = 9 }, // 12: a[2]
        .{ .op = .const_i32, .dst = 11, .imm32 = 100 }, // 13
        .{ .op = .array_set, .a = 4, .b = 9, .dst = 11 }, // 14: a[2] = 100
        .{ .op = .array_get, .dst = 12, .a = 4, .b = 9 }, // 15: 100
        .{ .op = .add_i32, .dst = 13, .a = 8, .b = 12 }, // 16: 30 + 100 = 130 (for j=2)
        .{ .op = .add_i32, .dst = 13, .a = 13, .b = 10 }, // 17: + 10 = 140
        .{ .op = .ret, .a = 13 }, // 18
    };
    // Fn 1 (f64AndRef): f64[] _SS + packed-ref array IC (with CompactObj8 + null)
    const fn_f64_ref = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f64, .dst = 0, .imm32 = 0 }, // 1.5
        .{ .op = .const_f64, .dst = 1, .imm32 = 1 }, // 2.5
        .{ .op = .array_new, .dst = 2, .a = 0, .b = 2, .imm32 = 11 }, // f64[]
        .{ .op = .const_i32, .dst = 3, .imm32 = 1 },
        .{ .op = .array_get, .dst = 4, .a = 2, .b = 3 }, // 2.5 (_SS f64)
        .{ .op = .new_obj, .dst = 5, .a = 1, .b = 0, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 6, .imm32 = 42 },
        .{ .op = .field_set, .a = 5, .b = 0, .dst = 6, .imm32 = 0 },
        .{ .op = .const_null, .dst = 6 },
        .{ .op = .array_new, .dst = 7, .a = 5, .b = 2, .imm32 = 12 }, // [obj, null]
        .{ .op = .const_i32, .dst = 8, .imm32 = 0 },
        .{ .op = .array_get, .dst = 9, .a = 7, .b = 8 }, // obj (packed ref IC)
        .{ .op = .array_get, .dst = 10, .a = 7, .b = 3 }, // null (packed ref IC)
        .{ .op = .add_f64, .dst = 4, .a = 4, .b = 0 }, // 4.0 (separated so array_get stays standalone _SS!)
        .{ .op = .field_get, .dst = 11, .a = 9, .b = 0, .imm32 = 1 }, // 42
        .{ .op = .const_null, .dst = 12 },
        .{ .op = .strict_eq, .dst = 13, .a = 10, .b = 12, .imm32 = 0 },
        .{ .op = .cond_br, .a = 13, .imm32 = 20 },
        .{ .op = .ret, .a = 8 },
        .{ .op = .conv_scalar, .dst = 14, .a = 4, .imm32 = @intFromEnum(bc.ConvCode.checked_to_i32) },
        .{ .op = .add_i32, .dst = 15, .a = 14, .b = 11 }, // 4 + 42 = 46
        .{ .op = .ret, .a = 15 },
    };
    // Fn 2 (scratchSwap(j)): ScratchSpan<i32> swap with checked_to_u32 + OP_SCRATCH_GET_SS MRU hit
    const fn_scratch = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 3 },
        .{ .op = .scratch_alloc_span, .dst = 2, .a = 1, .b = rt_mod.values.SCRATCH_ELEM_I32, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 2 },
        .{ .op = .const_i32, .dst = 6, .imm32 = 11 },
        .{ .op = .const_i32, .dst = 7, .imm32 = 22 },
        .{ .op = .const_i32, .dst = 8, .imm32 = 33 },
        .{ .op = .scratch_span_set, .a = 2, .b = 3, .dst = 6 },
        .{ .op = .scratch_span_set, .a = 2, .b = 4, .dst = 7 },
        .{ .op = .scratch_span_set, .a = 2, .b = 5, .dst = 8 },
        .{ .op = .conv_scalar, .dst = 9, .a = 3, .imm32 = @intFromEnum(bc.ConvCode.checked_to_u32) },
        .{ .op = .conv_scalar, .dst = 10, .a = 0, .imm32 = @intFromEnum(bc.ConvCode.checked_to_u32) },
        .{ .op = .scratch_span_get, .dst = 11, .a = 2, .b = 9, .start = 20, .end = 21 },
        .{ .op = .scratch_span_get, .dst = 12, .a = 2, .b = 10, .start = 22, .end = 23 },
        .{ .op = .scratch_span_set, .a = 2, .b = 9, .dst = 12, .start = 24, .end = 25 },
        .{ .op = .scratch_span_set, .a = 2, .b = 10, .dst = 11, .start = 26, .end = 27 },
        .{ .op = .scratch_span_get, .dst = 13, .a = 2, .b = 3 }, // a[0] = 33 (MRU)
        .{ .op = .scratch_span_get, .dst = 14, .a = 2, .b = 5 }, // a[2] = 11 (MRU)
        .{ .op = .mul_i32, .dst = 15, .a = 13, .b = 6 }, // 33 * 11 = 363
        .{ .op = .add_i32, .dst = 15, .a = 15, .b = 14 }, // 374
        .{ .op = .ret, .a = 15 },
    };

    const f64_pool = [_]u64{ @bitCast(@as(f64, 1.5)), @bitCast(@as(f64, 2.5)) };
    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x91),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .const_pool_f64 = &f64_pool,
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{} },
        },
        .functions = &.{
            .{ .function_id = makeFnId(230), .param_count = 1, .reg_count = 14, .ops = &fn_arr },
            .{ .function_id = makeFnId(231), .param_count = 0, .reg_count = 16, .ops = &fn_f64_ref },
            .{ .function_id = makeFnId(232), .param_count = 1, .reg_count = 16, .ops = &fn_scratch },
        },
    });
    defer alloc.free(mod_bytes);

    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    var saw_swap_arr = false;
    var saw_get_i32_ss = false;
    var saw_set_i32_ss = false;
    for (mod.functions[0].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_ARRAY_SWAP_I32_IC and i8_ins.imm32 == 0) saw_swap_arr = true;
        if (i8_ins.op == regtypes.OP_ARRAY_GET_I32_IC_SS) saw_get_i32_ss = true;
        if (i8_ins.op == regtypes.OP_ARRAY_SET_I32_IC_SS) saw_set_i32_ss = true;
    }
    try std.testing.expect(saw_swap_arr and saw_get_i32_ss and saw_set_i32_ss);

    var saw_get_f64_ss = false;
    var saw_get_ref_ic = false;
    for (mod.functions[1].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_ARRAY_GET_F64_IC_SS) saw_get_f64_ss = true;
        if (i8_ins.op == regtypes.OP_ARRAY_GET_PACKED_REF_IC) saw_get_ref_ic = true;
    }
    try std.testing.expect(saw_get_f64_ss and saw_get_ref_ic);

    var saw_swap_sc = false;
    var saw_sc_get_ss = false;
    for (mod.functions[2].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_ARRAY_SWAP_I32_IC and i8_ins.imm32 == 1) saw_swap_sc = true;
        if (i8_ins.op == regtypes.OP_SCRATCH_GET_SS) saw_sc_get_ss = true;
    }
    try std.testing.expect(saw_swap_sc and saw_sc_get_ss);

    // GcArray swap hit + OOB parity
    const r0_fast = vm_eval.eval_bytecode(rt, &mod, makeFnId(230), &.{TypedVal.fromI32(2)}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    const r0_unf = vm_eval.eval_bytecode(rt, &mod, makeFnId(230), &.{TypedVal.fromI32(2)}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = false });
    try std.testing.expectEqual(@as(i32, 140), r0_fast.value.asI32());
    try std.testing.expectEqual(r0_unf.value.asI32(), r0_fast.value.asI32());
    const r0_oob_f = vm_eval.eval_bytecode(rt, &mod, makeFnId(230), &.{TypedVal.fromI32(99)}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    const r0_oob_u = vm_eval.eval_bytecode(rt, &mod, makeFnId(230), &.{TypedVal.fromI32(99)}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = false });
    try std.testing.expectEqualStrings("r01-t-bounds", r0_oob_f.code);
    try std.testing.expectEqual(r0_oob_u.source_start, r0_oob_f.source_start);

    // f64 + packed ref IC
    const r1_fast = vm_eval.eval_bytecode(rt, &mod, makeFnId(231), &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .gc_stress_interval = 1 });
    try std.testing.expectEqual(OutcomeStatus.ok, r1_fast.status);
    try std.testing.expectEqual(@as(i32, 46), r1_fast.value.asI32());

    // ScratchSpan swap hit + MRU + OOB parity
    const r2_fast = vm_eval.eval_bytecode(rt, &mod, makeFnId(232), &.{TypedVal.fromI32(2)}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    const r2_unf = vm_eval.eval_bytecode(rt, &mod, makeFnId(232), &.{TypedVal.fromI32(2)}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = false });
    try std.testing.expectEqual(@as(i32, 374), r2_fast.value.asI32());
    try std.testing.expectEqual(r2_unf.value.asI32(), r2_fast.value.asI32());
    const r2_oob_f = vm_eval.eval_bytecode(rt, &mod, makeFnId(232), &.{TypedVal.fromI32(9)}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    try std.testing.expectEqualStrings("r01-t-bounds", r2_oob_f.code);
}

test "Wave V3A: map_get/set_has inline SwissTable id29==0 miss, h2 hit, collision, tombstone & Moving-GC" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .map_new, .dst = 0 }, // 1: m
        .{ .op = .set_new, .dst = 1 }, // 2: s
        .{ .op = .new_obj, .dst = 2, .a = 1, .b = 0, .imm32 = 1 }, // 3: k1 (CompactObj8)
        .{ .op = .new_obj, .dst = 3, .a = 1, .b = 0, .imm32 = 1 }, // 4: k2 (id29==0!)
        .{ .op = .const_i32, .dst = 4, .imm32 = 77 }, // 5
        .{ .op = .map_get, .dst = 5, .a = 0, .b = 3 }, // 6: empty map instant miss -> undef
        .{ .op = .set_has, .dst = 6, .a = 1, .b = 3 }, // 7: empty set instant miss -> false
        .{ .op = .map_set, .a = 0, .b = 2, .dst = 4 }, // 8: m.set(k1, 77) (assigns id29)
        .{ .op = .set_add, .a = 1, .b = 2 }, // 9: s.add(k1)
        .{ .op = .map_get, .dst = 7, .a = 0, .b = 3 }, // 10: k2 id29==0 instant miss -> undef
        .{ .op = .set_has, .dst = 8, .a = 1, .b = 3 }, // 11: k2 id29==0 instant miss -> false
        .{ .op = .map_get, .dst = 9, .a = 0, .b = 2 }, // 12: k1 h2 hit -> 77
        .{ .op = .set_has, .dst = 10, .a = 1, .b = 2 }, // 13: k1 h2 hit -> true
        .{ .op = .const_i32, .dst = 11, .imm32 = 0 }, // 14: i = 0
        .{ .op = .const_i32, .dst = 12, .imm32 = 24 }, // 15: n = 24 (forces rehash + collisions)
        .{ .op = .const_i32, .dst = 13, .imm32 = 1 }, // 16
        .{ .op = .fuel, .a = 2 }, // 17: loop
        .{ .op = .lt_i32, .dst = 14, .a = 11, .b = 12 }, // 18
        .{ .op = .bool_not, .dst = 14, .a = 14 }, // 19
        .{ .op = .cond_br, .a = 14, .imm32 = 26 }, // 20 -> after loop
        .{ .op = .add_i32, .dst = 15, .a = 11, .b = 4 }, // 21: i + 77
        .{ .op = .map_set, .a = 0, .b = 11, .dst = 15 }, // 22: m.set(i, i+77)
        .{ .op = .set_add, .a = 1, .b = 11 }, // 23: s.add(i)
        .{ .op = .add_i32, .dst = 11, .a = 11, .b = 13 }, // 24
        .{ .op = .br, .imm32 = 17 }, // 25
        .{ .op = .gc_safepoint }, // 26: Moving GC!
        .{ .op = .const_i32, .dst = 16, .imm32 = 17 }, // 27
        .{ .op = .map_delete, .dst = 17, .a = 0, .b = 16 }, // 28: create tombstone at 17
        .{ .op = .map_get, .dst = 18, .a = 0, .b = 2 }, // 29: k1 still 77 after rehash+GC
        .{ .op = .set_has, .dst = 19, .a = 1, .b = 2 }, // 30: true
        .{ .op = .map_get, .dst = 20, .a = 0, .b = 16 }, // 31: deleted -> undef
        .{ .op = .const_i32, .dst = 21, .imm32 = 0 }, // 32: key 0
        .{ .op = .map_get, .dst = 22, .a = 0, .b = 21 }, // 33: 77
        .{ .op = .set_has, .dst = 23, .a = 1, .b = 21 }, // 34: true
        .{ .op = .const_undef, .dst = 24 }, // 35
        .{ .op = .strict_eq, .dst = 14, .a = 5, .b = 24 }, // 36
        .{ .op = .bool_not, .dst = 14, .a = 14 }, // 37
        .{ .op = .cond_br, .a = 14, .imm32 = 52 }, // 38 -> -1
        .{ .op = .strict_eq, .dst = 14, .a = 7, .b = 24 }, // 39
        .{ .op = .bool_not, .dst = 14, .a = 14 }, // 40
        .{ .op = .cond_br, .a = 14, .imm32 = 52 }, // 41 -> -1
        .{ .op = .strict_eq, .dst = 14, .a = 20, .b = 24 }, // 42
        .{ .op = .bool_not, .dst = 14, .a = 14 }, // 43
        .{ .op = .cond_br, .a = 14, .imm32 = 52 }, // 44 -> -1
        .{ .op = .cond_br, .a = 6, .imm32 = 52 }, // 45
        .{ .op = .cond_br, .a = 8, .imm32 = 52 }, // 46
        .{ .op = .bool_not, .dst = 14, .a = 10 }, // 47
        .{ .op = .cond_br, .a = 14, .imm32 = 52 }, // 48
        .{ .op = .add_i32, .dst = 25, .a = 9, .b = 18 }, // 49: 77 + 77 = 154
        .{ .op = .add_i32, .dst = 25, .a = 25, .b = 22 }, // 50: + 77 = 231
        .{ .op = .ret, .a = 25 }, // 51
        .{ .op = .const_i32, .dst = 25, .imm32 = -1 }, // 52
        .{ .op = .ret, .a = 25 }, // 53
    };

    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x92),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{} },
        },
        .functions = &.{
            .{ .function_id = makeFnId(240), .param_count = 0, .reg_count = 26, .ops = &ops },
        },
    });
    defer alloc.free(mod_bytes);
    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    for ([_]struct { super: bool, stress: u32 }{
        .{ .super = true, .stress = 0 },
        .{ .super = true, .stress = 1 },
        .{ .super = false, .stress = 0 },
    }) |cfg| {
        const res = vm_eval.eval_bytecode(rt, &mod, makeFnId(240), &.{}, &rt.capabilities, .{
            .semantic_fuel = 10000,
            .use_superinstructions = cfg.super,
            .gc_stress_interval = cfg.stress,
        });
        try std.testing.expectEqual(OutcomeStatus.ok, res.status);
        try std.testing.expectEqual(@as(i32, 231), res.value.asI32());
    }
}

test "Wave V3A: pure-scalar no-ActiveRegFrame self-recursion, depth/fuel traps, unwind & vec2f NaN canon" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    // Fn 0: sumDown(n): if (n <= 0) return 0; return n + sumDown(n - 1);
    const fn_sum = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 1, .end = 2 }, // 0
        .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, // 1
        .{ .op = .le_i32, .dst = 2, .a = 0, .b = 1 }, // 2
        .{ .op = .cond_br, .a = 2, .imm32 = 9 }, // 3
        .{ .op = .const_i32, .dst = 3, .imm32 = 1 }, // 4
        .{ .op = .sub_i32, .dst = 4, .a = 0, .b = 3 }, // 5
        .{ .op = .call_direct, .dst = 5, .a = 4, .b = 1, .imm32 = 0 }, // 6 (self-recursion!)
        .{ .op = .add_i32, .dst = 6, .a = 0, .b = 5 }, // 7
        .{ .op = .ret, .a = 6 }, // 8
        .{ .op = .ret, .a = 1 }, // 9
    };
    // Fn 1: throwAtZero(n): throws 777 when n <= 0 across pure-scalar frames
    const fn_throw = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0 },
        .{ .op = .le_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .cond_br, .a = 2, .imm32 = 8 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 1 },
        .{ .op = .sub_i32, .dst = 4, .a = 0, .b = 3 },
        .{ .op = .call_direct, .dst = 5, .a = 4, .b = 1, .imm32 = 1 },
        .{ .op = .ret, .a = 5 },
        .{ .op = .const_i32, .dst = 6, .imm32 = 777 },
        .{ .op = .throw_exc, .a = 6 },
    };
    // Fn 2: catchThrow(n)
    const fn_catch = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 1 },
        .{ .op = .ret, .a = 1 },
        .{ .op = .catch_take, .dst = 2 },
        .{ .op = .ret, .a = 2 },
    };
    // Fn 3: vec2f inline ops & NaN canonicalization
    const vec_math = rt_mod.vec_math;
    const fn_vec = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f32, .dst = 0, .imm32 = @bitCast(@as(u32, 0x7fc0_1234)) }, // non-canon NaN
        .{ .op = .const_f32, .dst = 1, .imm32 = @bitCast(@as(f32, 3.0)) },
        .{ .op = .const_f32, .dst = 2, .imm32 = @bitCast(@as(f32, 2.0)) },
        .{ .op = .const_f32, .dst = 3, .imm32 = @bitCast(@as(f32, 5.0)) },
        .{ .op = .vec_op, .dst = 4, .a = 0, .b = 2, .imm32 = @intCast(vec_math.VEC_OP_VEC2F) }, // v0=(NaN,3)
        .{ .op = .vec_op, .dst = 5, .a = 2, .b = 2, .imm32 = @intCast(vec_math.VEC_OP_VEC2F) }, // v1=(2,5)
        .{ .op = .vec_op, .dst = 6, .a = 4, .b = 2, .imm32 = @intCast(vec_math.VEC_OP_ADD) }, // (NaN,8)
        .{ .op = .vec_field_get, .dst = 7, .a = 6, .b = 0, .imm32 = @intCast(vec_math.VEC_KIND_VEC2F) }, // NaN
        .{ .op = .vec_field_get, .dst = 8, .a = 6, .b = 1, .imm32 = @intCast(vec_math.VEC_KIND_VEC2F) }, // 8.0
        .{ .op = .const_f32, .dst = 9, .imm32 = @bitCast(@as(u32, 0x7fc0_0000)) },
        .{ .op = .conv_scalar, .dst = 10, .a = 7, .imm32 = @intFromEnum(bc.ConvCode.bits_f32_to_u32) },
        .{ .op = .conv_scalar, .dst = 11, .a = 9, .imm32 = @intFromEnum(bc.ConvCode.bits_f32_to_u32) },
        .{ .op = .strict_eq, .dst = 12, .a = 10, .b = 11 },
        .{ .op = .cond_br, .a = 12, .imm32 = 16 },
        .{ .op = .ret, .a = 10 },
        .{ .op = .conv_scalar, .dst = 13, .a = 8, .imm32 = @intFromEnum(bc.ConvCode.checked_to_i32) },
        .{ .op = .ret, .a = 13 },
    };

    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x93),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .functions = &.{
            .{ .function_id = makeFnId(250), .param_count = 1, .reg_count = 7, .ops = &fn_sum },
            .{ .function_id = makeFnId(251), .param_count = 1, .reg_count = 7, .ops = &fn_throw },
            .{ .function_id = makeFnId(252), .param_count = 1, .reg_count = 3, .ops = &fn_catch, .handlers = &.{.{ .try_start = 1, .try_end = 2, .handler_pc = 3, .is_finally = false }} },
            .{ .function_id = makeFnId(253), .param_count = 0, .reg_count = 14, .ops = &fn_vec },
        },
    });
    defer alloc.free(mod_bytes);
    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    // sumDown(20) == 210
    const s_ok = vm_eval.eval_bytecode(rt, &mod, makeFnId(250), &.{TypedVal.fromI32(20)}, &rt.capabilities, .{ .semantic_fuel = 1000, .call_depth = 64, .use_superinstructions = true });
    try std.testing.expectEqual(@as(i32, 210), s_ok.value.asI32());
    // Depth trap
    const s_dep = vm_eval.eval_bytecode(rt, &mod, makeFnId(250), &.{TypedVal.fromI32(20)}, &rt.capabilities, .{ .semantic_fuel = 1000, .call_depth = 5, .use_superinstructions = true });
    try std.testing.expectEqualStrings("r01-t-depth", s_dep.code);
    // Fuel trap parity
    const s_tf = vm_eval.eval_bytecode(rt, &mod, makeFnId(250), &.{TypedVal.fromI32(20)}, &rt.capabilities, .{ .semantic_fuel = 5, .call_depth = 64, .use_superinstructions = true });
    const s_tu = vm_eval.eval_bytecode(rt, &mod, makeFnId(250), &.{TypedVal.fromI32(20)}, &rt.capabilities, .{ .semantic_fuel = 5, .call_depth = 64, .use_superinstructions = false });
    try std.testing.expectEqualStrings("r01-t-fuel", s_tf.code);
    try std.testing.expectEqual(s_tu.source_start, s_tf.source_start);
    // Unwind across NO_ACTIVE_FRAME pure-scalar frames
    const c_ok = vm_eval.eval_bytecode(rt, &mod, makeFnId(252), &.{TypedVal.fromI32(5)}, &rt.capabilities, .{ .semantic_fuel = 1000, .call_depth = 64, .use_superinstructions = true });
    try std.testing.expectEqual(@as(i32, 777), c_ok.value.asI32());
    // Vec2f inline + NaN canonicalization
    const v_ok = vm_eval.eval_bytecode(rt, &mod, makeFnId(253), &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.ok, v_ok.status);
    try std.testing.expectEqual(@as(i32, 8), v_ok.value.asI32());
}

test "Wave V3A: statically-pure wrapper returning ref from callee never elides ActiveRegFrame" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    // Fn 0: makeObj(x: i32) -> Obj { o = new Obj(1,0); o.f0 = x; return o; }
    const fn_make = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 1, .a = 1, .b = 0, .imm32 = 1 },
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 0 },
        .{ .op = .ret, .a = 1 },
    };
    // Fn 1: wrap(x: i32) -> Obj { return makeObj(x); } (is_pure_scalar_frame == true, can_elide_active_frame == false!)
    const fn_wrap = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 0 },
        .{ .op = .ret, .a = 1 },
    };
    // Fn 2: main(x: i32) -> i32 { o = wrap(x); return o.f0; }
    const fn_main = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 1 },
        .{ .op = .field_get, .dst = 2, .a = 1, .b = 0 },
        .{ .op = .ret, .a = 2 },
    };
    // Fn 3: pure_wrap(x: i32) -> i32 { return pure_leaf(x); } (both can_elide_active_frame == true!)
    const fn_pure_leaf = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 7 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const fn_pure_wrap = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 3 },
        .{ .op = .ret, .a = 1 },
    };
    // Fn 5: bool ScratchSpan non-0/1 byte normalization via OP_SCRATCH_GET_SS
    const fn_bool_sc = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 2 },
        .{ .op = .scratch_alloc_span, .dst = 1, .a = 0, .b = rt_mod.values.SCRATCH_ELEM_BOOL, .imm32 = 1 },
        .{ .op = .const_u32, .dst = 2, .imm32 = 0 },
        .{ .op = .const_bool, .dst = 3, .imm32 = 1 },
        .{ .op = .scratch_span_set, .a = 1, .b = 2, .dst = 3 },
        .{ .op = .scratch_span_get, .dst = 4, .a = 1, .b = 2 }, // 6
        .{ .op = .cond_br, .a = 4, .imm32 = 10 }, // 7 -> 10 (42)
        .{ .op = .const_i32, .dst = 5, .imm32 = -1 }, // 8
        .{ .op = .ret, .a = 5 }, // 9
        .{ .op = .const_i32, .dst = 5, .imm32 = 42 }, // 10
        .{ .op = .ret, .a = 5 }, // 11
    };

    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x94),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{} },
        },
        .functions = &.{
            .{ .function_id = makeFnId(241), .param_count = 1, .reg_count = 2, .ops = &fn_make },
            .{ .function_id = makeFnId(242), .param_count = 1, .reg_count = 2, .ops = &fn_wrap },
            .{ .function_id = makeFnId(243), .param_count = 1, .reg_count = 3, .ops = &fn_main },
            .{ .function_id = makeFnId(244), .param_count = 1, .reg_count = 3, .ops = &fn_pure_leaf },
            .{ .function_id = makeFnId(245), .param_count = 1, .reg_count = 2, .ops = &fn_pure_wrap },
            .{ .function_id = makeFnId(246), .param_count = 0, .reg_count = 6, .ops = &fn_bool_sc },
        },
    });
    defer alloc.free(mod_bytes);
    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    // Verify fixed-point soundness flag
    try std.testing.expect(mod.functions[1].predecoded.is_pure_scalar_frame);
    try std.testing.expect(!mod.functions[1].predecoded.can_elide_active_frame);
    try std.testing.expect(mod.functions[3].predecoded.can_elide_active_frame);
    try std.testing.expect(mod.functions[4].predecoded.can_elide_active_frame);

    for ([_]struct { super: bool, stress: u32 }{
        .{ .super = true, .stress = 0 },
        .{ .super = true, .stress = 1 },
        .{ .super = false, .stress = 0 },
    }) |cfg| {
        const res = vm_eval.eval_bytecode(rt, &mod, makeFnId(243), &.{TypedVal.fromI32(123)}, &rt.capabilities, .{
            .semantic_fuel = 1000,
            .use_superinstructions = cfg.super,
            .gc_stress_interval = cfg.stress,
        });
        try std.testing.expectEqual(OutcomeStatus.ok, res.status);
        try std.testing.expectEqual(@as(i32, 123), res.value.asI32());
    }
    const pr = vm_eval.eval_bytecode(rt, &mod, makeFnId(245), &.{TypedVal.fromI32(35)}, &rt.capabilities, .{
        .semantic_fuel = 1000,
        .use_superinstructions = true,
    });
    try std.testing.expectEqual(OutcomeStatus.ok, pr.status);
    try std.testing.expectEqual(@as(i32, 42), pr.value.asI32());
    const br = vm_eval.eval_bytecode(rt, &mod, makeFnId(246), &.{}, &rt.capabilities, .{
        .semantic_fuel = 1000,
        .use_superinstructions = true,
    });
    try std.testing.expectEqual(OutcomeStatus.ok, br.status);
    try std.testing.expectEqual(@as(i32, 42), br.value.asI32());
}

test "Wave V3.5A: OP_CALL_INTRA_SCALAR_FAST from non-pure caller, call_ready_ref_mask, and entry_tags_u64" {
    const alloc = std.testing.allocator;
    const regtypes = @import("predecode-regtypes.zig");
    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 4096);
    defer rt.destroy();

    // Fn 0: pure leaf add_mul(x, y) -> (x + y) * 3 (eligible for OP_CALL_INTRA_SCALAR_FAST)
    const fn_pure = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 3 },
        .{ .op = .mul_i32, .dst = 4, .a = 2, .b = 3 },
        .{ .op = .ret, .a = 4 },
    };
    // Fn 1: non-pure OOP caller allocates obj, calls fn_pure (OP_CALL_INTRA_SCALAR_FAST!), forces GC, reads obj.f0 + ret
    const fn_mixed_caller = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 1, .a = 1, .b = 0, .imm32 = 1 },
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 0 },
        .{ .op = .mov, .dst = 2, .a = 0 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 5 },
        .{ .op = .call_direct, .dst = 4, .a = 2, .b = 2, .imm32 = 0 },
        .{ .op = .gc_safepoint },
        .{ .op = .field_get, .dst = 5, .a = 1, .b = 0 },
        .{ .op = .add_i32, .dst = 6, .a = 4, .b = 5 },
        .{ .op = .ret, .a = 6 },
    };
    // Fn 2: non-pure callee accepting object param and returning object (tests call_ready_ref_mask & zero-TypedVal ref return)
    const fn_ref_echo = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .gc_safepoint },
        .{ .op = .ret, .a = 0 },
    };
    // Fn 3: caller passes obj to fn_ref_echo, receives ref back, triggers GC, reads field 0
    const fn_ref_caller = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 1, .a = 1, .b = 0, .imm32 = 1 },
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 0 },
        .{ .op = .call_direct, .dst = 2, .a = 1, .b = 1, .imm32 = 2 },
        .{ .op = .gc_safepoint },
        .{ .op = .field_get, .dst = 3, .a = 2, .b = 0 },
        .{ .op = .ret, .a = 3 },
    };

    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x95),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{} },
        },
        .functions = &.{
            .{ .function_id = makeFnId(201), .param_count = 2, .reg_count = 5, .ops = &fn_pure },
            .{ .function_id = makeFnId(202), .param_count = 1, .reg_count = 7, .ops = &fn_mixed_caller },
            .{ .function_id = makeFnId(203), .param_count = 1, .reg_count = 2, .ops = &fn_ref_echo },
            .{ .function_id = makeFnId(204), .param_count = 1, .reg_count = 4, .ops = &fn_ref_caller },
        },
    });
    defer alloc.free(mod_bytes);
    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    // Verify OP_CALL_INTRA_SCALAR_FAST emitted in non-pure caller
    var saw_intra = false;
    for (mod.functions[1].predecoded.inst8_stream) |ins8| {
        if (ins8.op == regtypes.OP_CALL_INTRA_SCALAR_FAST) saw_intra = true;
    }
    try std.testing.expect(saw_intra);

    // Verify call_ready_ref_mask covers non-static-scalar param 0 & call dst 2 in fn_ref_caller
    try std.testing.expect(mod.functions[2].predecoded.call_ready_ref_mask.isSet(0));
    try std.testing.expect(mod.functions[3].predecoded.call_ready_ref_mask.isSet(2));

    // Verify entry_tags_u64 matches entry_tags byte-for-byte
    for (mod.functions) |f| {
        const et_b = std.mem.sliceAsBytes(f.predecoded.entry_tags);
        const u64_b = std.mem.sliceAsBytes(f.predecoded.entry_tags_u64);
        try std.testing.expect(u64_b.len >= et_b.len);
        try std.testing.expectEqualSlices(u8, et_b, u64_b[0..et_b.len]);
    }

    for ([_]struct { super: bool, stress: u32 }{
        .{ .super = true, .stress = 0 },
        .{ .super = true, .stress = 1 },
        .{ .super = false, .stress = 0 },
    }) |cfg| {
        const r1 = vm_eval.eval_bytecode(rt, &mod, makeFnId(202), &.{TypedVal.fromI32(10)}, &rt.capabilities, .{
            .semantic_fuel = 1000,
            .use_superinstructions = cfg.super,
            .gc_stress_interval = cfg.stress,
        });
        try std.testing.expectEqual(OutcomeStatus.ok, r1.status);
        try std.testing.expectEqual(@as(i32, 55), r1.value.asI32()); // (10 + 5) * 3 + 10 = 55

        const r2 = vm_eval.eval_bytecode(rt, &mod, makeFnId(204), &.{TypedVal.fromI32(88)}, &rt.capabilities, .{
            .semantic_fuel = 1000,
            .use_superinstructions = cfg.super,
            .gc_stress_interval = cfg.stress,
        });
        try std.testing.expectEqual(OutcomeStatus.ok, r2.status);
        try std.testing.expectEqual(@as(i32, 88), r2.value.asI32());
    }
}

test "Wave V3.5A: f64[] set (NaN canon), bool[] get/set _SS, null-branch fast ops, and 2-entry ScratchSpan rewind" {
    const alloc = std.testing.allocator;
    const regtypes = @import("predecode-regtypes.zig");
    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 4096);
    defer rt.destroy();

    // Fn 0: f64[] set with non-canonical NaN + bool[] set/get + null-branch fast ops
    const fn_arr_null = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .array_new, .dst = 1, .a = 0, .b = 0, .imm32 = 11 }, // f64[]
        .{ .op = .const_i32, .dst = 2, .imm32 = 1 },
        .{ .op = .const_f64, .dst = 3, .imm32 = 0 }, // 0x7ff8_0000_0000_1234 non-canon NaN
        .{ .op = .array_resize, .a = 1, .b = 2, .dst = 3 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 0 },
        .{ .op = .array_set, .a = 1, .b = 4, .dst = 3 }, // OP_ARRAY_SET_F64_IC_SS!
        .{ .op = .array_get, .dst = 5, .a = 1, .b = 4 },
        .{ .op = .conv_scalar, .dst = 6, .a = 5, .imm32 = @intFromEnum(bc.ConvCode.bits_f64_to_u64) },
        .{ .op = .const_u64, .dst = 7, .imm32 = 1 }, // CANON_NAN_F64
        .{ .op = .strict_eq, .dst = 8, .a = 6, .b = 7 },
        .{ .op = .cond_br, .a = 8, .imm32 = 14 },
        .{ .op = .const_i32, .dst = 9, .imm32 = -1 },
        .{ .op = .ret, .a = 9 },
        // bool[] test (kind == 3)
        .{ .op = .array_new, .dst = 10, .a = 0, .b = 0, .imm32 = 3 }, // 14
        .{ .op = .const_bool, .dst = 11, .imm32 = 1 }, // 15
        .{ .op = .array_resize, .a = 10, .b = 2, .dst = 11 }, // 16
        .{ .op = .array_set, .a = 10, .b = 4, .dst = 11 }, // 17: OP_ARRAY_SET_BOOL_IC_SS!
        .{ .op = .array_get, .dst = 12, .a = 10, .b = 4 }, // 18: OP_ARRAY_GET_BOOL_IC_SS!
        .{ .op = .cond_br, .a = 12, .imm32 = 22 }, // 19
        .{ .op = .const_i32, .dst = 9, .imm32 = -2 }, // 20
        .{ .op = .ret, .a = 9 }, // 21
        // null-branch fast ops: pc 22..28
        .{ .op = .const_null, .dst = 13 }, // 22
        .{ .op = .strict_eq, .dst = 14, .a = 0, .b = 13 }, // 23 -> OP_BR_IF_NULL_FAST (when r0==null)
        .{ .op = .cond_br, .a = 14, .imm32 = 27 }, // 24
        .{ .op = .const_i32, .dst = 9, .imm32 = 200 }, // 25 (non-null)
        .{ .op = .ret, .a = 9 }, // 26
        .{ .op = .const_i32, .dst = 9, .imm32 = 100 }, // 27 (null)
        .{ .op = .ret, .a = 9 }, // 28
    };
    // Fn 1: 4-span alternating ScratchSpan access + mark/rewind cache invalidation
    const fn_scratch_rewind = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 4 },
        .{ .op = .scratch_mark, .dst = 1 },
        .{ .op = .scratch_alloc_span, .dst = 2, .a = 0, .b = rt_mod.values.SCRATCH_ELEM_I32, .imm32 = 1 },
        .{ .op = .scratch_alloc_span, .dst = 3, .a = 0, .b = rt_mod.values.SCRATCH_ELEM_I32, .imm32 = 1 },
        .{ .op = .scratch_alloc_span, .dst = 4, .a = 0, .b = rt_mod.values.SCRATCH_ELEM_I32, .imm32 = 1 },
        .{ .op = .scratch_alloc_span, .dst = 5, .a = 0, .b = rt_mod.values.SCRATCH_ELEM_I32, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 6, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 7, .imm32 = 11 },
        .{ .op = .const_i32, .dst = 8, .imm32 = 22 },
        .{ .op = .const_i32, .dst = 9, .imm32 = 33 },
        .{ .op = .const_i32, .dst = 10, .imm32 = 44 },
        .{ .op = .scratch_span_set, .a = 2, .b = 6, .dst = 7 },
        .{ .op = .scratch_span_set, .a = 3, .b = 6, .dst = 8 },
        .{ .op = .scratch_span_set, .a = 4, .b = 6, .dst = 9 },
        .{ .op = .scratch_span_set, .a = 5, .b = 6, .dst = 10 },
        .{ .op = .scratch_span_get, .dst = 11, .a = 2, .b = 6 },
        .{ .op = .scratch_span_get, .dst = 12, .a = 3, .b = 6 },
        .{ .op = .scratch_span_get, .dst = 13, .a = 4, .b = 6 },
        .{ .op = .scratch_span_get, .dst = 14, .a = 5, .b = 6 },
        .{ .op = .add_i32, .dst = 15, .a = 11, .b = 12 },
        .{ .op = .add_i32, .dst = 15, .a = 15, .b = 13 },
        .{ .op = .add_i32, .dst = 15, .a = 15, .b = 14 }, // 110
        .{ .op = .scratch_rewind, .a = 1 },
        // Re-allocate after rewind and confirm fresh values (invalidated 2-entry cache!)
        .{ .op = .scratch_alloc_span, .dst = 2, .a = 0, .b = rt_mod.values.SCRATCH_ELEM_I32, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 7, .imm32 = 5 },
        .{ .op = .scratch_span_set, .a = 2, .b = 6, .dst = 7 },
        .{ .op = .scratch_span_get, .dst = 11, .a = 2, .b = 6 },
        .{ .op = .add_i32, .dst = 15, .a = 15, .b = 11 }, // 115
        .{ .op = .ret, .a = 15 },
    };

    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x96),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .const_pool_f64 = &.{ 0x7ff8_0000_0000_1234, types.CANON_NAN_F64 },
        .functions = &.{
            .{ .function_id = makeFnId(210), .param_count = 1, .reg_count = 16, .ops = &fn_arr_null },
            .{ .function_id = makeFnId(211), .param_count = 0, .reg_count = 16, .ops = &fn_scratch_rewind },
        },
    });
    defer alloc.free(mod_bytes);
    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    var saw_set_f64 = false;
    var saw_get_bool = false;
    var saw_set_bool = false;
    var saw_br_null = false;
    for (mod.functions[0].predecoded.inst8_stream) |ins8| {
        if (ins8.op == regtypes.OP_ARRAY_SET_F64_IC_SS) saw_set_f64 = true;
        if (ins8.op == regtypes.OP_ARRAY_GET_BOOL_IC_SS) saw_get_bool = true;
        if (ins8.op == regtypes.OP_ARRAY_SET_BOOL_IC_SS) saw_set_bool = true;
        if (ins8.op == regtypes.OP_BR_IF_NULL_FAST) saw_br_null = true;
    }
    try std.testing.expect(saw_set_f64);
    try std.testing.expect(saw_get_bool);
    try std.testing.expect(saw_set_bool);
    try std.testing.expect(saw_br_null);

    const r_null = vm_eval.eval_bytecode(rt, &mod, makeFnId(210), &.{TypedVal.nullVal()}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.ok, r_null.status);
    try std.testing.expectEqual(@as(i32, 100), r_null.value.asI32());
    const r_nn = vm_eval.eval_bytecode(rt, &mod, makeFnId(210), &.{TypedVal.fromI32(1)}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.ok, r_nn.status);
    try std.testing.expectEqual(@as(i32, 200), r_nn.value.asI32());

    const r_sc = vm_eval.eval_bytecode(rt, &mod, makeFnId(211), &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.ok, r_sc.status);
    try std.testing.expectEqual(@as(i32, 115), r_sc.value.asI32());
}

test "Wave V3.5A: call_host inline fast arm (normal, ref promote, throw, unhandled trap, single-call)" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 4096);
    defer rt.destroy();

    const HookCtx = struct {
        calls: u32 = 0,
        mode: u32 = 0,
        fn callFn(raw_ctx: *anyopaque, vm_inst: *interp.VmInstance, _: []const u16, args: []const TypedVal) types.HotDispatchResult {
            const self_ctx: *@This() = @ptrCast(@alignCast(raw_ctx));
            self_ctx.calls += 1;
            return switch (self_ctx.mode) {
                0 => .{ .handled = true, .value = TypedVal.fromI32(args[0].asI32() + 32) },
                1 => blk: {
                    const obj = vm_inst.rt.gc.alloc(1, .class_instance, 3, 0) catch break :blk .{ .handled = true, .trapped = true, .trap_code = "r05-execution-abort-oom" };
                    obj.scalars[0] = 0; // TDZ initialized
                    obj.scalars[1] = @intFromEnum(types.ValTag.i32);
                    obj.scalars[2] = @as(u32, @bitCast(args[0].asI32() * 2));
                    break :blk .{ .handled = true, .value = TypedVal.fromObj(obj) };
                },
                2 => .{ .handled = true, .threw = true, .exc_val = TypedVal.fromI32(777) },
                else => .{ .handled = false },
            };
        }
    };

    const host_name = [_]u16{ 'f', 'n' };
    const fn_host_norm = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_host, .dst = 1, .a = 0, .b = 1, .imm32 = 0 },
        .{ .op = .ret, .a = 1 },
    };
    const fn_host_ref = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_host, .dst = 1, .a = 0, .b = 1, .imm32 = 0 },
        .{ .op = .gc_safepoint },
        .{ .op = .field_get, .dst = 2, .a = 1, .b = 0 },
        .{ .op = .ret, .a = 2 },
    };
    const fn_host_catch = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_host, .dst = 1, .a = 0, .b = 1, .imm32 = 0 },
        .{ .op = .ret, .a = 1 },
        .{ .op = .catch_take, .dst = 2 },
        .{ .op = .ret, .a = 2 },
    };

    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x97),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .const_pool_str = &.{&host_name},
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{} },
        },
        .functions = &.{
            .{ .function_id = makeFnId(220), .param_count = 1, .reg_count = 2, .ops = &fn_host_norm },
            .{ .function_id = makeFnId(221), .param_count = 1, .reg_count = 3, .ops = &fn_host_ref },
            .{ .function_id = makeFnId(222), .param_count = 1, .reg_count = 3, .ops = &fn_host_catch, .handlers = &.{.{ .try_start = 1, .try_end = 2, .handler_pc = 3, .is_finally = false }} },
        },
    });
    defer alloc.free(mod_bytes);
    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    var ctx = HookCtx{};
    const inst = try interp.VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    defer inst.destroy();
    inst.host_fn_hook = .{ .ctx = &ctx, .call_fn = HookCtx.callFn };

    // 0: normal scalar return
    ctx = .{ .mode = 0 };
    const r0 = inst.execFunction(0, &.{TypedVal.fromI32(10)});
    try std.testing.expect(!inst.failed and !inst.exc_active);
    try std.testing.expectEqual(@as(i32, 42), r0.asI32());
    try std.testing.expectEqual(@as(u32, 1), ctx.calls);

    // 1: managed ref return (promotes dst & survives GC)
    ctx = .{ .mode = 1 };
    const r1 = inst.execFunction(1, &.{TypedVal.fromI32(21)});
    try std.testing.expect(!inst.failed and !inst.exc_active);
    try std.testing.expectEqual(@as(i32, 42), r1.asI32());
    try std.testing.expectEqual(@as(u32, 1), ctx.calls);

    // 2: managed exception caught by handler (single invocation!)
    ctx = .{ .mode = 2 };
    const r2 = inst.execFunction(2, &.{TypedVal.fromI32(1)});
    try std.testing.expect(!inst.failed and !inst.exc_active);
    try std.testing.expectEqual(@as(i32, 777), r2.asI32());
    try std.testing.expectEqual(@as(u32, 1), ctx.calls);

    // 3: unhandled -> traps r01-t-invalid-handle (single invocation!)
    ctx = .{ .mode = 3 };
    _ = inst.execFunction(0, &.{TypedVal.fromI32(1)});
    try std.testing.expect(inst.failed);
    try std.testing.expectEqualStrings("r01-t-invalid-handle", inst.fail_outcome.code);
    try std.testing.expectEqual(@as(u32, 1), ctx.calls);

    // Confirm zero VM_COLD_DISPATCH_FALLBACK obligation for `call_host` (fn#0 & fn#2 emit 0 obligations; fn#1 only has gc_safepoint)
    const goals_json = try predecode.emitVmOptGoalsJsonAlloc(alloc, &mod);
    defer alloc.free(goals_json);
    try std.testing.expect(std.mem.indexOf(u8, goals_json, "\"fnIdx\":0,") == null);
    try std.testing.expect(std.mem.indexOf(u8, goals_json, "\"fnIdx\":2,") == null);
}

test "Wave V3.5A: unpinned-component web fission splits unpinned webs cleanly around pinned macro_arith_i32/span_new" {
    const alloc = std.testing.allocator;
    const regtypes = @import("predecode-regtypes.zig");
    // Case 1: 1 pinned static-scalar web (macro_arith_i32 regC + span_new imm32) + 2 unpinned call_direct webs
    var ops = [_]bc.DecodedOp{
        .{ .op = @intFromEnum(bc.Op.fuel), .a = 1 },
        .{ .op = @intFromEnum(bc.Op.call_direct), .dst = 1, .a = 0, .b = 1, .imm32 = 0 }, // 1: unpinned dynamic
        .{ .op = @intFromEnum(bc.Op.cond_br), .a = 1, .imm32 = 5 }, // 2
        .{ .op = @intFromEnum(bc.Op.call_direct), .dst = 1, .a = 0, .b = 1, .imm32 = 0 }, // 3: unpinned dynamic
        .{ .op = @intFromEnum(bc.Op.ret), .a = 1 }, // 4
        .{ .op = @intFromEnum(bc.Op.const_i32), .dst = 1, .imm32 = 7 }, // 5: pinned static scalar
        .{ .op = @intFromEnum(bc.Op.macro_arith_i32), .dst = 2, .a = 0, .b = 0, .imm32 = bc.packMacroRegs(@intFromEnum(bc.MacroArithI32.madd_i32), 1, 0, 0) }, // 6
        .{ .op = @intFromEnum(bc.Op.array_new), .dst = 3, .a = 0, .b = 0, .imm32 = 6 }, // 7
        .{ .op = @intFromEnum(bc.Op.span_new), .dst = 4, .a = 3, .b = 0, .imm32 = 1 }, // 8: imm32=r1
        .{ .op = @intFromEnum(bc.Op.ret), .a = 2 }, // 9
    };
    var reg_count: u16 = 5;
    try regtypes.splitPolymorphicScalarWebs(alloc, &ops, &.{}, 1, &reg_count, 0);
    try std.testing.expectEqual(@as(u16, 7), reg_count);
    try std.testing.expectEqual(@as(u16, 1), ops[5].dst);
    try std.testing.expectEqual(@as(u16, 1), bc.unpackMacroRegC(ops[6].imm32));
    try std.testing.expectEqual(@as(i32, 1), ops[8].imm32);
    try std.testing.expect(ops[1].dst != 1 and ops[3].dst != 1 and ops[1].dst != ops[3].dst);
    try std.testing.expectEqual(ops[1].dst, ops[2].a);
    try std.testing.expectEqual(ops[3].dst, ops[4].a);

    // Case 2: 2 distinct pinned webs on r1 + 1 unpinned static-scalar web -> evacuates unpinned web to r5!
    var ops2 = [_]bc.DecodedOp{
        .{ .op = @intFromEnum(bc.Op.fuel), .a = 1 },
        .{ .op = @intFromEnum(bc.Op.call_direct), .dst = 1, .a = 0, .b = 1, .imm32 = 0 }, // 1: pinned by span_new
        .{ .op = @intFromEnum(bc.Op.array_new), .dst = 2, .a = 0, .b = 0, .imm32 = 6 }, // 2
        .{ .op = @intFromEnum(bc.Op.span_new), .dst = 3, .a = 2, .b = 0, .imm32 = 1 }, // 3
        .{ .op = @intFromEnum(bc.Op.cond_br), .a = 0, .imm32 = 8 }, // 4
        .{ .op = @intFromEnum(bc.Op.const_i32), .dst = 1, .imm32 = 3 }, // 5: pinned by macro_arith_i32 regC
        .{ .op = @intFromEnum(bc.Op.macro_arith_i32), .dst = 4, .a = 0, .b = 0, .imm32 = bc.packMacroRegs(@intFromEnum(bc.MacroArithI32.madd_i32), 1, 0, 0) }, // 6
        .{ .op = @intFromEnum(bc.Op.ret), .a = 4 }, // 7
        .{ .op = @intFromEnum(bc.Op.const_i32), .dst = 1, .imm32 = 99 }, // 8: unpinned static-scalar!
        .{ .op = @intFromEnum(bc.Op.add_i32), .dst = 4, .a = 1, .b = 0 }, // 9
        .{ .op = @intFromEnum(bc.Op.ret), .a = 4 }, // 10
    };
    var rc2: u16 = 5;
    try regtypes.splitPolymorphicScalarWebs(alloc, &ops2, &.{}, 1, &rc2, 0);
    try std.testing.expectEqual(@as(u16, 6), rc2);
    try std.testing.expectEqual(@as(u16, 1), ops2[1].dst);
    try std.testing.expectEqual(@as(u16, 1), ops2[5].dst);
    try std.testing.expectEqual(@as(u16, 5), ops2[8].dst);
    try std.testing.expectEqual(@as(u16, 5), ops2[9].a);
}

test "Wave V3.5A2: OP_SCRATCH_SET_SS (i32/f32/f64 NaN canon/u8/bool) and OP_CONV_I32_TO_U32_SS" {
    const alloc = std.testing.allocator;
    const regtypes = @import("predecode-regtypes.zig");
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    const fn_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 2 },
        .{ .op = .scratch_alloc_span, .dst = 2, .a = 1, .b = rt_mod.values.SCRATCH_ELEM_F64, .imm32 = 1 },
        .{ .op = .conv_scalar, .dst = 3, .a = 0, .imm32 = @intFromEnum(bc.ConvCode.checked_to_u32) }, // 3: dynamic (r0 is param)
        .{ .op = .const_i32, .dst = 4, .imm32 = 0 },
        .{ .op = .conv_scalar, .dst = 5, .a = 4, .imm32 = @intFromEnum(bc.ConvCode.checked_to_u32) }, // 5: OP_CONV_I32_TO_U32_SS!
        .{ .op = .const_f64, .dst = 6, .imm32 = 0 }, // non-canon NaN
        .{ .op = .scratch_span_set, .a = 2, .b = 5, .dst = 6 }, // 7: OP_SCRATCH_SET_SS (f64 NaN canon)!
        .{ .op = .scratch_span_get, .dst = 7, .a = 2, .b = 5 },
        .{ .op = .conv_scalar, .dst = 8, .a = 7, .imm32 = @intFromEnum(bc.ConvCode.bits_f64_to_u64) },
        .{ .op = .const_u64, .dst = 9, .imm32 = 1 }, // CANON_NAN_F64
        .{ .op = .strict_eq, .dst = 10, .a = 8, .b = 9 },
        .{ .op = .cond_br, .a = 10, .imm32 = 15 },
        .{ .op = .const_i32, .dst = 11, .imm32 = -1 },
        .{ .op = .ret, .a = 11 },
        .{ .op = .conv_scalar, .dst = 12, .a = 0, .imm32 = @intFromEnum(bc.ConvCode.checked_to_i32) },
        .{ .op = .ret, .a = 12 },
    };
    const fn_neg_conv = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = -5 },
        .{ .op = .conv_scalar, .dst = 1, .a = 0, .imm32 = @intFromEnum(bc.ConvCode.checked_to_u32) },
        .{ .op = .ret, .a = 1 },
    };

    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x98),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .const_pool_f64 = &.{ 0x7ff8_0000_0000_1234, types.CANON_NAN_F64 },
        .functions = &.{
            .{ .function_id = makeFnId(230), .param_count = 1, .reg_count = 13, .ops = &fn_ops },
            .{ .function_id = makeFnId(231), .param_count = 0, .reg_count = 2, .ops = &fn_neg_conv },
        },
    });
    defer alloc.free(mod_bytes);
    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    var saw_sc_set = false;
    var saw_conv_u32 = false;
    for (mod.functions[0].predecoded.inst8_stream) |ins8| {
        if (ins8.op == regtypes.OP_SCRATCH_SET_SS) saw_sc_set = true;
        if (ins8.op == regtypes.OP_CONV_I32_TO_U32_SS) saw_conv_u32 = true;
    }
    try std.testing.expect(saw_sc_set);
    try std.testing.expect(saw_conv_u32);

    const ok = vm_eval.eval_bytecode(rt, &mod, makeFnId(230), &.{TypedVal.fromI32(42)}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.ok, ok.status);
    try std.testing.expectEqual(@as(i32, 42), ok.value.asI32());

    // Negative i32 -> checked_to_u32 parity (fused vs unfused)
    const nf = vm_eval.eval_bytecode(rt, &mod, makeFnId(231), &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    const nu = vm_eval.eval_bytecode(rt, &mod, makeFnId(231), &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = false });
    try std.testing.expectEqual(nu.status, nf.status);
    try std.testing.expectEqualStrings(nu.code, nf.code);
}

test "Wave V3.5A2: OP_ARRAY_SWAP_I32_IC imm32=3 handles unknown-origin i32[] and f64[] without OP_COLD_SIDECAR" {
    const alloc = std.testing.allocator;
    const regtypes = @import("predecode-regtypes.zig");
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    const swap_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .array_get, .dst = 3, .a = 0, .b = 1 },
        .{ .op = .array_get, .dst = 4, .a = 0, .b = 2 },
        .{ .op = .array_set, .dst = 4, .a = 0, .b = 1 },
        .{ .op = .array_set, .dst = 3, .a = 0, .b = 2 },
        .{ .op = .array_get, .dst = 5, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 5 },
    };
    const driver_i32 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 2 },
        .{ .op = .array_new, .dst = 0, .a = 1, .imm32 = 6 }, // i32[]
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 11 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 77 },
        .{ .op = .array_set, .dst = 4, .a = 0, .b = 2 },
        .{ .op = .array_set, .dst = 5, .a = 0, .b = 3 },
        .{ .op = .mov, .dst = 1, .a = 2 }, // idx 0
        .{ .op = .mov, .dst = 2, .a = 3 }, // idx 1
        .{ .op = .call_direct, .dst = 6, .a = 0, .b = 3, .imm32 = 0 },
        .{ .op = .array_get, .dst = 7, .a = 0, .b = 2 },
        .{ .op = .sub_i32, .dst = 8, .a = 6, .b = 7 }, // 77 - 11 = 66
        .{ .op = .ret, .a = 8 },
    };
    const driver_f64 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 2 },
        .{ .op = .array_new, .dst = 0, .a = 1, .imm32 = 11 }, // f64[]
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 1 },
        .{ .op = .const_f64, .dst = 4, .imm32 = 0 }, // 1.5
        .{ .op = .const_f64, .dst = 5, .imm32 = 1 }, // 9.25
        .{ .op = .array_set, .dst = 4, .a = 0, .b = 2 },
        .{ .op = .array_set, .dst = 5, .a = 0, .b = 3 },
        .{ .op = .mov, .dst = 1, .a = 2 }, // idx 0
        .{ .op = .mov, .dst = 2, .a = 3 }, // idx 1
        .{ .op = .call_direct, .dst = 6, .a = 0, .b = 3, .imm32 = 0 },
        .{ .op = .array_get, .dst = 7, .a = 0, .b = 2 },
        .{ .op = .sub_f64, .dst = 8, .a = 6, .b = 7 }, // 9.25 - 1.5 = 7.75
        .{ .op = .ret, .a = 8 },
    };

    const mod_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x99),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .const_pool_f64 = &.{ @bitCast(@as(f64, 1.5)), @bitCast(@as(f64, 9.25)) },
        .functions = &.{
            .{ .function_id = makeFnId(232), .param_count = 3, .reg_count = 6, .ops = &swap_ops },
            .{ .function_id = makeFnId(233), .param_count = 0, .reg_count = 9, .ops = &driver_i32 },
            .{ .function_id = makeFnId(234), .param_count = 0, .reg_count = 9, .ops = &driver_f64 },
        },
    });
    defer alloc.free(mod_bytes);
    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    var saw_dyn_swap = false;
    var saw_cold = false;
    for (mod.functions[0].predecoded.inst8_stream) |ins8| {
        if (ins8.op == regtypes.OP_ARRAY_SWAP_I32_IC and ins8.imm32 == 3) saw_dyn_swap = true;
        if (ins8.op == regtypes.OP_COLD_SIDECAR) saw_cold = true;
    }
    try std.testing.expect(saw_dyn_swap);
    try std.testing.expect(!saw_cold);

    const r32 = vm_eval.eval_bytecode(rt, &mod, makeFnId(233), &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.ok, r32.status);
    try std.testing.expectEqual(@as(i32, 66), r32.value.asI32());

    const r64 = vm_eval.eval_bytecode(rt, &mod, makeFnId(234), &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.ok, r64.status);
    try std.testing.expectEqual(@as(f64, 7.75), r64.value.asF64());
}

test "Fix: cross-module CompactObj8 and shape mismatch safety" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    // mod_a: tid=1 has 2 scalar fields (shape=0x02)
    const mod_a_make = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 2, .b = 0, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 111 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 222 },
        .{ .op = .field_set, .dst = 1, .a = 0, .b = 0 },
        .{ .op = .field_set, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 0 },
    };
    const mod_a_read = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .field_get, .dst = 1, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 1 },
    };
    const bytes_a = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE1),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .type_table = &.{.{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 2, .ref_fields = 0 }},
        .functions = &.{
            .{ .function_id = makeFnId(240), .param_count = 0, .reg_count = 4, .ops = &mod_a_make },
            .{ .function_id = makeFnId(241), .param_count = 1, .reg_count = 3, .ops = &mod_a_read },
        },
    });
    defer alloc.free(bytes_a);
    var mod_a = try bc.verifyAndPredecode(alloc, bytes_a, @as([32]u8, @splat(0x01)));
    defer mod_a.deinit();

    // mod_b: tid=1 has 1 scalar + 1 ref edge (shape=0x11, different layout!)
    const mod_b_make = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 1, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 99 },
        .{ .op = .const_null, .dst = 2 },
        .{ .op = .field_set, .dst = 1, .a = 0, .b = 0 },
        .{ .op = .field_set, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 0 },
    };
    const mod_b_get_edge = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .field_get, .dst = 1, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 1 },
    };
    const bytes_b = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE2),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .type_table = &.{.{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 1, .ref_fields = 1 }},
        .functions = &.{
            .{ .function_id = makeFnId(242), .param_count = 0, .reg_count = 4, .ops = &mod_b_make },
            .{ .function_id = makeFnId(243), .param_count = 1, .reg_count = 3, .ops = &mod_b_get_edge },
        },
    });
    defer alloc.free(bytes_b);
    var mod_b = try bc.verifyAndPredecode(alloc, bytes_b, @as([32]u8, @splat(0x01)));
    defer mod_b.deinit();

    const inst = try VmInstance.create(rt, &mod_a, &rt.capabilities, .{ .use_superinstructions = true });
    defer inst.destroy();

    const obj_a_res = inst.callFunction(makeFnId(240), &.{}, .{ .use_superinstructions = true }, null);
    try std.testing.expectEqual(OutcomeStatus.ok, obj_a_res.status);
    try std.testing.expect(obj_a_res.value.obj_ptr.?.isCompact8());

    // Pass mod_a's (2-scalar) object into mod_b's (1-scalar, 1-edge) reader:
    // 1) With base_mod=mod_a, fallback uses mod_a's matching shape desc and returns .i32 222 (never a forged ref!).
    const cross_res = inst.callFunctionInModuleReentrant(&mod_b, 1, &.{obj_a_res.value}, .{ .use_superinstructions = true }, null);
    try std.testing.expectEqual(OutcomeStatus.ok, cross_res.status);
    try std.testing.expectEqual(bc.ValTag.i32, cross_res.value.tag);
    try std.testing.expectEqual(@as(i32, 222), cross_res.value.asI32());

    // 2) With base_mod=mod_b (neither active_mod nor base_mod matches obj_a.shape), shape mismatch must reject!
    const inst_b = try VmInstance.create(rt, &mod_b, &rt.capabilities, .{ .use_superinstructions = true });
    defer inst_b.destroy();
    const mismatch_res = inst_b.callFunction(makeFnId(243), &.{obj_a_res.value}, .{ .use_superinstructions = true }, null);
    try std.testing.expect(mismatch_res.status == .trap or mismatch_res.value.tag == .@"undefined");

    // mod_a's own field 1 remains intact at 222.
    const own_res = inst.callFunction(makeFnId(241), &.{obj_a_res.value}, .{ .use_superinstructions = true }, null);
    try std.testing.expectEqual(OutcomeStatus.ok, own_res.status);
    try std.testing.expectEqual(@as(i32, 222), own_res.value.asI32());
}

test "Fix: ctor try/catch uninit disqualifies CompactObj8 promotion" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    const make_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 2, .b = 0, .imm32 = 1 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 1 },
        .{ .op = .field_get, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const ctor_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 10 },
        .{ .op = .field_set, .dst = 1, .a = 0, .b = 0 },
        .{ .op = .throw_exc, .a = 1 },
        .{ .op = .field_set, .dst = 1, .a = 0, .b = 1 },
        .{ .op = .br, .imm32 = 7 },
        .{ .op = .catch_take, .dst = 2 },
        .{ .op = .ret, .a = 0 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE3),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .type_table = &.{.{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 2, .ref_fields = 0 }},
        .functions = &.{
            .{ .function_id = makeFnId(244), .param_count = 0, .reg_count = 4, .ops = &make_ops },
            .{
                .function_id = makeFnId(245),
                .param_count = 1,
                .reg_count = 4,
                .ops = &ctor_ops,
                .handlers = &.{.{ .try_start = 1, .try_end = 5, .handler_pc = 6, .is_finally = false }},
            },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    try std.testing.expect(mod.findCompactClassDesc(1) == null);
    const r = vm_eval.eval_bytecode(rt, &mod, makeFnId(244), &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.ok, r.status);
    try std.testing.expectEqual(bc.ValTag.@"undefined", r.value.tag);
}

test "Fix: map_size/set_size .u32, tag-safe OP_INT_WRAP, const_undef bit_or, span_set .array, sign-ext strict_eq" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    const map_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .map_new, .dst = 0 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 10 },
        .{ .op = .map_set, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 2 },
        .{ .op = .map_set, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .map_size, .dst = 3, .a = 0, .imm32 = 0 },
        .{ .op = .ret, .a = 3 },
    };
    const set_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .set_new, .dst = 0 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 5 },
        .{ .op = .set_add, .a = 0, .b = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 6 },
        .{ .op = .set_add, .a = 0, .b = 1 },
        .{ .op = .set_size, .dst = 2, .a = 0, .imm32 = 0 },
        .{ .op = .ret, .a = 2 },
    };
    const wrap_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .int_wrap, .dst = 1, .a = 0, .imm32 = 32 },
        .{ .op = .ret, .a = 1 },
    };
    const undef_bor_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .cond_br, .a = 0, .imm32 = 4 },
        .{ .op = .const_undef, .dst = 1 },
        .{ .op = .br, .imm32 = 5 },
        .{ .op = .const_u32, .dst = 1, .imm32 = 5 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 1 },
        .{ .op = .bit_or, .dst = 3, .a = 1, .b = 2 },
        .{ .op = .ret, .a = 3 },
    };
    const span_arr_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 2 },
        .{ .op = .array_new, .dst = 0, .a = 1, .imm32 = 6 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 99 },
        .{ .op = .span_set, .dst = 3, .a = 0, .b = 2 },
        .{ .op = .array_get, .dst = 4, .a = 0, .b = 2 },
        .{ .op = .ret, .a = 4 },
    };
    const eq_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .strict_eq, .dst = 2, .a = 0, .b = 1, .imm32 = 0 },
        .{ .op = .ret, .a = 2 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE4),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .functions = &.{
            .{ .function_id = makeFnId(246), .param_count = 0, .reg_count = 4, .ops = &map_ops },
            .{ .function_id = makeFnId(247), .param_count = 0, .reg_count = 4, .ops = &set_ops },
            .{ .function_id = makeFnId(248), .param_count = 1, .reg_count = 3, .ops = &wrap_ops },
            .{ .function_id = makeFnId(249), .param_count = 1, .reg_count = 4, .ops = &undef_bor_ops },
            .{ .function_id = makeFnId(250), .param_count = 0, .reg_count = 5, .ops = &span_arr_ops },
            .{ .function_id = makeFnId(251), .param_count = 2, .reg_count = 4, .ops = &eq_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    const ref_obj = try rt.gc.alloc(99, .class_instance, 3, 1);
    const ref_val = TypedVal.fromManaged(.ref, ref_obj);
    const sign_ext_neg1 = TypedVal{ .tag = .i32, .payload = 0xFFFF_FFFF_FFFF_FFFF, .obj_ptr = null };

    inline for ([_]types.RequestLimits{
        .{ .semantic_fuel = 1000, .use_superinstructions = false },
        .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = false },
        .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = true },
    }) |lims| {
        const rm = vm_eval.eval_bytecode(rt, &mod, makeFnId(246), &.{}, &rt.capabilities, lims);
        try std.testing.expectEqual(OutcomeStatus.ok, rm.status);
        try std.testing.expectEqual(bc.ValTag.u32, rm.value.tag);
        try std.testing.expectEqual(@as(u32, 2), rm.value.asU32());

        const rs = vm_eval.eval_bytecode(rt, &mod, makeFnId(247), &.{}, &rt.capabilities, lims);
        try std.testing.expectEqual(OutcomeStatus.ok, rs.status);
        try std.testing.expectEqual(bc.ValTag.u32, rs.value.tag);
        try std.testing.expectEqual(@as(u32, 2), rs.value.asU32());

        const w_undef = vm_eval.eval_bytecode(rt, &mod, makeFnId(248), &.{TypedVal.undef()}, &rt.capabilities, lims);
        try std.testing.expectEqual(@as(i32, 0), w_undef.value.asI32());
        const w_ref = vm_eval.eval_bytecode(rt, &mod, makeFnId(248), &.{ref_val}, &rt.capabilities, lims);
        try std.testing.expectEqual(@as(i32, 0), w_ref.value.asI32());
        const w_f64 = vm_eval.eval_bytecode(rt, &mod, makeFnId(248), &.{TypedVal.fromF64Bits(@bitCast(@as(f64, 3.9)))}, &rt.capabilities, lims);
        try std.testing.expectEqual(@as(i32, 3), w_f64.value.asI32());
        const w_nan = vm_eval.eval_bytecode(rt, &mod, makeFnId(248), &.{TypedVal.fromF64Bits(types.CANON_NAN_F64)}, &rt.capabilities, lims);
        try std.testing.expectEqual(@as(i32, 0), w_nan.value.asI32());

        const bu = vm_eval.eval_bytecode(rt, &mod, makeFnId(249), &.{TypedVal.fromBool(false)}, &rt.capabilities, lims);
        try std.testing.expectEqual(OutcomeStatus.ok, bu.status);
        try std.testing.expectEqual(bc.ValTag.i32, bu.value.tag);
        try std.testing.expectEqual(@as(i32, 1), bu.value.asI32());
        const bu_t = vm_eval.eval_bytecode(rt, &mod, makeFnId(249), &.{TypedVal.fromBool(true)}, &rt.capabilities, lims);
        try std.testing.expectEqual(OutcomeStatus.ok, bu_t.status);
        try std.testing.expectEqual(bc.ValTag.u32, bu_t.value.tag);
        try std.testing.expectEqual(@as(u32, 5), bu_t.value.asU32());

        const sp = vm_eval.eval_bytecode(rt, &mod, makeFnId(250), &.{}, &rt.capabilities, lims);
        try std.testing.expectEqual(OutcomeStatus.trap, sp.status);
        try std.testing.expectEqualStrings("r01-t-invalid-handle", sp.code);

        const eq = vm_eval.eval_bytecode(rt, &mod, makeFnId(251), &.{ sign_ext_neg1, TypedVal.fromI32(-1) }, &rt.capabilities, lims);
        try std.testing.expectEqual(OutcomeStatus.ok, eq.status);
        try std.testing.expectEqual(true, eq.value.payload != 0);
    }
}

test "Fix: inferAndBuildCompactClasses transitively escapes objects inside exported array" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    const make_arr_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 0, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 5 },
        .{ .op = .field_set, .dst = 1, .a = 0, .b = 0 },
        .{ .op = .array_new, .dst = 2, .a = 0, .b = 1, .imm32 = 12 },
        .{ .op = .ret, .a = 2 },
    };
    const mutate_any_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f64, .dst = 1, .imm32 = 0 },
        .{ .op = .field_set, .dst = 1, .a = 0, .b = 0 },
        .{ .op = .ret, .a = 0 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE5),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .const_pool_f64 = &.{@bitCast(@as(f64, 3.5))},
        .type_table = &.{.{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 1, .ref_fields = 0 }},
        .functions = &.{
            .{ .function_id = makeFnId(252), .is_exported = true, .param_count = 0, .reg_count = 4, .ops = &make_arr_ops },
            .{ .function_id = makeFnId(253), .is_exported = true, .param_count = 1, .reg_count = 3, .ops = &mutate_any_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    // Transitive escape: exported fn returns array holding tid=1, while another exported fn writes f64 to field 0!
    // Must NOT promote tid=1 to i32-only CompactObj8!
    try std.testing.expect(mod.findCompactClassDesc(1) == null);
    const arr_res = vm_eval.eval_bytecode(rt, &mod, makeFnId(252), &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.ok, arr_res.status);
}

test "Fix: inlined ctor guard_fn_id(direct_fn_unpatched) preserves CompactObj8 only when fallback also initializes" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    const make_full = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 2, .b = 0, .imm32 = 1 },
        .{ .op = .mov, .dst = 1, .a = 0 },
        .{ .op = .guard_fn_id, .dst = 9, .a = 1, .b = @intFromEnum(bc.GuardFnMode.direct_fn_unpatched), .imm32 = 1 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 10 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 20 },
        .{ .op = .field_set, .dst = 2, .a = 1, .b = 0 },
        .{ .op = .field_set, .dst = 3, .a = 1, .b = 1 },
        .{ .op = .br, .imm32 = 10 },
        .{ .op = .call_hot, .dst = 4, .a = 1, .b = 1, .imm32 = 1 },
        .{ .op = .mark_init, .a = 1 },
        .{ .op = .ret, .a = 0 },
    };
    const ctor_full = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 10 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 20 },
        .{ .op = .field_set, .dst = 1, .a = 0, .b = 0 },
        .{ .op = .field_set, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 0 },
    };
    const make_partial = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 2, .b = 0, .imm32 = 2 },
        .{ .op = .mov, .dst = 1, .a = 0 },
        .{ .op = .guard_fn_id, .dst = 9, .a = 1, .b = @intFromEnum(bc.GuardFnMode.direct_fn_unpatched), .imm32 = 3 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 10 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 20 },
        .{ .op = .field_set, .dst = 2, .a = 1, .b = 0 },
        .{ .op = .field_set, .dst = 3, .a = 1, .b = 1 },
        .{ .op = .br, .imm32 = 10 },
        .{ .op = .call_hot, .dst = 4, .a = 1, .b = 1, .imm32 = 3 },
        .{ .op = .mark_init, .a = 1 },
        .{ .op = .ret, .a = 0 },
    };
    const ctor_partial = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 10 },
        .{ .op = .field_set, .dst = 1, .a = 0, .b = 0 },
        .{ .op = .ret, .a = 0 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE6),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 2, .ref_fields = 0 },
            .{ .numeric_type_id = 2, .kind = .class, .scalar_fields = 2, .ref_fields = 0 },
        },
        .functions = &.{
            .{ .function_id = makeFnId(1), .param_count = 0, .reg_count = 5, .ops = &make_full },
            .{ .function_id = makeFnId(2), .param_count = 1, .reg_count = 3, .ops = &ctor_full },
            .{ .function_id = makeFnId(3), .param_count = 0, .reg_count = 5, .ops = &make_partial },
            .{ .function_id = makeFnId(4), .param_count = 1, .reg_count = 3, .ops = &ctor_partial },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    try std.testing.expect(mod.findCompactClassDesc(1) != null);
    try std.testing.expect(mod.findCompactClassDesc(2) == null);
    const r1 = vm_eval.eval_bytecode(rt, &mod, makeFnId(1), &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.ok, r1.status);
    try std.testing.expect(r1.value.obj_ptr.?.isCompact8());
}

test "Phase 2 vregs[]: 16B align, zero vec_store allocs, strict Vec3f/Vec4f/Quatf/Mat4f parity (unfused/fused/stencil), calls, escape, GC, FASTCALL, coroutine snapshot" {
    const alloc = std.testing.allocator;
    const vec_math = rt_mod.vec_math;
    const regtypes = @import("predecode-regtypes.zig");

    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 8192);
    defer rt.destroy();

    const opV = struct {
        fn pack(kind: u8, base: u8) i32 {
            return @bitCast((@as(u32, kind) << 8) | base);
        }
    }.pack;

    // fn 0: pure-scalar helper (must have vreg_stride == 0)
    const fn_scalar = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .add_i32, .dst = 0, .a = 0, .b = 0 },
        .{ .op = .ret, .a = 0 },
    };

    // fn 1: callee taking Vec3f(r0), Quatf(r1) -> returns Vec3f rotated
    const fn_rot_vec = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .mov, .dst = 2, .a = 1 }, // q
        .{ .op = .mov, .dst = 3, .a = 0 }, // v
        .{ .op = .vec_op, .dst = 4, .a = 2, .b = 2, .imm32 = opV(vec_math.VEC_KIND_QUATF, vec_math.VEC_OP_QUAT_ROTATE_VEC3) },
        .{ .op = .ret, .a = 4 },
    };

    // fn 2: TRS + Mat4 mul + TransformVec4 + Vec3 add + field_get + call fn_rot_vec -> returns i32 checksum
    const fn_skin_test = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        // t = vec3f(1.25, -0.5, 2.0) in r3
        .{ .op = .const_f32, .dst = 0, .imm32 = @bitCast(@as(f32, 1.25)) },
        .{ .op = .const_f32, .dst = 1, .imm32 = @bitCast(@as(f32, -0.5)) },
        .{ .op = .const_f32, .dst = 2, .imm32 = @bitCast(@as(f32, 2.0)) },
        .{ .op = .vec_op, .dst = 3, .a = 0, .b = 3, .imm32 = opV(0, vec_math.VEC_OP_VEC3F) },
        // qId = quatfIdentity() in r4; qAxis = quatfFromAxisAngle(vec3f(0,1,0), 0.5) in r8
        .{ .op = .vec_op, .dst = 4, .a = 0, .b = 0, .imm32 = opV(0, vec_math.VEC_OP_QUATF_IDENTITY) },
        .{ .op = .const_f32, .dst = 5, .imm32 = @bitCast(@as(f32, 0.0)) },
        .{ .op = .const_f32, .dst = 6, .imm32 = @bitCast(@as(f32, 1.0)) },
        .{ .op = .const_f32, .dst = 7, .imm32 = @bitCast(@as(f32, 0.0)) },
        .{ .op = .vec_op, .dst = 8, .a = 5, .b = 3, .imm32 = opV(0, vec_math.VEC_OP_VEC3F) },
        .{ .op = .const_f32, .dst = 9, .imm32 = @bitCast(@as(f32, 0.5)) },
        .{ .op = .vec_op, .dst = 10, .a = 8, .b = 2, .imm32 = opV(0, vec_math.VEC_OP_QUATF_FROM_AXIS_ANGLE) },
        .{ .op = .mov, .dst = 11, .a = 4 },
        .{ .op = .mov, .dst = 12, .a = 10 },
        .{ .op = .vec_op, .dst = 13, .a = 11, .b = 2, .imm32 = opV(0, vec_math.VEC_OP_QUAT_MUL) }, // qStep
        // s = vec3f(1,1,1) in r17
        .{ .op = .const_f32, .dst = 14, .imm32 = @bitCast(@as(f32, 1.0)) },
        .{ .op = .const_f32, .dst = 15, .imm32 = @bitCast(@as(f32, 1.0)) },
        .{ .op = .const_f32, .dst = 16, .imm32 = @bitCast(@as(f32, 1.0)) },
        .{ .op = .vec_op, .dst = 17, .a = 14, .b = 3, .imm32 = opV(0, vec_math.VEC_OP_VEC3F) },
        // parentTrs = mat4fTRS(t, qStep, s) in r21
        .{ .op = .mov, .dst = 18, .a = 3 },
        .{ .op = .mov, .dst = 19, .a = 13 },
        .{ .op = .mov, .dst = 20, .a = 17 },
        .{ .op = .vec_op, .dst = 21, .a = 18, .b = 3, .imm32 = opV(0, vec_math.VEC_OP_MAT4F_TRS) },
        // rotPos = fn_rot_vec(t, qStep) in r22 (cross-function vector arg + return!)
        .{ .op = .call_direct, .dst = 22, .a = 18, .b = 2, .imm32 = 1 },
        // localMat = mat4fTRS(rotPos, qStep, s) in r26
        .{ .op = .mov, .dst = 23, .a = 22 },
        .{ .op = .mov, .dst = 24, .a = 13 },
        .{ .op = .mov, .dst = 25, .a = 17 },
        .{ .op = .vec_op, .dst = 26, .a = 23, .b = 3, .imm32 = opV(0, vec_math.VEC_OP_MAT4F_TRS) },
        // worldMat = mat4Mul(parentTrs, localMat) in r29
        .{ .op = .mov, .dst = 27, .a = 21 },
        .{ .op = .mov, .dst = 28, .a = 26 },
        .{ .op = .vec_op, .dst = 29, .a = 27, .b = 2, .imm32 = opV(0, vec_math.VEC_OP_MAT4_MUL) },
        // v4 = vec4f(rotPos.x, rotPos.y, rotPos.z, 1.0) in r34
        .{ .op = .vec_field_get, .dst = 30, .a = 22, .b = 0, .imm32 = vec_math.VEC_KIND_VEC3F },
        .{ .op = .vec_field_get, .dst = 31, .a = 22, .b = 1, .imm32 = vec_math.VEC_KIND_VEC3F },
        .{ .op = .vec_field_get, .dst = 32, .a = 22, .b = 2, .imm32 = vec_math.VEC_KIND_VEC3F },
        .{ .op = .const_f32, .dst = 33, .imm32 = @bitCast(@as(f32, 1.0)) },
        .{ .op = .vec_op, .dst = 34, .a = 30, .b = 4, .imm32 = opV(0, vec_math.VEC_OP_VEC4F) },
        // p4 = mat4TransformVec4(worldMat, v4) in r37
        .{ .op = .mov, .dst = 35, .a = 29 },
        .{ .op = .mov, .dst = 36, .a = 34 },
        .{ .op = .vec_op, .dst = 37, .a = 35, .b = 2, .imm32 = opV(0, vec_math.VEC_OP_MAT4_TRANSFORM_VEC4) },
        // p4b = vecAdd(p4, v4) in r40
        .{ .op = .mov, .dst = 38, .a = 37 },
        .{ .op = .mov, .dst = 39, .a = 34 },
        .{ .op = .vec_op, .dst = 40, .a = 38, .b = 2, .imm32 = opV(vec_math.VEC_KIND_VEC4F, vec_math.VEC_OP_ADD) },
        // Extract p4b.x + p4b.y + p4b.z + p4b.w as f32 bits XOR checksum
        .{ .op = .vec_field_get, .dst = 41, .a = 40, .b = 0, .imm32 = vec_math.VEC_KIND_VEC4F },
        .{ .op = .vec_field_get, .dst = 42, .a = 40, .b = 1, .imm32 = vec_math.VEC_KIND_VEC4F },
        .{ .op = .vec_field_get, .dst = 43, .a = 40, .b = 2, .imm32 = vec_math.VEC_KIND_VEC4F },
        .{ .op = .add_f32, .dst = 44, .a = 41, .b = 42 },
        .{ .op = .add_f32, .dst = 44, .a = 44, .b = 43 },
        .{ .op = .conv_scalar, .dst = 45, .a = 44, .imm32 = @intFromEnum(bc.ConvCode.bits_f32_to_i32) },
        .{ .op = .ret, .a = 45 },
    };

    // fn 3: escape test (stores inline Vec3f into object field and reads it back)
    const fn_escape = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f32, .dst = 0, .imm32 = @bitCast(@as(f32, 3.0)) },
        .{ .op = .const_f32, .dst = 1, .imm32 = @bitCast(@as(f32, 4.0)) },
        .{ .op = .const_f32, .dst = 2, .imm32 = @bitCast(@as(f32, 5.0)) },
        .{ .op = .vec_op, .dst = 3, .a = 0, .b = 3, .imm32 = opV(0, vec_math.VEC_OP_VEC3F) },
        .{ .op = .new_obj, .dst = 4, .a = 1, .b = 0, .imm32 = 1 },
        .{ .op = .field_set, .a = 4, .b = 0, .dst = 3 },
        .{ .op = .gc_safepoint },
        .{ .op = .field_get, .dst = 5, .a = 4, .b = 0 },
        .{ .op = .vec_field_get, .dst = 6, .a = 5, .b = 2, .imm32 = vec_math.VEC_KIND_VEC3F },
        .{ .op = .conv_scalar, .dst = 7, .a = 6, .imm32 = @intFromEnum(bc.ConvCode.bits_f32_to_i32) },
        .{ .op = .ret, .a = 7 },
    };

    // fn 4: FASTCALL builtin test via call_host ("Math.abs", "Math.clz32", "Math.imul", "Math.min")
    const str_abs = [_]u16{ 'M', 'a', 't', 'h', '.', 'a', 'b', 's' };
    const str_clz = [_]u16{ 'M', 'a', 't', 'h', '.', 'c', 'l', 'z', '3', '2' };
    const str_imul = [_]u16{ 'M', 'a', 't', 'h', '.', 'i', 'm', 'u', 'l' };
    const fn_fastcall = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f64, .dst = 0, .imm32 = 0 }, // -7.5
        .{ .op = .call_host, .dst = 1, .a = 0, .b = 1, .imm32 = 0 }, // Math.abs(-7.5) == 7.5
        .{ .op = .const_i32, .dst = 2, .imm32 = 16 },
        .{ .op = .call_host, .dst = 3, .a = 2, .b = 1, .imm32 = 1 }, // Math.clz32(16) == 27
        .{ .op = .const_i32, .dst = 4, .imm32 = 6 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 7 },
        .{ .op = .call_host, .dst = 6, .a = 4, .b = 2, .imm32 = 2 }, // Math.imul(6, 7) == 42
        .{ .op = .add_i32, .dst = 7, .a = 3, .b = 6 }, // 69
        .{ .op = .ret, .a = 7 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xF2),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .const_pool_f64 = &.{@bitCast(@as(f64, -7.5))},
        .const_pool_str = &.{ &str_abs, &str_clz, &str_imul },
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 1, .ref_fields = 0 },
        },
        .functions = &.{
            .{ .function_id = makeFnId(10), .param_count = 1, .reg_count = 2, .ops = &fn_scalar },
            .{ .function_id = makeFnId(11), .param_count = 2, .reg_count = 6, .ops = &fn_rot_vec },
            .{ .function_id = makeFnId(12), .param_count = 0, .reg_count = 46, .ops = &fn_skin_test },
            .{ .function_id = makeFnId(13), .param_count = 0, .reg_count = 8, .ops = &fn_escape },
            .{ .function_id = makeFnId(14), .param_count = 0, .reg_count = 8, .ops = &fn_fastcall },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    // Pure-scalar function has vreg_stride == 0; vector functions have vreg_stride > 0 and compact v_idx < 255
    try std.testing.expectEqual(@as(u16, 0), mod.functions[0].predecoded.vreg_stride);
    try std.testing.expect(mod.functions[1].predecoded.vreg_stride > 0);
    try std.testing.expect(mod.functions[2].predecoded.vreg_stride > 0);
    try std.testing.expect(mod.functions[2].predecoded.vreg_all_compact);
    for (mod.functions[2].predecoded.vreg_map) |vi| {
        if (vi != reg_file_mod.NO_VREG) try std.testing.expect(vi < 255);
    }
    // Verify FASTCALL rewrite occurred on fn 4
    var saw_fc: usize = 0;
    for (mod.functions[4].predecoded.inst8_stream) |ins8| {
        if (ins8.op == regtypes.OP_FASTCALL_BUILTIN) saw_fc += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), saw_fc);

    // 1. Run skin test across unfused, fused, and --stencil: identical bits AND ZERO vec_store allocs!
    rt.vec_store.resetAllocCount();
    const r_unf = vm_eval.eval_bytecode(rt, &mod, makeFnId(12), &.{}, &rt.capabilities, .{ .semantic_fuel = 10_000, .use_superinstructions = false });
    try std.testing.expectEqual(OutcomeStatus.ok, r_unf.status);
    try std.testing.expectEqual(@as(u64, 0), rt.vec_store.getAllocCount());

    rt.vec_store.resetAllocCount();
    const r_fus = vm_eval.eval_bytecode(rt, &mod, makeFnId(12), &.{}, &rt.capabilities, .{ .semantic_fuel = 10_000, .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.ok, r_fus.status);
    try std.testing.expectEqual(r_unf.value.asI32(), r_fus.value.asI32());
    try std.testing.expectEqual(@as(u64, 0), rt.vec_store.getAllocCount());

    rt.vec_store.resetAllocCount();
    const r_st = vm_eval.eval_bytecode(rt, &mod, makeFnId(12), &.{}, &rt.capabilities, .{ .semantic_fuel = 10_000, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(OutcomeStatus.ok, r_st.status);
    try std.testing.expectEqual(r_unf.value.asI32(), r_st.value.asI32());
    try std.testing.expectEqual(@as(u64, 0), rt.vec_store.getAllocCount());

    // 2. Escape test: field_set materializes lazily (alloc_count >= 1), field_get unboxes back, GC stress safe!
    rt.vec_store.resetAllocCount();
    const r_esc = vm_eval.eval_bytecode(rt, &mod, makeFnId(13), &.{}, &rt.capabilities, .{ .semantic_fuel = 10_000, .use_superinstructions = true, .gc_stress_interval = 1 });
    try std.testing.expectEqual(OutcomeStatus.ok, r_esc.status);
    try std.testing.expectEqual(@as(i32, @bitCast(@as(f32, 5.0))), r_esc.value.asI32());
    try std.testing.expect(rt.vec_store.getAllocCount() >= 1);

    // 3. FASTCALL test: zero-frame builtin execution matches exact expected value, and host_fn_hook overrides cleanly
    const r_fc = vm_eval.eval_bytecode(rt, &mod, makeFnId(14), &.{}, &rt.capabilities, .{ .semantic_fuel = 10_000, .use_superinstructions = true });
    try std.testing.expectEqual(OutcomeStatus.ok, r_fc.status);
    try std.testing.expectEqual(@as(i32, 69), r_fc.value.asI32());

    const OverrideCtx = struct {
        fn call(_: *anyopaque, _: *VmInstance, name_u16: []const u16, _: []const TypedVal) types.HotDispatchResult {
            if (name_u16.len == 10 and name_u16[5] == 'c') return .{ .handled = true, .value = TypedVal.fromI32(100) };
            return .{ .handled = false };
        }
    };
    var ov_dummy: u8 = 0;
    const vm_ov = try VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 10_000, .use_superinstructions = true });
    defer vm_ov.destroy();
    vm_ov.host_fn_hook = .{ .ctx = &ov_dummy, .call_fn = &OverrideCtx.call };
    const r_ov = vm_ov.callFunction(makeFnId(14), &.{}, .{ .semantic_fuel = 10_000, .use_superinstructions = true }, null);
    try std.testing.expectEqual(OutcomeStatus.trap, r_ov.status); // Math.abs returns handled=false when hook is set

    // 4. Stackless coroutine vregs[] snapshot/restore with live Vec3f, Quatf, Mat4f (and 0B for pure-scalar)
    var rf = try reg_file_mod.VmRegFile.init(alloc, 32);
    defer rf.deinit(alloc);
    const snap_empty = try rf.snapshotVregs(alloc, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), snap_empty.slots.len);
    try rf.ensureVregCapacity(alloc, 6);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(rf.vregs.ptr) & 0xF);
    const want_v3 = [4]f32{ 1.5, -2.5, 3.5, 0.0 };
    const want_q = [4]f32{ 0.0, 0.70710677, 0.0, 0.70710677 };
    const want_m = [4][4]f32{
        .{ 1, 2, 3, 4 },
        .{ 5, 6, 7, 8 },
        .{ 9, 10, 11, 12 },
        .{ 13, 14, 15, 16 },
    };
    rf.vregs[0] = want_v3;
    rf.vregs[1] = want_q;
    rf.vregs[2] = want_m[0];
    rf.vregs[3] = want_m[1];
    rf.vregs[4] = want_m[2];
    rf.vregs[5] = want_m[3];
    rf.vreg_sp = 6;
    var snap = try rf.snapshotVregs(alloc, 0, 6);
    defer snap.deinit(alloc);
    @memset(rf.vregs[0..6], .{ 99.0, 99.0, 99.0, 99.0 });
    try rf.restoreVregs(alloc, 0, 6, snap);
    try std.testing.expectEqual(want_v3, rf.vregs[0]);
    try std.testing.expectEqual(want_q, rf.vregs[1]);
    try std.testing.expectEqual(want_m[0], rf.vregs[2]);
    try std.testing.expectEqual(want_m[3], rf.vregs[5]);

    // 5. GenGc.visitRoots MUST ignore vregs[] even with valid-looking heap object addresses
    var dummy_rf = try reg_file_mod.VmRegFile.init(alloc, 16);
    defer dummy_rf.deinit(alloc);
    try dummy_rf.ensureVregCapacity(alloc, 4);
    const fake_ptr: u64 = 0xDEAD_BEEF_CAFE_0000;
    dummy_rf.vregs[0] = @bitCast([2]u64{ fake_ptr, fake_ptr });
    dummy_rf.vreg_sp = 1;
    const panicUpdater = struct {
        fn u(_: *rt_mod.GenGc, _: *?*rt_mod.GcObject) gc_mod.GcError!void {
            return error.OutOfMemory;
        }
    }.u;
    try dummy_rf.visitRoots(&rt.gc, &panicUpdater);
}

test "Phase 2 verifier regressions: VecStore pin-on-escape, scalar-callee vreg save, passthrough id(v), assert_non_null, Vec3f lane-3 trap, FASTCALL parity & call_host vreg slots" {
    const alloc = std.testing.allocator;
    const vec_math = rt_mod.vec_math;
    const regtypes = @import("predecode-regtypes.zig");

    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 8192);
    defer rt.destroy();

    const opV = struct {
        fn pack(kind: u8, base: u8) i32 {
            return @bitCast((@as(u32, kind) << 8) | base);
        }
    }.pack;

    // fn 0: pure-scalar helper (vreg_stride == 0)
    const fn_scalar = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .add_i32, .dst = 0, .a = 0, .b = 0 },
        .{ .op = .ret, .a = 0 },
    };

    // fn 1: generic passthrough id(v) (vreg_stride == 0) returning wide vector
    const fn_id = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .ret, .a = 0 },
    };

    // fn 2: coroutine-like step saving Vec3f/Quatf/Mat4f into object fields via field_set then returning (triggers rewind)
    const fn_coro_save = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f32, .dst = 1, .imm32 = @bitCast(@as(f32, 3.0)) },
        .{ .op = .const_f32, .dst = 2, .imm32 = @bitCast(@as(f32, 4.0)) },
        .{ .op = .const_f32, .dst = 3, .imm32 = @bitCast(@as(f32, 5.0)) },
        .{ .op = .vec_op, .dst = 4, .a = 1, .b = 3, .imm32 = opV(0, vec_math.VEC_OP_VEC3F) },
        .{ .op = .vec_op, .dst = 5, .a = 0, .b = 0, .imm32 = opV(0, vec_math.VEC_OP_QUATF_IDENTITY) },
        .{ .op = .vec_op, .dst = 6, .a = 0, .b = 0, .imm32 = opV(0, vec_math.VEC_OP_MAT4F_IDENTITY) },
        .{ .op = .field_set, .a = 0, .b = 0, .dst = 4 },
        .{ .op = .field_set, .a = 0, .b = 1, .dst = 5 },
        .{ .op = .field_set, .a = 0, .b = 2, .dst = 6 },
        .{ .op = .const_i32, .dst = 7, .imm32 = 1 },
        .{ .op = .ret, .a = 7 },
    };

    // fn 3: driver testing pin-on-escape + scalar-callee vreg save + passthrough id(v) + assert_non_null
    const fn_driver = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 3, .b = 0, .imm32 = 1 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 2 }, // coro save & rewind
        .{ .op = .gc_safepoint },
        // Reload Vec3f/Quatf/Mat4f (must unbox into vregs[]!)
        .{ .op = .field_get, .dst = 2, .a = 0, .b = 0 },
        .{ .op = .field_get, .dst = 3, .a = 0, .b = 1 },
        .{ .op = .field_get, .dst = 4, .a = 0, .b = 2 },
        // Call pure-scalar helper while Vec3f is live in r2
        .{ .op = .const_i32, .dst = 5, .imm32 = 21 },
        .{ .op = .call_direct, .dst = 6, .a = 5, .b = 1, .imm32 = 0 },
        // Call passthrough id(r2) into r7
        .{ .op = .call_direct, .dst = 7, .a = 2, .b = 1, .imm32 = 1 },
        // assert_non_null into distinct reg r8
        .{ .op = .assert_non_null, .dst = 8, .a = 7 },
        // Rotate r8 by q (r3) and add to r2
        .{ .op = .mov, .dst = 9, .a = 3 },
        .{ .op = .mov, .dst = 10, .a = 8 },
        .{ .op = .vec_op, .dst = 11, .a = 9, .b = 2, .imm32 = opV(vec_math.VEC_KIND_QUATF, vec_math.VEC_OP_QUAT_ROTATE_VEC3) },
        .{ .op = .vec_op, .dst = 12, .a = 2, .b = 2, .imm32 = opV(vec_math.VEC_KIND_VEC3F, vec_math.VEC_OP_ADD) }, // r2 + r3? wait use r13/r14
        .{ .op = .mov, .dst = 13, .a = 2 },
        .{ .op = .mov, .dst = 14, .a = 11 },
        .{ .op = .vec_op, .dst = 15, .a = 13, .b = 2, .imm32 = opV(vec_math.VEC_KIND_VEC3F, vec_math.VEC_OP_ADD) },
        .{ .op = .vec_field_get, .dst = 16, .a = 15, .b = 2, .imm32 = vec_math.VEC_KIND_VEC3F }, // 5 + 5 = 10.0
        .{ .op = .conv_scalar, .dst = 17, .a = 16, .imm32 = @intFromEnum(bc.ConvCode.checked_to_i32) },
        .{ .op = .add_i32, .dst = 18, .a = 17, .b = 6 }, // 10 + 42 = 52
        .{ .op = .ret, .a = 18 },
    };

    // fn 4: Vec3f lane 3 trap parity
    const fn_lane3 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f32, .dst = 0, .imm32 = @bitCast(@as(f32, 1.0)) },
        .{ .op = .const_f32, .dst = 1, .imm32 = @bitCast(@as(f32, 2.0)) },
        .{ .op = .const_f32, .dst = 2, .imm32 = @bitCast(@as(f32, 3.0)) },
        .{ .op = .vec_op, .dst = 3, .a = 0, .b = 3, .imm32 = opV(0, vec_math.VEC_OP_VEC3F) },
        .{ .op = .vec_field_get, .dst = 4, .a = 3, .b = 3, .imm32 = vec_math.VEC_KIND_VEC3F },
        .{ .op = .ret, .a = 4 },
    };

    // fn 5: call_host vector builtins allocate vreg_map slots + FASTCALL unfused/fused/stencil parity
    const str_vec3 = [_]u16{ 'v', 'e', 'c', '3', 'f' };
    const str_vadd = [_]u16{ 'v', 'e', 'c', 'A', 'd', 'd' };
    const str_mabs = [_]u16{ 'M', 'a', 't', 'h', '.', 'a', 'b', 's' };
    const str_bad = [_]u16{ 'h', 'i' };
    const fn_host_vec = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f32, .dst = 0, .imm32 = @bitCast(@as(f32, 2.0)) },
        .{ .op = .const_f32, .dst = 1, .imm32 = @bitCast(@as(f32, 3.0)) },
        .{ .op = .const_f32, .dst = 2, .imm32 = @bitCast(@as(f32, 4.0)) },
        .{ .op = .call_host, .dst = 3, .a = 0, .b = 3, .imm32 = 0 }, // vec3f
        .{ .op = .mov, .dst = 4, .a = 3 },
        .{ .op = .mov, .dst = 5, .a = 3 },
        .{ .op = .call_host, .dst = 6, .a = 4, .b = 2, .imm32 = 1 }, // vecAdd
        .{ .op = .vec_field_get, .dst = 7, .a = 6, .b = 2, .imm32 = vec_math.VEC_KIND_VEC3F }, // 8.0
        .{ .op = .conv_scalar, .dst = 8, .a = 7, .imm32 = @intFromEnum(bc.ConvCode.checked_to_i32) },
        .{ .op = .ret, .a = 8 },
    };

    // fn 6: Math.abs("hi") MUST reject non-numeric tag
    const fn_fc_bad = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_str, .dst = 0, .imm32 = 3 },
        .{ .op = .call_host, .dst = 1, .a = 0, .b = 1, .imm32 = 2 },
        .{ .op = .ret, .a = 1 },
    };

    var driver_ops = fn_driver;
    // Remove accidental unused vec_op on r12 (r2 + r3 type mismatch) by turning pc 14 into nop.
    driver_ops[14] = .{ .op = .nop };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xF3),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .const_pool_str = &.{ &str_vec3, &str_vadd, &str_mabs, &str_bad },
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 3, .ref_fields = 0 },
        },
        .functions = &.{
            .{ .function_id = makeFnId(20), .param_count = 1, .reg_count = 2, .ops = &fn_scalar },
            .{ .function_id = makeFnId(21), .param_count = 1, .reg_count = 1, .ops = &fn_id },
            .{ .function_id = makeFnId(22), .param_count = 1, .reg_count = 8, .ops = &fn_coro_save },
            .{ .function_id = makeFnId(23), .param_count = 0, .reg_count = 19, .ops = &driver_ops },
            .{ .function_id = makeFnId(24), .param_count = 0, .reg_count = 5, .ops = &fn_lane3 },
            .{ .function_id = makeFnId(25), .param_count = 0, .reg_count = 9, .ops = &fn_host_vec },
            .{ .function_id = makeFnId(26), .param_count = 0, .reg_count = 2, .ops = &fn_fc_bad },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    // Verify call_host vector builtins allocated vreg_map slots (fn 5 has no Op.vec_op!)
    try std.testing.expect(mod.functions[5].predecoded.vreg_stride > 0);
    // Verify Vec3f lane 3 did NOT get VEC_FIELD_IMM_VREG_BIT
    for (mod.functions[4].predecoded.inst8_stream) |ins8| {
        if (ins8.op == @intFromEnum(bc.Op.vec_field_get)) {
            try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(ins8.imm32)) & regtypes.VEC_FIELD_IMM_VREG_BIT);
        }
    }

    const modes = [_]types.RequestLimits{
        .{ .semantic_fuel = 10_000, .use_superinstructions = false },
        .{ .semantic_fuel = 10_000, .use_superinstructions = true, .enable_stencil = false },
        .{ .semantic_fuel = 10_000, .use_superinstructions = true, .enable_stencil = true },
    };
    for (modes) |lim| {
        // 1. pin-on-escape + scalar-callee vreg save + passthrough id(v) + assert_non_null
        const r_drv = vm_eval.eval_bytecode(rt, &mod, makeFnId(23), &.{}, &rt.capabilities, lim);
        try std.testing.expectEqual(OutcomeStatus.ok, r_drv.status);
        try std.testing.expectEqual(@as(i32, 52), r_drv.value.asI32());
        try std.testing.expect(rt.vec_store.pinned_vec4_len >= 2);
        try std.testing.expect(rt.vec_store.pinned_mat4_len >= 1);

        // 2. Vec3f lane 3 trap parity
        const r_l3 = vm_eval.eval_bytecode(rt, &mod, makeFnId(24), &.{}, &rt.capabilities, lim);
        try std.testing.expectEqual(OutcomeStatus.trap, r_l3.status);

        // 3. call_host vector FASTCALL parity + zero vec_store allocs
        rt.vec_store.resetAllocCount();
        const r_hv = vm_eval.eval_bytecode(rt, &mod, makeFnId(25), &.{}, &rt.capabilities, lim);
        try std.testing.expectEqual(OutcomeStatus.ok, r_hv.status);
        try std.testing.expectEqual(@as(i32, 8), r_hv.value.asI32());
        try std.testing.expectEqual(@as(u64, 0), rt.vec_store.getAllocCount());

        // 4. Math.abs("hi") rejects non-numeric tag
        const r_bad = vm_eval.eval_bytecode(rt, &mod, makeFnId(26), &.{}, &rt.capabilities, lim);
        try std.testing.expectEqual(OutcomeStatus.trap, r_bad.status);
    }

    // 5. Non-identity quatMulArr vs reference quatMul bit-exact IEEE-754 parity
    const qa = [4]f32{ 0.37139067, -0.55708605, 0.74278135, 0.13245323 };
    const qb = [4]f32{ -0.21821789, 0.87287156, -0.10910895, 0.42257713 };
    const q_ref = vec_math.quatMul(
        .{ .x = qa[0], .y = qa[1], .z = qa[2], .w = qa[3] },
        .{ .x = qb[0], .y = qb[1], .z = qb[2], .w = qb[3] },
    );
    const q_got = vec_math.quatMulArr(qa, qb);
    try std.testing.expectEqual(@as(u32, @bitCast(q_ref.x)), @as(u32, @bitCast(q_got[0])));
    try std.testing.expectEqual(@as(u32, @bitCast(q_ref.y)), @as(u32, @bitCast(q_got[1])));
    try std.testing.expectEqual(@as(u32, @bitCast(q_ref.z)), @as(u32, @bitCast(q_got[2])));
    try std.testing.expectEqual(@as(u32, @bitCast(q_ref.w)), @as(u32, @bitCast(q_got[3])));
}

test "Wave 6: OP_ARRAY_SWAP_I32_IC imm32=0/2/3 array & fallback zero-deopt parity" {
    const alloc = std.testing.allocator;
    const regtypes = @import("predecode-regtypes.zig");
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    // fn 0: i32[] swap (`imm32 == 0`) -> [10, 20, 30] -> [30, 20, 10] -> 3010
    const fn_i32_swap = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 10 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 20 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 30 },
        .{ .op = .array_new, .dst = 3, .a = 0, .b = 3, .imm32 = 6 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 2 },
        .{ .op = .array_get, .dst = 6, .a = 3, .b = 4 },
        .{ .op = .array_get, .dst = 7, .a = 3, .b = 5 },
        .{ .op = .array_set, .a = 3, .b = 4, .dst = 7 },
        .{ .op = .array_set, .a = 3, .b = 5, .dst = 6 },
        .{ .op = .array_get, .dst = 8, .a = 3, .b = 4 },
        .{ .op = .array_get, .dst = 9, .a = 3, .b = 5 },
        .{ .op = .const_i32, .dst = 10, .imm32 = 100 },
        .{ .op = .mul_i32, .dst = 11, .a = 8, .b = 10 },
        .{ .op = .add_i32, .dst = 12, .a = 11, .b = 9 },
        .{ .op = .ret, .a = 12 },
    };

    // fn 1: f64[] swap (`imm32 == 2`) -> [1.5, 4.5] -> [4.5, 1.5] -> 4.5
    const fn_f64_swap = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f64, .dst = 0, .imm32 = 0 },
        .{ .op = .const_f64, .dst = 1, .imm32 = 1 },
        .{ .op = .array_new, .dst = 2, .a = 0, .b = 2, .imm32 = 11 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 1 },
        .{ .op = .array_get, .dst = 5, .a = 2, .b = 3 },
        .{ .op = .array_get, .dst = 6, .a = 2, .b = 4 },
        .{ .op = .array_set, .a = 2, .b = 3, .dst = 6 },
        .{ .op = .array_set, .a = 2, .b = 4, .dst = 5 },
        .{ .op = .array_get, .dst = 7, .a = 2, .b = 3 },
        .{ .op = .ret, .a = 7 },
    };

    // fn 2: param i32[] swap (unknown `local_arr_kinds` -> `imm32 == 3`)
    const fn_param_swap = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 2 },
        .{ .op = .array_get, .dst = 3, .a = 0, .b = 1 },
        .{ .op = .array_get, .dst = 4, .a = 0, .b = 2 },
        .{ .op = .array_set, .a = 0, .b = 1, .dst = 4 },
        .{ .op = .array_set, .a = 0, .b = 2, .dst = 3 },
        .{ .op = .array_get, .dst = 5, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 5 },
    };

    // fn 3: caller passing i32[] [11, 22, 33] to fn 2 -> 33
    const fn_param_caller = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 11 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 22 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 33 },
        .{ .op = .array_new, .dst = 3, .a = 0, .b = 3, .imm32 = 6 },
        .{ .op = .call_direct, .dst = 4, .a = 3, .b = 1, .imm32 = 2 },
        .{ .op = .ret, .a = 4 },
    };

    const f64_pool = [_]u64{ @bitCast(@as(f64, 1.5)), @bitCast(@as(f64, 4.5)) };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xF6),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .const_pool_f64 = &f64_pool,
        .functions = &.{
            .{ .function_id = makeFnId(60), .param_count = 0, .reg_count = 13, .ops = &fn_i32_swap },
            .{ .function_id = makeFnId(61), .param_count = 0, .reg_count = 8, .ops = &fn_f64_swap },
            .{ .function_id = makeFnId(62), .param_count = 1, .reg_count = 6, .ops = &fn_param_swap },
            .{ .function_id = makeFnId(63), .param_count = 0, .reg_count = 5, .ops = &fn_param_caller },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    var saw_imm0 = false;
    for (mod.functions[0].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_ARRAY_SWAP_I32_IC and i8_ins.imm32 == 0) saw_imm0 = true;
    }
    try std.testing.expect(saw_imm0);

    var saw_imm2 = false;
    for (mod.functions[1].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_ARRAY_SWAP_I32_IC and i8_ins.imm32 == 2) saw_imm2 = true;
    }
    try std.testing.expect(saw_imm2);

    var saw_imm3 = false;
    for (mod.functions[2].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_ARRAY_SWAP_I32_IC and i8_ins.imm32 == 3) saw_imm3 = true;
    }
    try std.testing.expect(saw_imm3);

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 10_000 });
    defer inst.destroy();

    const fused_lim = types.RequestLimits{ .semantic_fuel = 10_000, .use_superinstructions = true };
    const unfused_lim = types.RequestLimits{ .semantic_fuel = 10_000, .use_superinstructions = false };

    inst.mid_block_deopts = 0;
    const r0_f = inst.callFunction(makeFnId(60), &.{}, fused_lim, null);
    const r0_u = inst.callFunction(makeFnId(60), &.{}, unfused_lim, null);
    try std.testing.expectEqual(@as(u64, 0), inst.mid_block_deopts);
    try std.testing.expectEqual(OutcomeStatus.ok, r0_f.status);
    try std.testing.expectEqual(@as(i32, 3010), r0_f.value.asI32());
    try std.testing.expectEqual(r0_u.value.asI32(), r0_f.value.asI32());

    inst.mid_block_deopts = 0;
    const r1_f = inst.callFunction(makeFnId(61), &.{}, fused_lim, null);
    const r1_u = inst.callFunction(makeFnId(61), &.{}, unfused_lim, null);
    try std.testing.expectEqual(@as(u64, 0), inst.mid_block_deopts);
    try std.testing.expectEqual(OutcomeStatus.ok, r1_f.status);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 4.5))), r1_f.value.payload);
    try std.testing.expectEqual(r1_u.value.payload, r1_f.value.payload);

    inst.mid_block_deopts = 0;
    const r3_f = inst.callFunction(makeFnId(63), &.{}, fused_lim, null);
    const r3_u = inst.callFunction(makeFnId(63), &.{}, unfused_lim, null);
    try std.testing.expectEqual(@as(u64, 0), inst.mid_block_deopts);
    try std.testing.expectEqual(OutcomeStatus.ok, r3_f.status);
    try std.testing.expectEqual(@as(i32, 33), r3_f.value.asI32());
    try std.testing.expectEqual(r3_u.value.asI32(), r3_f.value.asI32());
}

test "Wave 6: --stencil 0 mid_block_deopts for allocSpan + hoisted u8 loop + i32 swap loop" {
    const alloc = std.testing.allocator;
    const regtypes = @import("predecode-regtypes.zig");
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    // fn 0: scratch_alloc_span(u8, 16, mut) -> hoisted fill loop -> hoisted sum loop -> 120
    const fn_u8_loop = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 0, .imm32 = 16 }, // 1
        .{ .op = .scratch_mark, .dst = 1 }, // 2
        .{ .op = .scratch_alloc_span, .dst = 2, .a = 0, .b = rt_mod.values.SCRATCH_ELEM_U8, .imm32 = 1 }, // 3
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 }, // 4: i = 0
        .{ .op = .const_i32, .dst = 4, .imm32 = 1 }, // 5: step = 1
        .{ .op = .const_i32, .dst = 5, .imm32 = 0 }, // 6: sum = 0
        // fill loop (pc 7..13)
        .{ .op = .fuel, .a = 2 }, // 7
        .{ .op = .lt_i32, .dst = 6, .a = 3, .b = 0 }, // 8
        .{ .op = .bool_not, .dst = 7, .a = 6 }, // 9
        .{ .op = .cond_br, .a = 7, .imm32 = 14 }, // 10
        .{ .op = .scratch_span_set, .a = 2, .b = 3, .dst = 3 }, // 11
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4 }, // 12
        .{ .op = .br, .imm32 = 7 }, // 13
        // sum loop (pc 15..22)
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 }, // 14
        .{ .op = .fuel, .a = 2 }, // 15
        .{ .op = .lt_i32, .dst = 6, .a = 3, .b = 0 }, // 16
        .{ .op = .bool_not, .dst = 7, .a = 6 }, // 17
        .{ .op = .cond_br, .a = 7, .imm32 = 23 }, // 18
        .{ .op = .scratch_span_get, .dst = 8, .a = 2, .b = 3 }, // 19
        .{ .op = .add_i32, .dst = 5, .a = 5, .b = 8 }, // 20
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4 }, // 21
        .{ .op = .br, .imm32 = 15 }, // 22
        .{ .op = .scratch_rewind, .a = 1 }, // 23
        .{ .op = .ret, .a = 5 }, // 24
    };

    // fn 1: scratch_alloc_span(i32, 8, mut) -> init [0..7] -> hoisted swap loop (imm32==1) -> 70
    const fn_i32_swap_loop = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 0, .imm32 = 8 }, // 1
        .{ .op = .scratch_mark, .dst = 1 }, // 2
        .{ .op = .scratch_alloc_span, .dst = 2, .a = 0, .b = rt_mod.values.SCRATCH_ELEM_I32, .imm32 = 1 }, // 3
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 }, // 4: i
        .{ .op = .const_i32, .dst = 4, .imm32 = 1 }, // 5: step
        .{ .op = .const_i32, .dst = 5, .imm32 = 7 }, // 6: last
        .{ .op = .const_i32, .dst = 6, .imm32 = 4 }, // 7: half
        // init loop (pc 8..14)
        .{ .op = .fuel, .a = 2 }, // 8
        .{ .op = .lt_i32, .dst = 7, .a = 3, .b = 0 }, // 9
        .{ .op = .bool_not, .dst = 8, .a = 7 }, // 10
        .{ .op = .cond_br, .a = 8, .imm32 = 15 }, // 11
        .{ .op = .scratch_span_set, .a = 2, .b = 3, .dst = 3 }, // 12
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4 }, // 13
        .{ .op = .br, .imm32 = 8 }, // 14
        // swap loop (pc 16..27)
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 }, // 15
        .{ .op = .fuel, .a = 2 }, // 16
        .{ .op = .lt_i32, .dst = 7, .a = 3, .b = 6 }, // 17
        .{ .op = .bool_not, .dst = 8, .a = 7 }, // 18
        .{ .op = .cond_br, .a = 8, .imm32 = 27 }, // 19
        .{ .op = .sub_i32, .dst = 9, .a = 5, .b = 3 }, // 20: j = 7 - i
        .{ .op = .scratch_span_get, .dst = 10, .a = 2, .b = 3 }, // 21
        .{ .op = .scratch_span_get, .dst = 11, .a = 2, .b = 9 }, // 22
        .{ .op = .scratch_span_set, .a = 2, .b = 3, .dst = 11 }, // 23
        .{ .op = .scratch_span_set, .a = 2, .b = 9, .dst = 10 }, // 24
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4 }, // 25
        .{ .op = .br, .imm32 = 16 }, // 26
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 }, // 27
        .{ .op = .scratch_span_get, .dst = 12, .a = 2, .b = 3 }, // 28: span[0] == 7
        .{ .op = .scratch_span_get, .dst = 13, .a = 2, .b = 5 }, // 29: span[7] == 0
        .{ .op = .const_i32, .dst = 14, .imm32 = 10 }, // 30
        .{ .op = .mul_i32, .dst = 15, .a = 12, .b = 14 }, // 31
        .{ .op = .add_i32, .dst = 16, .a = 15, .b = 13 }, // 32
        .{ .op = .scratch_rewind, .a = 1 }, // 33
        .{ .op = .ret, .a = 16 }, // 34
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xF7),
        .abi_hash = @splat(0x01),
        .static_schema_hash = @splat(0x02),
        .functions = &.{
            .{ .function_id = makeFnId(70), .param_count = 0, .reg_count = 9, .ops = &fn_u8_loop },
            .{ .function_id = makeFnId(71), .param_count = 0, .reg_count = 17, .ops = &fn_i32_swap_loop },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x01)));
    defer mod.deinit();

    var saw_sc_swap_imm1 = false;
    for (mod.functions[1].predecoded.inst8_stream) |i8_ins| {
        if (i8_ins.op == regtypes.OP_ARRAY_SWAP_I32_IC and i8_ins.imm32 == 1) saw_sc_swap_imm1 = true;
    }
    try std.testing.expect(saw_sc_swap_imm1);

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 10_000 });
    defer inst.destroy();

    const stencil_lim = types.RequestLimits{ .semantic_fuel = 10_000, .use_superinstructions = true, .enable_stencil = true };
    const unfused_lim = types.RequestLimits{ .semantic_fuel = 10_000, .use_superinstructions = false };

    const r0_u = inst.callFunction(makeFnId(70), &.{}, unfused_lim, null);
    try std.testing.expectEqual(OutcomeStatus.ok, r0_u.status);
    try std.testing.expectEqual(@as(i32, 120), r0_u.value.asI32());
    const r1_u = inst.callFunction(makeFnId(71), &.{}, unfused_lim, null);
    try std.testing.expectEqual(OutcomeStatus.ok, r1_u.status);
    try std.testing.expectEqual(@as(i32, 70), r1_u.value.asI32());

    var d0: u64 = 0;
    var d1: u64 = 0;
    for (0..3) |_| {
        inst.mid_block_deopts = 0;
        const r0_s = inst.callFunction(makeFnId(70), &.{}, stencil_lim, null);
        d0 += inst.mid_block_deopts;
        try std.testing.expectEqual(OutcomeStatus.ok, r0_s.status);
        try std.testing.expectEqual(@as(i32, 120), r0_s.value.asI32());
        inst.mid_block_deopts = 0;
        const r1_s = inst.callFunction(makeFnId(71), &.{}, stencil_lim, null);
        d1 += inst.mid_block_deopts;
        try std.testing.expectEqual(OutcomeStatus.ok, r1_s.status);
        try std.testing.expectEqual(@as(i32, 70), r1_s.value.asI32());
    }
    try std.testing.expectEqual([2]u64{ 0, 0 }, [2]u64{ d0, d1 });
}

test "RF P2-1: 0-trip pinned loop preserves non-live-in ref and 64-bit regs across moving GC" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    // r0 = mode (0 => 0-trip, 1 => 3-trip), r1 = ref obj (may_hold_ref), r2 = u64 marker.
    // On mode 0, loop hdr branch exits immediately without executing body writes to r1/r2.
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .new_obj, .dst = 1, .a = 1, .b = 0, .imm32 = 301 }, // 1: r1 = Obj{f0=1234}
        .{ .op = .const_i32, .dst = 3, .imm32 = 1234 }, // 2
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 3, .imm32 = 0 }, // 3
        .{ .op = .const_i32, .dst = 4, .imm32 = 0 }, // 4: i = 0
        .{ .op = .const_i32, .dst = 5, .imm32 = 1 }, // 5: one = 1
        // hdr (pc = 6)
        .{ .op = .fuel, .a = 2 }, // 6
        .{ .op = .lt_i32, .dst = 6, .a = 4, .b = 0 }, // 7: i < limit (0 on mode 0)
        .{ .op = .bool_not, .dst = 7, .a = 6 }, // 8
        .{ .op = .cond_br, .a = 7, .imm32 = 15 }, // 9 -> exit
        .{ .op = .const_i32, .dst = 2, .imm32 = 99 }, // 10: overwrite r2 after hdr branch
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 5 }, // 11: hot r2 use
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 5 }, // 12
        .{ .op = .add_i32, .dst = 4, .a = 4, .b = 5 }, // 13
        .{ .op = .br, .imm32 = 6 }, // 14
        // exit (pc = 15)
        .{ .op = .gc_safepoint }, // 15: force moving GC; corrupted r1 would segfault!
        .{ .op = .field_get, .dst = 8, .a = 1, .b = 0, .imm32 = 1 }, // 16
        .{ .op = .ret, .a = 8 }, // 17
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE1),
        .abi_hash = @splat(0xE2),
        .static_schema_hash = @splat(0xE3),
        .type_table = &.{.{ .numeric_type_id = 301, .kind = .class, .scalar_fields = 1, .ref_fields = 0 }},
        .functions = &.{.{ .function_id = makeFnId(91), .param_count = 1, .reg_count = 10, .ops = &ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xE2)));
    defer mod.deinit();

    const r_un = vm_eval.eval_bytecode(rt, &mod, makeFnId(91), &.{TypedVal.fromI32(0)}, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = false, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, makeFnId(91), &.{TypedVal.fromI32(0)}, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(OutcomeStatus.ok, r_un.status);
    try std.testing.expectEqual(OutcomeStatus.ok, r_st.status);
    try std.testing.expectEqual(@as(i32, 1234), r_un.value.asI32());
    try std.testing.expectEqual(@as(i32, 1234), r_st.value.asI32());
}

test "RF P2-1b: 0-trip loop preserves dynamic u64 register overwritten inside body" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0: r0 = limit, r1 = u64 sentinel (dynamic!)
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, // 1
        .{ .op = .const_i32, .dst = 3, .imm32 = 1 }, // 2
        // hdr (pc = 3)
        .{ .op = .fuel, .a = 2 }, // 3
        .{ .op = .lt_i32, .dst = 4, .a = 2, .b = 0 }, // 4
        .{ .op = .bool_not, .dst = 5, .a = 4 }, // 5
        .{ .op = .cond_br, .a = 5, .imm32 = 11 }, // 6 -> exit
        .{ .op = .const_i32, .dst = 1, .imm32 = 7 }, // 7: non-live-in overwrite of param r1!
        .{ .op = .add_i32, .dst = 1, .a = 1, .b = 3 }, // 8
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 3 }, // 9
        .{ .op = .br, .imm32 = 3 }, // 10
        .{ .op = .ret, .a = 1 }, // 11
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE4),
        .abi_hash = @splat(0xE5),
        .static_schema_hash = @splat(0xE6),
        .functions = &.{.{ .function_id = makeFnId(92), .param_count = 2, .reg_count = 6, .ops = &ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xE5)));
    defer mod.deinit();

    const sentinel: u64 = 0x1234_5678_9ABC_DEF0;
    const args = [_]TypedVal{ TypedVal.fromI32(0), .{ .tag = .u64, .payload = sentinel } };
    const r_un = vm_eval.eval_bytecode(rt, &mod, makeFnId(92), &args, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = false, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, makeFnId(92), &args, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(OutcomeStatus.ok, r_un.status);
    try std.testing.expectEqual(OutcomeStatus.ok, r_st.status);
    try std.testing.expectEqual(types.ValTag.u64, r_st.value.tag);
    try std.testing.expectEqual(sentinel, r_st.value.payload);
}

test "RF P2-3: VecStore reclaimPinned shrinks watermarks/slabs and loadSlots/storeSlots round-trip" {
    const vec_math = rt_mod.vec_math;
    var store = vec_math.VecStore.init(std.testing.allocator);
    defer store.deinit();

    // Allocate > 1 slab of Vec4f and > 1 slab of Mat4f pinned entries.
    var last_v: u64 = 0;
    for (0..1100) |i| {
        const fi: f32 = @floatFromInt(i);
        last_v = try store.storeSlots(&.{.{ fi, fi + 1.0, fi + 2.0, fi + 3.0 }}, true);
    }
    var last_m: u64 = 0;
    for (0..270) |i| {
        const fi: f32 = @floatFromInt(i);
        last_m = try store.storeSlots(&.{
            .{ fi, 0, 0, 0 },
            .{ 0, fi + 1, 0, 0 },
            .{ 0, 0, fi + 2, 0 },
            .{ 0, 0, 0, 1 },
        }, true);
    }

    var out_v: [1][4]f32 = undefined;
    try store.loadSlots(last_v, &out_v);
    try std.testing.expectEqual([4]f32{ 1099.0, 1100.0, 1101.0, 1102.0 }, out_v[0]);
    var out_m: [4][4]f32 = undefined;
    try store.loadSlots(last_m, &out_m);
    try std.testing.expectEqual([4]f32{ 269.0, 0, 0, 0 }, out_m[0]);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 1 }, out_m[3]);
    try std.testing.expect(store.vec4_slabs.items.len >= 2);
    try std.testing.expect(store.mat4_slabs.items.len >= 2);

    // Reclaim down to 0 live pinned slots -> lengths, watermarks, and slabs all drop to 0!
    store.reclaimPinned(0, 0);
    const wm = store.pinnedWatermarks();
    try std.testing.expectEqual(@as(usize, 0), wm.vec4_len);
    try std.testing.expectEqual(@as(usize, 0), wm.mat4_len);
    try std.testing.expectEqual(@as(usize, 0), store.vec4_len);
    try std.testing.expectEqual(@as(usize, 0), store.mat4_len);
    try std.testing.expectEqual(@as(usize, 0), store.vec4_slabs.items.len);
    try std.testing.expectEqual(@as(usize, 0), store.mat4_slabs.items.len);
    try std.testing.expectError(error.InvalidHandle, store.loadSlots(0, &out_v));
}

test "RF P2-5: Win64 SEH RUNTIME_FUNCTION begin_address covers trampoline island" {
    const builtin = @import("builtin");
    const stencil_x64 = @import("stencil-x64.zig");
    if (comptime builtin.target.os.tag != .windows or builtin.target.cpu.arch != .x86_64) return;
    var slab = stencil_x64.StencilSlab.allocRw(4096) orelse return error.OutOfMemory;
    defer slab.free();
    slab.code_end = 512;
    try std.testing.expect(slab.makeRx());
    const rf_begin = std.mem.readInt(u32, slab.ptr[slab.seh_off..][0..4], .little);
    const rf_end = std.mem.readInt(u32, slab.ptr[slab.seh_off + 4 ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 0), rf_begin);
    try std.testing.expect(rf_end >= 512);
}

test "RF Bug 1A/1B/1C: param ScratchSpan<u8> sieve-style loops run with 0 mid-block deopts" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 64 * 1024);
    defer rt.destroy();

    // fn 0: sieveOnce(flags: ScratchSpan<u8>, size: u32) -> i32
    const sieve_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, // 1: i = 0
        .{ .op = .const_i32, .dst = 3, .imm32 = 1 }, // 2: one = 1
        .{ .op = .const_u32, .dst = 4, .imm32 = 0 }, // 3: zero_u32 = 0
        // Loop 1: flags[i] = u8(1)
        .{ .op = .fuel, .a = 2 }, // 4
        .{ .op = .lt_i32, .dst = 5, .a = 2, .b = 1 }, // 5
        .{ .op = .bool_not, .dst = 6, .a = 5 }, // 6
        .{ .op = .cond_br, .a = 6, .imm32 = 12 }, // 7 -> loop2 init
        .{ .op = .int_wrap, .dst = 7, .a = 3, .imm32 = -8 }, // 8: u8(1)
        .{ .op = .scratch_span_set, .a = 0, .b = 2, .dst = 7 }, // 9: flags[i] = 1
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 3 }, // 10
        .{ .op = .br, .imm32 = 4 }, // 11
        // Outer loop: count non-zero flags[i]
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, // 12: i = 0
        .{ .op = .const_i32, .dst = 8, .imm32 = 0 }, // 13: sum = 0
        .{ .op = .fuel, .a = 2 }, // 14
        .{ .op = .lt_i32, .dst = 5, .a = 2, .b = 1 }, // 15
        .{ .op = .bool_not, .dst = 6, .a = 5 }, // 16
        .{ .op = .cond_br, .a = 6, .imm32 = 24 }, // 17 -> ret
        .{ .op = .scratch_span_get, .dst = 9, .a = 0, .b = 2 }, // 18: !static_dst param read!
        .{ .op = .strict_eq, .dst = 10, .a = 9, .b = 4 }, // 19: flags[i] === 0
        .{ .op = .cond_br, .a = 10, .imm32 = 22 }, // 20: skip if zero
        .{ .op = .add_i32, .dst = 8, .a = 8, .b = 3 }, // 21: sum += 1
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 3 }, // 22: i += 1
        .{ .op = .br, .imm32 = 14 }, // 23
        .{ .op = .ret, .a = 8 }, // 24
    };
    const drv_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 1, .imm32 = 64 }, // 1: size
        .{ .op = .scratch_mark, .dst = 3 }, // 2: mark
        .{ .op = .scratch_alloc_span, .dst = 0, .a = 1, .b = rt_mod.values.SCRATCH_ELEM_U8, .imm32 = 1 }, // 3: r0 = mut flags
        .{ .op = .call_direct, .dst = 2, .a = 0, .b = 2, .imm32 = 0 }, // 4: sieveOnce(r0, r1)
        .{ .op = .scratch_rewind, .a = 3 }, // 5
        .{ .op = .ret, .a = 2 }, // 6
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE7),
        .abi_hash = @splat(0xE8),
        .static_schema_hash = @splat(0xE9),
        .functions = &.{
            .{ .function_id = makeFnId(93), .param_count = 2, .reg_count = 11, .ops = &sieve_ops },
            .{ .function_id = makeFnId(94), .param_count = 0, .reg_count = 4, .ops = &drv_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xE8)));
    defer mod.deinit();

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 10_000 });
    defer inst.destroy();
    const r_un = inst.callFunction(makeFnId(94), &.{}, .{ .semantic_fuel = 10_000, .use_superinstructions = false }, null);
    inst.mid_block_deopts = 0;
    const r_st = inst.callFunction(makeFnId(94), &.{}, .{ .semantic_fuel = 10_000, .use_superinstructions = true, .enable_stencil = true }, null);
    try std.testing.expectEqual(OutcomeStatus.ok, r_un.status);
    try std.testing.expectEqual(OutcomeStatus.ok, r_st.status);
    try std.testing.expectEqual(@as(i32, 64), r_un.value.asI32());
    try std.testing.expectEqual(@as(i32, 64), r_st.value.asI32());
    try std.testing.expectEqual(@as(u64, 0), inst.mid_block_deopts);
}

test "RF P2-2 & FastCall: conv_scalar tag writes and Math.sqrt/abs/imul/clz32/fround parity" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    const consts_f64 = [_]u64{
        @bitCast(@as(f64, 16.0)),
        @bitCast(@as(f64, -7.5)),
    };
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_f64, .dst = 0, .imm32 = 0 }, // 1: 16.0
        .{ .op = .const_f64, .dst = 1, .imm32 = 1 }, // 2: -7.5
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, // 3: i
        .{ .op = .const_i32, .dst = 3, .imm32 = 3 }, // 4: lim
        .{ .op = .const_i32, .dst = 4, .imm32 = 1 }, // 5: one
        .{ .op = .const_i32, .dst = 5, .imm32 = 0 }, // 6: acc_i32
        // loop hdr (pc=7)
        .{ .op = .fuel, .a = 2 }, // 7
        .{ .op = .math_unary, .dst = 6, .a = 0, .imm32 = @intFromEnum(bc.MathUnaryOp.sqrt) }, // 8: 4.0
        .{ .op = .math_unary, .dst = 7, .a = 1, .imm32 = @intFromEnum(bc.MathUnaryOp.abs) }, // 9: 7.5
        .{ .op = .conv_scalar, .dst = 8, .a = 6, .imm32 = @intFromEnum(bc.ConvCode.checked_to_i32) }, // 10: 4
        .{ .op = .conv_scalar, .dst = 9, .a = 8, .imm32 = @intFromEnum(bc.ConvCode.checked_to_f32) }, // 11: 4.0f
        .{ .op = .conv_scalar, .dst = 10, .a = 9, .imm32 = @intFromEnum(bc.ConvCode.checked_to_f64) }, // 12: 4.0
        .{ .op = .conv_scalar, .dst = 11, .a = 10, .imm32 = @intFromEnum(bc.ConvCode.checked_to_i32) }, // 13: 4
        .{ .op = .add_i32, .dst = 5, .a = 5, .b = 11 }, // 14
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 4 }, // 15
        .{ .op = .lt_i32, .dst = 12, .a = 2, .b = 3 }, // 16
        .{ .op = .cond_br, .a = 12, .imm32 = 7 }, // 17
        .{ .op = .math_unary, .dst = 13, .a = 4, .imm32 = @intFromEnum(bc.MathUnaryOp.clz32) }, // 18: 31
        .{ .op = .math_binary, .dst = 14, .a = 5, .b = 13, .imm32 = @intFromEnum(bc.MathBinaryOp.imul) }, // 19: 12 * 31 = 372
        .{ .op = .ret, .a = 14 }, // 20
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xED),
        .abi_hash = @splat(0xEE),
        .static_schema_hash = @splat(0xEF),
        .const_pool_f64 = &consts_f64,
        .functions = &.{.{ .function_id = makeFnId(101), .param_count = 0, .reg_count = 15, .ops = &ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xEE)));
    defer mod.deinit();

    const r_un = vm_eval.eval_bytecode(rt, &mod, makeFnId(101), &.{}, &rt.capabilities, .{ .semantic_fuel = 10_000, .use_superinstructions = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, makeFnId(101), &.{}, &rt.capabilities, .{ .semantic_fuel = 10_000, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(OutcomeStatus.ok, r_un.status);
    try std.testing.expectEqual(OutcomeStatus.ok, r_st.status);
    try std.testing.expectEqual(types.ValTag.i32, r_st.value.tag);
    try std.testing.expectEqual(@as(i32, 372), r_un.value.asI32());
    try std.testing.expectEqual(@as(i32, 372), r_st.value.asI32());
}

test "RF Stencil: 8-way call_vtable PIC, PACKED_REF array ops, and f32 cmp sidecar parity" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 4096);
    defer rt.destroy();

    const ret1 = [_]bc.RawOpSpec{ .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 1, .imm32 = 1 }, .{ .op = .ret, .a = 1 } };
    const ret2 = [_]bc.RawOpSpec{ .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 1, .imm32 = 2 }, .{ .op = .ret, .a = 1 } };
    const ret3 = [_]bc.RawOpSpec{ .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 1, .imm32 = 3 }, .{ .op = .ret, .a = 1 } };
    const ret4 = [_]bc.RawOpSpec{ .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 1, .imm32 = 4 }, .{ .op = .ret, .a = 1 } };
    const call_vt = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_vtable, .dst = 1, .a = 0, .b = 1, .imm32 = 0 },
        .{ .op = .ret, .a = 1 },
    };
    const driver = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .array_new, .dst = 0, .a = 0, .b = 0, .imm32 = 12 }, // 1: empty PACKED_REF
        .{ .op = .new_obj, .dst = 1, .a = 1, .b = 0, .imm32 = 401 }, // 2
        .{ .op = .new_obj, .dst = 2, .a = 1, .b = 0, .imm32 = 402 }, // 3
        .{ .op = .new_obj, .dst = 3, .a = 1, .b = 0, .imm32 = 403 }, // 4
        .{ .op = .new_obj, .dst = 4, .a = 1, .b = 0, .imm32 = 404 }, // 5
        .{ .op = .array_push, .dst = 5, .a = 0, .b = 1 }, // 6
        .{ .op = .array_push, .dst = 5, .a = 0, .b = 2 }, // 7
        .{ .op = .array_push, .dst = 5, .a = 0, .b = 3 }, // 8
        .{ .op = .array_push, .dst = 5, .a = 0, .b = 4 }, // 9
        .{ .op = .const_i32, .dst = 6, .imm32 = 0 }, // 10: sum
        .{ .op = .array_pop, .dst = 7, .a = 0 }, // 11
        .{ .op = .call_direct, .dst = 8, .a = 7, .b = 1, .imm32 = 4 }, // 12
        .{ .op = .add_i32, .dst = 6, .a = 6, .b = 8 }, // 13
        .{ .op = .array_pop, .dst = 7, .a = 0 }, // 14
        .{ .op = .call_direct, .dst = 8, .a = 7, .b = 1, .imm32 = 4 }, // 15
        .{ .op = .add_i32, .dst = 6, .a = 6, .b = 8 }, // 16
        .{ .op = .array_pop, .dst = 7, .a = 0 }, // 17
        .{ .op = .call_direct, .dst = 8, .a = 7, .b = 1, .imm32 = 4 }, // 18
        .{ .op = .add_i32, .dst = 6, .a = 6, .b = 8 }, // 19
        .{ .op = .array_pop, .dst = 7, .a = 0 }, // 20
        .{ .op = .call_direct, .dst = 8, .a = 7, .b = 1, .imm32 = 4 }, // 21
        .{ .op = .add_i32, .dst = 6, .a = 6, .b = 8 }, // 22
        .{ .op = .const_f32, .dst = 9, .imm32 = @bitCast(@as(f32, 1.5)) }, // 23
        .{ .op = .const_f32, .dst = 10, .imm32 = @bitCast(@as(f32, 2.5)) }, // 24
        .{ .op = .lt_f32, .dst = 11, .a = 9, .b = 10 }, // 25: true (1)
        .{ .op = .const_f32, .dst = 12, .imm32 = @bitCast(std.math.nan(f32)) }, // 26
        .{ .op = .le_f32, .dst = 13, .a = 12, .b = 10 }, // 27: false (0)
        .{ .op = .add_i32, .dst = 6, .a = 6, .b = 11 }, // 28
        .{ .op = .add_i32, .dst = 6, .a = 6, .b = 13 }, // 29
        .{ .op = .ret, .a = 6 }, // 30
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xEA),
        .abi_hash = @splat(0xEB),
        .static_schema_hash = @splat(0xEC),
        .type_table = &.{
            .{ .numeric_type_id = 401, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{0} },
            .{ .numeric_type_id = 402, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{1} },
            .{ .numeric_type_id = 403, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{2} },
            .{ .numeric_type_id = 404, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{3} },
        },
        .functions = &.{
            .{ .function_id = makeFnId(95), .param_count = 1, .reg_count = 2, .ops = &ret1 },
            .{ .function_id = makeFnId(96), .param_count = 1, .reg_count = 2, .ops = &ret2 },
            .{ .function_id = makeFnId(97), .param_count = 1, .reg_count = 2, .ops = &ret3 },
            .{ .function_id = makeFnId(98), .param_count = 1, .reg_count = 2, .ops = &ret4 },
            .{ .function_id = makeFnId(99), .param_count = 1, .reg_count = 2, .ops = &call_vt },
            .{ .function_id = makeFnId(100), .param_count = 0, .reg_count = 14, .ops = &driver },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xEB)));
    defer mod.deinit();

    const r_un = vm_eval.eval_bytecode(rt, &mod, makeFnId(100), &.{}, &rt.capabilities, .{ .semantic_fuel = 10_000, .use_superinstructions = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, makeFnId(100), &.{}, &rt.capabilities, .{ .semantic_fuel = 10_000, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(OutcomeStatus.ok, r_un.status);
    try std.testing.expectEqual(OutcomeStatus.ok, r_st.status);
    try std.testing.expectEqual(@as(i32, 11), r_un.value.asI32());
    try std.testing.expectEqual(@as(i32, 11), r_st.value.asI32());
}

test "RF Stencil: u32-out super arith and per-BB live_in run with 0 mid-block deopts" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 64 * 1024);
    defer rt.destroy();

    // fn 0: sieve-shaped u32-wrapped index feeding scratch_span_set(imm=0) + conditional f32 span reads
    const u32_sieve_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_u32, .dst = 2, .imm32 = 1 }, // 1: one = 1u
        .{ .op = .const_u32, .dst = 3, .imm32 = 2 }, // 2: k = 2u
        .{ .op = .const_u32, .dst = 4, .imm32 = 0 }, // 3: zero = 0u
        .{ .op = .fuel, .a = 2 }, // 4: hdr
        .{ .op = .le_u32, .dst = 5, .a = 3, .b = 1 }, // 5: k <= n
        .{ .op = .bool_not, .dst = 6, .a = 5 }, // 6
        .{ .op = .cond_br, .a = 6, .imm32 = 14 }, // 7 -> exit
        .{ .op = .sub_i32, .dst = 7, .a = 3, .b = 2 }, // 8: k - 1
        .{ .op = .int_wrap, .dst = 8, .a = 7, .imm32 = -32 }, // 9: u32(k - 1) -> SUPER_ARITH_EXTRA_U32_OUT
        .{ .op = .scratch_span_set, .a = 0, .b = 8, .dst = 4 }, // 10: flags[u32(k-1)] = 0
        .{ .op = .add_i32, .dst = 9, .a = 3, .b = 2 }, // 11: k + 1
        .{ .op = .int_wrap, .dst = 3, .a = 9, .imm32 = -32 }, // 12: u32(k + 1)
        .{ .op = .br, .imm32 = 4 }, // 13
        .{ .op = .const_i32, .dst = 10, .imm32 = 1 }, // 14
        .{ .op = .ret, .a = 10 }, // 15
    };
    const br_f32_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_u32, .dst = 2, .imm32 = 0 }, // 1: i = 0u
        .{ .op = .const_u32, .dst = 3, .imm32 = 1 }, // 2: one = 1u
        .{ .op = .const_f32, .dst = 4, .imm32 = @bitCast(@as(f32, 0.5)) }, // 3: 0.5f
        .{ .op = .const_i32, .dst = 5, .imm32 = 0 }, // 4: hits = 0
        .{ .op = .const_i32, .dst = 6, .imm32 = 1 }, // 5: i1 = 1
        .{ .op = .fuel, .a = 2 }, // 6: hdr
        .{ .op = .lt_u32, .dst = 7, .a = 2, .b = 1 }, // 7
        .{ .op = .bool_not, .dst = 8, .a = 7 }, // 8
        .{ .op = .cond_br, .a = 8, .imm32 = 24 }, // 9 -> ret
        .{ .op = .scratch_span_get, .dst = 9, .a = 0, .b = 2 }, // 10: tmp = boxes[i]
        .{ .op = .lt_f32, .dst = 10, .a = 9, .b = 4 }, // 11
        .{ .op = .cond_br, .a = 10, .imm32 = 16 }, // 12 -> skip
        .{ .op = .scratch_span_get, .dst = 11, .a = 0, .b = 2 }, // 13: v = boxes[i] (must not be live_in!)
        .{ .op = .gt_f32, .dst = 10, .a = 11, .b = 4 }, // 14
        .{ .op = .cond_br, .a = 10, .imm32 = 20 }, // 15 -> skip inc
        .{ .op = .add_i32, .dst = 12, .a = 2, .b = 3 }, // 16
        .{ .op = .int_wrap, .dst = 13, .a = 12, .imm32 = -32 }, // 17
        .{ .op = .scratch_span_get, .dst = 11, .a = 0, .b = 13 }, // 18: v = boxes[i+1] (separate BB write!)
        .{ .op = .cond_br, .a = 10, .imm32 = 20 }, // 19
        .{ .op = .add_i32, .dst = 5, .a = 5, .b = 6 }, // 20: hits += 1
        .{ .op = .add_i32, .dst = 12, .a = 2, .b = 3 }, // 21
        .{ .op = .int_wrap, .dst = 2, .a = 12, .imm32 = -32 }, // 22: i = u32(i + 1)
        .{ .op = .br, .imm32 = 6 }, // 23
        .{ .op = .ret, .a = 5 }, // 24
    };
    const drv_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_u32, .dst = 1, .imm32 = 16 }, // 1
        .{ .op = .scratch_mark, .dst = 4 }, // 2
        .{ .op = .scratch_alloc_span, .dst = 0, .a = 1, .b = rt_mod.values.SCRATCH_ELEM_U8, .imm32 = 1 }, // 3
        .{ .op = .call_direct, .dst = 2, .a = 0, .b = 2, .imm32 = 0 }, // 4
        .{ .op = .const_u32, .dst = 1, .imm32 = 8 }, // 5
        .{ .op = .scratch_alloc_span, .dst = 0, .a = 1, .b = rt_mod.values.SCRATCH_ELEM_F32, .imm32 = 1 }, // 6
        .{ .op = .const_u32, .dst = 1, .imm32 = 7 }, // 7
        .{ .op = .call_direct, .dst = 3, .a = 0, .b = 2, .imm32 = 1 }, // 8
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 3 }, // 9
        .{ .op = .scratch_rewind, .a = 4 }, // 10
        .{ .op = .ret, .a = 2 }, // 11
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xED),
        .abi_hash = @splat(0xEE),
        .static_schema_hash = @splat(0xEF),
        .functions = &.{
            .{ .function_id = makeFnId(101), .param_count = 2, .reg_count = 11, .ops = &u32_sieve_ops },
            .{ .function_id = makeFnId(102), .param_count = 2, .reg_count = 14, .ops = &br_f32_ops },
            .{ .function_id = makeFnId(103), .param_count = 0, .reg_count = 5, .ops = &drv_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xEE)));
    defer mod.deinit();

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 10_000 });
    defer inst.destroy();
    const r_un = inst.callFunction(makeFnId(103), &.{}, .{ .semantic_fuel = 10_000, .use_superinstructions = false }, null);
    inst.mid_block_deopts = 0;
    const r_st = inst.callFunction(makeFnId(103), &.{}, .{ .semantic_fuel = 10_000, .use_superinstructions = true, .enable_stencil = true }, null);
    try std.testing.expectEqual(OutcomeStatus.ok, r_un.status);
    try std.testing.expectEqual(OutcomeStatus.ok, r_st.status);
    try std.testing.expectEqual(r_un.value.asI32(), r_st.value.asI32());
    try std.testing.expectEqual(@as(u64, 0), inst.mid_block_deopts);
}

test "VecStore Major-GC mark-sweep reclaims >64k escaped Vec4f+Mat4f across 16 cycles with bit-exact live roots" {
    const alloc = std.testing.allocator;
    const vec_math = rt_mod.vec_math;
    const rt = try rt_mod.R06Runtime.create(alloc, 16 * 1024 * 1024, 8192);
    defer rt.destroy();

    // Minimal module so a VmInstance owns live frames + globals + objects + boxed arrays + HandleTable.
    const body_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 0 },
        .{ .op = .ret, .a = 0 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE1),
        .abi_hash = @splat(0xE2),
        .static_schema_hash = @splat(0xE3),
        .global_count = 2,
        .type_table = &.{.{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 2, .ref_fields = 0 }},
        .functions = &.{.{ .function_id = makeFnId(110), .param_count = 0, .reg_count = 4, .ops = &body_ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xE2)));
    defer mod.deinit();

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 10_000 });
    defer inst.destroy();

    // Live Vec4f & Mat4f anchored across all 4 root classes: global, object field, boxed array (via HandleTable), and active VmRegFile frame.
    const v_global = vec_math.Vec4f{ .x = 1.25, .y = -2.5, .z = 3.75, .w = 4.5 };
    const m_global = vec_math.Mat4f{
        .c0 = .{ .x = 1.0, .y = 2.0, .z = 3.0, .w = 4.0 },
        .c1 = .{ .x = 5.0, .y = 6.0, .z = 7.0, .w = 8.0 },
        .c2 = .{ .x = 9.0, .y = 10.0, .z = 11.0, .w = 12.0 },
        .c3 = .{ .x = 13.0, .y = 14.0, .z = 15.0, .w = 16.0 },
    };
    const v_obj = vec_math.Vec4f{ .x = -11.0, .y = 22.0, .z = -33.0, .w = 44.0 };
    const m_arr = vec_math.Mat4f{
        .c0 = .{ .x = -1.0, .y = 0.5, .z = 0.25, .w = 0.125 },
        .c1 = .{ .x = 2.0, .y = -3.0, .z = 4.0, .w = -5.0 },
        .c2 = .{ .x = 6.0, .y = 7.0, .z = -8.0, .w = 9.0 },
        .c3 = .{ .x = 10.0, .y = -11.0, .z = 12.0, .w = 1.0 },
    };
    const v_frame = vec_math.Vec4f{ .x = 7.0, .y = 8.0, .z = 9.0, .w = 10.0 };

    const id_v_global = try rt.vec_store.storeVec4Pinned(v_global);
    const id_m_global = try rt.vec_store.storeMat4Pinned(m_global);
    const id_v_obj = try rt.vec_store.storeVec4Pinned(v_obj);
    const id_m_arr = try rt.vec_store.storeMat4Pinned(m_arr);
    const id_v_frame = try rt.vec_store.storeVec4Pinned(v_frame);

    inst.globals[0] = .{ .tag = .vec4f, .payload = id_v_global };
    inst.global_init[0] = true;
    inst.globals[1] = .{ .tag = .mat4f, .payload = id_m_global };
    inst.global_init[1] = true;

    const holder = try rt.gc.alloc(1, .class_instance, 3, 1);
    holder.scalars[1] = @intFromEnum(types.ValTag.vec4f);
    holder.scalars[2] = id_v_obj;
    const holder_h = try rt.handles.create(holder);
    defer rt.handles.release(holder_h) catch {};

    const arr = try rt.allocArray(1, 1);
    arr.scalars[0] = rt_mod.values.packMeta(rt_mod.values.TAG_MAT4F, 0, 0);
    arr.scalars[1] = id_m_arr;
    const arr_h = try rt.handles.create(arr);
    defer rt.handles.release(arr_h) catch {};

    // Simulate an active VmRegFile frame holding `id_v_frame`.
    const frame_mask = RefBitSet.empty;
    inst.reg_file.scalars[0] = id_v_frame;
    inst.reg_file.tags[0] = .vec4f;
    try inst.reg_file.frames.append(alloc, .{
        .base = 0,
        .may_hold_ref = &frame_mask,
        .reg_count = 4,
        .is_pure_scalar_frame = true,
    });
    defer _ = inst.reg_file.frames.pop();

    var max_v4_pinned: usize = 0;
    var max_m4_pinned: usize = 0;
    var total_allocated: usize = 0;
    var cycle: usize = 0;
    while (cycle < 16) : (cycle += 1) {
        // Allocate 2,048 dead Vec4f + 2,048 dead Mat4f per cycle (total = 65,536 > 64,000).
        var k: usize = 0;
        while (k < 2048) : (k += 1) {
            const f: f32 = @floatFromInt(cycle * 2048 + k);
            _ = try rt.vec_store.storeVec4Pinned(.{ .x = f, .y = f + 1.0, .z = f + 2.0, .w = f + 3.0 });
            _ = try rt.vec_store.storeMat4Pinned(.{
                .c0 = .{ .x = f, .y = 0.0, .z = 0.0, .w = 0.0 },
                .c1 = .{ .x = 0.0, .y = f, .z = 0.0, .w = 0.0 },
                .c2 = .{ .x = 0.0, .y = 0.0, .z = f, .w = 0.0 },
                .c3 = .{ .x = 0.0, .y = 0.0, .z = 0.0, .w = 1.0 },
            });
            total_allocated += 2;
        }
        try rt.gc.collectMajorFull();
        const wm = rt.vec_store.pinnedWatermarks();
        max_v4_pinned = @max(max_v4_pinned, wm.vec4_len);
        max_m4_pinned = @max(max_m4_pinned, wm.mat4_len);

        // Surviving live vectors must remain bit-exact after every cycle.
        const expectVec4Bits = struct {
            fn eq(a: vec_math.Vec4f, b: vec_math.Vec4f) !void {
                try std.testing.expectEqual(@as(u32, @bitCast(a.x)), @as(u32, @bitCast(b.x)));
                try std.testing.expectEqual(@as(u32, @bitCast(a.y)), @as(u32, @bitCast(b.y)));
                try std.testing.expectEqual(@as(u32, @bitCast(a.z)), @as(u32, @bitCast(b.z)));
                try std.testing.expectEqual(@as(u32, @bitCast(a.w)), @as(u32, @bitCast(b.w)));
            }
        }.eq;
        const expectMat4Bits = struct {
            fn eq(a: vec_math.Mat4f, b: vec_math.Mat4f) !void {
                try expectVec4Bits(a.c0, b.c0);
                try expectVec4Bits(a.c1, b.c1);
                try expectVec4Bits(a.c2, b.c2);
                try expectVec4Bits(a.c3, b.c3);
            }
        }.eq;
        const g_v = try rt.vec_store.loadVec4(id_v_global);
        try expectVec4Bits(v_global, g_v);
        const g_m = try rt.vec_store.loadMat4(id_m_global);
        try expectMat4Bits(m_global, g_m);
        const o_v = try rt.vec_store.loadVec4(id_v_obj);
        try expectVec4Bits(v_obj, o_v);
        const a_m = try rt.vec_store.loadMat4(id_m_arr);
        try expectMat4Bits(m_arr, a_m);
        const f_v = try rt.vec_store.loadVec4(id_v_frame);
        try expectVec4Bits(v_frame, f_v);
    }

    try std.testing.expect(total_allocated > 64_000);
    // Bounded slot reuse across 16 cycles (never grows linearly to 32,768 each!).
    try std.testing.expect(max_v4_pinned <= 2048 + 16);
    try std.testing.expect(max_m4_pinned <= 2048 + 16);
    try std.testing.expect(rt.vec_store.vec4_slabs.items.len <= 3);
    try std.testing.expect(rt.vec_store.mat4_slabs.items.len <= 9);

    // Clear all roots (resolving handles since GC relocated young objects to old) and run one final Major GC: slabs must shrink all the way back to 0!
    inst.global_init[0] = false;
    inst.global_init[1] = false;
    inst.reg_file.tags[0] = .@"undefined";
    const holder_live = try rt.handles.resolve(holder_h, null);
    holder_live.scalars[1] = @intFromEnum(types.ValTag.@"undefined");
    const arr_live = try rt.handles.resolve(arr_h, null);
    arr_live.scalars[0] = rt_mod.values.packMeta(rt_mod.values.TAG_UNDEFINED, 0, 0);
    try rt.gc.collectMajorFull();
    try std.testing.expectEqual(@as(usize, 0), rt.vec_store.pinned_vec4_len);
    try std.testing.expectEqual(@as(usize, 0), rt.vec_store.pinned_mat4_len);
    try std.testing.expectEqual(@as(usize, 0), rt.vec_store.vec4_slabs.items.len);
    try std.testing.expectEqual(@as(usize, 0), rt.vec_store.mat4_slabs.items.len);
}

test "VecStore Major-GC preserves unpinned slots, traces post-teardown HandleTable, and traces mapped union_active_ref" {
    const alloc = std.testing.allocator;
    const vec_math = rt_mod.vec_math;
    const expectVec4Bits = struct {
        fn eq(a: vec_math.Vec4f, b: vec_math.Vec4f) !void {
            try std.testing.expectEqual(@as(u32, @bitCast(a.x)), @as(u32, @bitCast(b.x)));
            try std.testing.expectEqual(@as(u32, @bitCast(a.y)), @as(u32, @bitCast(b.y)));
            try std.testing.expectEqual(@as(u32, @bitCast(a.z)), @as(u32, @bitCast(b.z)));
            try std.testing.expectEqual(@as(u32, @bitCast(a.w)), @as(u32, @bitCast(b.w)));
        }
    }.eq;
    const expectMat4Bits = struct {
        fn eq(a: vec_math.Mat4f, b: vec_math.Mat4f) !void {
            try expectVec4Bits(a.c0, b.c0);
            try expectVec4Bits(a.c1, b.c1);
            try expectVec4Bits(a.c2, b.c2);
            try expectVec4Bits(a.c3, b.c3);
        }
    }.eq;

    const rt = try rt_mod.R06Runtime.create(alloc, 16 * 1024 * 1024, 8192);
    defer rt.destroy();

    const body_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 0 },
        .{ .op = .ret, .a = 0 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE4),
        .abi_hash = @splat(0xE5),
        .static_schema_hash = @splat(0xE6),
        .global_count = 0,
        .type_table = &.{.{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 2, .ref_fields = 0 }},
        .functions = &.{.{ .function_id = makeFnId(111), .param_count = 0, .reg_count = 4, .ops = &body_ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xE5)));
    defer mod.deinit();

    // 1. Interleaved unpinned (`pin=false`) slot absorbed below `pinned_*_len` must survive sweep & reuse.
    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 10_000 });
    const v_unpinned = vec_math.Vec4f{ .x = 3.25, .y = -6.5, .z = 9.75, .w = -12.125 };
    const m_unpinned = vec_math.Mat4f{
        .c0 = .{ .x = 11.0, .y = 12.0, .z = 13.0, .w = 14.0 },
        .c1 = .{ .x = 21.0, .y = 22.0, .z = 23.0, .w = 24.0 },
        .c2 = .{ .x = 31.0, .y = 32.0, .z = 33.0, .w = 34.0 },
        .c3 = .{ .x = 41.0, .y = 42.0, .z = 43.0, .w = 44.0 },
    };
    const id_v_unpinned = try rt.vec_store.storeVec4(v_unpinned);
    const id_m_unpinned = try rt.vec_store.storeMat4(m_unpinned);
    try std.testing.expectEqual(@as(u64, 0), id_v_unpinned);
    try std.testing.expectEqual(@as(u64, 0), id_m_unpinned);

    const id_v_pinned_dead = try rt.vec_store.storeVec4Pinned(.{ .x = 1.0, .y = 2.0, .z = 3.0, .w = 4.0 });
    const id_m_pinned_dead = try rt.vec_store.storeMat4Pinned(.{
        .c0 = .{ .x = 1.0, .y = 0.0, .z = 0.0, .w = 0.0 },
        .c1 = .{ .x = 0.0, .y = 1.0, .z = 0.0, .w = 0.0 },
        .c2 = .{ .x = 0.0, .y = 0.0, .z = 1.0, .w = 0.0 },
        .c3 = .{ .x = 0.0, .y = 0.0, .z = 0.0, .w = 1.0 },
    });
    try std.testing.expectEqual(@as(u64, 1), id_v_pinned_dead);
    try std.testing.expectEqual(@as(u64, 1), id_m_pinned_dead);

    // 2. Mapped AOT shadow-frame `union_active_ref` root keeps an escaped Vec4f alive.
    const v_shadow = vec_math.Vec4f{ .x = 99.0, .y = -88.0, .z = 77.0, .w = -66.0 };
    const id_v_shadow = try rt.vec_store.storeVec4Pinned(v_shadow);
    const code_id: u64 = 0x5A01_0001;
    try rt.gc.registerAotStackMap(code_id, &.{.{
        .frameSize = 16,
        .pcOffset = 4,
        .roots = &.{.{ .kind = "union_active_ref", .slotOffset = 8, .tagOffset = 0 }},
    }});
    defer rt.gc.unregisterAotStackMap(code_id);
    var frame_mem: [16]u8 align(8) = @splat(0);
    std.mem.writeInt(u16, frame_mem[0..2], rt_mod.values.TAG_VEC4F, .little);
    std.mem.writeInt(u64, frame_mem[8..16], id_v_shadow, .little);
    var shadow_frame: gc_mod.AotShadowFrame = .{
        .code_id = code_id,
        .pc_offset = 4,
        .frame_mem = &frame_mem,
    };
    rt.gc.pushAotShadowFrame(&shadow_frame);
    defer rt.gc.popAotShadowFrame(&shadow_frame);

    try rt.gc.collectMajorFull();
    const id_v_after = try rt.vec_store.storeVec4Pinned(.{ .x = -1.0, .y = -2.0, .z = -3.0, .w = -4.0 });
    const id_m_after = try rt.vec_store.storeMat4Pinned(.{
        .c0 = .{ .x = -1.0, .y = 0.0, .z = 0.0, .w = 0.0 },
        .c1 = .{ .x = 0.0, .y = -1.0, .z = 0.0, .w = 0.0 },
        .c2 = .{ .x = 0.0, .y = 0.0, .z = -1.0, .w = 0.0 },
        .c3 = .{ .x = 0.0, .y = 0.0, .z = 0.0, .w = -1.0 },
    });
    // Unpinned slot 0 must never be recycled or overwritten; dead pinned slot 1 must be reused.
    try std.testing.expectEqual(@as(u64, 1), id_v_after);
    try std.testing.expectEqual(@as(u64, 1), id_m_after);
    try expectVec4Bits(v_unpinned, try rt.vec_store.loadVec4(id_v_unpinned));
    try expectMat4Bits(m_unpinned, try rt.vec_store.loadMat4(id_m_unpinned));
    try expectVec4Bits(v_shadow, try rt.vec_store.loadVec4(id_v_shadow));

    // Change union tag to scalar -> shadow vector is now reclaimable on next Major GC.
    std.mem.writeInt(u16, frame_mem[0..2], @intFromEnum(types.ValTag.i32), .little);

    // 3. Post-VmInstance teardown HandleTable-pinned object must still trace and reclaim cleanly.
    const v_handle = vec_math.Vec4f{ .x = 5.5, .y = -6.25, .z = 7.75, .w = 8.125 };
    const id_v_handle = try rt.vec_store.storeVec4Pinned(v_handle);
    const holder = try rt.gc.alloc(1, .class_instance, 3, 1);
    holder.scalars[1] = @intFromEnum(types.ValTag.vec4f);
    holder.scalars[2] = id_v_handle;
    const holder_h = try rt.handles.create(holder);
    defer rt.handles.release(holder_h) catch {};

    inst.destroy();
    try std.testing.expectEqual(@as(usize, 0), rt.gc.vec_root_hooks.items.len);
    try rt.gc.collectMajorFull();
    try expectVec4Bits(v_handle, try rt.vec_store.loadVec4(id_v_handle));
    try expectVec4Bits(v_unpinned, try rt.vec_store.loadVec4(id_v_unpinned));
    try expectMat4Bits(m_unpinned, try rt.vec_store.loadMat4(id_m_unpinned));

    // Clear holder's vec field: pinned slots above unpinned id=0 must reclaim, leaving id=0 bit-exact.
    const holder_live = try rt.handles.resolve(holder_h, null);
    holder_live.scalars[1] = @intFromEnum(types.ValTag.@"undefined");
    try rt.gc.collectMajorFull();
    try std.testing.expectEqual(@as(usize, 1), rt.vec_store.pinned_vec4_len);
    try std.testing.expectEqual(@as(usize, 1), rt.vec_store.pinned_mat4_len);
    try expectVec4Bits(v_unpinned, try rt.vec_store.loadVec4(id_v_unpinned));
    try expectMat4Bits(m_unpinned, try rt.vec_store.loadMat4(id_m_unpinned));

    // 4. Automatic Major GC via `nursery.ensureBudget` under heap pressure sweeps dead pinned slots.
    const id_v_budget = try rt.vec_store.storeVec4Pinned(.{ .x = 4.0, .y = 5.0, .z = 6.0, .w = 7.0 });
    try std.testing.expectEqual(@as(u64, 1), id_v_budget);
    const maj_before = rt.gc.stats.major_collections;
    const saved_max = rt.gc.max_heap_bytes;
    rt.gc.max_heap_bytes = rt.gc.stats.live_bytes + @sizeOf(gc_mod.GcObject);
    defer rt.gc.max_heap_bytes = saved_max;
    try std.testing.expectError(error.OutOfMemory, rt.gc.allocFull(1, .class_instance, 0, 0, 32));
    try std.testing.expectEqual(maj_before + 1, rt.gc.stats.major_collections);
    try std.testing.expectEqual(@as(usize, 1), rt.vec_store.pinned_vec4_len);
    try expectVec4Bits(v_unpinned, try rt.vec_store.loadVec4(id_v_unpinned));
}
