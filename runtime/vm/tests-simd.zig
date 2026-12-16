// SPDX-License-Identifier: MIT
//! Phase 5 S10 Comprehensive Unit, Parity, First-Trap, Fuel, Fuzz, and 100k-Entity Benchmark Suite:
//!   1. `ecs_chunk_len` (`184`) across lengths 0..64, `DynamicChunk` binding, invalid handle traps,
//!      and scalar `@system` loop execution.
//!   2. Bit-for-bit 3-way parity (`Scalar === SSE2(4-wide) === AVX2(8-wide)`) across ALL 11 `vcol_*`
//!      opcodes (`185..195`) and lengths `{0, 1, 3, 4, 7, 8, 15, 16, 63, 64}`, including `-0.0`,
//!      subnormals, `+/-Inf`, sNaN / negative qNaN -> Canonical Quiet NaN (`0x7fc00000` /
//!      `0x7ff8000000000000`), strict zero-FMA two-step rounding, col-scalar mode, strided AoS
//!      fallback, partial-overlap alias fallback, and 16B-aligned `DynamicColumn.field_buffers` sync.
//!   3. Exact first-trap lane stepping for `vcol_div_i32` (`194`) at lanes `0, 3, 5, 7, 63`
//!      (both divide-by-zero and `INT32_MIN / -1`), verifying rows `0..k-1` committed, rows `k..len-1`
//!      untouched, exact `fuel_consumed`, and fused === unfused `instructions_executed`.
//!   4. Exact `N + 1` Semantic Fuel & `r01-t-fuel` parity (single-op & multi-op `defer_fuel`),
//!      `r01-t-borrow-conflict`, and `DebugHook` stepping parity.
//!   5. 280 deterministic bytecode verifier fuzz rounds over opcodes `184..195` (0 crashes / 0 leaks).
//!   6. 100,000-entity `DynamicChunk` VM `vcol_scale_add_f32` vs scalar `ecs_col_get`/`ecs_col_set`
//!      bit-exact parity and speedup benchmark.

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const platform = @import("../tsfg-platform.zig");
const storage = @import("../ecs/archetype-storage.zig");
const isa_dispatch = @import("../ecs/isa-dispatch.zig");
const types = @import("types.zig");
const dispatch_simd = @import("dispatch-simd.zig");
const VmInstance = @import("interpreter.zig").VmInstance;

const Op = bc.Op;
const TypedVal = types.TypedVal;
const OutcomeStatus = types.OutcomeStatus;
const SimdExecTier = dispatch_simd.SimdExecTier;

fn fnId(tag: u8) [32]u8 {
    var out = [_]u8{0} ** 32;
    out[0] = tag;
    return out;
}

fn fillEdgeF32Pattern(buf: []f32, seed: u32) void {
    const special_bits = [_]u32{
        0xbf800002, // -(1 + 2^-22) FMA test A
        0x3f800001, //  (1 + 2^-23) FMA test B/C
        0x80000000, // -0.0
        0x00000000, // +0.0
        0x00000001, // smallest positive f32 subnormal
        0x80000001, // smallest negative f32 subnormal
        0x007fffff, // largest positive f32 subnormal
        0x7f800000, // +Inf
        0xff800000, // -Inf
        0x7f800001, // positive sNaN (must normalize to 0x7fc00000)
        0xffc01234, // negative qNaN with payload (must normalize to 0x7fc00000)
        0x3e800000, // 0.25
        0xbf400000, // -0.75
        0x42280000, // 42.0
        0x7f000000, // large finite
        0xff000000, // large negative finite
    };
    for (buf, 0..) |*slot, i| {
        const idx = (i + seed) % special_bits.len;
        if (i < 16) {
            slot.* = @bitCast(special_bits[idx]);
        } else {
            const v: f32 = @as(f32, @floatFromInt(@as(i32, @intCast((i *% 17 +% seed *% 31) % 257)) - 128)) * 0.125;
            slot.* = v;
        }
    }
}

fn fillEdgeF64Pattern(buf: []f64, seed: u32) void {
    const special_bits = [_]u64{
        0x8000000000000000, // -0.0
        0x0000000000000000, // +0.0
        0x0000000000000001, // smallest positive f64 subnormal
        0x8000000000000001, // smallest negative f64 subnormal
        0x7ff0000000000000, // +Inf
        0xfff0000000000000, // -Inf
        0x7ff0000000000001, // sNaN -> 0x7ff8000000000000
        0xfff8000000001234, // negative qNaN -> 0x7ff8000000000000
        0x3ff0000000000001, // 1 + 2^-52
        0xbff0000000000002, // -(1 + 2^-51)
    };
    for (buf, 0..) |*slot, i| {
        if (i < 10) {
            slot.* = @bitCast(special_bits[(i + seed) % special_bits.len]);
        } else {
            slot.* = @as(f64, @floatFromInt(@as(i32, @intCast((i *% 13 +% seed *% 29) % 509)) - 254)) * 0.0625;
        }
    }
}

fn fillEdgeI32Pattern(buf: []i32, seed: u32, avoid_zero_and_neg1: bool) void {
    const specials = [_]i32{
        std.math.minInt(i32),
        std.math.maxInt(i32),
        -1,
        0,
        1,
        -7,
        13,
        1024,
        -65536,
        0x3fff_ffff,
    };
    for (buf, 0..) |*slot, i| {
        var v: i32 = if (i < specials.len)
            specials[(i + seed) % specials.len]
        else
            @as(i32, @intCast((i *% 37 +% seed *% 19) % 1000)) - 500;
        if (avoid_zero_and_neg1 and (v == 0 or v == -1)) v = 3;
        slot.* = v;
    }
}

fn expectSoaMatchesAos(col: *const storage.DynamicColumn, len: usize) !void {
    for (col.field_specs, 0..) |f, fi| {
        const fsz = f.kind.byteSize();
        for (0..len) |row| {
            const soa_bytes = col.field_buffers[fi][row * fsz .. (row + 1) * fsz];
            const aos_bytes = col.data[row * col.stride + f.offset .. row * col.stride + f.offset + fsz];
            try std.testing.expectEqualSlices(u8, soa_bytes, aos_bytes);
        }
    }
}

test "S10 ecs_chunk_len (184): DynamicChunk binding, lengths 0..64, invalid handle trap, and scalar loop" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // Scalar @system loop using `ecs_chunk_len` (184): pos.x[row] += vel.vx[row] * dt; returns chunk len
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, // 0
        .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 }, // 1: len = chunk_len(r0)
        .{ .op = .const_i32, .dst = 3, .imm32 = 0, .start = 8, .end = 12 }, // 2: row = 0
        .{ .op = .const_i32, .dst = 4, .imm32 = 1, .start = 12, .end = 16 }, // 3: one = 1
        .{ .op = .fuel, .a = 2, .start = 16, .end = 20 }, // 4: loop header
        .{ .op = .lt_i32, .dst = 5, .a = 3, .b = 2, .start = 20, .end = 24 }, // 5
        .{ .op = .bool_not, .dst = 6, .a = 5, .start = 20, .end = 24 }, // 6
        .{ .op = .cond_br, .a = 6, .imm32 = 15, .start = 20, .end = 24 }, // 7
        .{ .op = .ecs_col_get, .dst = 7, .a = 0, .b = 3, .imm32 = (0 << 16) | 0, .start = 24, .end = 28 }, // 8: pos.x
        .{ .op = .ecs_col_get, .dst = 8, .a = 0, .b = 3, .imm32 = (1 << 16) | 0, .start = 28, .end = 32 }, // 9: vel.vx
        .{ .op = .mul_f32, .dst = 8, .a = 8, .b = 1, .start = 32, .end = 36 }, // 10: vel.vx * dt
        .{ .op = .add_f32, .dst = 7, .a = 7, .b = 8, .start = 36, .end = 40 }, // 11: pos.x + vel.vx * dt
        .{ .op = .ecs_col_set, .dst = 7, .a = 0, .b = 3, .imm32 = (0 << 16) | 0, .start = 40, .end = 44 }, // 12
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4, .start = 44, .end = 48 }, // 13: row += 1
        .{ .op = .br, .imm32 = 4, .start = 48, .end = 52 }, // 14
        .{ .op = .ret, .a = 2, .start = 52, .end = 56 }, // 15
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0xA0} ** 32,
        .abi_hash = [_]u8{0xA1} ** 32,
        .static_schema_hash = [_]u8{0xA2} ** 32,
        .functions = &.{.{
            .function_id = fnId(1),
            .param_count = 2, // r0 = chunk_ctx, r1 = dt
            .reg_count = 9,
            .is_exported = true,
            .name = "scalarIntegrate",
            .ops = &ops,
        }},
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();
    try std.testing.expect(mod.functions[0].predecoded.is_pure_scalar_frame);

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    // Invalid chunk handle traps cleanly with r01-t-invalid-handle
    const bad = inst.callFunction(fnId(1), &.{ TypedVal.fromI32(99), TypedVal.fromF32Bits(@bitCast(@as(f32, 0.5))) }, .{}, null);
    try std.testing.expectEqual(OutcomeStatus.trap, bad.status);
    try std.testing.expectEqualStrings("r01-t-invalid-handle", bad.code);

    // Test real DynamicChunk lengths {0, 1, 17, 63, 64}
    const test_lens = [_]usize{ 0, 1, 17, 63, 64 };
    for (test_lens) |n| {
        var world = storage.DynamicEcsWorld.init(alloc);
        defer world.deinit();
        const pos_id = try world.registerComponentSchema("Pos", &.{
            .{ .name = "x", .kind = .f32 },
            .{ .name = "y", .kind = .f32 },
        });
        const vel_id = try world.registerComponentSchema("Vel", &.{
            .{ .name = "vx", .kind = .f32 },
            .{ .name = "vy", .kind = .f32 },
        });
        const mask = storage.DynamicEcsWorld.maskFor(pos_id) | storage.DynamicEcsWorld.maskFor(vel_id);
        for (0..n) |i| {
            const e = try world.spawn(mask);
            try world.setFieldF32(e, pos_id, 0, @floatFromInt(i));
            try world.setFieldF32(e, vel_id, 0, 2.0);
        }

        inst.clearEcsChunks();
        var dummy_cols = [_]types.EcsColSlice{};
        const empty_ctx = types.EcsChunkContext{ .cols = &dummy_cols, .row_count = 0 };
        var binding = dispatch_simd.DynamicChunkBinding{};
        const ctx_ptr: *const types.EcsChunkContext = if (n == 0)
            &empty_ctx
        else
            try binding.bind(world.archetypes.items[0].chunks.items[0], &.{
                .{ .comp_id = pos_id, .writable = true },
                .{ .comp_id = vel_id, .writable = false },
            }, true);
        const cid = try inst.registerEcsChunk(ctx_ptr);
        const dt_bits: u32 = @bitCast(@as(f32, 0.5));
        const res = inst.callFunction(fnId(1), &.{ TypedVal.fromI32(@intCast(cid)), TypedVal.fromF32Bits(dt_bits) }, .{}, null);
        try std.testing.expectEqual(OutcomeStatus.ok, res.status);
        try std.testing.expectEqual(@as(i32, @intCast(n)), res.value.asI32());
        try std.testing.expectEqual(@as(u64, 1 + n + 1), res.fuel_consumed);
        if (n > 0) {
            const dcol = world.archetypes.items[0].chunks.items[0].findColumn(pos_id).?;
            try expectSoaMatchesAos(dcol, n);
            const xs = try dcol.fieldSliceF32(0, n);
            for (0..n) |i| {
                const exp: f32 = @as(f32, @floatFromInt(i)) + 1.0;
                try std.testing.expectEqual(@as(u32, @bitCast(exp)), @as(u32, @bitCast(xs[i])));
            }
        }
    }
}

test "S10 Bit-Exact 3-Way Parity (Scalar === SSE2-v4 === AVX2-v8) across ALL 11 vcol_* opcodes, edge IEEE-754, zero-FMA, strided & aliased" {
    const alloc = std.testing.allocator;
    const lengths = [_]usize{ 0, 1, 3, 4, 7, 8, 15, 16, 63, 64 };
    const f32_ops = [_]Op{
        .vcol_add_f32,
        .vcol_sub_f32,
        .vcol_mul_f32,
        .vcol_div_f32,
        .vcol_mul_add_f32,
        .vcol_scale_add_f32,
    };
    const i32_ops = [_]Op{
        .vcol_add_i32,
        .vcol_sub_i32,
        .vcol_mul_i32,
        .vcol_div_i32,
    };

    // 1. All 6 f32 vcol_* opcodes across all lengths (col-col AND col-scalar where applicable)
    for (lengths) |n| {
        var base_dst: [64]f32 align(16) = undefined;
        var base_a: [64]f32 align(16) = undefined;
        var base_b: [64]f32 align(16) = undefined;
        fillEdgeF32Pattern(&base_dst, 0);
        fillEdgeF32Pattern(&base_a, 1);
        fillEdgeF32Pattern(&base_b, 2);

        // Pin lane 0 to the exact FMA-sensitive triplet:
        //   dst/a = -(1 + 2^-22), a/b = (1 + 2^-23), b/s = (1 + 2^-23) -> strict 0.0, FMA 2^-46!
        const fma_a: f32 = @bitCast(@as(u32, 0xbf800002));
        const fma_b: f32 = @bitCast(@as(u32, 0x3f800001));
        if (n > 0) {
            base_dst[0] = fma_a;
            base_a[0] = fma_b;
            base_b[0] = fma_b;
        }

        for (f32_ops) |op_e| {
            const scalar_modes: []const bool = switch (op_e) {
                .vcol_mul_add_f32 => &.{false},
                .vcol_scale_add_f32 => &.{true},
                else => &.{ false, true },
            };
            for (scalar_modes) |use_scalar| {
                var out_scalar: [64]f32 align(16) = base_dst;
                var out_sse2: [64]f32 align(16) = base_dst;
                var out_avx2: [64]f32 align(16) = base_dst;
                var a_for_op: [64]f32 align(16) = if (op_e == .vcol_scale_add_f32) base_dst else base_a;
                const scale_v: f32 = fma_b;

                const outs = [_]*[64]f32{ &out_scalar, &out_sse2, &out_avx2 };
                const tiers = [_]SimdExecTier{ .scalar, .sse2_v4, .avx2_v8 };
                for (outs, tiers) |obuf, tier| {
                    const cols = [_]types.EcsColSlice{
                        .{ .ptr = std.mem.sliceAsBytes(obuf).ptr, .stride = 4, .row_count = n, .writable = true, .field_kinds = &.{.f32} },
                        .{ .ptr = std.mem.sliceAsBytes(&a_for_op).ptr, .stride = 4, .row_count = n, .writable = false, .field_kinds = &.{.f32} },
                        .{ .ptr = std.mem.sliceAsBytes(&base_b).ptr, .stride = 4, .row_count = n, .writable = false, .field_kinds = &.{.f32} },
                    };
                    const cctx = types.EcsChunkContext{ .cols = &cols, .row_count = n };
                    const dr = try dispatch_simd.execVcolDirectForTest(op_e, tier, &cctx, 0, 0, 1, 0, 2, 0, use_scalar, scale_v, 0, 0.0);
                    try std.testing.expect(!dr.trapped);
                }

                // Exact bit-for-bit equality across Scalar, SSE2-v4, and AVX2-v8!
                for (0..n) |i| {
                    const b_sc: u32 = @bitCast(out_scalar[i]);
                    const b_v2: u32 = @bitCast(out_sse2[i]);
                    const b_av: u32 = @bitCast(out_avx2[i]);
                    try std.testing.expectEqual(b_sc, b_v2);
                    try std.testing.expectEqual(b_sc, b_av);
                    // Any NaN MUST be exact canonical quiet NaN 0x7fc00000!
                    if (std.math.isNan(out_avx2[i])) {
                        try std.testing.expectEqual(types.CANON_NAN_F32, b_av);
                    }
                }
                // Strict zero-FMA check on lane 0 for mul_add_f32 and scale_add_f32!
                if (n > 0 and (op_e == .vcol_mul_add_f32 or op_e == .vcol_scale_add_f32)) {
                    try std.testing.expectEqual(@as(u32, 0x00000000), @as(u32, @bitCast(out_scalar[0])));
                    try std.testing.expectEqual(@as(u32, 0x00000000), @as(u32, @bitCast(out_sse2[0])));
                    try std.testing.expectEqual(@as(u32, 0x00000000), @as(u32, @bitCast(out_avx2[0])));
                }
            }
        }
    }

    // 2. All 4 i32 vcol_* opcodes across all lengths (non-trapping divisors here; trapping tested below)
    for (lengths) |n| {
        var base_a: [64]i32 align(16) = undefined;
        var base_b: [64]i32 align(16) = undefined;
        fillEdgeI32Pattern(&base_a, 3, false);
        fillEdgeI32Pattern(&base_b, 5, true);

        for (i32_ops) |op_e| {
            for ([_]bool{ false, true }) |use_scalar| {
                var out_sc: [64]i32 align(16) = [_]i32{0} ** 64;
                var out_v2: [64]i32 align(16) = [_]i32{0} ** 64;
                var out_av: [64]i32 align(16) = [_]i32{0} ** 64;
                const outs = [_]*[64]i32{ &out_sc, &out_v2, &out_av };
                const tiers = [_]SimdExecTier{ .scalar, .sse2_v4, .avx2_v8 };
                for (outs, tiers) |obuf, tier| {
                    const cols = [_]types.EcsColSlice{
                        .{ .ptr = std.mem.sliceAsBytes(obuf).ptr, .stride = 4, .row_count = n, .writable = true, .field_kinds = &.{.i32} },
                        .{ .ptr = std.mem.sliceAsBytes(&base_a).ptr, .stride = 4, .row_count = n, .writable = false, .field_kinds = &.{.i32} },
                        .{ .ptr = std.mem.sliceAsBytes(&base_b).ptr, .stride = 4, .row_count = n, .writable = false, .field_kinds = &.{.i32} },
                    };
                    const cctx = types.EcsChunkContext{ .cols = &cols, .row_count = n };
                    const dr = try dispatch_simd.execVcolDirectForTest(op_e, tier, &cctx, 0, 0, 1, 0, 2, 0, use_scalar, 0.0, -7, 0.0);
                    try std.testing.expect(!dr.trapped);
                }
                try std.testing.expectEqualSlices(i32, out_sc[0..n], out_v2[0..n]);
                try std.testing.expectEqualSlices(i32, out_sc[0..n], out_av[0..n]);
            }
        }
    }

    // 3. vcol_add_f64 (195) across all lengths (including -0.0, subnormals, Inf, sNaN/qNaN -> 0x7ff8000000000000)
    for (lengths) |n| {
        var base_a: [64]f64 align(16) = undefined;
        var base_b: [64]f64 align(16) = undefined;
        fillEdgeF64Pattern(&base_a, 0);
        fillEdgeF64Pattern(&base_b, 3);
        for ([_]bool{ false, true }) |use_scalar| {
            var out_sc: [64]f64 align(16) = [_]f64{0.0} ** 64;
            var out_v2: [64]f64 align(16) = [_]f64{0.0} ** 64;
            var out_av: [64]f64 align(16) = [_]f64{0.0} ** 64;
            const outs = [_]*[64]f64{ &out_sc, &out_v2, &out_av };
            const tiers = [_]SimdExecTier{ .scalar, .sse2_v4, .avx2_v8 };
            for (outs, tiers) |obuf, tier| {
                const cols = [_]types.EcsColSlice{
                    .{ .ptr = std.mem.sliceAsBytes(obuf).ptr, .stride = 8, .row_count = n, .writable = true, .field_kinds = &.{.f64} },
                    .{ .ptr = std.mem.sliceAsBytes(&base_a).ptr, .stride = 8, .row_count = n, .writable = false, .field_kinds = &.{.f64} },
                    .{ .ptr = std.mem.sliceAsBytes(&base_b).ptr, .stride = 8, .row_count = n, .writable = false, .field_kinds = &.{.f64} },
                };
                const cctx = types.EcsChunkContext{ .cols = &cols, .row_count = n };
                const dr = try dispatch_simd.execVcolDirectForTest(.vcol_add_f64, tier, &cctx, 0, 0, 1, 0, 2, 0, use_scalar, 0.0, 0, 1.5);
                try std.testing.expect(!dr.trapped);
            }
            for (0..n) |i| {
                const b_sc: u64 = @bitCast(out_sc[i]);
                const b_v2: u64 = @bitCast(out_v2[i]);
                const b_av: u64 = @bitCast(out_av[i]);
                try std.testing.expectEqual(b_sc, b_v2);
                try std.testing.expectEqual(b_sc, b_av);
                if (std.math.isNan(out_av[i])) {
                    try std.testing.expectEqual(types.CANON_NAN_F64, b_av);
                }
            }
        }
    }

    // 4. Strided AoS fallback (`stride = 12 != 4`) + partial-overlap alias fallback + DynamicChunk sync
    {
        const Pair3 = extern struct { x: f32, y: f32, z: f32 };
        var aos_sc = [_]Pair3{.{ .x = 1.0, .y = 2.0, .z = 3.0 }} ** 19;
        var aos_av = aos_sc;
        var vel = [_]Pair3{.{ .x = 0.5, .y = -1.5, .z = 2.0 }} ** 19;
        const c_sc = [_]types.EcsColSlice{
            .{ .ptr = std.mem.sliceAsBytes(&aos_sc).ptr, .stride = 12, .row_count = 19, .writable = true, .field_offsets = &.{ 0, 4, 8 }, .field_kinds = &.{ .f32, .f32, .f32 } },
            .{ .ptr = std.mem.sliceAsBytes(&vel).ptr, .stride = 12, .row_count = 19, .writable = false, .field_offsets = &.{ 0, 4, 8 }, .field_kinds = &.{ .f32, .f32, .f32 } },
        };
        const c_av = [_]types.EcsColSlice{
            .{ .ptr = std.mem.sliceAsBytes(&aos_av).ptr, .stride = 12, .row_count = 19, .writable = true, .field_offsets = &.{ 0, 4, 8 }, .field_kinds = &.{ .f32, .f32, .f32 } },
            .{ .ptr = std.mem.sliceAsBytes(&vel).ptr, .stride = 12, .row_count = 19, .writable = false, .field_offsets = &.{ 0, 4, 8 }, .field_kinds = &.{ .f32, .f32, .f32 } },
        };
        _ = try dispatch_simd.execVcolDirectForTest(.vcol_scale_add_f32, .scalar, &.{ .cols = &c_sc, .row_count = 19 }, 0, 1, 0, 1, 1, 1, true, 0.25, 0, 0.0);
        _ = try dispatch_simd.execVcolDirectForTest(.vcol_scale_add_f32, .avx2_v8, &.{ .cols = &c_av, .row_count = 19 }, 0, 1, 0, 1, 1, 1, true, 0.25, 0, 0.0);
        for (0..19) |i| {
            try std.testing.expectEqual(@as(u32, @bitCast(aos_sc[i].y)), @as(u32, @bitCast(aos_av[i].y)));
            try std.testing.expectEqual(@as(f32, 1.625), aos_av[i].y);
        }

        // Partial-overlap alias (`dst = buf[1..17]`, `a = buf[0..16]`) MUST fall back to exact row-by-row sequential order!
        var alias_sc: [20]i32 = undefined;
        var alias_av: [20]i32 = undefined;
        for (0..20) |i| {
            alias_sc[i] = @intCast(i + 1);
            alias_av[i] = @intCast(i + 1);
        }
        var one_col = [_]i32{1} ** 16;
        const ac_sc = [_]types.EcsColSlice{
            .{ .ptr = std.mem.sliceAsBytes(alias_sc[1..17]).ptr, .stride = 4, .row_count = 16, .writable = true, .field_kinds = &.{.i32} },
            .{ .ptr = std.mem.sliceAsBytes(alias_sc[0..16]).ptr, .stride = 4, .row_count = 16, .writable = false, .field_kinds = &.{.i32} },
            .{ .ptr = std.mem.sliceAsBytes(&one_col).ptr, .stride = 4, .row_count = 16, .writable = false, .field_kinds = &.{.i32} },
        };
        const ac_av = [_]types.EcsColSlice{
            .{ .ptr = std.mem.sliceAsBytes(alias_av[1..17]).ptr, .stride = 4, .row_count = 16, .writable = true, .field_kinds = &.{.i32} },
            .{ .ptr = std.mem.sliceAsBytes(alias_av[0..16]).ptr, .stride = 4, .row_count = 16, .writable = false, .field_kinds = &.{.i32} },
            .{ .ptr = std.mem.sliceAsBytes(&one_col).ptr, .stride = 4, .row_count = 16, .writable = false, .field_kinds = &.{.i32} },
        };
        _ = try dispatch_simd.execVcolDirectForTest(.vcol_add_i32, .scalar, &.{ .cols = &ac_sc, .row_count = 16 }, 0, 0, 1, 0, 2, 0, false, 0.0, 0, 0.0);
        _ = try dispatch_simd.execVcolDirectForTest(.vcol_add_i32, .avx2_v8, &.{ .cols = &ac_av, .row_count = 16 }, 0, 0, 1, 0, 2, 0, false, 0.0, 0, 0.0);
        try std.testing.expectEqualSlices(i32, &alias_sc, &alias_av);
        // Sequential propagation: alias[1] = alias[0]+1 = 2, alias[2] = alias[1]+1 = 3, ..., alias[16] = 17!
        try std.testing.expectEqual(@as(i32, 17), alias_av[16]);

        // Real DynamicChunk 16B-aligned SoA + AoS sync check
        var world = storage.DynamicEcsWorld.init(alloc);
        defer world.deinit();
        const pos_id = try world.registerComponentSchema("Pos", &.{ .{ .name = "x", .kind = .f32 }, .{ .name = "y", .kind = .f32 } });
        const vel_id = try world.registerComponentSchema("Vel", &.{ .{ .name = "vx", .kind = .f32 }, .{ .name = "vy", .kind = .f32 } });
        const mask = storage.DynamicEcsWorld.maskFor(pos_id) | storage.DynamicEcsWorld.maskFor(vel_id);
        for (0..29) |i| {
            const e = try world.spawn(mask);
            try world.setFieldF32(e, pos_id, 0, @floatFromInt(i));
            try world.setFieldF32(e, vel_id, 0, 4.0);
        }
        var binding = dispatch_simd.DynamicChunkBinding{};
        const cctx = try binding.bind(world.archetypes.items[0].chunks.items[0], &.{
            .{ .comp_id = pos_id, .writable = true },
            .{ .comp_id = vel_id, .writable = false },
        }, true);
        _ = try dispatch_simd.execVcolDirectForTest(.vcol_scale_add_f32, .avx2_v8, cctx, 0, 0, 0, 0, 1, 0, true, 0.5, 0, 0.0);
        try expectSoaMatchesAos(world.archetypes.items[0].chunks.items[0].findColumn(pos_id).?, 29);
    }
}

test "S10 vcol_div_i32 (194): exact first-trap lane stepping at lanes 0, 3, 5, 7, 63 (div-by-0 AND INT32_MIN / -1)" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{
            .op = .vcol_div_i32,
            .dst = bc.packVcolDst(0, 0, false),
            .a = 0,
            .b = 0xFFFF,
            .imm32 = bc.packVcolSrc(1, 0, 2, 0),
            .start = 10,
            .end = 24,
        },
        .{ .op = .ret, .a = 0xFFFF, .start = 24, .end = 28 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0xB0} ** 32,
        .abi_hash = [_]u8{0xB1} ** 32,
        .static_schema_hash = [_]u8{0xB2} ** 32,
        .functions = &.{.{ .function_id = fnId(2), .param_count = 1, .reg_count = 2, .ops = &ops }},
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    const SENTINEL: i32 = 0x5A5A5A5A;
    const trap_lanes = [_]usize{ 0, 3, 5, 7, 63 };
    for (trap_lanes) |k| {
        // Case A: divide-by-zero traps at exact lane k (preserving 0..k-1, leaving k..63 untouched)
        {
            var num: [64]i32 align(16) = undefined;
            var den: [64]i32 align(16) = undefined;
            for (0..64) |i| {
                num[i] = @intCast((i + 1) * 100);
                den[i] = 5;
            }
            // Place a non-trapping INT32_MIN / -1 before the div-by-0 lane when possible
            if (k >= 2) {
                num[k - 2] = std.math.minInt(i32);
                den[k - 2] = -1;
            }
            den[k] = 0;

            for ([_]SimdExecTier{ .scalar, .sse2_v4, .avx2_v8 }) |tier| {
                var out: [64]i32 align(16) = [_]i32{SENTINEL} ** 64;
                const cols = [_]types.EcsColSlice{
                    .{ .ptr = std.mem.sliceAsBytes(&out).ptr, .stride = 4, .row_count = 64, .writable = true, .field_kinds = &.{.i32} },
                    .{ .ptr = std.mem.sliceAsBytes(&num).ptr, .stride = 4, .row_count = 64, .writable = false, .field_kinds = &.{.i32} },
                    .{ .ptr = std.mem.sliceAsBytes(&den).ptr, .stride = 4, .row_count = 64, .writable = false, .field_kinds = &.{.i32} },
                };
                const cctx = types.EcsChunkContext{ .cols = &cols, .row_count = 64 };
                const dr = try dispatch_simd.execVcolDirectForTest(.vcol_div_i32, tier, &cctx, 0, 0, 1, 0, 2, 0, false, 0.0, 0, 0.0);
                try std.testing.expect(dr.trapped);
                try std.testing.expectEqual(k, dr.first_trap_row);
                for (0..k) |r| {
                    const exp: i32 = if (num[r] == std.math.minInt(i32) and den[r] == -1) std.math.minInt(i32) else @divTrunc(num[r], den[r]);
                    try std.testing.expectEqual(exp, out[r]);
                }
                for (k..64) |r| try std.testing.expectEqual(SENTINEL, out[r]);
            }

            var out_f: [64]i32 align(16) = [_]i32{SENTINEL} ** 64;
            var out_u: [64]i32 align(16) = [_]i32{SENTINEL} ** 64;
            const cols_f = [_]types.EcsColSlice{
                .{ .ptr = std.mem.sliceAsBytes(&out_f).ptr, .stride = 4, .row_count = 64, .writable = true, .field_kinds = &.{.i32} },
                .{ .ptr = std.mem.sliceAsBytes(&num).ptr, .stride = 4, .row_count = 64, .writable = false, .field_kinds = &.{.i32} },
                .{ .ptr = std.mem.sliceAsBytes(&den).ptr, .stride = 4, .row_count = 64, .writable = false, .field_kinds = &.{.i32} },
            };
            const cols_u = [_]types.EcsColSlice{
                .{ .ptr = std.mem.sliceAsBytes(&out_u).ptr, .stride = 4, .row_count = 64, .writable = true, .field_kinds = &.{.i32} },
                .{ .ptr = std.mem.sliceAsBytes(&num).ptr, .stride = 4, .row_count = 64, .writable = false, .field_kinds = &.{.i32} },
                .{ .ptr = std.mem.sliceAsBytes(&den).ptr, .stride = 4, .row_count = 64, .writable = false, .field_kinds = &.{.i32} },
            };
            const ctx_f = types.EcsChunkContext{ .cols = &cols_f, .row_count = 64 };
            const ctx_u = types.EcsChunkContext{ .cols = &cols_u, .row_count = 64 };
            inst.clearEcsChunks();
            const cf = try inst.registerEcsChunk(&ctx_f);
            const cu = try inst.registerEcsChunk(&ctx_u);

            const rf = inst.callFunction(fnId(2), &.{TypedVal.fromI32(@intCast(cf))}, .{ .use_superinstructions = true }, null);
            const ru = inst.callFunction(fnId(2), &.{TypedVal.fromI32(@intCast(cu))}, .{ .use_superinstructions = false }, null);
            try std.testing.expectEqual(OutcomeStatus.trap, rf.status);
            try std.testing.expectEqualStrings("r01-t-divide-zero", rf.code);
            try std.testing.expectEqual(@as(u64, 1 + k + 1), rf.fuel_consumed);
            try std.testing.expectEqual(ru.fuel_consumed, rf.fuel_consumed);
            try std.testing.expectEqual(ru.instructions_executed, rf.instructions_executed);
            try std.testing.expectEqual(@as(u32, 10), rf.source_start);
            try std.testing.expectEqual(@as(u32, 24), rf.source_end);
            try std.testing.expectEqualSlices(i32, &out_u, &out_f);
            for (0..k) |r| {
                const exp: i32 = if (num[r] == std.math.minInt(i32) and den[r] == -1) std.math.minInt(i32) else @divTrunc(num[r], den[r]);
                try std.testing.expectEqual(exp, out_f[r]);
            }
            for (k..64) |r| try std.testing.expectEqual(SENTINEL, out_f[r]);
        }

        // Case B: INT32_MIN / -1 MUST NOT trap and MUST yield INT32_MIN (R01 parity with scalar div_i32)
        {
            var num: [64]i32 align(16) = undefined;
            var den: [64]i32 align(16) = undefined;
            for (0..64) |i| {
                num[i] = @intCast((i + 1) * 100);
                den[i] = 5;
            }
            num[k] = std.math.minInt(i32);
            den[k] = -1;

            for ([_]SimdExecTier{ .scalar, .sse2_v4, .avx2_v8 }) |tier| {
                var out: [64]i32 align(16) = [_]i32{SENTINEL} ** 64;
                const cols = [_]types.EcsColSlice{
                    .{ .ptr = std.mem.sliceAsBytes(&out).ptr, .stride = 4, .row_count = 64, .writable = true, .field_kinds = &.{.i32} },
                    .{ .ptr = std.mem.sliceAsBytes(&num).ptr, .stride = 4, .row_count = 64, .writable = false, .field_kinds = &.{.i32} },
                    .{ .ptr = std.mem.sliceAsBytes(&den).ptr, .stride = 4, .row_count = 64, .writable = false, .field_kinds = &.{.i32} },
                };
                const cctx = types.EcsChunkContext{ .cols = &cols, .row_count = 64 };
                const dr = try dispatch_simd.execVcolDirectForTest(.vcol_div_i32, tier, &cctx, 0, 0, 1, 0, 2, 0, false, 0.0, 0, 0.0);
                try std.testing.expect(!dr.trapped);
                for (0..64) |r| {
                    const exp: i32 = if (r == k) std.math.minInt(i32) else @divTrunc(num[r], den[r]);
                    try std.testing.expectEqual(exp, out[r]);
                }
            }

            var out_f: [64]i32 align(16) = [_]i32{SENTINEL} ** 64;
            var out_u: [64]i32 align(16) = [_]i32{SENTINEL} ** 64;
            const cols_f = [_]types.EcsColSlice{
                .{ .ptr = std.mem.sliceAsBytes(&out_f).ptr, .stride = 4, .row_count = 64, .writable = true, .field_kinds = &.{.i32} },
                .{ .ptr = std.mem.sliceAsBytes(&num).ptr, .stride = 4, .row_count = 64, .writable = false, .field_kinds = &.{.i32} },
                .{ .ptr = std.mem.sliceAsBytes(&den).ptr, .stride = 4, .row_count = 64, .writable = false, .field_kinds = &.{.i32} },
            };
            const cols_u = [_]types.EcsColSlice{
                .{ .ptr = std.mem.sliceAsBytes(&out_u).ptr, .stride = 4, .row_count = 64, .writable = true, .field_kinds = &.{.i32} },
                .{ .ptr = std.mem.sliceAsBytes(&num).ptr, .stride = 4, .row_count = 64, .writable = false, .field_kinds = &.{.i32} },
                .{ .ptr = std.mem.sliceAsBytes(&den).ptr, .stride = 4, .row_count = 64, .writable = false, .field_kinds = &.{.i32} },
            };
            const ctx_f = types.EcsChunkContext{ .cols = &cols_f, .row_count = 64 };
            const ctx_u = types.EcsChunkContext{ .cols = &cols_u, .row_count = 64 };
            inst.clearEcsChunks();
            const cf = try inst.registerEcsChunk(&ctx_f);
            const cu = try inst.registerEcsChunk(&ctx_u);

            const rf = inst.callFunction(fnId(2), &.{TypedVal.fromI32(@intCast(cf))}, .{ .use_superinstructions = true }, null);
            const ru = inst.callFunction(fnId(2), &.{TypedVal.fromI32(@intCast(cu))}, .{ .use_superinstructions = false }, null);
            try std.testing.expectEqual(OutcomeStatus.ok, rf.status);
            try std.testing.expectEqual(OutcomeStatus.ok, ru.status);
            try std.testing.expectEqual(@as(u64, 1 + 64 + 1), rf.fuel_consumed);
            try std.testing.expectEqual(ru.fuel_consumed, rf.fuel_consumed);
            try std.testing.expectEqual(ru.instructions_executed, rf.instructions_executed);
            try std.testing.expectEqualSlices(i32, &out_u, &out_f);
            try std.testing.expectEqual(std.math.minInt(i32), out_f[k]);
        }
    }
}

test "S10 Semantic Fuel (N + 1) & r01-t-fuel Row-Exact Parity (Multi-Op defer_fuel, Borrow Conflict, DebugHook)" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // fn 0: Vectorized 2D integrate (`ecs_chunk_len` + `vcol_scale_add_f32` x [defer] + `vcol_scale_add_f32` y [debit])
    const vec_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .vcol_scale_add_f32, .dst = bc.packVcolDst(0, 0, true), .a = 0, .b = 1, .imm32 = bc.packVcolSrc(0, 0, 1, 0), .start = 10, .end = 20 },
        .{ .op = .vcol_scale_add_f32, .dst = bc.packVcolDst(0, 1, false), .a = 0, .b = 1, .imm32 = bc.packVcolSrc(0, 1, 1, 1), .start = 20, .end = 30 },
        .{ .op = .ret, .a = 0xFFFF, .start = 30, .end = 34 },
    };

    // fn 1: Exact scalar 2D integrate loop reference
    const sca_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, // 0
        .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 }, // 1
        .{ .op = .const_i32, .dst = 3, .imm32 = 0, .start = 4, .end = 8 }, // 2: row=0
        .{ .op = .const_i32, .dst = 4, .imm32 = 1, .start = 4, .end = 8 }, // 3: one=1
        .{ .op = .fuel, .a = 2, .start = 10, .end = 20 }, // 4: loop fuel
        .{ .op = .lt_i32, .dst = 5, .a = 3, .b = 2, .start = 10, .end = 20 }, // 5
        .{ .op = .bool_not, .dst = 6, .a = 5, .start = 10, .end = 20 }, // 6
        .{ .op = .cond_br, .a = 6, .imm32 = 20, .start = 10, .end = 20 }, // 7
        .{ .op = .ecs_col_get, .dst = 7, .a = 0, .b = 3, .imm32 = (0 << 16) | 0 }, // 8: pos.x
        .{ .op = .ecs_col_get, .dst = 8, .a = 0, .b = 3, .imm32 = (1 << 16) | 0 }, // 9: vel.vx
        .{ .op = .mul_f32, .dst = 8, .a = 8, .b = 1 }, // 10
        .{ .op = .add_f32, .dst = 7, .a = 7, .b = 8 }, // 11
        .{ .op = .ecs_col_set, .dst = 7, .a = 0, .b = 3, .imm32 = (0 << 16) | 0 }, // 12
        .{ .op = .ecs_col_get, .dst = 7, .a = 0, .b = 3, .imm32 = (0 << 16) | 1 }, // 13: pos.y
        .{ .op = .ecs_col_get, .dst = 8, .a = 0, .b = 3, .imm32 = (1 << 16) | 1 }, // 14: vel.vy
        .{ .op = .mul_f32, .dst = 8, .a = 8, .b = 1 }, // 15
        .{ .op = .add_f32, .dst = 7, .a = 7, .b = 8 }, // 16
        .{ .op = .ecs_col_set, .dst = 7, .a = 0, .b = 3, .imm32 = (0 << 16) | 1 }, // 17
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4 }, // 18
        .{ .op = .br, .imm32 = 4 }, // 19
        .{ .op = .ret, .a = 0xFFFF }, // 20
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0xC0} ** 32,
        .abi_hash = [_]u8{0xC1} ** 32,
        .static_schema_hash = [_]u8{0xC2} ** 32,
        .functions = &.{
            .{ .function_id = fnId(10), .param_count = 2, .reg_count = 4, .ops = &vec_ops },
            .{ .function_id = fnId(11), .param_count = 2, .reg_count = 10, .ops = &sca_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    const dt = TypedVal.fromF32Bits(@bitCast(@as(f32, 0.25)));
    const fuel_budgets = [_]u64{ 1, 2, 5, 10, 11, 12, 13 };
    const N: usize = 10;
    for (fuel_budgets) |budget| {
        var px_v: [N]f32 align(16) = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
        var py_v: [N]f32 align(16) = .{ 11, 12, 13, 14, 15, 16, 17, 18, 19, 20 };
        var px_s: [N]f32 align(16) = px_v;
        var py_s: [N]f32 align(16) = py_v;
        var vx: [N]f32 align(16) = .{ 4, 8, 12, 16, 20, 24, 28, 32, 36, 40 };
        var vy: [N]f32 align(16) = .{ -4, -8, -12, -16, -20, -24, -28, -32, -36, -40 };

        const pos_fbs_v = [_][]align(16) u8{ std.mem.sliceAsBytes(&px_v), std.mem.sliceAsBytes(&py_v) };
        const pos_fbs_s = [_][]align(16) u8{ std.mem.sliceAsBytes(&px_s), std.mem.sliceAsBytes(&py_s) };
        const vel_fbs = [_][]align(16) u8{ std.mem.sliceAsBytes(&vx), std.mem.sliceAsBytes(&vy) };

        const cols_v = [_]types.EcsColSlice{
            .{ .ptr = pos_fbs_v[0].ptr, .stride = 8, .row_count = N, .writable = true, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &pos_fbs_v },
            .{ .ptr = vel_fbs[0].ptr, .stride = 8, .row_count = N, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &vel_fbs },
        };
        const cols_s = [_]types.EcsColSlice{
            .{ .ptr = pos_fbs_s[0].ptr, .stride = 8, .row_count = N, .writable = true, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &pos_fbs_s },
            .{ .ptr = vel_fbs[0].ptr, .stride = 8, .row_count = N, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &vel_fbs },
        };
        const ctx_v = types.EcsChunkContext{ .cols = &cols_v, .row_count = N };
        const ctx_s = types.EcsChunkContext{ .cols = &cols_s, .row_count = N };
        inst.clearEcsChunks();
        const cv = try inst.registerEcsChunk(&ctx_v);
        const cs = try inst.registerEcsChunk(&ctx_s);

        const rv = inst.callFunction(fnId(10), &.{ TypedVal.fromI32(@intCast(cv)), dt }, .{ .semantic_fuel = budget }, null);
        const rs = inst.callFunction(fnId(11), &.{ TypedVal.fromI32(@intCast(cs)), dt }, .{ .semantic_fuel = budget }, null);

        try std.testing.expectEqual(rs.status, rv.status);
        try std.testing.expectEqualStrings(rs.code, rv.code);
        try std.testing.expectEqual(rs.fuel_consumed, rv.fuel_consumed);
        try std.testing.expectEqual(rs.fuel_remaining, rv.fuel_remaining);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&px_s), std.mem.sliceAsBytes(&px_v));
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&py_s), std.mem.sliceAsBytes(&py_v));
    }

    // Read-only column write MUST trap r01-t-borrow-conflict with zero mutations
    var ro_x: [8]f32 align(16) = .{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var ro_y: [8]f32 align(16) = .{ 9, 10, 11, 12, 13, 14, 15, 16 };
    const ro_orig = ro_x;
    const ro_fbs = [_][]align(16) u8{ std.mem.sliceAsBytes(&ro_x), std.mem.sliceAsBytes(&ro_y) };
    const ro_cols = [_]types.EcsColSlice{
        .{ .ptr = ro_fbs[0].ptr, .stride = 8, .row_count = 8, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &ro_fbs },
        .{ .ptr = ro_fbs[0].ptr, .stride = 8, .row_count = 8, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &ro_fbs },
    };
    const ro_ctx = types.EcsChunkContext{ .cols = &ro_cols, .row_count = 8 };
    inst.clearEcsChunks();
    const ro_id = try inst.registerEcsChunk(&ro_ctx);
    const ro_res = inst.callFunction(fnId(10), &.{ TypedVal.fromI32(@intCast(ro_id)), dt }, .{}, null);
    try std.testing.expectEqual(OutcomeStatus.trap, ro_res.status);
    try std.testing.expectEqualStrings("r01-t-borrow-conflict", ro_res.code);
    try std.testing.expectEqualSlices(f32, &ro_orig, &ro_x);

    // DebugHook stepping over vcol_* instructions executes cleanly
    var dbg = types.DebugHook{ .step_all = true, .max_events = 16 };
    defer dbg.deinit(alloc);
    var dbg_x: [8]f32 align(16) = .{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var dbg_y: [8]f32 align(16) = .{ 1, 1, 1, 1, 1, 1, 1, 1 };
    const dbg_fbs = [_][]align(16) u8{ std.mem.sliceAsBytes(&dbg_x), std.mem.sliceAsBytes(&dbg_y) };
    const dbg_cols = [_]types.EcsColSlice{
        .{ .ptr = dbg_fbs[0].ptr, .stride = 8, .row_count = 8, .writable = true, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &dbg_fbs },
        .{ .ptr = dbg_fbs[0].ptr, .stride = 8, .row_count = 8, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &dbg_fbs },
    };
    const dbg_ctx = types.EcsChunkContext{ .cols = &dbg_cols, .row_count = 8 };
    inst.clearEcsChunks();
    const dbg_id = try inst.registerEcsChunk(&dbg_ctx);
    const dbg_res = inst.callFunction(fnId(10), &.{ TypedVal.fromI32(@intCast(dbg_id)), dt }, .{ .debug_hook = &dbg }, null);
    try std.testing.expectEqual(OutcomeStatus.ok, dbg_res.status);
    try std.testing.expectEqual(@as(usize, 5), dbg.events.items.len);
}

test "S10 Fuzz: 280 mutation rounds + structural negative checks over opcodes 184..195 verifier (0 crashes / 0 leaks)" {
    const alloc = std.testing.allocator;
    const base_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0 },
        .{ .op = .vcol_scale_add_f32, .dst = bc.packVcolDst(0, 0, true), .a = 0, .b = 1, .imm32 = bc.packVcolSrc(0, 0, 1, 0) },
        .{ .op = .vcol_mul_add_f32, .dst = bc.packVcolDst(0, 1, true), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(1, 0, 1, 1) },
        .{ .op = .vcol_div_i32, .dst = bc.packVcolDst(0, 0, false), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(1, 0, 2, 0) },
        .{ .op = .vcol_add_f64, .dst = bc.packVcolDst(0, 0, false), .a = 0, .b = 1, .imm32 = bc.packVcolSrc(1, 0, 0, 0) },
        .{ .op = .ret, .a = 2 },
    };
    const tbc = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0xD0} ** 32,
        .abi_hash = [_]u8{0xD1} ** 32,
        .static_schema_hash = [_]u8{0xD2} ** 32,
        .functions = &.{.{ .function_id = fnId(20), .param_count = 2, .reg_count = 4, .ops = &base_ops }},
    });
    defer alloc.free(tbc);

    // Valid baseline verifies cleanly
    var ok_mod = try bc.verifyAndPredecode(alloc, tbc, null);
    ok_mod.deinit();

    // Negative structural checks MUST reject fail-closed
    const bad_cases = [_]struct { op: bc.RawOpSpec, err: bc.VerifyError }{
        .{ .op = .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 1, .imm32 = 0 }, .err = error.InvalidOpcode },
        .{ .op = .{ .op = .ecs_chunk_len, .dst = 99, .a = 0, .b = 0, .imm32 = 0 }, .err = error.InvalidRegister },
        .{ .op = .{ .op = .vcol_add_f32, .dst = 0x2000, .a = 0, .b = 0xFFFF, .imm32 = 0 }, .err = error.InvalidOpcode }, // reserved dst bit
        .{ .op = .{ .op = .vcol_add_f32, .dst = 0, .a = 0, .b = 0xFFFF, .imm32 = 0x1000 }, .err = error.InvalidOpcode }, // reserved imm bit
        .{ .op = .{ .op = .vcol_scale_add_f32, .dst = 0, .a = 0, .b = 0xFFFF, .imm32 = 0 }, .err = error.InvalidRegister }, // missing scalar reg
        .{ .op = .{ .op = .vcol_mul_add_f32, .dst = 0, .a = 0, .b = 1, .imm32 = 0 }, .err = error.InvalidOpcode }, // non-0xFFFF b
        .{ .op = .{ .op = .vcol_div_i32, .dst = 0, .a = 0, .b = 1, .imm32 = bc.packVcolSrc(0, 0, 1, 0) }, .err = error.InvalidOpcode }, // non-zero b_col with scalar reg
        .{ .op = .{ .op = .vcol_add_f64, .dst = 0, .a = 99, .b = 0xFFFF, .imm32 = 0 }, .err = error.InvalidRegister }, // OOB chunk reg
    };
    for (bad_cases, 0..) |tc, ci| {
        const bops = [_]bc.RawOpSpec{
            .{ .op = .fuel, .a = 1 },
            tc.op,
            .{ .op = .ret, .a = 0xFFFF },
        };
        const raw = try bc.encodeModule(alloc, .{
            .force_v3 = true,
            .module_id = [_]u8{0xD5} ** 32,
            .abi_hash = [_]u8{0xD6} ** 32,
            .static_schema_hash = [_]u8{0xD7} ** 32,
            .functions = &.{.{ .function_id = fnId(@intCast(30 + ci)), .param_count = 2, .reg_count = 4, .ops = &bops }},
        });
        defer alloc.free(raw);
        try std.testing.expectError(tc.err, bc.verifyAndPredecode(alloc, raw, null));
    }

    // 280 deterministic fuzz mutation rounds with recomputed SHA-256 header
    var prng = std.Random.DefaultPrng.init(0x510_510_0001);
    const rng = prng.random();
    var round: usize = 0;
    while (round < 280) : (round += 1) {
        const mut = try alloc.dupe(u8, tbc);
        defer alloc.free(mut);
        const mode = round % 3;
        if (mode == 0) {
            const cut = rng.uintLessThan(usize, mut.len);
            if (bc.verifyAndPredecode(alloc, mut[0..cut], null)) |m_ok| {
                var m = m_ok;
                m.deinit();
            } else |_| {}
        } else {
            const flips = 1 + rng.uintLessThan(usize, 5);
            for (0..flips) |_| {
                const idx = 48 + rng.uintLessThan(usize, mut.len - 48);
                mut[idx] = rng.int(u8);
            }
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(mut[48..], &digest, .{});
            @memcpy(mut[16..48], &digest);
            if (bc.verifyAndPredecode(alloc, mut, null)) |m_ok| {
                var m = m_ok;
                m.deinit();
            } else |_| {}
        }
    }
}

test "S10 Benchmark: 100,000-entity DynamicChunk vcol_scale_add_f32 vs scalar ecs_col loop bit-exact parity & speedup" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    const vec_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0 },
        .{ .op = .vcol_scale_add_f32, .dst = bc.packVcolDst(0, 0, true), .a = 0, .b = 1, .imm32 = bc.packVcolSrc(0, 0, 1, 0) },
        .{ .op = .vcol_scale_add_f32, .dst = bc.packVcolDst(0, 1, false), .a = 0, .b = 1, .imm32 = bc.packVcolSrc(0, 1, 1, 1) },
        .{ .op = .ret, .a = 0xFFFF },
    };
    const sca_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 1 },
        .{ .op = .fuel, .a = 2 },
        .{ .op = .lt_i32, .dst = 5, .a = 3, .b = 2 },
        .{ .op = .bool_not, .dst = 6, .a = 5 },
        .{ .op = .cond_br, .a = 6, .imm32 = 20 },
        .{ .op = .ecs_col_get, .dst = 7, .a = 0, .b = 3, .imm32 = (0 << 16) | 0 },
        .{ .op = .ecs_col_get, .dst = 8, .a = 0, .b = 3, .imm32 = (1 << 16) | 0 },
        .{ .op = .mul_f32, .dst = 8, .a = 8, .b = 1 },
        .{ .op = .add_f32, .dst = 7, .a = 7, .b = 8 },
        .{ .op = .ecs_col_set, .dst = 7, .a = 0, .b = 3, .imm32 = (0 << 16) | 0 },
        .{ .op = .ecs_col_get, .dst = 7, .a = 0, .b = 3, .imm32 = (0 << 16) | 1 },
        .{ .op = .ecs_col_get, .dst = 8, .a = 0, .b = 3, .imm32 = (1 << 16) | 1 },
        .{ .op = .mul_f32, .dst = 8, .a = 8, .b = 1 },
        .{ .op = .add_f32, .dst = 7, .a = 7, .b = 8 },
        .{ .op = .ecs_col_set, .dst = 7, .a = 0, .b = 3, .imm32 = (0 << 16) | 1 },
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4 },
        .{ .op = .br, .imm32 = 4 },
        .{ .op = .ret, .a = 0xFFFF },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0xE0} ** 32,
        .abi_hash = [_]u8{0xE1} ** 32,
        .static_schema_hash = [_]u8{0xE2} ** 32,
        .functions = &.{
            .{ .function_id = fnId(50), .param_count = 2, .reg_count = 4, .ops = &vec_ops },
            .{ .function_id = fnId(51), .param_count = 2, .reg_count = 10, .ops = &sca_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();

    // Build two identical 100,000-entity DynamicEcsWorlds (1,563 chunks x 64)
    const ENTITIES: usize = 100_000;
    var w_vec = storage.DynamicEcsWorld.init(alloc);
    defer w_vec.deinit();
    var w_sca = storage.DynamicEcsWorld.init(alloc);
    defer w_sca.deinit();

    const pos_v = try w_vec.registerComponentSchema("Pos", &.{ .{ .name = "x", .kind = .f32 }, .{ .name = "y", .kind = .f32 } });
    const vel_v = try w_vec.registerComponentSchema("Vel", &.{ .{ .name = "vx", .kind = .f32 }, .{ .name = "vy", .kind = .f32 } });
    const pos_s = try w_sca.registerComponentSchema("Pos", &.{ .{ .name = "x", .kind = .f32 }, .{ .name = "y", .kind = .f32 } });
    const vel_s = try w_sca.registerComponentSchema("Vel", &.{ .{ .name = "vx", .kind = .f32 }, .{ .name = "vy", .kind = .f32 } });
    const mask = storage.DynamicEcsWorld.maskFor(pos_v) | storage.DynamicEcsWorld.maskFor(vel_v);

    for (0..ENTITIES) |i| {
        const px: f32 = @as(f32, @floatFromInt(@as(i32, @intCast(i % 256)) - 128)) * 0.25;
        const py: f32 = @as(f32, @floatFromInt(@as(i32, @intCast((i * 7) % 256)) - 128)) * 0.125;
        const vx: f32 = @as(f32, @floatFromInt(@as(i32, @intCast((i % 11))) - 5)) * 0.5;
        const vy: f32 = @as(f32, @floatFromInt(@as(i32, @intCast((i % 9))) - 4)) * 0.375;
        const ev = try w_vec.spawn(mask);
        try w_vec.setFieldF32(ev, pos_v, 0, px);
        try w_vec.setFieldF32(ev, pos_v, 1, py);
        try w_vec.setFieldF32(ev, vel_v, 0, vx);
        try w_vec.setFieldF32(ev, vel_v, 1, vy);
        const es = try w_sca.spawn(mask);
        try w_sca.setFieldF32(es, pos_s, 0, px);
        try w_sca.setFieldF32(es, pos_s, 1, py);
        try w_sca.setFieldF32(es, vel_s, 0, vx);
        try w_sca.setFieldF32(es, vel_s, 1, vy);
    }

    const chunks_v = w_vec.archetypes.items[0].chunks.items;
    const chunks_s = w_sca.archetypes.items[0].chunks.items;
    try std.testing.expectEqual(chunks_s.len, chunks_v.len);

    const binds_v = try alloc.alloc(dispatch_simd.DynamicChunkBinding, chunks_v.len);
    defer alloc.free(binds_v);
    const binds_s = try alloc.alloc(dispatch_simd.DynamicChunkBinding, chunks_s.len);
    defer alloc.free(binds_s);

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    const cids_v = try alloc.alloc(u32, chunks_v.len);
    defer alloc.free(cids_v);
    const cids_s = try alloc.alloc(u32, chunks_s.len);
    defer alloc.free(cids_s);
    for (chunks_v, 0..) |ch, ci| {
        binds_v[ci] = .{};
        const ctx = try binds_v[ci].bind(ch, &.{ .{ .comp_id = pos_v, .writable = true }, .{ .comp_id = vel_v, .writable = false } }, false);
        cids_v[ci] = try inst.registerEcsChunk(ctx);
    }
    for (chunks_s, 0..) |ch, ci| {
        binds_s[ci] = .{};
        const ctx = try binds_s[ci].bind(ch, &.{ .{ .comp_id = pos_s, .writable = true }, .{ .comp_id = vel_s, .writable = false } }, false);
        cids_s[ci] = try inst.registerEcsChunk(ctx);
    }

    const dt = TypedVal.fromF32Bits(@bitCast(@as(f32, 0.016666668)));
    const lim = types.RequestLimits{ .semantic_fuel = 1000, .physical_instructions = 100_000, .use_superinstructions = true };

    const t0 = platform.monotonicTicks();
    for (cids_v) |cid| {
        const r = inst.callFunction(fnId(50), &.{ TypedVal.fromI32(@intCast(cid)), dt }, lim, null);
        try std.testing.expectEqual(OutcomeStatus.ok, r.status);
    }
    const t1 = platform.monotonicTicks();
    for (cids_s) |cid| {
        const r = inst.callFunction(fnId(51), &.{ TypedVal.fromI32(@intCast(cid)), dt }, lim, null);
        try std.testing.expectEqual(OutcomeStatus.ok, r.status);
    }
    const t2 = platform.monotonicTicks();

    // 100% bit-exact parity across ALL 100,000 entities!
    for (chunks_v, chunks_s) |cv, cs| {
        const pv = cv.findColumn(pos_v).?;
        const ps = cs.findColumn(pos_s).?;
        try std.testing.expectEqualSlices(u8, pv.field_buffers[0][0 .. cv.len * 4], ps.field_buffers[0][0 .. cs.len * 4]);
        try std.testing.expectEqualSlices(u8, pv.field_buffers[1][0 .. cv.len * 4], ps.field_buffers[1][0 .. cs.len * 4]);
    }
    const vec_ticks = @max(@as(i64, 1), t1 - t0);
    const sca_ticks = @max(@as(i64, 1), t2 - t1);
    try std.testing.expect(sca_ticks > vec_ticks * 3);
    _ = isa_dispatch.activeIsa();
}

test "S10 Regression: sub-32-bit EcsColKind never aliases .i32 and field_idx >= 16 fails closed" {
    const alloc = std.testing.allocator;

    // 1. Sub-32-bit component (.bool, .i8, .u8, .i16, .u16) MUST trap r01-t-bounds on vcol_add_i32 without corrupting SoA/AoS
    var w_sub = storage.DynamicEcsWorld.init(alloc);
    defer w_sub.deinit();
    const sub_c = try w_sub.registerComponentSchema("SmallFlags", &.{
        .{ .name = "flag", .kind = .bool },
        .{ .name = "s8", .kind = .i8 },
        .{ .name = "u8v", .kind = .u8 },
        .{ .name = "s16", .kind = .i16 },
        .{ .name = "u16v", .kind = .u16 },
    });
    for (0..8) |_| _ = try w_sub.spawn(storage.DynamicEcsWorld.maskFor(sub_c));
    const sub_ch = w_sub.archetypes.items[0].chunks.items[0];
    var sub_bind = dispatch_simd.DynamicChunkBinding{};
    const sub_ctx = try sub_bind.bind(sub_ch, &.{.{ .comp_id = sub_c, .writable = true }}, true);
    for (0..5) |fi| {
        try std.testing.expectError(
            error.Bounds,
            dispatch_simd.execVcolDirectForTest(.vcol_add_i32, .sse2_v4, sub_ctx, 0, fi, 0, fi, 0, fi, true, 0.0, 1, 0.0),
        );
    }

    // 2. Component with 17 fields (> MAX_FIELDS = 16): field_idx == 16 MUST fail closed instead of bypassing field_kinds!
    var w_wide = storage.DynamicEcsWorld.init(alloc);
    defer w_wide.deinit();
    const wide_specs = [_]storage.ComponentFieldInit{
        .{ .name = "f0", .kind = .f32 },  .{ .name = "f1", .kind = .f32 },  .{ .name = "f2", .kind = .f32 },  .{ .name = "f3", .kind = .f32 },
        .{ .name = "f4", .kind = .f32 },  .{ .name = "f5", .kind = .f32 },  .{ .name = "f6", .kind = .f32 },  .{ .name = "f7", .kind = .f32 },
        .{ .name = "f8", .kind = .f32 },  .{ .name = "f9", .kind = .f32 },  .{ .name = "f10", .kind = .f32 }, .{ .name = "f11", .kind = .f32 },
        .{ .name = "f12", .kind = .f32 }, .{ .name = "f13", .kind = .f32 }, .{ .name = "f14", .kind = .f32 }, .{ .name = "f15", .kind = .f32 },
        .{ .name = "f16", .kind = .f32 },
    };
    const wide_c = try w_wide.registerComponentSchema("Wide17", &wide_specs);
    for (0..8) |_| _ = try w_wide.spawn(storage.DynamicEcsWorld.maskFor(wide_c));
    const wide_ch = w_wide.archetypes.items[0].chunks.items[0];
    var wide_bind = dispatch_simd.DynamicChunkBinding{};
    const wide_ctx = try wide_bind.bind(wide_ch, &.{.{ .comp_id = wide_c, .writable = true }}, false);
    try std.testing.expectEqual(@as(usize, dispatch_simd.DynamicChunkBinding.MAX_FIELDS), wide_ctx.cols[0].soa_field_buffers.len);
    try std.testing.expectError(
        error.Bounds,
        dispatch_simd.execVcolDirectForTest(.vcol_add_f64, .sse2_v4, wide_ctx, 0, 16, 0, 16, 0, 16, true, 0.0, 0, 1.0),
    );
}

test "S10 Regression: defer_fuel verifier rejects dangling/cross-block chains and borrow-conflict debits exact header fuel" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // 1. Verifier MUST reject dangling defer_fuel == true before ret
    const dangling_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .vcol_add_f32, .dst = bc.packVcolDst(0, 0, true), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(0, 0, 1, 0) },
        .{ .op = .ret, .a = 0xFFFF },
    };
    const bad1 = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0xE1} ** 32,
        .abi_hash = [_]u8{0xE2} ** 32,
        .static_schema_hash = [_]u8{0xE3} ** 32,
        .functions = &.{.{ .function_id = fnId(60), .param_count = 1, .reg_count = 2, .ops = &dangling_ops }},
    });
    defer alloc.free(bad1);
    try std.testing.expectError(error.InvalidOpcode, bc.verifyAndPredecode(alloc, bad1, null));

    // 2. Verifier MUST reject defer_fuel == true followed by different chunk reg
    const mismatch_chunk_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .vcol_add_f32, .dst = bc.packVcolDst(0, 0, true), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(0, 0, 1, 0) },
        .{ .op = .vcol_add_f32, .dst = bc.packVcolDst(0, 1, false), .a = 1, .b = 0xFFFF, .imm32 = bc.packVcolSrc(0, 1, 1, 1) },
        .{ .op = .ret, .a = 0xFFFF },
    };
    const bad2 = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0xE1} ** 32,
        .abi_hash = [_]u8{0xE2} ** 32,
        .static_schema_hash = [_]u8{0xE3} ** 32,
        .functions = &.{.{ .function_id = fnId(61), .param_count = 2, .reg_count = 3, .ops = &mismatch_chunk_ops }},
    });
    defer alloc.free(bad2);
    try std.testing.expectError(error.InvalidOpcode, bc.verifyAndPredecode(alloc, bad2, null));

    // 3. Verifier MUST reject defer_fuel == true separated from terminator by a branch target
    const split_bb_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .cond_br, .a = 1, .imm32 = 3 }, // makes pc 3 a branch target!
        .{ .op = .vcol_add_f32, .dst = bc.packVcolDst(0, 0, true), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(0, 0, 1, 0) },
        .{ .op = .vcol_add_f32, .dst = bc.packVcolDst(0, 1, false), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(0, 1, 1, 1) },
        .{ .op = .ret, .a = 0xFFFF },
    };
    const bad3 = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0xE1} ** 32,
        .abi_hash = [_]u8{0xE2} ** 32,
        .static_schema_hash = [_]u8{0xE3} ** 32,
        .functions = &.{.{ .function_id = fnId(62), .param_count = 2, .reg_count = 3, .ops = &split_bb_ops }},
    });
    defer alloc.free(bad3);
    try std.testing.expectError(error.InvalidOpcode, bc.verifyAndPredecode(alloc, bad3, null));

    // 4. Read-only column write on defer_fuel == true debits exact 1 loop-header fuel (total fuel_consumed == 2)
    const valid_ro_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .vcol_add_f32, .dst = bc.packVcolDst(0, 0, true), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(0, 0, 1, 0) },
        .{ .op = .vcol_add_f32, .dst = bc.packVcolDst(0, 1, false), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(0, 1, 1, 1) },
        .{ .op = .ret, .a = 0xFFFF },
    };
    const ok_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0xE4} ** 32,
        .abi_hash = [_]u8{0xE5} ** 32,
        .static_schema_hash = [_]u8{0xE6} ** 32,
        .functions = &.{.{ .function_id = fnId(63), .param_count = 1, .reg_count = 2, .ops = &valid_ro_ops }},
    });
    defer alloc.free(ok_bytes);
    var ok_mod = try bc.verifyAndPredecode(alloc, ok_bytes, null);
    defer ok_mod.deinit();

    var f0: [8]f32 align(16) = .{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var f1: [8]f32 align(16) = .{ 1, 1, 1, 1, 1, 1, 1, 1 };
    const fbs = [_][]align(16) u8{ std.mem.sliceAsBytes(&f0), std.mem.sliceAsBytes(&f1) };
    const cols = [_]types.EcsColSlice{
        .{ .ptr = fbs[0].ptr, .stride = 8, .row_count = 8, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &fbs },
        .{ .ptr = fbs[0].ptr, .stride = 8, .row_count = 8, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &fbs },
    };
    const cctx = types.EcsChunkContext{ .cols = &cols, .row_count = 8 };
    const inst = try VmInstance.create(rt, &ok_mod, &rt.capabilities, .{});
    defer inst.destroy();
    const cid = try inst.registerEcsChunk(&cctx);
    const res = inst.callFunction(fnId(63), &.{TypedVal.fromI32(@intCast(cid))}, .{}, null);
    try std.testing.expectEqual(OutcomeStatus.trap, res.status);
    try std.testing.expectEqualStrings("r01-t-borrow-conflict", res.code);
    try std.testing.expectEqual(@as(u64, 2), res.fuel_consumed);
}

test "S10 ARM64 NEON 128-bit SIMD tier matches scalar bit-for-bit across f32/i32/f64" {
    if (comptime platform.IS_AARCH64) {
        try std.testing.expectEqual(SimdExecTier.arm64_neon_v4, dispatch_simd.activeSimdTier());
    }

    const n: usize = 19;
    var a_f32: [n]f32 align(16) = undefined;
    var b_f32: [n]f32 align(16) = undefined;
    var dst_sc: [n]f32 align(16) = undefined;
    var dst_neon: [n]f32 align(16) = undefined;
    fillEdgeF32Pattern(&a_f32, 1);
    fillEdgeF32Pattern(&b_f32, 4);
    fillEdgeF32Pattern(&dst_sc, 7);
    dst_neon = dst_sc;

    const c_sc = [_]types.EcsColSlice{
        .{ .ptr = std.mem.sliceAsBytes(&dst_sc).ptr, .stride = 4, .row_count = n, .writable = true, .field_kinds = &.{.f32} },
        .{ .ptr = std.mem.sliceAsBytes(&a_f32).ptr, .stride = 4, .row_count = n, .writable = false, .field_kinds = &.{.f32} },
        .{ .ptr = std.mem.sliceAsBytes(&b_f32).ptr, .stride = 4, .row_count = n, .writable = false, .field_kinds = &.{.f32} },
    };
    const c_neon = [_]types.EcsColSlice{
        .{ .ptr = std.mem.sliceAsBytes(&dst_neon).ptr, .stride = 4, .row_count = n, .writable = true, .field_kinds = &.{.f32} },
        .{ .ptr = std.mem.sliceAsBytes(&a_f32).ptr, .stride = 4, .row_count = n, .writable = false, .field_kinds = &.{.f32} },
        .{ .ptr = std.mem.sliceAsBytes(&b_f32).ptr, .stride = 4, .row_count = n, .writable = false, .field_kinds = &.{.f32} },
    };
    _ = try dispatch_simd.execVcolDirectForTest(.vcol_mul_add_f32, .scalar, &.{ .cols = &c_sc, .row_count = n }, 0, 0, 1, 0, 2, 0, false, 0.0, 0, 0.0);
    _ = try dispatch_simd.execVcolDirectForTest(.vcol_mul_add_f32, .arm64_neon_v4, &.{ .cols = &c_neon, .row_count = n }, 0, 0, 1, 0, 2, 0, false, 0.0, 0, 0.0);
    for (0..n) |i| {
        try std.testing.expectEqual(@as(u32, @bitCast(dst_sc[i])), @as(u32, @bitCast(dst_neon[i])));
    }

    var a_f64: [n]f64 align(16) = undefined;
    var b_f64: [n]f64 align(16) = undefined;
    var d64_sc: [n]f64 align(16) = [_]f64{0.0} ** n;
    var d64_neon: [n]f64 align(16) = [_]f64{0.0} ** n;
    fillEdgeF64Pattern(&a_f64, 2);
    fillEdgeF64Pattern(&b_f64, 5);
    const c64_sc = [_]types.EcsColSlice{
        .{ .ptr = std.mem.sliceAsBytes(&d64_sc).ptr, .stride = 8, .row_count = n, .writable = true, .field_kinds = &.{.f64} },
        .{ .ptr = std.mem.sliceAsBytes(&a_f64).ptr, .stride = 8, .row_count = n, .writable = false, .field_kinds = &.{.f64} },
        .{ .ptr = std.mem.sliceAsBytes(&b_f64).ptr, .stride = 8, .row_count = n, .writable = false, .field_kinds = &.{.f64} },
    };
    const c64_neon = [_]types.EcsColSlice{
        .{ .ptr = std.mem.sliceAsBytes(&d64_neon).ptr, .stride = 8, .row_count = n, .writable = true, .field_kinds = &.{.f64} },
        .{ .ptr = std.mem.sliceAsBytes(&a_f64).ptr, .stride = 8, .row_count = n, .writable = false, .field_kinds = &.{.f64} },
        .{ .ptr = std.mem.sliceAsBytes(&b_f64).ptr, .stride = 8, .row_count = n, .writable = false, .field_kinds = &.{.f64} },
    };
    _ = try dispatch_simd.execVcolDirectForTest(.vcol_add_f64, .scalar, &.{ .cols = &c64_sc, .row_count = n }, 0, 0, 1, 0, 2, 0, false, 0.0, 0, 0.0);
    _ = try dispatch_simd.execVcolDirectForTest(.vcol_add_f64, .arm64_neon_v4, &.{ .cols = &c64_neon, .row_count = n }, 0, 0, 1, 0, 2, 0, false, 0.0, 0, 0.0);
    for (0..n) |i| {
        try std.testing.expectEqual(@as(u64, @bitCast(d64_sc[i])), @as(u64, @bitCast(d64_neon[i])));
    }
}
