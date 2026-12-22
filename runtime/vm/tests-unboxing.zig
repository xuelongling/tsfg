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
    var out = [_]u8{0} ** 32;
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
        .module_id = [_]u8{0xC1} ** 32,
        .abi_hash = [_]u8{0xC2} ** 32,
        .static_schema_hash = [_]u8{0xC3} ** 32,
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

    var mod = try bc.verifyAndPredecode(alloc, bytes, [_]u8{0xC2} ** 32);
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
        .module_id = [_]u8{0xD1} ** 32,
        .abi_hash = [_]u8{0xD2} ** 32,
        .static_schema_hash = [_]u8{0xD3} ** 32,
        .functions = &.{
            .{ .function_id = makeFnId(10), .param_count = 1, .reg_count = 10, .ops = &driver_ops },
            .{ .function_id = makeFnId(11), .param_count = 1, .reg_count = 20, .ops = &scalar_rec_full },
            .{ .function_id = makeFnId(12), .param_count = 0, .reg_count = 4, .ops = &gc_leaf_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, [_]u8{0xD2} ** 32);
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
    // 4 GC safepoints x 9 pure-scalar frames = 36 pure-scalar frames O(1) skipped!
    try std.testing.expect(stats.frames_skipped_pure_scalar >= 36);
    try std.testing.expect(stats.total_live_slots > 0);
    // Massive scan reduction: scanned slots must be well under 50% of total live slots!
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
        .module_id = [_]u8{0xE1} ** 32,
        .abi_hash = [_]u8{0xE2} ** 32,
        .static_schema_hash = [_]u8{0xE3} ** 32,
        .functions = &.{
            .{ .function_id = makeFnId(20), .param_count = 0, .reg_count = 4, .ops = &caller_ops },
            .{ .function_id = makeFnId(21), .param_count = 0, .reg_count = 2, .ops = &make_obj_ops },
            .{ .function_id = makeFnId(22), .param_count = 0, .reg_count = 2, .ops = &force_gc_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, [_]u8{0xE2} ** 32);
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
        .module_id = [_]u8{0xF1} ** 32,
        .abi_hash = [_]u8{0xF2} ** 32,
        .static_schema_hash = [_]u8{0xF3} ** 32,
        .functions = &.{
            .{ .function_id = makeFnId(30), .param_count = 1, .reg_count = 12, .ops = &loop_ops },
            .{ .function_id = makeFnId(31), .param_count = 0, .reg_count = 6, .ops = &oob_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, [_]u8{0xF2} ** 32);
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
        .module_id = [_]u8{0x91} ** 32,
        .abi_hash = [_]u8{0x92} ** 32,
        .static_schema_hash = [_]u8{0x93} ** 32,
        .functions = &.{
            .{ .function_id = makeFnId(40), .param_count = 1, .reg_count = 12, .ops = &bench_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, [_]u8{0x92} ** 32);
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
        .module_id = [_]u8{0xA1} ** 32,
        .abi_hash = [_]u8{0xA2} ** 32,
        .static_schema_hash = [_]u8{0xA3} ** 32,
        .const_pool_f64 = &pool_f64,
        .functions = &.{.{ .function_id = makeFnId(41), .param_count = 1, .reg_count = 8, .ops = &ops }},
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, [_]u8{0xA2} ** 32);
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
        .module_id = [_]u8{0xA4} ** 32,
        .abi_hash = [_]u8{0xA5} ** 32,
        .static_schema_hash = [_]u8{0xA6} ** 32,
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
        .module_id = [_]u8{0xB1} ** 32,
        .abi_hash = [_]u8{0xB2} ** 32,
        .static_schema_hash = [_]u8{0xB3} ** 32,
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
        .module_id = [_]u8{0xB4} ** 32,
        .abi_hash = [_]u8{0xB2} ** 32,
        .static_schema_hash = [_]u8{0xB3} ** 32,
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
            .module_id = [_]u8{0xC1} ** 32,
            .abi_hash = [_]u8{0xC2} ** 32,
            .static_schema_hash = [_]u8{0xC3} ** 32,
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
            .module_id = [_]u8{0xC4} ** 32,
            .abi_hash = [_]u8{0xC5} ** 32,
            .static_schema_hash = [_]u8{0xC6} ** 32,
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
        .module_id = [_]u8{0x55} ** 32,
        .abi_hash = [_]u8{0x01} ** 32,
        .static_schema_hash = [_]u8{0x02} ** 32,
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

    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, [_]u8{0x01} ** 32);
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
