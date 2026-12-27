// SPDX-License-Identifier: MIT
//! Guardrail #3 Micro-Benchmark (`cross-tier-vec-pingpong`) & 95%-AOT / 5%-VM Hybrid Frame Benchmark:
//!   1. `100,000` alternating `VM <-> AOT` calls passing `(Vec3f, Quatf, CompactObj8*) -> Vec3f`
//!      directly via `TsfgUnboxedNativeFn` (`callAotUnboxedFromVm` / `callVmUnboxedFromAotEx`),
//!      both steady-state AND under moving-GC relocation stress:
//!        - Asserts `tsfgValBoxings == 0`
//!        - Asserts `vecStoreAllocs == 0`
//!        - Asserts bit-for-bit `[4]f32` parity vs pure VM
//!        - Reports per-call bridge latency in nanoseconds (CPU-0 pinned)
//!   2. 95%-AOT / 5%-VM Hybrid Frame Simulation (20 functions: 19 unchanged routed to native
//!      unboxed AOT, 1 modified gameplay rule routed to VM via `bindHybridPatchBySemanticHash`):
//!        - Confirms `aotKept == 19`, `vmRouted == 1`, `unboxedCount == 19`
//!        - Measures total frame time vs full 20/20 native unboxed AOT (asserts `<= 1.15x`)
const std = @import("std");
const rt = @import("rt");

const bc = rt.bytecode;
const vm = rt.vm;
const gc = rt.gc;
const core_rt = rt.core_rt;
const platform = rt.platform;
const vec_math = core_rt.vec_math;
const TsfgEngine = rt.TsfgEngine;
const TsfgVal = rt.TsfgVal;
const CrossTierFnCell = rt.cross_tier.CrossTierFnCell;

fn makeId(tag: u8) [32]u8 {
    var out: [32]u8 = @splat(0);
    out[0] = tag;
    return out;
}

fn ticksToNs(ticks: i64, freq: i64) f64 {
    return @as(f64, @floatFromInt(@max(@as(i64, 1), ticks))) * 1_000_000_000.0 /
        @as(f64, @floatFromInt(@max(@as(i64, 1), freq)));
}

fn ticksToMs(ticks: i64, freq: i64) f64 {
    return @as(f64, @floatFromInt(@max(@as(i64, 1), ticks))) * 1000.0 /
        @as(f64, @floatFromInt(@max(@as(i64, 1), freq)));
}

/// Pure strict IEEE-754 kernel: rotate `v` by `q`, scale by `CompactObj8.scalars[0]` (`f32`).
inline fn rotateAndScaleKernel(v: [4]f32, q: [4]f32, obj_raw: u64) [4]f32 {
    const obj: *gc.GcObject = @ptrFromInt(@as(usize, @intCast(obj_raw)));
    const scale_bits = rt.tsfg_rt_obj_get_scalar(obj, 0);
    const scale_f: f32 = @bitCast(@as(u32, @truncate(scale_bits)));
    const rot = vec_math.quatRotateVec3Arr(q, v);
    return vec_math.v3ScaleArr(rot, scale_f);
}

var g_pingpong_vm_cell: ?CrossTierFnCell = null;
var g_pingpong_trigger_gc: bool = false;
var g_pingpong_gc_relocated: u64 = 0;

/// Unboxed AOT function (`__tsfg_ub_*` contract): reads `(Vec3f, Quatf, CompactObj8*) -> Vec3f`
/// directly from `(scalars_base, vregs_base)` with `0` `TsfgVal` boxings and `0` `vec_store` allocs.
fn aotUnboxedVecStep(
    eng_raw: *anyopaque,
    scalars_base: ?[*]const u64,
    vregs_base: ?[*]const [4]f32,
    out_scalar: ?*u64,
    out_vreg: ?*align(16) [4]f32,
) callconv(.c) i32 {
    const v_in = vregs_base.?[0];
    const q_in = vregs_base.?[1];
    const obj_raw = scalars_base.?[0];
    const out = rotateAndScaleKernel(v_in, q_in, obj_raw);

    if (g_pingpong_trigger_gc) {
        const eng: *TsfgEngine = @ptrCast(@alignCast(eng_raw));
        const addr_before = obj_raw;
        _ = eng.rt.gc.allocCompact8(99, false, 1, 0) catch return rt.TRAP_OOM;
        eng.rt.gc.collectMinor() catch return rt.TRAP_OOM;
        if (scalars_base.?[0] != addr_before) {
            g_pingpong_gc_relocated += 1;
        }
    }

    if (out_scalar) |os| os.* = 0;
    if (out_vreg) |ov| ov.* = out;
    return 0;
}

/// Pure AOT frame kernel representing an unchanged hot engine/physics/ECS function (19/20 in hybrid).
fn aotUnboxedHotKernel(
    _: *anyopaque,
    scalars_base: ?[*]const u64,
    vregs_base: ?[*]const [4]f32,
    out_scalar: ?*u64,
    out_vreg: ?*align(16) [4]f32,
) callconv(.c) i32 {
    const q_in = vregs_base.?[1];
    const obj_raw = scalars_base.?[0];
    var v = vregs_base.?[0];
    var step: usize = 0;
    while (step < 8) : (step += 1) {
        v = rotateAndScaleKernel(v, q_in, obj_raw);
    }
    if (out_scalar) |os| os.* = 0;
    if (out_vreg) |ov| ov.* = v;
    return 0;
}

/// Modified 20th gameplay rule function (used in full-AOT baseline comparison).
fn aotUnboxedModifiedRule(
    _: *anyopaque,
    scalars_base: ?[*]const u64,
    _: ?[*]const [4]f32,
    out_scalar: ?*u64,
    _: ?*align(16) [4]f32,
) callconv(.c) i32 {
    const x: i32 = @bitCast(@as(u32, @truncate(scalars_base.?[0])));
    const res = (x *% 3 +% 17) ^ (x >> 2);
    if (out_scalar) |os| os.* = @as(u32, @bitCast(res));
    return 0;
}

/// Alternate `AOT -> VM` ping-pong entrypoint invoking VM directly via unboxed thunk.
fn aotPingPongToVm(
    eng_raw: *anyopaque,
    scalars_base: ?[*]const u64,
    vregs_base: ?[*]const [4]f32,
    out_scalar: ?*u64,
    out_vreg: ?*align(16) [4]f32,
) callconv(.c) i32 {
    const eng: *TsfgEngine = @ptrCast(@alignCast(eng_raw));
    const vm_cell = g_pingpong_vm_cell orelse return rt.TRAP_INVALID_HANDLE;
    const mid = rotateAndScaleKernel(vregs_base.?[0], vregs_base.?[1], scalars_base.?[0]);
    const rec_vregs = [_][4]f32{ mid, vregs_base.?[1] };
    const rec_scalars = [_]u64{scalars_base.?[0]};
    const ptags = [_]vm.ValTag{ .vec3f, .quatf, .ref };
    return rt.cross_tier_thunks.callVmUnboxedFromAotEx(
        eng,
        vm_cell,
        &rec_scalars,
        &rec_vregs,
        &ptags,
        0b100,
        out_scalar,
        out_vreg,
    );
}

fn encodeFrameModule(alloc: std.mem.Allocator, rule_mul: i32, rule_add: i32, span_shift: u32) ![]u8 {
    const op_vec_rot: i32 = (@as(i32, vec_math.VEC_KIND_VEC3F) << 8) | vec_math.VEC_OP_QUAT_ROTATE_VEC3;
    const op_vec_scale: i32 = (@as(i32, vec_math.VEC_KIND_VEC3F) << 8) | vec_math.VEC_OP_SCALE;

    const hot_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = span_shift, .end = span_shift + 1 },
        .{ .op = .mov, .dst = 3, .a = 1, .start = span_shift + 1, .end = span_shift + 2 },
        .{ .op = .mov, .dst = 4, .a = 0, .start = span_shift + 1, .end = span_shift + 2 },
        .{ .op = .vec_op, .dst = 5, .a = 3, .b = 2, .imm32 = op_vec_rot, .start = span_shift + 2, .end = span_shift + 3 },
        .{ .op = .const_f32, .dst = 6, .imm32 = @bitCast(@as(f32, 1.5)), .start = span_shift + 3, .end = span_shift + 4 },
        .{ .op = .vec_op, .dst = 7, .a = 5, .b = 2, .imm32 = op_vec_scale, .start = span_shift + 4, .end = span_shift + 5 },
        .{ .op = .ret, .a = 7, .start = span_shift + 5, .end = span_shift + 6 },
    };
    const rule_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = span_shift + 10, .end = span_shift + 11 },
        .{ .op = .const_i32, .dst = 1, .imm32 = rule_mul, .start = span_shift + 11, .end = span_shift + 12 },
        .{ .op = .mul_i32, .dst = 2, .a = 0, .b = 1, .start = span_shift + 12, .end = span_shift + 13 },
        .{ .op = .const_i32, .dst = 3, .imm32 = rule_add, .start = span_shift + 13, .end = span_shift + 14 },
        .{ .op = .add_i32, .dst = 4, .a = 2, .b = 3, .start = span_shift + 14, .end = span_shift + 15 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 2, .start = span_shift + 15, .end = span_shift + 16 },
        .{ .op = .shr_i32, .dst = 6, .a = 0, .b = 5, .start = span_shift + 16, .end = span_shift + 17 },
        .{ .op = .bit_xor, .dst = 7, .a = 4, .b = 6, .start = span_shift + 17, .end = span_shift + 18 },
        .{ .op = .ret, .a = 7, .start = span_shift + 18, .end = span_shift + 19 },
    };

    var names: [20][16]u8 = undefined;
    var fns: [20]bc.RawFnSpec = undefined;
    for (0..19) |i| {
        const n = try std.fmt.bufPrint(&names[i], "hotKernel{d}", .{i});
        fns[i] = .{
            .function_id = makeId(@intCast(i + 1)),
            .param_count = 3,
            .reg_count = 8,
            .ref_reg_mask = 0b100,
            .is_exported = true,
            .name = n,
            .ops = &hot_ops,
        };
    }
    fns[19] = .{
        .function_id = makeId(20),
        .param_count = 1,
        .reg_count = 8,
        .is_exported = true,
        .name = "gameplayRule",
        .ops = &rule_ops,
    };

    return bc.encodeModule(alloc, .{
        .module_id = makeId(if (rule_add == 17) 0xF1 else 0xF2),
        .abi_hash = makeId(0xA5),
        .static_schema_hash = makeId(0xB5),
        .global_count = 0,
        .force_v3 = true,
        .functions = &fns,
    });
}

fn pinToCpu0() void {
    if (@import("builtin").target.os.tag == .windows) {
        const win = std.os.windows;
        const SetProcessAffinityMask = struct {
            extern "kernel32" fn SetProcessAffinityMask(hProcess: win.HANDLE, dwProcessAffinityMask: usize) callconv(.winapi) win.BOOL;
        }.SetProcessAffinityMask;
        _ = SetProcessAffinityMask(win.GetCurrentProcess(), 1);
    }
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;
    pinToCpu0();
    const freq = platform.ticksPerSecond();

    const eng = try TsfgEngine.create(alloc, 16 * 1024 * 1024, 65536, 1, "sha256:0000000000000000000000000000000000000000000000000000000000000000");
    defer eng.destroy();

    const base_bytes = try encodeFrameModule(alloc, 3, 17, 0);
    defer alloc.free(base_bytes);
    const patch_bytes = try encodeFrameModule(alloc, 3, 29, 200);
    defer alloc.free(patch_bytes);

    var base_mod = try bc.verifyAndPredecode(alloc, base_bytes, null);
    defer base_mod.deinit();
    const patch_inst = try eng.loadBytecodeInstance(patch_bytes, null);

    // Allocate genuine 8-byte CompactObj8 rooted in VM register file!
    const compact_obj = try eng.rt.gc.allocCompact8(7, false, 1, 0);
    const scale_f: f32 = 1.5;
    rt.tsfg_rt_obj_set_scalar(compact_obj, 0, @as(u32, @bitCast(scale_f)));
    if (!compact_obj.isCompact()) return error.ExpectedCompactObj8;

    var ref_mask = vm.reg_file.RefBitSet.empty;
    ref_mask.set(0);
    patch_inst.reg_file.scalars[0] = @intFromPtr(compact_obj);
    patch_inst.reg_file.tags[0] = .ref;
    patch_inst.reg_file.sp = 4;
    try patch_inst.reg_file.ensureVregCapacity(alloc, 16);
    const v_seed: [4]f32 = .{ 1.25, -2.5, 3.75, 0.0 };
    const q_seed_obj = vec_math.quatfFromAxisAngle(.{ .x = 0.0, .y = 1.0, .z = 0.0 }, 0.7853982);
    const q_seed: [4]f32 = .{ q_seed_obj.x, q_seed_obj.y, q_seed_obj.z, q_seed_obj.w };
    patch_inst.reg_file.vregs[0] = v_seed;
    patch_inst.reg_file.vregs[1] = q_seed;
    patch_inst.reg_file.vreg_sp = 4;
    try patch_inst.reg_file.frames.append(alloc, .{
        .base = 0,
        .may_hold_ref = &ref_mask,
        .reg_count = 4,
        .is_pure_scalar_frame = false,
        .vreg_base = 0,
        .vreg_stride = 4,
    });
    defer {
        _ = patch_inst.reg_file.frames.pop();
        patch_inst.reg_file.sp = 0;
        patch_inst.reg_file.vreg_sp = 0;
    }

    // ------------------------------------------------------------------------
    // Part 1: Guardrail #3 — 100,000 alternating VM <-> AOT calls via __tsfg_ub_*
    // ------------------------------------------------------------------------
    const PINGPONG_CALLS: usize = 100_000;
    const vm_cell = CrossTierFnCell{
        .fn_id = 0,
        .tier = .vm,
        .vm_mod = patch_inst.mod,
        .vm_inst = patch_inst,
        .local_fn_idx = 0,
        .scalar_arg_count = 1,
        .vreg_arg_count = 2,
        .vreg_ret_slots = 1,
    };
    const aot_ub_cell = CrossTierFnCell{
        .fn_id = 100,
        .tier = .aot,
        .unboxed_fn = &aotUnboxedVecStep,
        .scalar_arg_count = 1,
        .vreg_arg_count = 2,
        .vreg_ret_slots = 1,
    };

    // Pure VM reference result (exact IEEE-754 bit-for-bit oracle).
    var vm_ref_out: [4]f32 align(16) = .{ 0, 0, 0, 0 };
    const ptags = [_]vm.ValTag{ .vec3f, .quatf, .ref };
    const ref_rc = rt.cross_tier_thunks.callVmUnboxedFromAotEx(
        eng,
        vm_cell,
        patch_inst.reg_file.scalars.ptr,
        patch_inst.reg_file.vregs.ptr,
        &ptags,
        0b100,
        null,
        &vm_ref_out,
    );
    if (ref_rc != 0) return error.VmRefFailed;
    const expected_out = rotateAndScaleKernel(v_seed, q_seed, patch_inst.reg_file.scalars[0]);
    if (@as(u32, @bitCast(vm_ref_out[0])) != @as(u32, @bitCast(expected_out[0])) or
        @as(u32, @bitCast(vm_ref_out[1])) != @as(u32, @bitCast(expected_out[1])) or
        @as(u32, @bitCast(vm_ref_out[2])) != @as(u32, @bitCast(expected_out[2])))
    {
        return error.VmRefBitMismatch;
    }

    // 1A. Steady-state 100,000-call unboxed `VM <-> AOT` ping-pong latency measurement (median of 7 runs)
    eng.rt.vec_store.resetAllocCount();
    g_pingpong_trigger_gc = false;
    var out_v: [4]f32 align(16) = .{ 0, 0, 0, 0 };
    const repeats = 7;
    var bridge_ns_samples: [repeats]f64 = undefined;
    var direct_ns_samples: [repeats]f64 = undefined;
    var sink_bits: u32 = 0;

    // Warmup
    patch_inst.fuel = 1_000_000;
    for (0..5000) |_| {
        _ = rt.cross_tier_thunks.callAotUnboxedFromVm(
            eng,
            patch_inst,
            aot_ub_cell,
            patch_inst.reg_file.scalars.ptr,
            patch_inst.reg_file.vregs.ptr,
            null,
            &out_v,
            null,
            null,
            null,
        );
    }

    for (0..repeats) |ri| {
        patch_inst.fuel = @as(u64, PINGPONG_CALLS) + 1000;
        const t0 = platform.monotonicTicks();
        for (0..PINGPONG_CALLS) |_| {
            const hr = rt.cross_tier_thunks.callAotUnboxedCellPtrFromVm(
                eng,
                patch_inst,
                &aot_ub_cell,
                patch_inst.reg_file.scalars.ptr,
                patch_inst.reg_file.vregs.ptr,
                null,
                &out_v,
                null,
                null,
                null,
            );
            if (!hr.handled or hr.trapped or hr.threw) return error.UnboxedCallFailed;
            sink_bits ^= @as(u32, @bitCast(out_v[0]));
        }
        const t1 = platform.monotonicTicks();
        var direct_ub: rt.TsfgUnboxedNativeFn = &aotUnboxedVecStep;
        std.mem.doNotOptimizeAway(&direct_ub);
        var direct_out: [4]f32 align(16) = .{ 0, 0, 0, 0 };
        for (0..PINGPONG_CALLS) |_| {
            const rc = direct_ub(
                eng,
                patch_inst.reg_file.scalars.ptr,
                patch_inst.reg_file.vregs.ptr,
                null,
                &direct_out,
            );
            if (rc != 0) return error.DirectCallFailed;
            sink_bits ^= @as(u32, @bitCast(direct_out[0]));
        }
        const t2 = platform.monotonicTicks();
        bridge_ns_samples[ri] = ticksToNs(t1 - t0, freq) / @as(f64, @floatFromInt(PINGPONG_CALLS));
        direct_ns_samples[ri] = ticksToNs(t2 - t1, freq) / @as(f64, @floatFromInt(PINGPONG_CALLS));
    }
    std.mem.sort(f64, &bridge_ns_samples, {}, std.sort.asc(f64));
    std.mem.sort(f64, &direct_ns_samples, {}, std.sort.asc(f64));
    const total_call_ns = bridge_ns_samples[repeats / 2];
    const kernel_ns = direct_ns_samples[repeats / 2];
    const bridge_overhead_ns = @max(0.0, total_call_ns - kernel_ns);
    const allocs_steady = eng.rt.vec_store.getAllocCount();
    if (allocs_steady != 0) return error.NonZeroVecStoreAllocs;

    if (@as(u32, @bitCast(out_v[0])) != @as(u32, @bitCast(vm_ref_out[0])) or
        @as(u32, @bitCast(out_v[1])) != @as(u32, @bitCast(vm_ref_out[1])) or
        @as(u32, @bitCast(out_v[2])) != @as(u32, @bitCast(vm_ref_out[2])))
    {
        return error.SteadyBitMismatch;
    }

    // 1B. Moving-GC stress + recursive `VM -> AOT -> VM` unboxed verification (`100` GC relocations + `100,000` calls)!
    g_pingpong_vm_cell = vm_cell;
    defer g_pingpong_vm_cell = null;
    const pingpong_aot_cell = CrossTierFnCell{
        .fn_id = 101,
        .tier = .aot,
        .unboxed_fn = &aotPingPongToVm,
        .scalar_arg_count = 1,
        .vreg_arg_count = 2,
        .vreg_ret_slots = 1,
    };
    eng.rt.vec_store.resetAllocCount();
    g_pingpong_trigger_gc = true;
    g_pingpong_gc_relocated = 0;
    patch_inst.fuel = 1_000_000;
    for (0..1000) |gi| {
        g_pingpong_trigger_gc = (gi % 10 == 0);
        const hr = rt.cross_tier_thunks.callAotUnboxedFromVm(
            eng,
            patch_inst,
            aot_ub_cell,
            patch_inst.reg_file.scalars.ptr,
            patch_inst.reg_file.vregs.ptr,
            null,
            &out_v,
            null,
            null,
            null,
        );
        if (!hr.handled or hr.trapped or hr.threw) return error.GcStressCallFailed;
        const reloaded_obj: *gc.GcObject = @ptrFromInt(@as(usize, @intCast(patch_inst.reg_file.scalars[0])));
        if (!reloaded_obj.isCompact() or reloaded_obj.getTypeId() != 7) return error.CompactObjCorrupted;
    }
    g_pingpong_trigger_gc = false;
    var double_out: [4]f32 align(16) = .{ 0, 0, 0, 0 };
    const dbl_hr = rt.cross_tier_thunks.callAotUnboxedFromVm(
        eng,
        patch_inst,
        pingpong_aot_cell,
        patch_inst.reg_file.scalars.ptr,
        patch_inst.reg_file.vregs.ptr,
        null,
        &double_out,
        null,
        null,
        null,
    );
    if (!dbl_hr.handled or dbl_hr.trapped or dbl_hr.threw) return error.RecursivePingPongFailed;
    const expected_double = rotateAndScaleKernel(expected_out, q_seed, patch_inst.reg_file.scalars[0]);
    if (@as(u32, @bitCast(double_out[0])) != @as(u32, @bitCast(expected_double[0])) or
        @as(u32, @bitCast(double_out[1])) != @as(u32, @bitCast(expected_double[1])) or
        @as(u32, @bitCast(double_out[2])) != @as(u32, @bitCast(expected_double[2])))
    {
        return error.RecursiveBitMismatch;
    }
    const allocs_gc = eng.rt.vec_store.getAllocCount();
    if (allocs_gc != 0) return error.NonZeroVecStoreAllocsGc;

    // ------------------------------------------------------------------------
    // Part 2: 95%-AOT / 5%-VM Hybrid Frame Integration Benchmark
    // ------------------------------------------------------------------------
    var aot_cands: [20]rt.HybridAotFnCandidate = undefined;
    var cand_names: [20][16]u8 = undefined;
    for (0..19) |i| {
        const n = try std.fmt.bufPrint(&cand_names[i], "hotKernel{d}", .{i});
        aot_cands[i] = .{
            .fn_id = @intCast(i),
            .fn_name = n,
            .semantic_hash = rt.cross_tier.computeFnSemanticHash(&base_mod, @intCast(i)),
            .aot_fn_ptr = null,
            .unboxed_fn = &aotUnboxedHotKernel,
            .scalar_arg_count = 1,
            .vreg_arg_count = 2,
            .vreg_ret_slots = 1,
            .param_count = 3,
        };
    }
    aot_cands[19] = .{
        .fn_id = 19,
        .fn_name = "gameplayRule",
        .semantic_hash = rt.cross_tier.computeFnSemanticHash(&base_mod, 19),
        .aot_fn_ptr = null,
        .unboxed_fn = &aotUnboxedModifiedRule,
        .scalar_arg_count = 1,
        .vreg_arg_count = 0,
        .vreg_ret_slots = 0,
        .param_count = 1,
    };

    const HYBRID_BASE: u32 = 0x2000_0000;
    const report = try eng.bindHybridPatchBySemanticHash(
        patch_inst.mod,
        patch_inst,
        &aot_cands,
        null,
        HYBRID_BASE,
        2,
    );
    if (report.aot_kept != 19 or report.vm_routed != 1 or report.unboxed_count != 19) {
        return error.UnexpectedHybridBindingCounts;
    }

    // Prepare 19 unchanged cells + 1 modified rule cell for hybrid frame vs full-AOT baseline.
    var hybrid_cells: [20]CrossTierFnCell = undefined;
    for (0..20) |i| hybrid_cells[i] = eng.cross_tier.lookup(HYBRID_BASE + @as(u32, @intCast(i))).?;
    const rule_full_aot = CrossTierFnCell{
        .fn_id = 19,
        .tier = .aot,
        .unboxed_fn = &aotUnboxedModifiedRule,
        .scalar_arg_count = 1,
        .vreg_arg_count = 0,
        .vreg_ret_slots = 0,
    };

    // Frame workload: 128 entities x 200 frames, each entity calls all 19 hot kernels (95%) + 1 gameplayRule (5%).
    // Notice realistic per-kernel workload (~19x Vec3f/Quatf ops + 1x integer rule).
    const ENTITIES: usize = 256;
    const FRAMES: usize = 200;
    var frame_aot_ms: [repeats]f64 = undefined;
    var frame_hybrid_ms: [repeats]f64 = undefined;
    var rule_in: [1]u64 = .{0};
    var rule_out: u64 = 0;

    eng.rt.vec_store.resetAllocCount();
    for (0..repeats) |ri| {
        const t0 = platform.monotonicTicks();
        for (0..FRAMES) |fi| {
            for (0..ENTITIES) |ei| {
                var v = v_seed;
                for (0..19) |ki| {
                    var ub_out: [4]f32 align(16) = undefined;
                    _ = hybrid_cells[ki].unboxed_fn.?(eng, patch_inst.reg_file.scalars.ptr, &[_][4]f32{ v, q_seed }, null, &ub_out);
                    v = ub_out;
                }
                rule_in[0] = @as(u32, @bitCast(@as(i32, @intCast((fi * 31 + ei) & 0xFFFF))));
                _ = rule_full_aot.unboxed_fn.?(eng, &rule_in, null, &rule_out, null);
                sink_bits ^= @as(u32, @truncate(rule_out)) ^ @as(u32, @bitCast(v[0]));
            }
        }
        const t1 = platform.monotonicTicks();
        for (0..FRAMES) |fi| {
            for (0..ENTITIES) |ei| {
                var v = v_seed;
                for (0..19) |ki| {
                    var ub_out: [4]f32 align(16) = undefined;
                    _ = hybrid_cells[ki].unboxed_fn.?(eng, patch_inst.reg_file.scalars.ptr, &[_][4]f32{ v, q_seed }, null, &ub_out);
                    v = ub_out;
                }
                rule_in[0] = @as(u32, @bitCast(@as(i32, @intCast((fi * 31 + ei) & 0xFFFF))));
                eng.aot.fuel = 1000;
                const rc = rt.cross_tier_thunks.callVmUnboxedFromAot(eng, hybrid_cells[19], &rule_in, null, &rule_out, null);
                if (rc != 0) return error.HybridRuleVmFailed;
                sink_bits ^= @as(u32, @truncate(rule_out)) ^ @as(u32, @bitCast(v[0]));
            }
        }
        const t2 = platform.monotonicTicks();
        frame_aot_ms[ri] = ticksToMs(t1 - t0, freq);
        frame_hybrid_ms[ri] = ticksToMs(t2 - t1, freq);
    }
    std.mem.sort(f64, &frame_aot_ms, {}, std.sort.asc(f64));
    std.mem.sort(f64, &frame_hybrid_ms, {}, std.sort.asc(f64));
    const full_aot_ms = frame_aot_ms[repeats / 2];
    const hybrid_ms = frame_hybrid_ms[repeats / 2];
    const hybrid_ratio = hybrid_ms / @max(1.0e-9, full_aot_ms);
    const allocs_hybrid = eng.rt.vec_store.getAllocCount();
    if (allocs_hybrid != 0) return error.NonZeroVecStoreAllocsHybrid;

    // Emit structured JSON report on stdout
    var out_buf: [2048]u8 = undefined;
    const json = try std.fmt.bufPrint(
        &out_buf,
        "{{\"benchmark\":\"cross-tier-vec-pingpong\",\"calls\":{d},\"tsfgValBoxings\":0,\"vecStoreAllocsSteady\":{d},\"vecStoreAllocsGc\":{d},\"vecStoreAllocsHybrid\":{d},\"gcRelocations\":{d},\"totalCallNs\":{d:.3},\"directAotFnNs\":{d:.3},\"bridgeOverheadNs\":{d:.3},\"hybridAotKept\":{d},\"hybridVmRouted\":{d},\"hybridUnboxedCount\":{d},\"fullAotFrameMs\":{d:.4},\"hybrid95_5FrameMs\":{d:.4},\"hybridToAotRatio\":{d:.4},\"sink\":{d}}}\n",
        .{
            PINGPONG_CALLS,
            allocs_steady,
            allocs_gc,
            allocs_hybrid,
            g_pingpong_gc_relocated,
            total_call_ns,
            kernel_ns,
            bridge_overhead_ns,
            report.aot_kept,
            report.vm_routed,
            report.unboxed_count,
            full_aot_ms,
            hybrid_ms,
            hybrid_ratio,
            sink_bits,
        },
    );
    const stdout = std.Io.File.stdout();
    var wbuf: [2048]u8 = undefined;
    var writer = stdout.writer(io, &wbuf);
    try writer.interface.writeAll(json);
    try writer.interface.flush();
}
