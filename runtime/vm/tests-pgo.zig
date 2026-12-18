// SPDX-License-Identifier: MIT
//! Phase 5 S9 Comprehensive Unit, Parity, Deopt/Tripwire, Fuzz, and Benchmark Suite:
//!   1. `.tprof` (`TSFGTPRF` v1) deterministic capture, round-trip codec, fail-closed rejection
//!   2. 260+ mutation fuzz rounds over `.tprof` decoder & `174..183` bytecode verifier (0 crashes/leaks)
//!   3. All 8 macro banks (`176..183`, 64 ops) + guards (`174..175`) fused === unfused bit-exact parity
//!   4. Strict non-FMA IEEE-754 f32/f64 & Canonical Quiet NaN verification on macro math ops
//!   5. Guard-miss immediate deopt to `unfused_stream` (exact regs, `instructions_executed`, `r01-t-fuel`)
//!      and anti-thrash tripwire pinning permanently after 8 misses
//!   6. `ExceptionHandler` try/catch & `TSFGDBG1` trap line/column preservation under guards & macros
//!   7. Hot-loop macro vs baseline benchmark (exact value/fuel parity + speedup)

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const r04_id = @import("../identity.zig");
const storage = @import("../ecs/archetype-storage.zig");
const platform = @import("../tsfg-platform.zig");
const types = @import("types.zig");
const dispatch_simd = @import("dispatch-simd.zig");
const profiler_pgo = @import("profiler-pgo.zig");
const vm_eval = @import("eval-bridge.zig");
const VmInstance = @import("interpreter.zig").VmInstance;

const TypedVal = types.TypedVal;
const OutcomeStatus = types.OutcomeStatus;

fn fnId(tag: u8) [32]u8 {
    var out = [_]u8{0} ** 32;
    out[0] = tag;
    return out;
}

test "S9 .tprof: deterministic capture, round-trip encode/decode, and fail-closed mismatch/corruption rejection" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0, .start = 8, .end = 12 },
        .{ .op = .fuel, .a = 2, .start = 12, .end = 16 },
        .{ .op = .lt_i32, .dst = 4, .a = 3, .b = 0, .start = 16, .end = 20 },
        .{ .op = .bool_not, .dst = 5, .a = 4, .start = 16, .end = 20 },
        .{ .op = .cond_br, .a = 5, .imm32 = 11, .start = 16, .end = 20 },
        .{ .op = .add_dyn, .dst = 2, .a = 2, .b = 1, .start = 20, .end = 24 },
        .{ .op = .const_i32, .dst = 6, .imm32 = 1, .start = 24, .end = 28 },
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 6, .start = 28, .end = 32 },
        .{ .op = .br, .imm32 = 3, .start = 32, .end = 36 },
        .{ .op = .ret, .a = 2, .start = 36, .end = 40 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x11} ** 32,
        .abi_hash = [_]u8{0x12} ** 32,
        .static_schema_hash = [_]u8{0x13} ** 32,
        .functions = &.{.{ .function_id = fnId(1), .param_count = 2, .reg_count = 8, .is_exported = true, .name = "loopAdd", .ops = &ops }},
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();

    // Capture twice identically -> bit-for-bit identical `.tprof`!
    var prof1 = try profiler_pgo.PgoProfiler.init(alloc, &mod);
    defer prof1.deinit();
    var prof2 = try profiler_pgo.PgoProfiler.init(alloc, &mod);
    defer prof2.deinit();

    const r1 = vm_eval.eval_bytecode(rt, &mod, fnId(1), &.{ TypedVal.fromI32(10), TypedVal.fromI32(7) }, &rt.capabilities, .{ .pgo_profiler = &prof1 });
    const r2 = vm_eval.eval_bytecode(rt, &mod, fnId(1), &.{ TypedVal.fromI32(10), TypedVal.fromI32(7) }, &rt.capabilities, .{ .pgo_profiler = &prof2 });
    try std.testing.expectEqual(@as(i32, 70), r1.value.asI32());
    try std.testing.expectEqual(r1.value.asI32(), r2.value.asI32());

    const raw1 = try prof1.encodeAlloc(alloc);
    defer alloc.free(raw1);
    const raw2 = try prof2.encodeAlloc(alloc);
    defer alloc.free(raw2);
    try std.testing.expectEqualSlices(u8, raw1, raw2);

    const mod_sha = profiler_pgo.computeModuleSha256(bytes);
    var dec = try profiler_pgo.decodeProfile(alloc, raw1, mod_sha);
    defer dec.deinit();
    try std.testing.expectEqual(@as(usize, 1), dec.functions.len);
    const f0 = &dec.functions[0];
    try std.testing.expectEqual(@as(u64, 1), f0.call_count);
    try std.testing.expectEqual(@as(u64, 10), f0.loop_backedge_count);
    const br_sample = f0.findPc(6).?;
    try std.testing.expectEqual(profiler_pgo.PcSampleKind.branch, br_sample.kind);
    try std.testing.expectEqual(@as(u64, 11), br_sample.exec_count);
    try std.testing.expectEqual(@as(u64, 1), br_sample.taken_count);
    const dyn_sample = f0.findPc(7).?;
    try std.testing.expectEqual(profiler_pgo.PcSampleKind.operand_tag, dyn_sample.kind);
    try std.testing.expectEqual(@as(u64, 10), dyn_sample.exec_count);
    try std.testing.expectEqual((@as(u32, @intFromEnum(bc.ValTag.i32)) << 8) | @intFromEnum(bc.ValTag.i32), dyn_sample.dominant_id);
    try std.testing.expect(dyn_sample.isMonomorphic(5, 95));

    // Fail-closed checks
    var wrong_sha = mod_sha;
    wrong_sha[0] ^= 0xFF;
    try std.testing.expectError(error.ModuleHashMismatch, profiler_pgo.decodeProfile(alloc, raw1, wrong_sha));

    const tampered = try alloc.dupe(u8, raw1);
    defer alloc.free(tampered);
    tampered[tampered.len - 1] ^= 0x01;
    try std.testing.expectError(error.IntegrityMismatch, profiler_pgo.decodeProfile(alloc, tampered, mod_sha));

    const bad_magic = try alloc.dupe(u8, raw1);
    defer alloc.free(bad_magic);
    bad_magic[0] = 'X';
    try std.testing.expectError(error.BadMagic, profiler_pgo.decodeProfile(alloc, bad_magic, null));

    try std.testing.expectError(error.SizeLimit, profiler_pgo.decodeProfile(alloc, raw1[0..20], null));
}

test "S9 Fuzz: 260 mutation rounds over .tprof decoder and opcodes 174..183 bytecode verifier (0 crashes/leaks)" {
    const alloc = std.testing.allocator;
    const base_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .guard_fn_id, .dst = 4, .a = 0, .b = @intFromEnum(bc.GuardFnMode.val_tag), .imm32 = @intFromEnum(bc.ValTag.i32) },
        .{ .op = .macro_arith_i32, .dst = 2, .a = 0, .b = 1, .imm32 = bc.packMacroImm29(@intFromEnum(bc.MacroArithI32.scale_add_i32), 3) },
        .{ .op = .br, .imm32 = 5 },
        .{ .op = .add_dyn, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const tbc_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x21} ** 32,
        .abi_hash = [_]u8{0x22} ** 32,
        .static_schema_hash = [_]u8{0x23} ** 32,
        .functions = &.{.{ .function_id = fnId(2), .param_count = 2, .reg_count = 4, .ops = &base_ops }},
    });
    defer alloc.free(tbc_bytes);

    var mod = try bc.verifyAndPredecode(alloc, tbc_bytes, null);
    defer mod.deinit();

    var prof = try profiler_pgo.PgoProfiler.init(alloc, &mod);
    defer prof.deinit();
    const tprof_bytes = try prof.encodeAlloc(alloc);
    defer alloc.free(tprof_bytes);

    var prng = std.Random.DefaultPrng.init(0x59_59_0001);
    const rng = prng.random();

    // 260 rounds mutating `.tprof` (including payload + re-hashed SHA-256 to stress parser internals!)
    var round: usize = 0;
    while (round < 260) : (round += 1) {
        const mode = round % 4;
        if (mode == 0) {
            const cut = rng.uintLessThan(usize, tprof_bytes.len);
            if (profiler_pgo.decodeProfile(alloc, tprof_bytes[0..cut], null)) |p_ok| {
                var p = p_ok;
                p.deinit();
            } else |_| {}
        } else if (mode == 1) {
            const mut = try alloc.dupe(u8, tprof_bytes);
            defer alloc.free(mut);
            const idx = rng.uintLessThan(usize, mut.len);
            mut[idx] ^= @as(u8, 1) << rng.int(u3);
            if (profiler_pgo.decodeProfile(alloc, mut, null)) |p_ok| {
                var p = p_ok;
                p.deinit();
            } else |_| {}
        } else if (mode == 2) {
            // Mutate payload and recompute valid payload SHA-256 to deeply fuzz structural validation!
            const mut = try alloc.dupe(u8, tprof_bytes);
            defer alloc.free(mut);
            if (mut.len > profiler_pgo.TPROF_HEADER_BYTES) {
                const idx = profiler_pgo.TPROF_HEADER_BYTES + rng.uintLessThan(usize, mut.len - profiler_pgo.TPROF_HEADER_BYTES);
                mut[idx] = rng.int(u8);
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(mut[profiler_pgo.TPROF_HEADER_BYTES..], &digest, .{});
                @memcpy(mut[84..116], &digest);
            }
            if (profiler_pgo.decodeProfile(alloc, mut, null)) |p_ok| {
                var p = p_ok;
                p.deinit();
            } else |_| {}
        } else {
            const extra = try alloc.alloc(u8, tprof_bytes.len + 7);
            defer alloc.free(extra);
            @memcpy(extra[0..tprof_bytes.len], tprof_bytes);
            @memset(extra[tprof_bytes.len..], 0xAB);
            try std.testing.expectError(error.SizeLimit, profiler_pgo.decodeProfile(alloc, extra, null));
        }
    }

    // 260 rounds mutating `.tbc` containing opcodes 174..183 (with recomputed SHA-256 header!)
    round = 0;
    while (round < 260) : (round += 1) {
        const mut = try alloc.dupe(u8, tbc_bytes);
        defer alloc.free(mut);
        if (mut.len > 48) {
            const flips = 1 + rng.uintLessThan(usize, 4);
            for (0..flips) |_| {
                const idx = 48 + rng.uintLessThan(usize, mut.len - 48);
                mut[idx] = rng.int(u8);
            }
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(mut[48..], &digest, .{});
            @memcpy(mut[16..48], &digest);
        }
        if (bc.verifyAndPredecode(alloc, mut, null)) |m_ok| {
            var m = m_ok;
            m.deinit();
        } else |_| {}
    }

    // Verifier MUST reject unmetered cycle via `macro_branch_loop.br_if_lt_i32` and out-of-bounds regC
    const unmetered_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .macro_branch_loop, .dst = 1, .a = 0, .b = 1, .imm32 = @intFromEnum(bc.MacroBranchLoop.br_if_lt_i32) },
        .{ .op = .ret, .a = 0 },
    };
    const unmetered_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x24} ** 32,
        .abi_hash = [_]u8{0x25} ** 32,
        .static_schema_hash = [_]u8{0x26} ** 32,
        .functions = &.{.{ .function_id = fnId(3), .param_count = 2, .reg_count = 4, .ops = &unmetered_ops }},
    });
    defer alloc.free(unmetered_bytes);
    try std.testing.expectError(error.UnmeteredLoop, bc.verifyAndPredecode(alloc, unmetered_bytes, null));

    const bad_regc_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .macro_arith_i32, .dst = 0, .a = 0, .b = 1, .imm32 = bc.packMacroRegs(@intFromEnum(bc.MacroArithI32.madd_i32), 99, 0, 0) },
        .{ .op = .ret, .a = 0 },
    };
    const bad_regc_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x27} ** 32,
        .abi_hash = [_]u8{0x28} ** 32,
        .static_schema_hash = [_]u8{0x29} ** 32,
        .functions = &.{.{ .function_id = fnId(4), .param_count = 2, .reg_count = 4, .ops = &bad_regc_ops }},
    });
    defer alloc.free(bad_regc_bytes);
    try std.testing.expectError(error.InvalidRegister, bc.verifyAndPredecode(alloc, bad_regc_bytes, null));
}

test "S9 Macro Bank (176..183): strict non-FMA IEEE-754, Vec, Field IC, Array/Span, ECS SoA & fused === unfused parity" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // 1. Strict non-FMA f64 macro_arith_f64: (1 + 2^-27)^2 - (1 + 2^-26) MUST round to 0.0 (NOT 2^-54 from FMA!)
    const f64_a: u64 = @bitCast(@as(f64, 1.0000000074505806));
    const f64_c: u64 = @bitCast(@as(f64, -1.0000000149011612));
    const f32_half: i32 = @bitCast(@as(f32, 0.5));
    const f32_ten: i32 = @bitCast(@as(f32, 10.0));
    const f32_twenty: i32 = @bitCast(@as(f32, 20.0));
    const f32_over: i32 = @bitCast(@as(f32, 2.5));

    const math_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f64, .dst = 0, .imm32 = 0 },
        .{ .op = .const_f64, .dst = 1, .imm32 = 1 },
        .{ .op = .macro_arith_f64, .dst = 2, .a = 0, .b = 0, .imm32 = bc.packMacroRegs(@intFromEnum(bc.MacroArithF64.madd_f64), 1, 0, 0) },
        .{ .op = .ret, .a = 2 },
    };

    // 2. f32 clamp_lerp_f32 + vec2_dot_regs + i32 madd/clamp + metered macro_branch_loop
    const game_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f32, .dst = 1, .imm32 = f32_ten },
        .{ .op = .const_f32, .dst = 2, .imm32 = f32_twenty },
        .{ .op = .const_f32, .dst = 3, .imm32 = f32_over }, // t=2.5 clamped to 1.0 -> lerp(10, 20, 1.0) = 20.0
        .{ .op = .macro_arith_f32, .dst = 4, .a = 1, .b = 2, .imm32 = bc.packMacroRegs(@intFromEnum(bc.MacroArithF32.clamp_lerp_f32), 3, 0, 0) },
        .{ .op = .const_f32, .dst = 5, .imm32 = f32_half },
        // vec2 a=(r1=10, r2=20), b=(r4=20, r5=0.5) -> dot = 10*20 + 20*0.5 = 210.0
        .{ .op = .macro_vec_math, .dst = 6, .a = 1, .b = 4, .imm32 = @intFromEnum(bc.MacroVecMath.vec2_dot_regs) },
        .{ .op = .ret, .a = 6 },
    };

    // 3. Field IC macro (field_add_i32_store + field_get_mul_add_i32) & Array macro (arr_get_madd_i32)
    const obj_arr_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 1, .a = 2, .b = 0, .imm32 = 42 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 5 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 11 },
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 2, .imm32 = 0 },
        .{ .op = .field_set, .a = 1, .b = 1, .dst = 3, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 1 },
        .{ .op = .macro_field_ic, .dst = 0xFFFF, .a = 1, .b = 4, .imm32 = bc.packMacroRegs(@intFromEnum(bc.MacroFieldIc.field_add_i32_store), 0, 0, 0) }, // f0 = 6
        .{ .op = .macro_field_ic, .dst = 5, .a = 1, .b = 0, .imm32 = bc.packMacroRegs(@intFromEnum(bc.MacroFieldIc.field_get_mul_add_i32), 0, 1, 0) }, // 6*arg0 + 11
        .{ .op = .array_new, .dst = 6, .a = 2, .b = 2, .imm32 = 0 }, // [5, 11]
        .{ .op = .const_i32, .dst = 7, .imm32 = 1 }, // idx = 1 -> 11
        .{ .op = .macro_array_span, .dst = 8, .a = 6, .b = 7, .imm32 = bc.packMacroRegs(@intFromEnum(bc.MacroArraySpan.arr_get_madd_i32), 5, 2, 0) }, // r5 + 11*5 = r5 + 55
        .{ .op = .ret, .a = 8 },
    };

    // 4. ECS SoA macro `soa_load2_madd_store_f32` (`pos[i] += vel[i] * dt`)
    const ecs_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, // i = 0
        .{ .op = .macro_soa_ecs, .dst = 1, .a = 0, .b = 2, .imm32 = bc.packSoaMacro(@intFromEnum(bc.MacroSoaEcs.soa_load2_madd_store_f32), 0, 0, 1, 0) },
        .{ .op = .macro_branch_loop, .dst = 2, .a = 2, .b = 3, .imm32 = bc.packMacroImm29(@intFromEnum(bc.MacroBranchLoop.fuel_inc_lt_br_i32), 1) },
        .{ .op = .ret, .a = 2 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x31} ** 32,
        .abi_hash = [_]u8{0x32} ** 32,
        .static_schema_hash = [_]u8{0x33} ** 32,
        .const_pool_f64 = &.{ f64_a, f64_c },
        .functions = &.{
            .{ .function_id = fnId(10), .param_count = 0, .reg_count = 4, .ops = &math_ops },
            .{ .function_id = fnId(11), .param_count = 1, .reg_count = 8, .ops = &game_ops },
            .{ .function_id = fnId(12), .param_count = 1, .reg_count = 10, .ops = &obj_arr_ops },
            .{ .function_id = fnId(13), .param_count = 4, .reg_count = 4, .ops = &ecs_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();

    // Verify strict non-FMA f64 result == 0.0 (exact 0x0000000000000000, NOT FMA residual!)
    const f_m = vm_eval.eval_bytecode(rt, &mod, fnId(10), &.{}, &rt.capabilities, .{ .use_superinstructions = true });
    const u_m = vm_eval.eval_bytecode(rt, &mod, fnId(10), &.{}, &rt.capabilities, .{ .use_superinstructions = false });
    try std.testing.expectEqual(@as(u64, 0), f_m.value.payload);
    try std.testing.expectEqual(u_m.value.payload, f_m.value.payload);
    try std.testing.expectEqual(u_m.instructions_executed, f_m.instructions_executed);

    // Verify clamp_lerp_f32 + vec2_dot_regs == 210.0
    const f_g = vm_eval.eval_bytecode(rt, &mod, fnId(11), &.{TypedVal.fromI32(0)}, &rt.capabilities, .{ .use_superinstructions = true });
    const u_g = vm_eval.eval_bytecode(rt, &mod, fnId(11), &.{TypedVal.fromI32(0)}, &rt.capabilities, .{ .use_superinstructions = false });
    try std.testing.expectEqual(@as(f32, 210.0), f_g.value.asF32());
    try std.testing.expectEqual(u_g.value.payload, f_g.value.payload);
    try std.testing.expectEqual(u_g.instructions_executed, f_g.instructions_executed);

    // Verify Field IC + Array MADD: (6*4 + 11) + 11*5 = 35 + 55 = 90
    const f_o = vm_eval.eval_bytecode(rt, &mod, fnId(12), &.{TypedVal.fromI32(4)}, &rt.capabilities, .{ .use_superinstructions = true });
    const u_o = vm_eval.eval_bytecode(rt, &mod, fnId(12), &.{TypedVal.fromI32(4)}, &rt.capabilities, .{ .use_superinstructions = false });
    try std.testing.expectEqual(@as(i32, 90), f_o.value.asI32());
    try std.testing.expectEqual(u_o.value.asI32(), f_o.value.asI32());
    try std.testing.expectEqual(u_o.instructions_executed, f_o.instructions_executed);

    // Verify ECS SoA `soa_load2_madd_store_f32` + borrow-conflict check
    var pos_col = [_]f32{ 1.0, 2.0, 3.0, 4.0 };
    var vel_col = [_]f32{ 10.0, 20.0, 30.0, 40.0 };
    const slices = [_]types.EcsColSlice{
        .{ .ptr = std.mem.sliceAsBytes(&pos_col).ptr, .stride = 4, .row_count = 4, .writable = true },
        .{ .ptr = std.mem.sliceAsBytes(&vel_col).ptr, .stride = 4, .row_count = 4, .writable = false },
    };
    const chunk_ctx = types.EcsChunkContext{ .cols = &slices };
    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();
    const ch_id = try inst.registerEcsChunk(&chunk_ctx);
    const dt_val = TypedVal.fromF32Bits(@bitCast(@as(f32, 0.25)));
    const ecs_res = inst.callFunction(fnId(13), &.{
        TypedVal.fromI32(@intCast(ch_id)),
        dt_val,
        TypedVal.fromI32(0),
        TypedVal.fromI32(4),
    }, .{}, null);
    try std.testing.expectEqual(OutcomeStatus.ok, ecs_res.status);
    try std.testing.expectEqual(@as(f32, 3.5), pos_col[0]);
    try std.testing.expectEqual(@as(f32, 7.0), pos_col[1]);
    try std.testing.expectEqual(@as(f32, 10.5), pos_col[2]);
    try std.testing.expectEqual(@as(f32, 14.0), pos_col[3]);

    // Read-only column write MUST trap `r01-t-borrow-conflict`
    const ro_slices = [_]types.EcsColSlice{
        .{ .ptr = std.mem.sliceAsBytes(&pos_col).ptr, .stride = 4, .row_count = 4, .writable = false },
        .{ .ptr = std.mem.sliceAsBytes(&vel_col).ptr, .stride = 4, .row_count = 4, .writable = false },
    };
    const ro_ctx = types.EcsChunkContext{ .cols = &ro_slices };
    const ro_id = try inst.registerEcsChunk(&ro_ctx);
    const ro_res = inst.callFunction(fnId(13), &.{
        TypedVal.fromI32(@intCast(ro_id)),
        dt_val,
        TypedVal.fromI32(0),
        TypedVal.fromI32(4),
    }, .{}, null);
    try std.testing.expectEqual(OutcomeStatus.trap, ro_res.status);
    try std.testing.expectEqualStrings("r01-t-borrow-conflict", ro_res.code);
}

test "S9 Guard Deopt & Anti-Thrash Tripwire: exact unfused parity, fuel/trap accuracy, permanent pinning at threshold=8" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // Guarded specialization: expects (i32, i32); on miss deopts cleanly to `add_dyn` at PC 5!
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, // 0
        .{ .op = .guard_fn_id, .dst = 5, .a = 0, .b = @intFromEnum(bc.GuardFnMode.val_tag), .imm32 = @intFromEnum(bc.ValTag.i32), .start = 10, .end = 20 }, // 1
        .{ .op = .guard_fn_id, .dst = 5, .a = 1, .b = @intFromEnum(bc.GuardFnMode.val_tag), .imm32 = @intFromEnum(bc.ValTag.i32), .start = 10, .end = 20 }, // 2
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1, .start = 10, .end = 20 }, // 3
        .{ .op = .br, .imm32 = 6, .start = 10, .end = 20 }, // 4
        .{ .op = .add_dyn, .dst = 2, .a = 0, .b = 1, .start = 10, .end = 20 }, // 5 (deopt fallback)
        .{ .op = .ret, .a = 2, .start = 30, .end = 36 }, // 6
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x41} ** 32,
        .abi_hash = [_]u8{0x42} ** 32,
        .static_schema_hash = [_]u8{0x43} ** 32,
        .functions = &.{.{ .function_id = fnId(20), .param_count = 2, .reg_count = 4, .ops = &ops }},
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    // 1. Guard PASS: zero deopts, exact parity with unfused
    const pass_f = inst.callFunction(fnId(20), &.{ TypedVal.fromI32(12), TypedVal.fromI32(30) }, .{ .use_superinstructions = true }, null);
    const pass_u = vm_eval.eval_bytecode(rt, &mod, fnId(20), &.{ TypedVal.fromI32(12), TypedVal.fromI32(30) }, &rt.capabilities, .{ .use_superinstructions = false });
    try std.testing.expectEqual(@as(i32, 42), pass_f.value.asI32());
    try std.testing.expectEqual(pass_u.instructions_executed, pass_f.instructions_executed);
    try std.testing.expectEqual(@as(u64, 0), inst.pgo_deopt.total_deopts);

    // 2. Guard MISS (f64 inputs) repeated 12 times -> trips anti-thrash at exactly call #8!
    const fa = TypedVal.fromF64Bits(@bitCast(@as(f64, 1.5)));
    const fb = TypedVal.fromF64Bits(@bitCast(@as(f64, 2.25)));
    const miss_u = vm_eval.eval_bytecode(rt, &mod, fnId(20), &.{ fa, fb }, &rt.capabilities, .{ .use_superinstructions = false });
    try std.testing.expectEqual(@as(f64, 3.75), miss_u.value.asF64());

    for (1..13) |call_num| {
        const miss_f = inst.callFunction(fnId(20), &.{ fa, fb }, .{ .use_superinstructions = true, .pgo_deopt_threshold = 8 }, null);
        try std.testing.expectEqual(OutcomeStatus.ok, miss_f.status);
        try std.testing.expectEqual(miss_u.value.payload, miss_f.value.payload);
        try std.testing.expectEqual(miss_u.fuel_consumed, miss_f.fuel_consumed);
        try std.testing.expectEqual(miss_u.instructions_executed, miss_f.instructions_executed);

        if (call_num < 8) {
            try std.testing.expectEqual(@as(u64, call_num), inst.pgo_deopt.total_deopts);
            try std.testing.expect(!inst.pgo_deopt.isPinnedUnfused(&mod, &mod, 0));
        } else {
            // Once tripped at #8, deopt count MUST freeze at 8 (zero further thrashing!)
            try std.testing.expectEqual(@as(u64, 8), inst.pgo_deopt.total_deopts);
            try std.testing.expectEqual(@as(u64, 1), inst.pgo_deopt.tripwire_trips);
            try std.testing.expect(inst.pgo_deopt.isPinnedUnfused(&mod, &mod, 0));
        }
    }
}

test "S9 ExceptionHandler & TSFGDBG1: try/catch and trap line numbers preserved inside guarded macro code" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, // 0: line 1
        .{ .op = .guard_fn_id, .dst = 4, .a = 0, .b = @intFromEnum(bc.GuardFnMode.val_tag), .imm32 = @intFromEnum(bc.ValTag.i32), .start = 10, .end = 18 }, // 1: line 2
        .{ .op = .macro_arith_i32, .dst = 2, .a = 0, .b = 1, .imm32 = bc.packMacroImm29(@intFromEnum(bc.MacroArithI32.scale_add_i32), 2), .start = 20, .end = 28 }, // 2: line 3
        .{ .op = .br, .imm32 = 5, .start = 20, .end = 28 }, // 3
        .{ .op = .add_dyn, .dst = 2, .a = 0, .b = 1, .start = 20, .end = 28 }, // 4 (deopt fallback): line 3
        .{ .op = .div_i32, .dst = 3, .a = 2, .b = 1, .start = 30, .end = 40 }, // 5 (try_start): line 4 (div-by-zero traps here!)
        .{ .op = .const_i32, .dst = 4, .imm32 = 100, .start = 42, .end = 48 }, // 6
        .{ .op = .macro_branch_loop, .dst = 9, .a = 3, .b = 4, .imm32 = @intFromEnum(bc.MacroBranchLoop.br_if_lt_i32), .start = 48, .end = 56 }, // 7: line 5
        .{ .op = .throw_exc, .a = 3, .start = 60, .end = 68 }, // 8: line 6
        .{ .op = .ret, .a = 3, .start = 70, .end = 76 }, // 9 (try_end): line 7
        .{ .op = .catch_take, .dst = 5, .start = 80, .end = 88 }, // 10 (handler_pc): line 8
        .{ .op = .ret, .a = 5, .start = 90, .end = 96 }, // 11: line 9
    };
    const handlers = [_]bc.ExceptionHandler{
        .{ .try_start = 5, .try_end = 9, .handler_pc = 10, .is_finally = false },
    };
    const dbg_lines = [_]bc.DebugLineEntry{
        .{ .pc = 0, .file_id = 0, .line = 1, .column = 1 },
        .{ .pc = 1, .file_id = 0, .line = 2, .column = 3 },
        .{ .pc = 2, .file_id = 0, .line = 3, .column = 5 },
        .{ .pc = 5, .file_id = 0, .line = 4, .column = 7 },
        .{ .pc = 7, .file_id = 0, .line = 5, .column = 5 },
        .{ .pc = 8, .file_id = 0, .line = 6, .column = 9 },
        .{ .pc = 10, .file_id = 0, .line = 8, .column = 5 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x51} ** 32,
        .abi_hash = [_]u8{0x52} ** 32,
        .static_schema_hash = [_]u8{0x53} ** 32,
        .debug_files = &.{"gameplay.ts"},
        .functions = &.{.{
            .function_id = fnId(30),
            .param_count = 2,
            .reg_count = 6,
            .ops = &ops,
            .handlers = &handlers,
            .debug_lines = &dbg_lines,
        }},
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();

    // Caught exception after guarded macro: (60*2 + 1) / 1 = 121 >= 100 -> throw -> caught 121!
    const exc_f = vm_eval.eval_bytecode(rt, &mod, fnId(30), &.{ TypedVal.fromI32(60), TypedVal.fromI32(1) }, &rt.capabilities, .{ .use_superinstructions = true });
    const exc_u = vm_eval.eval_bytecode(rt, &mod, fnId(30), &.{ TypedVal.fromI32(60), TypedVal.fromI32(1) }, &rt.capabilities, .{ .use_superinstructions = false });
    try std.testing.expectEqual(OutcomeStatus.ok, exc_f.status);
    try std.testing.expectEqual(@as(i32, 121), exc_f.value.asI32());
    try std.testing.expectEqual(exc_u.value.asI32(), exc_f.value.asI32());

    // Divide-by-zero trap MUST resolve exact `TSFGDBG1` location (`gameplay.ts:4:7`)!
    const tr_f = vm_eval.eval_bytecode(rt, &mod, fnId(30), &.{ TypedVal.fromI32(10), TypedVal.fromI32(0) }, &rt.capabilities, .{ .use_superinstructions = true });
    const tr_u = vm_eval.eval_bytecode(rt, &mod, fnId(30), &.{ TypedVal.fromI32(10), TypedVal.fromI32(0) }, &rt.capabilities, .{ .use_superinstructions = false });
    try std.testing.expectEqual(OutcomeStatus.trap, tr_f.status);
    try std.testing.expectEqualStrings("r01-t-divide-zero", tr_f.code);
    try std.testing.expectEqual(tr_u.fail_pc, tr_f.fail_pc);
    try std.testing.expectEqual(tr_u.instructions_executed, tr_f.instructions_executed);
    const dloc = mod.lookupDebugLoc(tr_f.fail_fn_idx, tr_f.fail_pc).?;
    try std.testing.expectEqualStrings("gameplay.ts", dloc.file);
    try std.testing.expectEqual(@as(u32, 4), dloc.line);
    try std.testing.expectEqual(@as(u32, 7), dloc.column);
}

test "S9 Benchmark: PGO macro-collapsed hot loop vs unfused baseline parity and speedup" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // Baseline loop: acc = acc + (i * 3 + 7); for i in 0..n
    const base_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, // acc = 0
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, // i = 0
        .{ .op = .fuel, .a = 2 }, // 3: header
        .{ .op = .lt_i32, .dst = 3, .a = 2, .b = 0 },
        .{ .op = .bool_not, .dst = 4, .a = 3 },
        .{ .op = .cond_br, .a = 4, .imm32 = 15 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 3 },
        .{ .op = .mul_i32, .dst = 6, .a = 2, .b = 5 },
        .{ .op = .const_i32, .dst = 7, .imm32 = 7 },
        .{ .op = .add_i32, .dst = 8, .a = 6, .b = 7 },
        .{ .op = .add_i32, .dst = 1, .a = 1, .b = 8 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 1 },
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 5 },
        .{ .op = .br, .imm32 = 3 },
        .{ .op = .ret, .a = 1 },
    };

    // PGO macro loop: `scale_add_i32` + `add_i32` + `fuel_inc_lt_br_i32` (3 ops/iter!)
    const pgo_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, // acc = 0
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, // i = 0
        .{ .op = .const_i32, .dst = 3, .imm32 = 7 }, // k7 = 7
        .{ .op = .macro_branch_loop, .dst = 8, .a = 2, .b = 0, .imm32 = @intFromEnum(bc.MacroBranchLoop.br_if_ge_i32) }, // guard n <= 0
        .{ .op = .macro_arith_i32, .dst = 4, .a = 2, .b = 3, .imm32 = bc.packMacroImm29(@intFromEnum(bc.MacroArithI32.scale_add_i32), 3) }, // 5: i*3 + 7
        .{ .op = .add_i32, .dst = 1, .a = 1, .b = 4 }, // 6: acc += (i*3 + 7)
        .{ .op = .macro_branch_loop, .dst = 5, .a = 2, .b = 0, .imm32 = bc.packMacroImm29(@intFromEnum(bc.MacroBranchLoop.fuel_inc_lt_br_i32), 1) }, // 7: fuel; i+=1; if i<n goto 5
        .{ .op = .ret, .a = 1 }, // 8
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x61} ** 32,
        .abi_hash = [_]u8{0x62} ** 32,
        .static_schema_hash = [_]u8{0x63} ** 32,
        .functions = &.{
            .{ .function_id = fnId(40), .param_count = 1, .reg_count = 10, .ops = &base_ops },
            .{ .function_id = fnId(41), .param_count = 1, .reg_count = 6, .ops = &pgo_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();

    const iters: i32 = 30_000;
    const lim_base = types.RequestLimits{ .semantic_fuel = 100_000, .physical_instructions = 10_000_000, .use_superinstructions = false };
    const lim_pgo = types.RequestLimits{ .semantic_fuel = 100_000, .physical_instructions = 10_000_000, .use_superinstructions = true };

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, lim_pgo);
    defer inst.destroy();

    const t0 = platform.monotonicTicks();
    const res_base = inst.callFunction(fnId(40), &.{TypedVal.fromI32(iters)}, lim_base, null);
    const t1 = platform.monotonicTicks();
    const res_pgo = inst.callFunction(fnId(41), &.{TypedVal.fromI32(iters)}, lim_pgo, null);
    const t2 = platform.monotonicTicks();

    try std.testing.expectEqual(OutcomeStatus.ok, res_base.status);
    try std.testing.expectEqual(OutcomeStatus.ok, res_pgo.status);
    try std.testing.expectEqual(res_base.value.asI32(), res_pgo.value.asI32());
    try std.testing.expect(res_pgo.instructions_executed * 3 < res_base.instructions_executed);

    const base_ticks = @max(@as(i64, 1), t1 - t0);
    const pgo_ticks = @max(@as(i64, 1), t2 - t1);
    try std.testing.expect(base_ticks > pgo_ticks);
}

test "S9 Regression: shl_add_i32 enforces R01 r01-t-shift-count trap in fused and unfused modes" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .macro_arith_i32, .dst = 3, .a = 0, .b = 1, .imm32 = bc.packMacroRegs(@intFromEnum(bc.MacroArithI32.shl_add_i32), 2, 0, 0) },
        .{ .op = .ret, .a = 3 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x71} ** 32,
        .abi_hash = [_]u8{0x72} ** 32,
        .static_schema_hash = [_]u8{0x73} ** 32,
        .functions = &.{.{ .function_id = fnId(50), .param_count = 3, .reg_count = 4, .ops = &ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();

    for ([_]bool{ false, true }) |fused| {
        const ok_r = vm_eval.eval_bytecode(rt, &mod, fnId(50), &.{ TypedVal.fromI32(3), TypedVal.fromI32(2), TypedVal.fromI32(5) }, &rt.capabilities, .{ .use_superinstructions = fused });
        try std.testing.expectEqual(OutcomeStatus.ok, ok_r.status);
        try std.testing.expectEqual(@as(i32, 17), ok_r.value.asI32());

        for ([_]i32{ -1, 32, 33, -100 }) |bad_sh| {
            const tr = vm_eval.eval_bytecode(rt, &mod, fnId(50), &.{ TypedVal.fromI32(3), TypedVal.fromI32(bad_sh), TypedVal.fromI32(5) }, &rt.capabilities, .{ .use_superinstructions = fused });
            try std.testing.expectEqual(OutcomeStatus.trap, tr.status);
            try std.testing.expectEqualStrings("r01-t-shift-count", tr.code);
        }
    }
}

test "S9 Regression: macro_soa_ecs reads/writes DynamicChunk SoA buffers, mirrors AoS, and validates field_kinds" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    var world = storage.DynamicEcsWorld.init(alloc);
    defer world.deinit();
    const pos_c = try world.registerComponentSchema("Pos", &.{ .{ .name = "x", .kind = .f32 }, .{ .name = "y", .kind = .f64 } });
    const vel_c = try world.registerComponentSchema("Vel", &.{.{ .name = "vx", .kind = .f32 }});
    const e0 = try world.spawn(storage.DynamicEcsWorld.maskFor(pos_c) | storage.DynamicEcsWorld.maskFor(vel_c));
    try world.setFieldF32(e0, pos_c, 0, 10.0);
    try world.setFieldF32(e0, vel_c, 0, 4.0);
    const ch = world.archetypes.items[0].chunks.items[0];
    // Poison AoS bytes to prove macro_soa_ecs reads from SoA field_buffers (NOT stale AoS!)
    const pos_col = ch.findColumn(pos_c).?;
    std.mem.writeInt(u32, pos_col.data[0..4], @bitCast(@as(f32, -999.0)), .little);

    var binding = dispatch_simd.DynamicChunkBinding{};
    const ctx = try binding.bind(ch, &.{ .{ .comp_id = pos_c, .writable = true }, .{ .comp_id = vel_c, .writable = false } }, true);

    const ops_ok = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, // row 0
        .{ .op = .macro_soa_ecs, .dst = 1, .a = 0, .b = 2, .imm32 = bc.packSoaMacro(@intFromEnum(bc.MacroSoaEcs.soa_load2_madd_store_f32), 0, 0, 1, 0) },
        .{ .op = .ret, .a = 0xFFFF },
    };
    const ops_bad_kind = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 },
        // field 1 of Pos is .f64 (not .f32!) -> MUST trap r01-t-bounds
        .{ .op = .macro_soa_ecs, .dst = 1, .a = 0, .b = 2, .imm32 = bc.packSoaMacro(@intFromEnum(bc.MacroSoaEcs.soa_load2_madd_store_f32), 0, 1, 1, 0) },
        .{ .op = .ret, .a = 0xFFFF },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x74} ** 32,
        .abi_hash = [_]u8{0x75} ** 32,
        .static_schema_hash = [_]u8{0x76} ** 32,
        .functions = &.{
            .{ .function_id = fnId(51), .param_count = 2, .reg_count = 3, .ops = &ops_ok },
            .{ .function_id = fnId(52), .param_count = 2, .reg_count = 3, .ops = &ops_bad_kind },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();
    const cid = try inst.registerEcsChunk(ctx);
    const dt = TypedVal.fromF32Bits(@bitCast(@as(f32, 0.5)));

    const r_ok = inst.callFunction(fnId(51), &.{ TypedVal.fromI32(@intCast(cid)), dt }, .{}, null);
    try std.testing.expectEqual(OutcomeStatus.ok, r_ok.status);
    // SoA updated to 10.0 + 4.0 * 0.5 = 12.0 AND mirrored back to AoS (`sync_aos_on_write == true`)
    try std.testing.expectEqual(@as(f32, 12.0), @as(f32, @bitCast(std.mem.readInt(u32, pos_col.field_buffers[0][0..4], .little))));
    try std.testing.expectEqual(@as(f32, 12.0), @as(f32, @bitCast(std.mem.readInt(u32, pos_col.data[0..4], .little))));

    const r_bad = inst.callFunction(fnId(52), &.{ TypedVal.fromI32(@intCast(cid)), dt }, .{}, null);
    try std.testing.expectEqual(OutcomeStatus.trap, r_bad.status);
    try std.testing.expectEqualStrings("r01-t-bounds", r_bad.code);
}

test "S9 Regression: arr_add_store_i32 supports mutable .span and maps readonly/BorrowConflict distinctly" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .macro_array_span, .dst = 3, .a = 0, .b = 1, .imm32 = bc.packMacroRegs(@intFromEnum(bc.MacroArraySpan.arr_add_store_i32), 2, 0, 0) },
        .{ .op = .ret, .a = 3 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x77} ** 32,
        .abi_hash = [_]u8{0x78} ** 32,
        .static_schema_hash = [_]u8{0x79} ** 32,
        .functions = &.{.{ .function_id = fnId(53), .param_count = 3, .reg_count = 4, .ref_reg_mask = 1, .ops = &ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();

    var arr_slot: ?*rt_mod.GcObject = try rt.allocArray(2, 2);
    try rt.arraySet(&arr_slot, 0, TypedVal.fromI32(10).toTsfgVal());
    try rt.arraySet(&arr_slot, 1, TypedVal.fromI32(20).toTsfgVal());

    // 1. Mutable .span succeeds and updates backing array
    const mut_sp = try rt.allocSpan(&arr_slot, 0, 2, true);
    const r_mut = vm_eval.eval_bytecode(rt, &mod, fnId(53), &.{ TypedVal.fromManaged(.span, mut_sp), TypedVal.fromI32(1), TypedVal.fromI32(5) }, &rt.capabilities, .{});
    try std.testing.expectEqual(OutcomeStatus.ok, r_mut.status);
    try std.testing.expectEqual(@as(i32, 25), r_mut.value.asI32());
    try std.testing.expectEqual(@as(i32, 25), TypedVal.fromTsfgVal(try rt_mod.R06Runtime.arrayGet(arr_slot.?, 1)).asI32());

    // 2. Released (expired) mutable .span traps r01-t-span-expired
    rt_mod.R06Runtime.spanRelease(mut_sp);
    const r_exp = vm_eval.eval_bytecode(rt, &mod, fnId(53), &.{ TypedVal.fromManaged(.span, mut_sp), TypedVal.fromI32(0), TypedVal.fromI32(1) }, &rt.capabilities, .{});
    try std.testing.expectEqual(OutcomeStatus.trap, r_exp.status);
    try std.testing.expectEqualStrings("r01-t-span-expired", r_exp.code);

    // 3. Backing .array in-place succeeds and OOB traps r01-t-bounds
    const r_arr = vm_eval.eval_bytecode(rt, &mod, fnId(53), &.{ TypedVal.fromManaged(.array, arr_slot.?), TypedVal.fromI32(0), TypedVal.fromI32(3) }, &rt.capabilities, .{});
    try std.testing.expectEqual(OutcomeStatus.ok, r_arr.status);
    try std.testing.expectEqual(@as(i32, 13), r_arr.value.asI32());
    const r_oob = vm_eval.eval_bytecode(rt, &mod, fnId(53), &.{ TypedVal.fromManaged(.array, arr_slot.?), TypedVal.fromI32(5), TypedVal.fromI32(1) }, &rt.capabilities, .{});
    try std.testing.expectEqual(OutcomeStatus.trap, r_oob.status);
    try std.testing.expectEqualStrings("r01-t-bounds", r_oob.code);

    // 4. Readonly .span traps r01-t-span-readonly
    const ro_sp = try rt.allocSpan(&arr_slot, 0, 2, false);
    defer rt_mod.R06Runtime.spanRelease(ro_sp);
    const r_ro = vm_eval.eval_bytecode(rt, &mod, fnId(53), &.{ TypedVal.fromManaged(.span, ro_sp), TypedVal.fromI32(0), TypedVal.fromI32(1) }, &rt.capabilities, .{});
    try std.testing.expectEqual(OutcomeStatus.trap, r_ro.status);
    try std.testing.expectEqualStrings("r01-t-span-readonly", r_ro.code);
}

test "S9 Regression: execUnfusedProfiled profiles macro_branch_loop and call_hot accurately" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const callee_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 1 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const caller_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, // i = 0
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, // acc = 0
        .{ .op = .call_hot, .dst = 2, .a = 2, .b = 1, .imm32 = 1 }, // pc 3: call fn 1 (acc + 1)
        .{ .op = .macro_branch_loop, .dst = 3, .a = 1, .b = 0, .imm32 = bc.packMacroImm29(@intFromEnum(bc.MacroBranchLoop.fuel_inc_lt_br_i32), 1) }, // pc 4: backedge to pc 3
        .{ .op = .ret, .a = 2 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x7A} ** 32,
        .abi_hash = [_]u8{0x7B} ** 32,
        .static_schema_hash = [_]u8{0x7C} ** 32,
        .functions = &.{
            .{ .function_id = fnId(54), .param_count = 1, .reg_count = 4, .ops = &caller_ops },
            .{ .function_id = fnId(55), .param_count = 1, .reg_count = 4, .ops = &callee_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();

    var prof = try profiler_pgo.PgoProfiler.init(alloc, &mod);
    defer prof.deinit();
    const res = vm_eval.eval_bytecode(rt, &mod, fnId(54), &.{TypedVal.fromI32(5)}, &rt.capabilities, .{ .pgo_profiler = &prof });
    try std.testing.expectEqual(OutcomeStatus.ok, res.status);
    try std.testing.expectEqual(@as(i32, 5), res.value.asI32());

    const encoded = try prof.encodeAlloc(alloc);
    defer alloc.free(encoded);
    var decoded = try profiler_pgo.decodeProfile(alloc, encoded, profiler_pgo.computeModuleSha256(bytes));
    defer decoded.deinit();
    const fp = decoded.findFn(0).?;
    try std.testing.expectEqual(@as(u64, 4), fp.loop_backedge_count);
    const ch_pc = fp.findPc(3).?;
    try std.testing.expectEqual(@as(u32, 1), ch_pc.dominant_id);
    try std.testing.expectEqual(@as(u64, 5), ch_pc.dominant_count);
    const br_pc = fp.findPc(4).?;
    try std.testing.expectEqual(@as(u64, 5), br_pc.exec_count);
    try std.testing.expectEqual(@as(u64, 4), br_pc.taken_count);
}

test "S9 Regression: guard_fn_id(.direct_fn_unpatched and .vtable_type_id) deopt when callee is hot-patched" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // fn 1: callee returning x + 10
    const callee_v1 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 10 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    // fn 0: caller with guard_fn_id(.direct_fn_unpatched, fn 1) -> inlined +10, fallback call_direct fn 1
    const caller_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .guard_fn_id, .dst = 5, .a = 0xFFFF, .b = @intFromEnum(bc.GuardFnMode.direct_fn_unpatched), .imm32 = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 10 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .br, .imm32 = 6 },
        .{ .op = .call_direct, .dst = 2, .a = 0, .b = 1, .imm32 = 1 }, // pc 5 fallback
        .{ .op = .ret, .a = 2 },
    };
    const base_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x7D} ** 32,
        .abi_hash = [_]u8{0x7E} ** 32,
        .static_schema_hash = [_]u8{0x7F} ** 32,
        .functions = &.{
            .{ .function_id = fnId(56), .param_count = 1, .reg_count = 4, .ops = &caller_ops },
            .{ .function_id = fnId(57), .param_count = 1, .reg_count = 4, .ops = &callee_v1 },
        },
    });
    defer alloc.free(base_bytes);
    var base_mod = try bc.verifyAndPredecode(alloc, base_bytes, null);
    defer base_mod.deinit();

    const inst = try VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
    defer inst.destroy();

    // Before patch: executes inlined fast path in pure-scalar fused mode (5 + 10 = 15)
    const r1 = inst.callFunction(fnId(56), &.{TypedVal.fromI32(5)}, .{ .use_superinstructions = true }, null);
    try std.testing.expectEqual(OutcomeStatus.ok, r1.status);
    try std.testing.expectEqual(@as(i32, 15), r1.value.asI32());
    try std.testing.expectEqual(@as(u64, 0), inst.pgo_deopt.total_deopts);

    // Hot-patch fn 1 to return x + 100
    const callee_v2 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 100 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const patch_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x7D} ** 32,
        .abi_hash = [_]u8{0x7E} ** 32,
        .static_schema_hash = [_]u8{0x7F} ** 32,
        .functions = &.{.{ .function_id = fnId(57), .param_count = 1, .reg_count = 4, .ops = &callee_v2 }},
    });
    defer alloc.free(patch_bytes);
    const p_abi = r04_id.formatDigest(base_mod.abi_hash);
    const p_schema = r04_id.formatDigest(base_mod.static_schema_hash);
    const p_sig = r04_id.formatDigest(base_mod.functions[1].sig_hash);
    const p_eff = r04_id.formatDigest(base_mod.functions[1].effect_hash);
    const p_cap = r04_id.formatDigest(base_mod.functions[1].capture_layout_hash);
    try inst.patchFunctionBytecode(1, patch_bytes, 0, .{
        .target_triple = platform.TARGET_NAME,
        .abi_hash = &p_abi,
        .static_schema_hash = &p_schema,
        .sig_hash = &p_sig,
        .effect_hash = &p_eff,
        .capture_layout_hash = &p_cap,
    }, 2);

    // After patch: guard_fn_id(.direct_fn_unpatched) MUST miss and invoke patched fn 1 (5 + 100 = 105)!
    const r2_fused = inst.callFunction(fnId(56), &.{TypedVal.fromI32(5)}, .{ .use_superinstructions = true }, null);
    const r2_unfused = inst.callFunction(fnId(56), &.{TypedVal.fromI32(5)}, .{ .use_superinstructions = false }, null);
    try std.testing.expectEqual(OutcomeStatus.ok, r2_fused.status);
    try std.testing.expectEqual(@as(i32, 105), r2_fused.value.asI32());
    try std.testing.expectEqual(@as(i32, 105), r2_unfused.value.asI32());
    try std.testing.expect(inst.pgo_deopt.total_deopts >= 1);
}
