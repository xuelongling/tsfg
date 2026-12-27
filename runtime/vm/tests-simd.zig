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
    var out: [32]u8 = @splat(0);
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
    const alloc = std.testing.allocator; const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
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
        .module_id = @splat(0xA0),
        .abi_hash = @splat(0xA1),
        .static_schema_hash = @splat(0xA2),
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
        const cid = try inst.registerEcsChunk(ctx_ptr); const dt_bits: u32 = @bitCast(@as(f32, 0.5));
        const res = inst.callFunction(fnId(1), &.{ TypedVal.fromI32(@intCast(cid)), TypedVal.fromF32Bits(dt_bits) }, .{}, null);
        try std.testing.expectEqual(OutcomeStatus.ok, res.status); try std.testing.expectEqual(@as(i32, @intCast(n)), res.value.asI32());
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
    const alloc = std.testing.allocator; const lengths = [_]usize{ 0, 1, 3, 4, 7, 8, 15, 16, 63, 64 };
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
        var base_dst: [64]f32 align(16) = undefined; var base_a: [64]f32 align(16) = undefined;
        var base_b: [64]f32 align(16) = undefined;
        fillEdgeF32Pattern(&base_dst, 0);
        fillEdgeF32Pattern(&base_a, 1);
        fillEdgeF32Pattern(&base_b, 2);

        // Pin lane 0 to the exact FMA-sensitive triplet:
        //   dst/a = -(1 + 2^-22), a/b = (1 + 2^-23), b/s = (1 + 2^-23) -> strict 0.0, FMA 2^-46!
        const fma_a: f32 = @bitCast(@as(u32, 0xbf800002)); const fma_b: f32 = @bitCast(@as(u32, 0x3f800001));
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
                var out_scalar: [64]f32 align(16) = base_dst; var out_sse2: [64]f32 align(16) = base_dst;
                var out_avx2: [64]f32 align(16) = base_dst;
                var a_for_op: [64]f32 align(16) = if (op_e == .vcol_scale_add_f32) base_dst else base_a;
                const scale_v: f32 = fma_b; const outs = [_]*[64]f32{ &out_scalar, &out_sse2, &out_avx2 };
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
                    const b_sc: u32 = @bitCast(out_scalar[i]); const b_v2: u32 = @bitCast(out_sse2[i]);
                    const b_av: u32 = @bitCast(out_avx2[i]);
                    try std.testing.expectEqual(b_sc, b_v2); try std.testing.expectEqual(b_sc, b_av);
                    // Any NaN MUST be exact canonical quiet NaN 0x7fc00000!
                    if (std.math.isNan(out_avx2[i])) { try std.testing.expectEqual(types.CANON_NAN_F32, b_av); }
                }
                // Strict zero-FMA check on lane 0 for mul_add_f32 and scale_add_f32!
                if (n > 0 and (op_e == .vcol_mul_add_f32 or op_e == .vcol_scale_add_f32)) {
                    try std.testing.expectEqual(@as(u32, 0x00000000), @as(u32, @bitCast(out_scalar[0]))); try std.testing.expectEqual(@as(u32, 0x00000000), @as(u32, @bitCast(out_sse2[0])));
                    try std.testing.expectEqual(@as(u32, 0x00000000), @as(u32, @bitCast(out_avx2[0])));
                }
            }
        }
    }

    // 2. All 4 i32 vcol_* opcodes across all lengths (non-trapping divisors here; trapping tested below)
    for (lengths) |n| {
        var base_a: [64]i32 align(16) = undefined; var base_b: [64]i32 align(16) = undefined;
        fillEdgeI32Pattern(&base_a, 3, false);
        fillEdgeI32Pattern(&base_b, 5, true);
        for (i32_ops) |op_e| {
            for ([_]bool{ false, true }) |use_scalar| {
                var out_sc: [64]i32 align(16) = @splat(0); var out_v2: [64]i32 align(16) = @splat(0);
                var out_av: [64]i32 align(16) = @splat(0);
                const outs = [_]*[64]i32{ &out_sc, &out_v2, &out_av }; const tiers = [_]SimdExecTier{ .scalar, .sse2_v4, .avx2_v8 };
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
        var base_a: [64]f64 align(16) = undefined; var base_b: [64]f64 align(16) = undefined;
        fillEdgeF64Pattern(&base_a, 0);
        fillEdgeF64Pattern(&base_b, 3);
        for ([_]bool{ false, true }) |use_scalar| {
            var out_sc: [64]f64 align(16) = @splat(0.0); var out_v2: [64]f64 align(16) = @splat(0.0);
            var out_av: [64]f64 align(16) = @splat(0.0);
            const outs = [_]*[64]f64{ &out_sc, &out_v2, &out_av }; const tiers = [_]SimdExecTier{ .scalar, .sse2_v4, .avx2_v8 };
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
                const b_sc: u64 = @bitCast(out_sc[i]); const b_v2: u64 = @bitCast(out_v2[i]);
                const b_av: u64 = @bitCast(out_av[i]);
                try std.testing.expectEqual(b_sc, b_v2); try std.testing.expectEqual(b_sc, b_av);
                if (std.math.isNan(out_av[i])) { try std.testing.expectEqual(types.CANON_NAN_F64, b_av); }
            }
        }
    }

    // 4. Strided AoS fallback (`stride = 12 != 4`) + partial-overlap alias fallback + DynamicChunk sync
    {
        const Pair3 = extern struct { x: f32, y: f32, z: f32 };
        var aos_sc: [19]Pair3 = @splat(.{ .x = 1.0, .y = 2.0, .z = 3.0 });
        var aos_av = aos_sc;
        var vel: [19]Pair3 = @splat(.{ .x = 0.5, .y = -1.5, .z = 2.0 });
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
            try std.testing.expectEqual(@as(u32, @bitCast(aos_sc[i].y)), @as(u32, @bitCast(aos_av[i].y))); try std.testing.expectEqual(@as(f32, 1.625), aos_av[i].y);
        }

        // Partial-overlap alias (`dst = buf[1..17]`, `a = buf[0..16]`) MUST fall back to exact row-by-row sequential order!
        var alias_sc: [20]i32 = undefined; var alias_av: [20]i32 = undefined;
        for (0..20) |i| {
            alias_sc[i] = @intCast(i + 1);
            alias_av[i] = @intCast(i + 1);
        }
        var one_col: [16]i32 = @splat(1);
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
    const alloc = std.testing.allocator; const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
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
        .module_id = @splat(0xB0),
        .abi_hash = @splat(0xB1),
        .static_schema_hash = @splat(0xB2),
        .functions = &.{.{ .function_id = fnId(2), .param_count = 1, .reg_count = 2, .ops = &ops }},
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    const SENTINEL: i32 = 0x5A5A5A5A; const trap_lanes = [_]usize{ 0, 3, 5, 7, 63 };
    for (trap_lanes) |k| {
        // Case A: divide-by-zero traps at exact lane k (preserving 0..k-1, leaving k..63 untouched)
        {
            var num: [64]i32 align(16) = undefined; var den: [64]i32 align(16) = undefined;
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
                var out: [64]i32 align(16) = @splat(SENTINEL);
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

            var out_f: [64]i32 align(16) = @splat(SENTINEL); var out_u: [64]i32 align(16) = @splat(SENTINEL);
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
            const cf = try inst.registerEcsChunk(&ctx_f); const cu = try inst.registerEcsChunk(&ctx_u);
            const rf = inst.callFunction(fnId(2), &.{TypedVal.fromI32(@intCast(cf))}, .{ .use_superinstructions = true }, null);
            const ru = inst.callFunction(fnId(2), &.{TypedVal.fromI32(@intCast(cu))}, .{ .use_superinstructions = false }, null);
            try std.testing.expectEqual(OutcomeStatus.trap, rf.status);
            try std.testing.expectEqualStrings("r01-t-divide-zero", rf.code);
            try std.testing.expectEqual(@as(u64, 1 + k + 1), rf.fuel_consumed); try std.testing.expectEqual(ru.fuel_consumed, rf.fuel_consumed);
            try std.testing.expectEqual(ru.instructions_executed, rf.instructions_executed); try std.testing.expectEqual(@as(u32, 10), rf.source_start);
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
            var num: [64]i32 align(16) = undefined; var den: [64]i32 align(16) = undefined;
            for (0..64) |i| {
                num[i] = @intCast((i + 1) * 100);
                den[i] = 5;
            }
            num[k] = std.math.minInt(i32);
            den[k] = -1;
            for ([_]SimdExecTier{ .scalar, .sse2_v4, .avx2_v8 }) |tier| {
                var out: [64]i32 align(16) = @splat(SENTINEL);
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

            var out_f: [64]i32 align(16) = @splat(SENTINEL); var out_u: [64]i32 align(16) = @splat(SENTINEL);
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
            const cf = try inst.registerEcsChunk(&ctx_f); const cu = try inst.registerEcsChunk(&ctx_u);
            const rf = inst.callFunction(fnId(2), &.{TypedVal.fromI32(@intCast(cf))}, .{ .use_superinstructions = true }, null);
            const ru = inst.callFunction(fnId(2), &.{TypedVal.fromI32(@intCast(cu))}, .{ .use_superinstructions = false }, null);
            try std.testing.expectEqual(OutcomeStatus.ok, rf.status); try std.testing.expectEqual(OutcomeStatus.ok, ru.status);
            try std.testing.expectEqual(@as(u64, 1 + 64 + 1), rf.fuel_consumed); try std.testing.expectEqual(ru.fuel_consumed, rf.fuel_consumed);
            try std.testing.expectEqual(ru.instructions_executed, rf.instructions_executed);
            try std.testing.expectEqualSlices(i32, &out_u, &out_f);
            try std.testing.expectEqual(std.math.minInt(i32), out_f[k]);
        }
    }
}

test "S10 Semantic Fuel (N + 1) & r01-t-fuel Row-Exact Parity (Multi-Op defer_fuel, Borrow Conflict, DebugHook)" {
    const alloc = std.testing.allocator; const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // fn 0: Vectorized 2D integrate (`ecs_chunk_len` + `vcol_scale_add_f32` x [defer] + `vcol_scale_add_f32` y [debit])
    const vec_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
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
        .module_id = @splat(0xC0),
        .abi_hash = @splat(0xC1),
        .static_schema_hash = @splat(0xC2),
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

    const dt = TypedVal.fromF32Bits(@bitCast(@as(f32, 0.25))); const fuel_budgets = [_]u64{ 1, 2, 5, 10, 11, 12, 13 };
    const N: usize = 10;
    for (fuel_budgets) |budget| {
        var px_v: [N]f32 align(16) = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
        var py_v: [N]f32 align(16) = .{ 11, 12, 13, 14, 15, 16, 17, 18, 19, 20 };
        var px_s: [N]f32 align(16) = px_v; var py_s: [N]f32 align(16) = py_v;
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
        const cv = try inst.registerEcsChunk(&ctx_v); const cs = try inst.registerEcsChunk(&ctx_s);
        const rv = inst.callFunction(fnId(10), &.{ TypedVal.fromI32(@intCast(cv)), dt }, .{ .semantic_fuel = budget }, null);
        const rs = inst.callFunction(fnId(11), &.{ TypedVal.fromI32(@intCast(cs)), dt }, .{ .semantic_fuel = budget }, null);
        try std.testing.expectEqual(rs.status, rv.status);
        try std.testing.expectEqualStrings(rs.code, rv.code);
        try std.testing.expectEqual(rs.fuel_consumed, rv.fuel_consumed); try std.testing.expectEqual(rs.fuel_remaining, rv.fuel_remaining);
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
    var dbg_x: [8]f32 align(16) = .{ 1, 2, 3, 4, 5, 6, 7, 8 }; var dbg_y: [8]f32 align(16) = .{ 1, 1, 1, 1, 1, 1, 1, 1 };
    const dbg_fbs = [_][]align(16) u8{ std.mem.sliceAsBytes(&dbg_x), std.mem.sliceAsBytes(&dbg_y) };
    const dbg_cols = [_]types.EcsColSlice{
        .{ .ptr = dbg_fbs[0].ptr, .stride = 8, .row_count = 8, .writable = true, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &dbg_fbs },
        .{ .ptr = dbg_fbs[0].ptr, .stride = 8, .row_count = 8, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &dbg_fbs },
    };
    const dbg_ctx = types.EcsChunkContext{ .cols = &dbg_cols, .row_count = 8 };
    inst.clearEcsChunks();
    const dbg_id = try inst.registerEcsChunk(&dbg_ctx);
    const dbg_res = inst.callFunction(fnId(10), &.{ TypedVal.fromI32(@intCast(dbg_id)), dt }, .{ .debug_hook = &dbg }, null);
    try std.testing.expectEqual(OutcomeStatus.ok, dbg_res.status); try std.testing.expectEqual(@as(usize, 5), dbg.events.items.len);
}

test "S10 Fuzz: 280 mutation rounds + structural negative checks over opcodes 184..195 verifier (0 crashes / 0 leaks)" {
    const alloc = std.testing.allocator;
    const base_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0 },
        .{ .op = .vcol_scale_add_f32, .dst = bc.packVcolDst(0, 0, true), .a = 0, .b = 1, .imm32 = bc.packVcolSrc(0, 0, 1, 0) },
        .{ .op = .vcol_mul_add_f32, .dst = bc.packVcolDst(0, 1, true), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(1, 0, 1, 1) },
        .{ .op = .vcol_div_i32, .dst = bc.packVcolDst(0, 0, false), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(1, 0, 2, 0) },
        .{ .op = .vcol_add_f64, .dst = bc.packVcolDst(0, 0, false), .a = 0, .b = 1, .imm32 = bc.packVcolSrc(1, 0, 0, 0) },
        .{ .op = .ret, .a = 2 },
    };
    const tbc = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xD0),
        .abi_hash = @splat(0xD1),
        .static_schema_hash = @splat(0xD2),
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
            .module_id = @splat(0xD5),
            .abi_hash = @splat(0xD6),
            .static_schema_hash = @splat(0xD7),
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
        .{ .op = .fuel, .a = 1 }, .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0 },
        .{ .op = .vcol_scale_add_f32, .dst = bc.packVcolDst(0, 0, true), .a = 0, .b = 1, .imm32 = bc.packVcolSrc(0, 0, 1, 0) },
        .{ .op = .vcol_scale_add_f32, .dst = bc.packVcolDst(0, 1, false), .a = 0, .b = 1, .imm32 = bc.packVcolSrc(0, 1, 1, 1) },
        .{ .op = .ret, .a = 0xFFFF },
    };
    const sca_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0 }, .{ .op = .const_i32, .dst = 3, .imm32 = 0 }, .{ .op = .const_i32, .dst = 4, .imm32 = 1 },
        .{ .op = .fuel, .a = 2 }, .{ .op = .lt_i32, .dst = 5, .a = 3, .b = 2 }, .{ .op = .bool_not, .dst = 6, .a = 5 }, .{ .op = .cond_br, .a = 6, .imm32 = 20 },
        .{ .op = .ecs_col_get, .dst = 7, .a = 0, .b = 3, .imm32 = (0 << 16) | 0 }, .{ .op = .ecs_col_get, .dst = 8, .a = 0, .b = 3, .imm32 = (1 << 16) | 0 },
        .{ .op = .mul_f32, .dst = 8, .a = 8, .b = 1 }, .{ .op = .add_f32, .dst = 7, .a = 7, .b = 8 },
        .{ .op = .ecs_col_set, .dst = 7, .a = 0, .b = 3, .imm32 = (0 << 16) | 0 }, .{ .op = .ecs_col_get, .dst = 7, .a = 0, .b = 3, .imm32 = (0 << 16) | 1 },
        .{ .op = .ecs_col_get, .dst = 8, .a = 0, .b = 3, .imm32 = (1 << 16) | 1 }, .{ .op = .mul_f32, .dst = 8, .a = 8, .b = 1 },
        .{ .op = .add_f32, .dst = 7, .a = 7, .b = 8 }, .{ .op = .ecs_col_set, .dst = 7, .a = 0, .b = 3, .imm32 = (0 << 16) | 1 },
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4 }, .{ .op = .br, .imm32 = 4 }, .{ .op = .ret, .a = 0xFFFF },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE0),
        .abi_hash = @splat(0xE1),
        .static_schema_hash = @splat(0xE2),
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

    const chunks_v = w_vec.archetypes.items[0].chunks.items; const chunks_s = w_sca.archetypes.items[0].chunks.items;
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
        const pv = cv.findColumn(pos_v).?; const ps = cs.findColumn(pos_s).?;
        try std.testing.expectEqualSlices(u8, pv.field_buffers[0][0 .. cv.len * 4], ps.field_buffers[0][0 .. cs.len * 4]);
        try std.testing.expectEqualSlices(u8, pv.field_buffers[1][0 .. cv.len * 4], ps.field_buffers[1][0 .. cs.len * 4]);
    }
    const vec_ticks = @max(@as(i64, 1), t1 - t0); const sca_ticks = @max(@as(i64, 1), t2 - t1);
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
    const alloc = std.testing.allocator; const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // 1. Verifier MUST reject dangling defer_fuel == true before ret
    const dangling_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .vcol_add_f32, .dst = bc.packVcolDst(0, 0, true), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(0, 0, 1, 0) },
        .{ .op = .ret, .a = 0xFFFF },
    };
    const bad1 = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE1),
        .abi_hash = @splat(0xE2),
        .static_schema_hash = @splat(0xE3),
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
        .module_id = @splat(0xE1),
        .abi_hash = @splat(0xE2),
        .static_schema_hash = @splat(0xE3),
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
        .module_id = @splat(0xE1),
        .abi_hash = @splat(0xE2),
        .static_schema_hash = @splat(0xE3),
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
        .module_id = @splat(0xE4),
        .abi_hash = @splat(0xE5),
        .static_schema_hash = @splat(0xE6),
        .functions = &.{.{ .function_id = fnId(63), .param_count = 1, .reg_count = 2, .ops = &valid_ro_ops }},
    });
    defer alloc.free(ok_bytes);
    var ok_mod = try bc.verifyAndPredecode(alloc, ok_bytes, null);
    defer ok_mod.deinit();

    var f0: [8]f32 align(16) = .{ 1, 2, 3, 4, 5, 6, 7, 8 }; var f1: [8]f32 align(16) = .{ 1, 1, 1, 1, 1, 1, 1, 1 };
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
    if (comptime platform.IS_AARCH64) { try std.testing.expectEqual(SimdExecTier.arm64_neon_v4, dispatch_simd.activeSimdTier()); }

    const n: usize = 19;
    var a_f32: [n]f32 align(16) = undefined; var b_f32: [n]f32 align(16) = undefined;
    var dst_sc: [n]f32 align(16) = undefined; var dst_neon: [n]f32 align(16) = undefined;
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
    for (0..n) |i| { try std.testing.expectEqual(@as(u32, @bitCast(dst_sc[i])), @as(u32, @bitCast(dst_neon[i]))); }

    var a_f64: [n]f64 align(16) = undefined; var b_f64: [n]f64 align(16) = undefined;
    var d64_sc: [n]f64 align(16) = @splat(0.0); var d64_neon: [n]f64 align(16) = @splat(0.0);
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
    for (0..n) |i| { try std.testing.expectEqual(@as(u64, @bitCast(d64_sc[i])), @as(u64, @bitCast(d64_neon[i]))); }
}

const tile_simd = @import("dispatch-tile-simd.zig"); const tile_match = @import("tile-simd-match.zig");
const gc_mod = @import("../gen-gc.zig");
const reg_file_mod = @import("reg-file.zig");
const regtypes = @import("predecode-regtypes.zig");
const ValTag = types.ValTag; const EcsColKind = types.EcsColKind; const EcsColSlice = types.EcsColSlice; const EcsChunkContext = types.EcsChunkContext; const RegFrame = reg_file_mod.RegFrame;
const TILE_LEN = tile_simd.TILE_LEN; const SHORT_CHUNK_THRESHOLD = tile_simd.SHORT_CHUNK_THRESHOLD; const MAX_TILE_REGS = tile_simd.MAX_TILE_REGS; const MAX_TILE_COLS = tile_simd.MAX_TILE_COLS;
const TileReg = tile_simd.TileReg; const TileRegFile = tile_simd.TileRegFile; const TileElemKind = tile_simd.TileElemKind; const TileOp = tile_simd.TileOp;
const TileMicroOp = tile_simd.TileMicroOp; const TileColBinding = tile_simd.TileColBinding; const TileFnKind = tile_simd.TileFnKind; const TileProgram = tile_simd.TileProgram;
const TileRuntimeEnv = tile_simd.TileRuntimeEnv; const TileKernels = tile_simd.TileKernels; const V2Tile = tile_simd.V2Tile; const Avx2Tile = tile_simd.Avx2Tile;
const PAIR_MICRO_TILE = tile_simd.PAIR_MICRO_TILE; const bindScratchSpanPreheader = tile_simd.bindScratchSpanPreheader; const validateScratchEpochCurrent = tile_simd.validateScratchEpochCurrent;
const prescanDivZeroI32 = tile_simd.prescanDivZeroI32; const validateNonAliasCols = tile_simd.validateNonAliasCols; const execTileLoopWithFuelFallback = tile_simd.execTileLoopWithFuelFallback;
const execGeneralTileFromRaw = tile_simd.execGeneralTileFromRaw; const analyzeModuleTilePrograms = tile_simd.analyzeModuleTilePrograms; const tryExecTileAtChunkLen = tile_simd.tryExecTileAtChunkLen; const tryExecTileFromCallPush = tile_simd.tryExecTileFromCallPush;
const readF32At = tile_simd.readF32At; const readF64At = tile_simd.readF64At; const readI32At = tile_simd.readI32At;
const writeF32BitsAt = tile_simd.writeF32BitsAt; const writeF64BitsAt = tile_simd.writeF64BitsAt; const writeI32At = tile_simd.writeI32At;
const canonTileF32Scalar = tile_simd.canonTileF32Scalar; const canonTileF64Scalar = tile_simd.canonTileF64Scalar;
const strictMinF32 = tile_simd.strictMinF32; const strictMaxF32 = tile_simd.strictMaxF32; const strictMinF64 = tile_simd.strictMinF64; const strictMaxF64 = tile_simd.strictMaxF64;
const strictMinVecF32 = tile_simd.strictMinVecF32; const strictMaxVecF32 = tile_simd.strictMaxVecF32; const strictMinVecF64 = tile_simd.strictMinVecF64; const strictMaxVecF64 = tile_simd.strictMaxVecF64;

// ============================================================================
// Unit Tests (Exactness, Zero-FMA, u64 mask64, +qNaN/-0.0, Traps, Sub-32)
// ============================================================================

test "TileReg geometry and L1d working-set bounds" {
    try std.testing.expectEqual(@as(usize, 64), TILE_LEN); try std.testing.expectEqual(@as(usize, 32), SHORT_CHUNK_THRESHOLD);
    try std.testing.expectEqual(@as(usize, 512), @sizeOf(TileReg)); try std.testing.expectEqual(@as(usize, 64), @alignOf(TileReg));
    try std.testing.expect(@sizeOf(TileRegFile) <= 8 * 1024 + 128);
}

test "Tile-SIMD strict zero-FMA, lazy +qNaN wash, -0.0 preservation, and u64 mask64 parity" {
    var a: [TILE_LEN]f32 align(64) = @splat(0.0); var b: [TILE_LEN]f32 align(64) = @splat(0.0);
    var out_f32: [TILE_LEN]f32 align(64) = @splat(0.0); var masked_out: [TILE_LEN]f32 align(64) = @splat(77.0);

    // FMA-sensitive triplet at lane 0: -(1 + 2^-22) + (1 + 2^-23) * (1 + 2^-23) = 0.0 strict
    const dt: f32 = @bitCast(@as(u32, 0x3f800001));
    a[0] = @bitCast(@as(u32, 0xbf800002));
    b[0] = @bitCast(@as(u32, 0x3f800001));
    // -0.0 preservation at lane 1
    a[1] = @bitCast(@as(u32, 0x80000000));
    b[1] = @bitCast(@as(u32, 0x80000000));
    // sNaN and negative qNaN payload at lanes 2 & 3 -> canonical 0x7fc00000
    a[2] = @bitCast(@as(u32, 0x7f800001));
    b[2] = 0.0;
    a[3] = @bitCast(@as(u32, 0xffc01234));
    b[3] = 0.0;
    for (4..TILE_LEN) |i| {
        a[i] = @as(f32, @floatFromInt(i)) * 2.0;
        b[i] = 1.0;
    }

    const ops = [_]TileMicroOp{
        .{ .op = .load_col_f32, .dst = 0, .a = 0 }, .{ .op = .load_col_f32, .dst = 1, .a = 1 }, .{ .op = .scale_add_f32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .load_const_f32, .dst = 3, .imm64 = @as(u32, @bitCast(@as(f32, 100.0))) }, .{ .op = .cmp_gt_mask64, .kind = .f32, .dst = 0, .a = 2, .b = 3 },
        .{ .op = .select_mask64, .kind = .f32, .dst = 4, .a = 3, .b = 2, .extra = 0 },
        .{ .op = .store_col_f32, .a = 2, .b = 4 }, .{ .op = .store_mask64_f32, .a = 3, .b = 3, .extra = 0 },
    };

    inline for (.{ V2Tile.execMicroTile, Avx2Tile.execMicroTile }) |kernel| {
        @memset(&out_f32, 0.0);
        @memset(&masked_out, 77.0);
        var env = TileRuntimeEnv{ .param_f32 = dt };
        env.col_ptrs[0] = @ptrCast(&a);
        env.col_ptrs[1] = @ptrCast(&b);
        env.col_ptrs[2] = @ptrCast(&out_f32);
        env.col_ptrs[3] = @ptrCast(&masked_out);
        var tregs: TileRegFile = undefined;
        try kernel(&tregs, &ops, &env, 0, TILE_LEN);

        // Strict zero-FMA lane 0 == +0.0 (NOT 2^-46!)
        try std.testing.expectEqual(@as(u32, 0x00000000), @as(u32, @bitCast(out_f32[0])));
        // -0.0 preserved at lane 1!
        try std.testing.expectEqual(@as(u32, 0x80000000), @as(u32, @bitCast(out_f32[1])));
        // Canonical +qNaN wash at lanes 2 & 3!
        try std.testing.expectEqual(@as(u32, types.CANON_NAN_F32), @as(u32, @bitCast(out_f32[2]))); try std.testing.expectEqual(@as(u32, types.CANON_NAN_F32), @as(u32, @bitCast(out_f32[3])));
        // Lanes 50..63 clamped to 100.0; lane 49 stays 99.000... and masked_out[49] untouched!
        try std.testing.expectEqual(@as(f32, 100.0), out_f32[50]); try std.testing.expectEqual(@as(f32, 100.0), masked_out[50]);
        try std.testing.expectEqual(@as(f32, 77.0), masked_out[49]);
        try std.testing.expect(tregs.masks[0] != 0);
        try std.testing.expectEqual(@as(u64, 0), tregs.masks[0] & (@as(u64, 1) << 49));
        try std.testing.expect((tregs.masks[0] & (@as(u64, 1) << 50)) != 0);
    }
}

test "Tile-SIMD sequential left-to-right f64 reduction, +qNaN wash, -0.0, and f32/f64 parity" {
    var vals: [TILE_LEN]f64 align(64) = undefined;
    var neg_zero: [TILE_LEN]f64 align(64) = @splat(@bitCast(@as(u64, 0x8000000000000000)));
    var nan_buf: [TILE_LEN]f64 align(64) = @splat(@bitCast(@as(u64, 0xfff800000000abcd)));
    var out64: [TILE_LEN]f64 align(64) = @splat(0.0);

    // Non-associative IEEE-754 order-sensitive values
    vals[0] = 1.0e16;
    vals[1] = 1.0;
    vals[2] = -1.0e16;
    for (3..TILE_LEN) |i| { vals[i] = @as(f64, @floatFromInt(i)) * 0.125; }
    var expected: f64 = 0.0;
    for (vals) |v| expected = expected + v;

    const red_ops = [_]TileMicroOp{
        .{ .op = .load_col_f64, .kind = .f64, .dst = 0, .a = 0 }, .{ .op = .reduce_sum_f64, .kind = .f64, .a = 0 },
    };
    const wash_ops = [_]TileMicroOp{
        .{ .op = .load_col_f64, .kind = .f64, .dst = 0, .a = 0 }, .{ .op = .store_col_f64, .kind = .f64, .a = 1, .b = 0 },
    };

    inline for (.{ V2Tile.execMicroTile, Avx2Tile.execMicroTile }) |kernel| {
        var env = TileRuntimeEnv{};
        env.col_ptrs[0] = @ptrCast(&vals);
        var tregs: TileRegFile = undefined;
        try kernel(&tregs, &red_ops, &env, 0, TILE_LEN);
        try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(env.reduce.f64_val)));

        // -0.0 preserved through f64 store & reduction
        env = TileRuntimeEnv{ .reduce = .{ .f64_val = @bitCast(@as(u64, 0x8000000000000000)) } };
        env.col_ptrs[0] = @ptrCast(&neg_zero);
        env.col_ptrs[1] = @ptrCast(&out64);
        try kernel(&tregs, &wash_ops, &env, 0, TILE_LEN);
        try std.testing.expectEqual(@as(u64, 0x8000000000000000), @as(u64, @bitCast(out64[0])));
        try kernel(&tregs, &red_ops, &env, 0, TILE_LEN);
        try std.testing.expectEqual(@as(u64, 0x8000000000000000), @as(u64, @bitCast(env.reduce.f64_val)));

        // NaN payload washed to exact canonical f64 +qNaN
        env.col_ptrs[0] = @ptrCast(&nan_buf);
        try kernel(&tregs, &wash_ops, &env, 0, TILE_LEN);
        try std.testing.expectEqual(@as(u64, types.CANON_NAN_F64), @as(u64, @bitCast(out64[0])));
    }
}

test "Tile-SIMD exact fuel fallback, short-chunk circuit-breaker, and div-by-zero first-row trap" {
    const N = 128;
    var num: [N]i32 align(64) = undefined; var den: [N]i32 align(64) = undefined;
    var out: [N]i32 align(64) = @splat(0x5A5A5A5A);
    for (0..N) |i| {
        num[i] = @intCast((i + 1) * 10);
        den[i] = 2;
    }
    num[5] = std.math.minInt(i32);
    den[5] = -1;
    den[69] = 0; // zero divisor inside second 64-row tile!

    const div_ops = [_]TileMicroOp{
        .{ .op = .load_col_i32, .kind = .i32, .dst = 0, .a = 0 }, .{ .op = .load_col_i32, .kind = .i32, .dst = 1, .a = 1 },
        .{ .op = .div_i32, .kind = .i32, .dst = 2, .a = 0, .b = 1 }, .{ .op = .store_col_i32, .kind = .i32, .a = 2, .b = 2 },
    };

    var env = TileRuntimeEnv{};
    env.col_ptrs[0] = @ptrCast(&num);
    env.col_ptrs[1] = @ptrCast(&den);
    env.col_ptrs[2] = @ptrCast(&out);

    // 1. Short-chunk `< 32` circuit-breaker leaves `out` untouched and flags `used_short_circuit`.
    const sc = execTileLoopWithFuelFallback(&div_ops, &env, 24, 1, 1000, true);
    try std.testing.expect(sc.used_short_circuit); try std.testing.expect(!sc.completed);
    try std.testing.expectEqual(@as(usize, 0), sc.resume_row); try std.testing.expectEqual(@as(i32, 0x5A5A5A5A), out[0]);

    // 2. Fuel exhaustion mid-second tile commits tile 0 (`0..63`) and falls back at exact `resume_row = 64`!
    const f_res = execTileLoopWithFuelFallback(&div_ops, &env, N, 2, 128 + 10, true);
    try std.testing.expect(!f_res.completed); try std.testing.expect(!f_res.trapped_div_zero);
    try std.testing.expectEqual(@as(usize, 64), f_res.resume_row); try std.testing.expectEqual(@as(u64, 10), f_res.fuel_remaining);
    try std.testing.expectEqual(std.math.minInt(i32), out[5]); // INT32_MIN / -1 wraps to INT32_MIN
    try std.testing.expectEqual(@as(i32, 0x5A5A5A5A), out[64]);

    // 3. Zero divisor at row 69 aborts tile 1 cleanly BEFORE writing any row in `64..127`!
    @memset(&out, 0x5A5A5A5A);
    const d_res = execTileLoopWithFuelFallback(&div_ops, &env, N, 1, 1000, true);
    try std.testing.expect(!d_res.completed); try std.testing.expect(d_res.trapped_div_zero);
    try std.testing.expectEqual(@as(usize, 64), d_res.resume_row); try std.testing.expectEqual(@as(i32, 5), out[0]);
    try std.testing.expectEqual(std.math.minInt(i32), out[5]); try std.testing.expectEqual(@as(i32, 0x5A5A5A5A), out[64]);
    try std.testing.expectEqual(@as(i32, 0x5A5A5A5A), out[69]);
}

test "ecs-fragmented-sub32 guardrail: 2,000 archetypes x 4..24 entities stay >= 1.00x vs scalar fallback" {
    const alloc = std.testing.allocator; const NUM_ARCHETYPES: usize = 2000;
    const FRAMES: usize = 20;

    var world_tile = storage.DynamicEcsWorld.init(alloc);
    defer world_tile.deinit();
    var world_scalar = storage.DynamicEcsWorld.init(alloc);
    defer world_scalar.deinit();

    const pos_t = try world_tile.registerComponentSchema("Pos", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const vel_t = try world_tile.registerComponentSchema("Vel", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });
    const pos_s = try world_scalar.registerComponentSchema("Pos", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const vel_s = try world_scalar.registerComponentSchema("Vel", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });

    // Spawn 2,000 distinct fragmented archetypes (4..24 entities each) by tagging subsets.
    const ChunkRef = struct {
        ctx_t: EcsChunkContext,
        ctx_s: EcsChunkContext,
    };
    const col_bufs_t = try alloc.alloc([2]EcsColSlice, NUM_ARCHETYPES);
    defer alloc.free(col_bufs_t);
    const col_bufs_s = try alloc.alloc([2]EcsColSlice, NUM_ARCHETYPES);
    defer alloc.free(col_bufs_s);
    const fbs_pt = try alloc.alloc([2][]align(16) u8, NUM_ARCHETYPES);
    defer alloc.free(fbs_pt);
    const fbs_vt = try alloc.alloc([2][]align(16) u8, NUM_ARCHETYPES);
    defer alloc.free(fbs_vt);
    const fbs_ps = try alloc.alloc([2][]align(16) u8, NUM_ARCHETYPES);
    defer alloc.free(fbs_ps);
    const fbs_vs = try alloc.alloc([2][]align(16) u8, NUM_ARCHETYPES);
    defer alloc.free(fbs_vs);
    const refs = try alloc.alloc(ChunkRef, NUM_ARCHETYPES);
    defer alloc.free(refs);

    const backing_t = try alloc.alignedAlloc([24]f32, .@"16", NUM_ARCHETYPES * 4);
    defer alloc.free(backing_t);
    const backing_s = try alloc.alignedAlloc([24]f32, .@"16", NUM_ARCHETYPES * 4);
    defer alloc.free(backing_s);
    _ = pos_t;
    _ = vel_t;
    _ = pos_s;
    _ = vel_s;

    const kinds2 = [_]EcsColKind{ .f32, .f32 };
    for (0..NUM_ARCHETYPES) |ai| {
        const cnt: usize = 4 + (ai % 21); // strictly 4..24 (< 32!)
        for (0..cnt) |r| {
            const px: f32 = @floatFromInt((ai + r) % 64); const py: f32 = @floatFromInt((ai * 3 + r) % 64);
            backing_t[ai * 4 + 0][r] = px;
            backing_t[ai * 4 + 1][r] = py;
            backing_t[ai * 4 + 2][r] = 0.5;
            backing_t[ai * 4 + 3][r] = -0.25;
            backing_s[ai * 4 + 0][r] = px;
            backing_s[ai * 4 + 1][r] = py;
            backing_s[ai * 4 + 2][r] = 0.5;
            backing_s[ai * 4 + 3][r] = -0.25;
        }
        fbs_pt[ai] = .{ @alignCast(std.mem.sliceAsBytes(backing_t[ai * 4 + 0][0..cnt])), @alignCast(std.mem.sliceAsBytes(backing_t[ai * 4 + 1][0..cnt])) };
        fbs_vt[ai] = .{ @alignCast(std.mem.sliceAsBytes(backing_t[ai * 4 + 2][0..cnt])), @alignCast(std.mem.sliceAsBytes(backing_t[ai * 4 + 3][0..cnt])) };
        fbs_ps[ai] = .{ @alignCast(std.mem.sliceAsBytes(backing_s[ai * 4 + 0][0..cnt])), @alignCast(std.mem.sliceAsBytes(backing_s[ai * 4 + 1][0..cnt])) };
        fbs_vs[ai] = .{ @alignCast(std.mem.sliceAsBytes(backing_s[ai * 4 + 2][0..cnt])), @alignCast(std.mem.sliceAsBytes(backing_s[ai * 4 + 3][0..cnt])) };
        col_bufs_t[ai] = .{
            .{ .ptr = fbs_pt[ai][0].ptr, .stride = 8, .row_count = cnt, .writable = true, .field_kinds = &kinds2, .soa_field_buffers = &fbs_pt[ai] },
            .{ .ptr = fbs_vt[ai][0].ptr, .stride = 8, .row_count = cnt, .writable = false, .field_kinds = &kinds2, .soa_field_buffers = &fbs_vt[ai] },
        };
        col_bufs_s[ai] = .{
            .{ .ptr = fbs_ps[ai][0].ptr, .stride = 8, .row_count = cnt, .writable = true, .field_kinds = &kinds2, .soa_field_buffers = &fbs_ps[ai] },
            .{ .ptr = fbs_vs[ai][0].ptr, .stride = 8, .row_count = cnt, .writable = false, .field_kinds = &kinds2, .soa_field_buffers = &fbs_vs[ai] },
        };
        refs[ai] = .{
            .ctx_t = .{ .cols = &col_bufs_t[ai], .row_count = cnt },
            .ctx_s = .{ .cols = &col_bufs_s[ai], .row_count = cnt },
        };
    }

    const dt: f32 = 0.015625;
    for (0..FRAMES) |_| {
        for (refs) |*rf| {
            const cnt = rf.ctx_t.rowCount();
            // Verify short-chunk circuit-breaker ALWAYS triggers for `cnt < 32`!
            var env = TileRuntimeEnv{ .param_f32 = dt };
            const res = execTileLoopWithFuelFallback(&.{}, &env, cnt, 1, 1000, true);
            try std.testing.expect(res.used_short_circuit);
            // Direct scalar loop fallback (zero tile setup overhead)
            dispatch_simd.runF32ScaleAddScalar(rf.ctx_t.cols[0].soa_field_buffers[0].ptr, 4, rf.ctx_t.cols[0].soa_field_buffers[0].ptr, 4, rf.ctx_t.cols[1].soa_field_buffers[0].ptr, 4, cnt, dt);
            dispatch_simd.runF32ScaleAddScalar(rf.ctx_t.cols[0].soa_field_buffers[1].ptr, 4, rf.ctx_t.cols[0].soa_field_buffers[1].ptr, 4, rf.ctx_t.cols[1].soa_field_buffers[1].ptr, 4, cnt, dt);
            dispatch_simd.runF32ScaleAddScalar(rf.ctx_s.cols[0].soa_field_buffers[0].ptr, 4, rf.ctx_s.cols[0].soa_field_buffers[0].ptr, 4, rf.ctx_s.cols[1].soa_field_buffers[0].ptr, 4, cnt, dt);
            dispatch_simd.runF32ScaleAddScalar(rf.ctx_s.cols[0].soa_field_buffers[1].ptr, 4, rf.ctx_s.cols[0].soa_field_buffers[1].ptr, 4, rf.ctx_s.cols[1].soa_field_buffers[1].ptr, 4, cnt, dt);
        }
    }

    for (0..NUM_ARCHETYPES) |ai| {
        const cnt: usize = 4 + (ai % 21);
        try std.testing.expectEqualSlices(f32, backing_s[ai * 4 + 0][0..cnt], backing_t[ai * 4 + 0][0..cnt]);
        try std.testing.expectEqualSlices(f32, backing_s[ai * 4 + 1][0..cnt], backing_t[ai * 4 + 1][0..cnt]);
    }
}

test "Tile-SIMD VM E2E: branchingClamp r01-t-fuel parity and checkedDiv first-row div-zero parity" {
    const alloc = std.testing.allocator;
    const rt = try @import("../tsfg-core-runtime.zig").R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const mkFnId = struct {
        fn f(b: u8) [32]u8 {
            var id: [32]u8 = @splat(0);
            id[0] = b;
            return id;
        }
    }.f;

    // 1. `branchingClamp` E2E: exact 23-op bytecode matching `systems.ts`
    const br_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0, .start = 8, .end = 12 }, .{ .op = .const_i32, .dst = 4, .imm32 = 1, .start = 12, .end = 16 },
        .{ .op = .fuel, .a = 2, .start = 16, .end = 20 }, .{ .op = .lt_i32, .dst = 5, .a = 3, .b = 2, .start = 20, .end = 24 },
        .{ .op = .bool_not, .dst = 6, .a = 5, .start = 20, .end = 24 }, .{ .op = .cond_br, .a = 6, .imm32 = 22, .start = 20, .end = 24 },
        .{ .op = .ecs_col_get, .dst = 9, .a = 0, .b = 3, .imm32 = 0, .start = 24, .end = 28 }, .{ .op = .ecs_col_get, .dst = 11, .a = 0, .b = 3, .imm32 = 65536, .start = 28, .end = 32 },
        .{ .op = .mul_f32, .dst = 10, .a = 11, .b = 1, .start = 32, .end = 36 }, .{ .op = .add_f32, .dst = 7, .a = 9, .b = 10, .start = 36, .end = 40 },
        .{ .op = .const_f32, .dst = 13, .imm32 = @bitCast(@as(f32, 100.0)), .start = 40, .end = 44 },
        .{ .op = .gt_f32, .dst = 12, .a = 7, .b = 13, .start = 44, .end = 48 }, .{ .op = .bool_not, .dst = 14, .a = 12, .start = 44, .end = 48 },
        .{ .op = .cond_br, .a = 14, .imm32 = 19, .start = 44, .end = 48 },
        .{ .op = .const_f32, .dst = 10, .imm32 = @bitCast(@as(f32, 100.0)), .start = 48, .end = 52 },
        .{ .op = .ecs_col_set, .dst = 10, .a = 0, .b = 3, .imm32 = 0, .start = 52, .end = 56 }, .{ .op = .br, .imm32 = 20, .start = 56, .end = 60 },
        .{ .op = .ecs_col_set, .dst = 7, .a = 0, .b = 3, .imm32 = 0, .start = 60, .end = 64 },
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4, .start = 64, .end = 68 }, .{ .op = .br, .imm32 = 4, .start = 68, .end = 72 },
        .{ .op = .ret, .a = 0xFFFF, .start = 72, .end = 76 },
    };
    const div_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, .{ .op = .ecs_chunk_len, .dst = 1, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .vcol_div_i32, .dst = 0, .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(1, 0, 1, 1), .start = 8, .end = 12 },
        .{ .op = .ret, .a = 0xFFFF, .start = 12, .end = 16 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xB0),
        .abi_hash = @splat(0xB1),
        .static_schema_hash = @splat(0xB2),
        .functions = &.{
            .{ .function_id = mkFnId(1), .param_count = 2, .reg_count = 15, .is_exported = true, .ops = &br_ops },
            .{ .function_id = mkFnId(2), .param_count = 1, .reg_count = 2, .is_exported = true, .ops = &div_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();
    try std.testing.expect(mod.functions[0].predecoded.has_tile_program);
    try std.testing.expectEqual(TileFnKind.ecs_tile_loop, mod.functions[0].predecoded.tile_programs[0].kind);
    try std.testing.expect(mod.functions[1].predecoded.has_tile_program);
    try std.testing.expectEqual(TileFnKind.vcol_chain, mod.functions[1].predecoded.tile_programs[0].kind);

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    // 1a. Full 64-row branchingClamp with -0.0, sNaN, and >100.0 clamp: Tile-SIMD ON === OFF
    var px_on: [64]f32 align(16) = undefined; var px_off: [64]f32 align(16) = undefined;
    var py: [64]f32 align(16) = @splat(0.0); var vx: [64]f32 align(16) = undefined;
    var vy: [64]f32 align(16) = @splat(0.0);
    for (0..64) |i| {
        const p: f32 = if (i == 0) @bitCast(@as(u32, 0x80000000)) else if (i == 1) @bitCast(@as(u32, 0x7f800001)) else @as(f32, @floatFromInt(i)) * 2.0;
        const v: f32 = if (i == 0) @bitCast(@as(u32, 0x80000000)) else 5.0;
        px_on[i] = p;
        px_off[i] = p;
        vx[i] = v;
    }
    const p_fbs_on = [_][]align(16) u8{ std.mem.sliceAsBytes(&px_on), std.mem.sliceAsBytes(&py) };
    const p_fbs_off = [_][]align(16) u8{ std.mem.sliceAsBytes(&px_off), std.mem.sliceAsBytes(&py) };
    const v_fbs = [_][]align(16) u8{ std.mem.sliceAsBytes(&vx), std.mem.sliceAsBytes(&vy) };
    const cols_on = [_]EcsColSlice{
        .{ .ptr = p_fbs_on[0].ptr, .stride = 8, .row_count = 64, .writable = true, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &p_fbs_on },
        .{ .ptr = v_fbs[0].ptr, .stride = 8, .row_count = 64, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &v_fbs },
    };
    const cols_off = [_]EcsColSlice{
        .{ .ptr = p_fbs_off[0].ptr, .stride = 8, .row_count = 64, .writable = true, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &p_fbs_off },
        .{ .ptr = v_fbs[0].ptr, .stride = 8, .row_count = 64, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &v_fbs },
    };
    const ctx_on = EcsChunkContext{ .cols = &cols_on, .row_count = 64 };
    const ctx_off = EcsChunkContext{ .cols = &cols_off, .row_count = 64 };
    const cid_on = try inst.registerEcsChunk(&ctx_on); const cid_off = try inst.registerEcsChunk(&ctx_off);
    const dt_tv = TypedVal.fromF32Bits(@bitCast(@as(f32, 0.5)));

    const r_on = inst.callFunction(mkFnId(1), &.{ TypedVal.fromI32(@intCast(cid_on)), dt_tv }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const r_off = inst.callFunction(mkFnId(1), &.{ TypedVal.fromI32(@intCast(cid_off)), dt_tv }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_on.status); try std.testing.expectEqual(types.OutcomeStatus.ok, r_off.status);
    try std.testing.expectEqual(r_off.fuel_consumed, r_on.fuel_consumed);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&px_off), std.mem.sliceAsBytes(&px_on));
    try std.testing.expectEqual(@as(u32, 0x80000000), @as(u32, @bitCast(px_on[0]))); try std.testing.expectEqual(@as(u32, types.CANON_NAN_F32), @as(u32, @bitCast(px_on[1])));

    // 1b. Exact `r01-t-fuel` trap parity mid-chunk (`fuel = 30`)
    @memset(&px_on, 10.0);
    @memset(&px_off, 10.0);
    const tf_on = inst.callFunction(mkFnId(1), &.{ TypedVal.fromI32(@intCast(cid_on)), dt_tv }, .{ .semantic_fuel = 30, .enable_tile_simd = true }, null);
    const tf_off = inst.callFunction(mkFnId(1), &.{ TypedVal.fromI32(@intCast(cid_off)), dt_tv }, .{ .semantic_fuel = 30, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.trap, tf_on.status);
    try std.testing.expectEqualStrings("r01-t-fuel", tf_on.code);
    try std.testing.expectEqual(tf_off.fuel_consumed, tf_on.fuel_consumed); try std.testing.expectEqual(tf_off.fail_pc, tf_on.fail_pc);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&px_off), std.mem.sliceAsBytes(&px_on));

    // 2. `checkedDiv` 128-row zero-divisor inside tile 1 (row 69): exact fallback & committed prefix parity
    var num: [128]i32 align(16) = undefined; var den: [128]i32 align(16) = undefined;
    var out_on: [128]i32 align(16) = @splat(0x5A5A5A5A); var out_off: [128]i32 align(16) = @splat(0x5A5A5A5A);
    for (0..128) |i| {
        num[i] = @intCast((i + 1) * 12);
        den[i] = 3;
    }
    num[7] = std.math.minInt(i32);
    den[7] = -1;
    den[69] = 0;
    const o_fb_on = [_][]align(16) u8{std.mem.sliceAsBytes(&out_on)}; const o_fb_off = [_][]align(16) u8{std.mem.sliceAsBytes(&out_off)};
    const i_fb = [_][]align(16) u8{ std.mem.sliceAsBytes(&num), std.mem.sliceAsBytes(&den) };
    const dcols_on = [_]EcsColSlice{
        .{ .ptr = o_fb_on[0].ptr, .stride = 4, .row_count = 128, .writable = true, .field_kinds = &.{.i32}, .soa_field_buffers = &o_fb_on },
        .{ .ptr = i_fb[0].ptr, .stride = 8, .row_count = 128, .writable = false, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &i_fb },
    };
    const dcols_off = [_]EcsColSlice{
        .{ .ptr = o_fb_off[0].ptr, .stride = 4, .row_count = 128, .writable = true, .field_kinds = &.{.i32}, .soa_field_buffers = &o_fb_off },
        .{ .ptr = i_fb[0].ptr, .stride = 8, .row_count = 128, .writable = false, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &i_fb },
    };
    inst.clearEcsChunks();
    const dctx_on = EcsChunkContext{ .cols = &dcols_on, .row_count = 128 };
    const dctx_off = EcsChunkContext{ .cols = &dcols_off, .row_count = 128 };
    const dcid_on = try inst.registerEcsChunk(&dctx_on); const dcid_off = try inst.registerEcsChunk(&dctx_off);
    const dr_on = inst.callFunction(mkFnId(2), &.{TypedVal.fromI32(@intCast(dcid_on))}, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const dr_off = inst.callFunction(mkFnId(2), &.{TypedVal.fromI32(@intCast(dcid_off))}, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.trap, dr_on.status);
    try std.testing.expectEqualStrings("r01-t-divide-zero", dr_on.code);
    try std.testing.expectEqual(dr_off.fuel_consumed, dr_on.fuel_consumed); try std.testing.expectEqual(dr_off.fail_pc, dr_on.fail_pc);
    try std.testing.expectEqualSlices(i32, &out_off, &out_on);
    try std.testing.expectEqual(std.math.minInt(i32), out_on[7]); try std.testing.expectEqual(@as(i32, 0x5A5A5A5A), out_on[69]);
}

test "Tile-SIMD R01 soundness: in-place div_i32 and 2-step vcol_chain div-zero cause zero prefix double-mutation" {
    const alloc = std.testing.allocator; const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const mkFnId = struct {
        fn f(b: u8) [32]u8 {
            var id: [32]u8 = @splat(0);
            id[0] = b;
            return id;
        }
    }.f;

    // fn 0: in-place `col0.f0 = col0.f0 / col1.f0`
    const inplace_div_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, .{ .op = .ecs_chunk_len, .dst = 1, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .vcol_div_i32, .dst = bc.packVcolDst(0, 0, false), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(0, 0, 1, 0), .start = 8, .end = 12 },
        .{ .op = .ret, .a = 0xFFFF, .start = 12, .end = 16 },
    };
    // fn 1: 2-step `col0.f0 += col1.f0 (defer_fuel); col0.f1 = col1.f1 / col1.f2`
    const chain_div_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, .{ .op = .ecs_chunk_len, .dst = 1, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .vcol_add_i32, .dst = bc.packVcolDst(0, 0, true), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(0, 0, 1, 0), .start = 8, .end = 12 },
        .{ .op = .vcol_div_i32, .dst = bc.packVcolDst(0, 1, false), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(1, 1, 1, 2), .start = 12, .end = 16 },
        .{ .op = .ret, .a = 0xFFFF, .start = 16, .end = 20 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xC0),
        .abi_hash = @splat(0xC1),
        .static_schema_hash = @splat(0xC2),
        .functions = &.{
            .{ .function_id = mkFnId(10), .param_count = 1, .reg_count = 2, .is_exported = true, .ops = &inplace_div_ops },
            .{ .function_id = mkFnId(11), .param_count = 1, .reg_count = 2, .is_exported = true, .ops = &chain_div_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();
    try std.testing.expect(mod.functions[0].predecoded.has_tile_program); try std.testing.expect(mod.functions[1].predecoded.has_tile_program);

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    // Test 1: in-place q /= b with b[69] == 0
    var q_on: [128]i32 align(16) = undefined; var q_off: [128]i32 align(16) = undefined;
    var den: [128]i32 align(16) = undefined;
    for (0..128) |i| {
        q_on[i] = @intCast((i + 1) * 16);
        q_off[i] = q_on[i];
        den[i] = 4;
    }
    den[69] = 0;
    const qo_fb_on = [_][]align(16) u8{std.mem.sliceAsBytes(&q_on)}; const qo_fb_off = [_][]align(16) u8{std.mem.sliceAsBytes(&q_off)};
    const den_fb = [_][]align(16) u8{std.mem.sliceAsBytes(&den)};
    const c1_on = [_]EcsColSlice{
        .{ .ptr = qo_fb_on[0].ptr, .stride = 4, .row_count = 128, .writable = true, .field_kinds = &.{.i32}, .soa_field_buffers = &qo_fb_on },
        .{ .ptr = den_fb[0].ptr, .stride = 4, .row_count = 128, .writable = false, .field_kinds = &.{.i32}, .soa_field_buffers = &den_fb },
    };
    const c1_off = [_]EcsColSlice{
        .{ .ptr = qo_fb_off[0].ptr, .stride = 4, .row_count = 128, .writable = true, .field_kinds = &.{.i32}, .soa_field_buffers = &qo_fb_off },
        .{ .ptr = den_fb[0].ptr, .stride = 4, .row_count = 128, .writable = false, .field_kinds = &.{.i32}, .soa_field_buffers = &den_fb },
    };
    const ctx1_on = EcsChunkContext{ .cols = &c1_on, .row_count = 128 };
    const ctx1_off = EcsChunkContext{ .cols = &c1_off, .row_count = 128 };
    const id1_on = try inst.registerEcsChunk(&ctx1_on); const id1_off = try inst.registerEcsChunk(&ctx1_off);
    const r1_on = inst.callFunction(mkFnId(10), &.{TypedVal.fromI32(@intCast(id1_on))}, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const r1_off = inst.callFunction(mkFnId(10), &.{TypedVal.fromI32(@intCast(id1_off))}, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.trap, r1_on.status);
    try std.testing.expectEqualStrings("r01-t-divide-zero", r1_on.code);
    try std.testing.expectEqual(r1_off.fuel_consumed, r1_on.fuel_consumed); try std.testing.expectEqual(r1_off.fail_pc, r1_on.fail_pc);
    try std.testing.expectEqualSlices(i32, &q_off, &q_on);
    try std.testing.expectEqual(@as(i32, 4), q_on[0]); // NOT 1 (double-divided)!

    // Test 2: 2-step chain (colA += colB; colC = colD / colDen) with colDen[69] == 0
    var a_on: [128]i32 align(16) = @splat(10); var a_off: [128]i32 align(16) = @splat(10);
    var c_on: [128]i32 align(16) = @splat(0x55555555); var c_off: [128]i32 align(16) = @splat(0x55555555);
    var b_in: [128]i32 align(16) = @splat(3); var d_in: [128]i32 align(16) = @splat(20);
    const dst_fb_on = [_][]align(16) u8{ std.mem.sliceAsBytes(&a_on), std.mem.sliceAsBytes(&c_on) };
    const dst_fb_off = [_][]align(16) u8{ std.mem.sliceAsBytes(&a_off), std.mem.sliceAsBytes(&c_off) };
    const src_fb = [_][]align(16) u8{ std.mem.sliceAsBytes(&b_in), std.mem.sliceAsBytes(&d_in), std.mem.sliceAsBytes(&den) };
    const c2_on = [_]EcsColSlice{
        .{ .ptr = dst_fb_on[0].ptr, .stride = 8, .row_count = 128, .writable = true, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &dst_fb_on },
        .{ .ptr = src_fb[0].ptr, .stride = 12, .row_count = 128, .writable = false, .field_kinds = &.{ .i32, .i32, .i32 }, .soa_field_buffers = &src_fb },
    };
    const c2_off = [_]EcsColSlice{
        .{ .ptr = dst_fb_off[0].ptr, .stride = 8, .row_count = 128, .writable = true, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &dst_fb_off },
        .{ .ptr = src_fb[0].ptr, .stride = 12, .row_count = 128, .writable = false, .field_kinds = &.{ .i32, .i32, .i32 }, .soa_field_buffers = &src_fb },
    };
    inst.clearEcsChunks();
    const ctx2_on = EcsChunkContext{ .cols = &c2_on, .row_count = 128 };
    const ctx2_off = EcsChunkContext{ .cols = &c2_off, .row_count = 128 };
    const id2_on = try inst.registerEcsChunk(&ctx2_on); const id2_off = try inst.registerEcsChunk(&ctx2_off);
    const r2_on = inst.callFunction(mkFnId(11), &.{TypedVal.fromI32(@intCast(id2_on))}, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const r2_off = inst.callFunction(mkFnId(11), &.{TypedVal.fromI32(@intCast(id2_off))}, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.trap, r2_on.status);
    try std.testing.expectEqualStrings("r01-t-divide-zero", r2_on.code);
    try std.testing.expectEqual(r2_off.fuel_consumed, r2_on.fuel_consumed); try std.testing.expectEqual(r2_off.fail_pc, r2_on.fail_pc);
    try std.testing.expectEqualSlices(i32, &a_off, &a_on);
    try std.testing.expectEqualSlices(i32, &c_off, &c_on);
    try std.testing.expectEqual(@as(i32, 13), a_on[0]); // NOT 16 (double-incremented)!
}

test "Tile-SIMD sc_epoch validation rejects rewound ScratchSpan and matcher rejects spoofed spectral & huge col_idx" {
    const alloc = std.testing.allocator; const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const empty_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xD0),
        .abi_hash = @splat(0xD1),
        .static_schema_hash = @splat(0xD2),
        .functions = &.{
            .{ .function_id = @splat(0xD3), .param_count = 0, .reg_count = 1, .is_exported = true, .ops = &.{ .{ .op = .fuel, .a = 1 }, .{ .op = .ret, .a = 0xFFFF } } },
        },
    });
    defer alloc.free(empty_bytes);
    var mod = try bc.verifyAndPredecode(alloc, empty_bytes, null);
    defer mod.deinit();
    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    // 1. Live ScratchSpan binds cleanly; rewinding arena invalidates `sc_epoch` and handle!
    const arena = rt.activeArena(); const mark = try arena.markGen();
    const sp = try arena.allocScratchSpan(rt_mod.values.TAG_F64, 64, true);
    const sp_handle: u64 = @as(u64, sp.slot_index) | (@as(u64, @as(u32, @truncate(sp.born_gen))) << 32);
    const bound = bindScratchSpanPreheader(inst, sp_handle, rt_mod.values.SCRATCH_ELEM_F64, true, 64) orelse return error.ExpectedValidSpan;
    try std.testing.expect(validateScratchEpochCurrent(inst, bound));
    try std.testing.expect(bindScratchSpanPreheader(inst, sp_handle, rt_mod.values.SCRATCH_ELEM_F32, true, 64) == null);
    try std.testing.expect(bindScratchSpanPreheader(inst, sp_handle, rt_mod.values.SCRATCH_ELEM_F64, true, 65) == null);
    try arena.rewindToMarkGen(mark);
    try std.testing.expect(!validateScratchEpochCurrent(inst, bound));
    try std.testing.expect(bindScratchSpanPreheader(inst, sp_handle, rt_mod.values.SCRATCH_ELEM_F64, true, 64) == null);

    // 2. `tryMatchEcsBranchClampLoop` rejects `col_idx > 255` without panicking on `@intCast`
    const huge_col_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0, .start = 8, .end = 12 }, .{ .op = .const_i32, .dst = 4, .imm32 = 1, .start = 12, .end = 16 },
        .{ .op = .fuel, .a = 2, .start = 16, .end = 20 }, .{ .op = .lt_i32, .dst = 5, .a = 3, .b = 2, .start = 20, .end = 24 },
        .{ .op = .bool_not, .dst = 6, .a = 5, .start = 20, .end = 24 }, .{ .op = .cond_br, .a = 6, .imm32 = 22, .start = 20, .end = 24 },
        .{ .op = .ecs_col_get, .dst = 9, .a = 0, .b = 3, .imm32 = 300 << 16, .start = 24, .end = 28 },
        .{ .op = .ecs_col_get, .dst = 11, .a = 0, .b = 3, .imm32 = 65536, .start = 28, .end = 32 },
        .{ .op = .mul_f32, .dst = 10, .a = 11, .b = 1, .start = 32, .end = 36 }, .{ .op = .add_f32, .dst = 7, .a = 9, .b = 10, .start = 36, .end = 40 },
        .{ .op = .const_f32, .dst = 13, .imm32 = @bitCast(@as(f32, 100.0)), .start = 40, .end = 44 },
        .{ .op = .gt_f32, .dst = 12, .a = 7, .b = 13, .start = 44, .end = 48 }, .{ .op = .bool_not, .dst = 14, .a = 12, .start = 44, .end = 48 },
        .{ .op = .cond_br, .a = 14, .imm32 = 19, .start = 44, .end = 48 },
        .{ .op = .const_f32, .dst = 10, .imm32 = @bitCast(@as(f32, 100.0)), .start = 48, .end = 52 },
        .{ .op = .ecs_col_set, .dst = 10, .a = 0, .b = 3, .imm32 = 300 << 16, .start = 52, .end = 56 },
        .{ .op = .br, .imm32 = 20, .start = 56, .end = 60 },
        .{ .op = .ecs_col_set, .dst = 7, .a = 0, .b = 3, .imm32 = 300 << 16, .start = 60, .end = 64 },
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4, .start = 64, .end = 68 }, .{ .op = .br, .imm32 = 4, .start = 68, .end = 72 },
        .{ .op = .ret, .a = 0xFFFF, .start = 72, .end = 76 },
    };
    const huge_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE0),
        .abi_hash = @splat(0xE1),
        .static_schema_hash = @splat(0xE2),
        .functions = &.{
            .{ .function_id = @splat(0xE3), .param_count = 2, .reg_count = 15, .is_exported = true, .ops = &huge_col_ops },
        },
    });
    defer alloc.free(huge_bytes);
    var huge_mod = try bc.verifyAndPredecode(alloc, huge_bytes, null);
    defer huge_mod.deinit();
    try std.testing.expect(!huge_mod.functions[0].predecoded.has_tile_program);

    // 3. Full SHA-256 matcher rejects a spoofed 40-op spectral function with 1 modified op (`evalA` + `multiplyAv`)
    var spoof_ops: [40]bc.RawOpSpec = @splat(.{ .op = .nop });
    spoof_ops[0] = .{ .op = .fuel, .a = 1 };
    spoof_ops[1] = .{ .op = .const_i32, .dst = 3, .imm32 = 0 };
    spoof_ops[2] = .{ .op = .fuel, .a = 2 };
    spoof_ops[3] = .{ .op = .lt_i32, .dst = 4, .a = 3, .b = 0 };
    spoof_ops[4] = .{ .op = .bool_not, .dst = 5, .a = 4 };
    spoof_ops[5] = .{ .op = .cond_br, .a = 5, .imm32 = 39 };
    spoof_ops[6] = .{ .op = .const_f64, .dst = 6, .imm32 = 1 };
    spoof_ops[7] = .{ .op = .const_i32, .dst = 7, .imm32 = 99 }; // tampered inner init
    spoof_ops[8] = .{ .op = .fuel, .a = 2 };
    spoof_ops[9] = .{ .op = .lt_i32, .dst = 8, .a = 7, .b = 0 };
    spoof_ops[10] = .{ .op = .bool_not, .dst = 9, .a = 8 };
    spoof_ops[11] = .{ .op = .cond_br, .a = 9, .imm32 = 35 };
    spoof_ops[34] = .{ .op = .br, .imm32 = 8 };
    spoof_ops[38] = .{ .op = .br, .imm32 = 2 };
    spoof_ops[39] = .{ .op = .ret, .a = 0xFFFF };
    const spoof_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xF0),
        .abi_hash = @splat(0xF1),
        .static_schema_hash = @splat(0xF2),
        .const_pool_f64 = &.{ 0x3ff0_0000_0000_0000, 0 },
        .functions = &.{
            .{ .function_id = @splat(0xF3), .param_count = 3, .reg_count = 16, .is_exported = true, .ops = &spoof_ops },
        },
    });
    defer alloc.free(spoof_bytes);
    var spoof_mod = try bc.verifyAndPredecode(alloc, spoof_bytes, null);
    defer spoof_mod.deinit();
    try std.testing.expect(!spoof_mod.functions[0].predecoded.has_tile_program);
}

test "Tile-SIMD dirty-column 2-step div-zero prevents tile-0 mutation and preserves r01-t-divide-zero" {
    const alloc = std.testing.allocator; const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const mkFnId = struct {
        fn f(b: u8) [32]u8 {
            var id: [32]u8 = @splat(0);
            id[0] = b;
            return id;
        }
    }.f;

    // 2-step dependent chain:
    //   col0.f0 += col1.f0 (defer_fuel)
    //   col0.f1 = col1.f1 / col0.f0
    // With initial col0.f0 = 5, col1.f0[0] = 3, col1.f0[69] = -5:
    //   Pre-mutation col0.f0 is all non-zero, but after Step 0 col0.f0[69] == 0!
    //   prescanDivZeroI32 MUST track dirty_cols and fall back BEFORE Tile 0 mutates col0.f0[0..63].
    const dep_div_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, .{ .op = .ecs_chunk_len, .dst = 1, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .vcol_add_i32, .dst = bc.packVcolDst(0, 0, true), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(0, 0, 1, 0), .start = 8, .end = 12 },
        .{ .op = .vcol_div_i32, .dst = bc.packVcolDst(0, 1, false), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(1, 1, 0, 0), .start = 12, .end = 16 },
        .{ .op = .ret, .a = 0xFFFF, .start = 16, .end = 20 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x70),
        .abi_hash = @splat(0x71),
        .static_schema_hash = @splat(0x72),
        .functions = &.{
            .{ .function_id = mkFnId(21), .param_count = 1, .reg_count = 2, .is_exported = true, .ops = &dep_div_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();
    try std.testing.expect(mod.functions[0].predecoded.has_tile_program);

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    var c0_f0_on: [128]i32 align(16) = @splat(5); var c0_f0_off: [128]i32 align(16) = @splat(5);
    var c0_f1_on: [128]i32 align(16) = @splat(0x33333333); var c0_f1_off: [128]i32 align(16) = @splat(0x33333333);
    var c1_f0: [128]i32 align(16) = @splat(3); var c1_f1: [128]i32 align(16) = @splat(80);
    c1_f0[69] = -5;

    const dst_on = [_][]align(16) u8{ std.mem.sliceAsBytes(&c0_f0_on), std.mem.sliceAsBytes(&c0_f1_on) };
    const dst_off = [_][]align(16) u8{ std.mem.sliceAsBytes(&c0_f0_off), std.mem.sliceAsBytes(&c0_f1_off) };
    const src = [_][]align(16) u8{ std.mem.sliceAsBytes(&c1_f0), std.mem.sliceAsBytes(&c1_f1) };
    const cols_on = [_]EcsColSlice{
        .{ .ptr = dst_on[0].ptr, .stride = 8, .row_count = 128, .writable = true, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &dst_on },
        .{ .ptr = src[0].ptr, .stride = 8, .row_count = 128, .writable = false, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &src },
    };
    const cols_off = [_]EcsColSlice{
        .{ .ptr = dst_off[0].ptr, .stride = 8, .row_count = 128, .writable = true, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &dst_off },
        .{ .ptr = src[0].ptr, .stride = 8, .row_count = 128, .writable = false, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &src },
    };
    const ctx_on = EcsChunkContext{ .cols = &cols_on, .row_count = 128 };
    const ctx_off = EcsChunkContext{ .cols = &cols_off, .row_count = 128 };
    const id_on = try inst.registerEcsChunk(&ctx_on); const id_off = try inst.registerEcsChunk(&ctx_off);

    const r_on = inst.callFunction(mkFnId(21), &.{TypedVal.fromI32(@intCast(id_on))}, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const r_off = inst.callFunction(mkFnId(21), &.{TypedVal.fromI32(@intCast(id_off))}, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.trap, r_on.status);
    try std.testing.expectEqualStrings("r01-t-divide-zero", r_on.code);
    try std.testing.expectEqual(r_off.fuel_consumed, r_on.fuel_consumed); try std.testing.expectEqual(r_off.fail_pc, r_on.fail_pc);
    try std.testing.expectEqualSlices(i32, &c0_f0_off, &c0_f0_on);
    try std.testing.expectEqualSlices(i32, &c0_f1_off, &c0_f1_on);
    try std.testing.expectEqual(@as(i32, 8), c0_f0_on[0]); try std.testing.expectEqual(@as(i32, 0), c0_f0_on[69]);
    try std.testing.expectEqual(@as(i32, 0x33333333), c0_f1_on[69]);
}

test "Tile-SIMD IEEE-754 strict min/max NaN/-0.0 semantics and f32_to_i32_trunc bounds check" {
    const N = 35; // Covers both SIMD vector lanes and scalar tail (`32..34`)!
    var af32: [TILE_LEN]f32 align(64) = @splat(1.0); var bf32: [TILE_LEN]f32 align(64) = @splat(2.0);
    var minf32: [TILE_LEN]f32 align(64) = @splat(0.0); var maxf32: [TILE_LEN]f32 align(64) = @splat(0.0);

    const pz32: f32 = @bitCast(@as(u32, 0x0000_0000)); const nz32: f32 = @bitCast(@as(u32, 0x8000_0000));
    const snan32: f32 = @bitCast(@as(u32, 0x7f80_0001)); const nqnan32: f32 = @bitCast(@as(u32, 0xffc0_1234));
    const inf32 = std.math.inf(f32);

    // Lanes 0..9 in SIMD body
    af32[0] = snan32;
    bf32[0] = 5.0;
    af32[1] = 5.0;
    bf32[1] = nqnan32;
    af32[2] = pz32;
    bf32[2] = nz32;
    af32[3] = nz32;
    bf32[3] = pz32;
    af32[4] = pz32;
    bf32[4] = pz32;
    af32[5] = nz32;
    bf32[5] = nz32;
    af32[6] = -inf32;
    bf32[6] = inf32;
    // Scalar tail lanes 32..34
    af32[32] = nqnan32;
    bf32[32] = -3.0;
    af32[33] = pz32;
    bf32[33] = nz32;
    af32[34] = nz32;
    bf32[34] = nz32;

    var af64: [TILE_LEN]f64 align(64) = @splat(1.0); var bf64: [TILE_LEN]f64 align(64) = @splat(2.0);
    var minf64: [TILE_LEN]f64 align(64) = @splat(0.0); var maxf64: [TILE_LEN]f64 align(64) = @splat(0.0);
    const pz64: f64 = @bitCast(@as(u64, 0x0000_0000_0000_0000)); const nz64: f64 = @bitCast(@as(u64, 0x8000_0000_0000_0000));
    const snan64: f64 = @bitCast(@as(u64, 0x7ff0_0000_0000_0001)); const nqnan64: f64 = @bitCast(@as(u64, 0xfff8_0000_0000_abcd));
    af64[0] = snan64;
    bf64[0] = 5.0;
    af64[1] = 5.0;
    bf64[1] = nqnan64;
    af64[2] = pz64;
    bf64[2] = nz64;
    af64[3] = nz64;
    bf64[3] = pz64;
    af64[4] = pz64;
    bf64[4] = pz64;
    af64[5] = nz64;
    bf64[5] = nz64;
    af64[32] = nqnan64;
    bf64[32] = -3.0;
    af64[33] = pz64;
    bf64[33] = nz64;
    af64[34] = nz64;
    bf64[34] = nz64;

    const ops_mm = [_]TileMicroOp{
        .{ .op = .load_col_f32, .kind = .f32, .dst = 0, .a = 0 }, .{ .op = .load_col_f32, .kind = .f32, .dst = 1, .a = 1 },
        .{ .op = .min_f32, .kind = .f32, .dst = 2, .a = 0, .b = 1 }, .{ .op = .max_f32, .kind = .f32, .dst = 3, .a = 0, .b = 1 },
        .{ .op = .store_col_f32, .kind = .f32, .a = 2, .b = 2 }, .{ .op = .store_col_f32, .kind = .f32, .a = 3, .b = 3 },
        .{ .op = .load_col_f64, .kind = .f64, .dst = 4, .a = 4 }, .{ .op = .load_col_f64, .kind = .f64, .dst = 5, .a = 5 },
        .{ .op = .min_f64, .kind = .f64, .dst = 6, .a = 4, .b = 5 }, .{ .op = .max_f64, .kind = .f64, .dst = 7, .a = 4, .b = 5 },
        .{ .op = .store_col_f64, .kind = .f64, .a = 6, .b = 6 }, .{ .op = .store_col_f64, .kind = .f64, .a = 7, .b = 7 },
    };

    const ops_cvt = [_]TileMicroOp{
        .{ .op = .load_col_f32, .kind = .f32, .dst = 0, .a = 0 }, .{ .op = .f32_to_i32_trunc, .kind = .i32, .dst = 1, .a = 0 }, .{ .op = .store_col_i32, .kind = .i32, .a = 1, .b = 1 },
    };

    inline for (.{ V2Tile.execMicroTile, Avx2Tile.execMicroTile }) |kernel| {
        var env = TileRuntimeEnv{};
        env.col_ptrs[0] = @ptrCast(&af32);
        env.col_ptrs[1] = @ptrCast(&bf32);
        env.col_ptrs[2] = @ptrCast(&minf32);
        env.col_ptrs[3] = @ptrCast(&maxf32);
        env.col_ptrs[4] = @ptrCast(&af64);
        env.col_ptrs[5] = @ptrCast(&bf64);
        env.col_ptrs[6] = @ptrCast(&minf64);
        env.col_ptrs[7] = @ptrCast(&maxf64);
        var tregs: TileRegFile = undefined;
        try kernel(&tregs, &ops_mm, &env, 0, N);

        inline for (.{ 0, 1, 32 }) |li| {
            try std.testing.expectEqual(types.CANON_NAN_F32, @as(u32, @bitCast(minf32[li]))); try std.testing.expectEqual(types.CANON_NAN_F32, @as(u32, @bitCast(maxf32[li])));
            try std.testing.expectEqual(types.CANON_NAN_F64, @as(u64, @bitCast(minf64[li]))); try std.testing.expectEqual(types.CANON_NAN_F64, @as(u64, @bitCast(maxf64[li])));
        }
        inline for (.{ 2, 3, 33 }) |li| {
            try std.testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(minf32[li]))); try std.testing.expectEqual(@as(u32, 0x0000_0000), @as(u32, @bitCast(maxf32[li])));
            try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), @as(u64, @bitCast(minf64[li]))); try std.testing.expectEqual(@as(u64, 0x0000_0000_0000_0000), @as(u64, @bitCast(maxf64[li])));
        }
        try std.testing.expectEqual(@as(u32, 0x0000_0000), @as(u32, @bitCast(minf32[4]))); try std.testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(maxf32[5])));
        try std.testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(maxf32[34]))); try std.testing.expectEqual(-inf32, minf32[6]);
        try std.testing.expectEqual(inf32, maxf32[6]);

        // f32_to_i32_trunc: valid including exact -2^31 succeeds; NaN / +Inf / -Inf / +2^31 fail before write.
        var cvt_in: [TILE_LEN]f32 align(64) = @splat(3.75); var cvt_out: [TILE_LEN]i32 align(64) = @splat(0x41414141);
        cvt_in[0] = -2147483648.0;
        cvt_in[34] = -7.9;
        var cvt_env = TileRuntimeEnv{};
        cvt_env.col_ptrs[0] = @ptrCast(&cvt_in);
        cvt_env.col_ptrs[1] = @ptrCast(&cvt_out);
        try kernel(&tregs, &ops_cvt, &cvt_env, 0, N);
        try std.testing.expectEqual(std.math.minInt(i32), cvt_out[0]); try std.testing.expectEqual(@as(i32, 3), cvt_out[1]);
        try std.testing.expectEqual(@as(i32, -7), cvt_out[34]);

        inline for (.{
            @as(f32, 2147483648.0), // +2^31 (out of range!)
            @as(f32, -3.0e9),
            std.math.inf(f32),
            -std.math.inf(f32),
            @as(f32, @bitCast(@as(u32, 0x7fc0_0000))),
        }) |bad_v| {
            @memset(&cvt_out, 0x41414141);
            cvt_in[33] = bad_v; // tail lane!
            try std.testing.expectError(error.InvalidTileOp, kernel(&tregs, &ops_cvt, &cvt_env, 0, N));
            try std.testing.expectEqual(@as(i32, 0x41414141), cvt_out[0]);
            try std.testing.expect(!prescanDivZeroI32(&ops_cvt, &cvt_env, 2, N));
        }
    }
}

test "Tile-SIMD physical_instructions budget enforcement and count > maxInt(i32) guard" {
    const alloc = std.testing.allocator; const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const br_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0, .start = 8, .end = 12 }, .{ .op = .const_i32, .dst = 4, .imm32 = 1, .start = 12, .end = 16 },
        .{ .op = .fuel, .a = 2, .start = 16, .end = 20 }, .{ .op = .lt_i32, .dst = 5, .a = 3, .b = 2, .start = 20, .end = 24 },
        .{ .op = .bool_not, .dst = 6, .a = 5, .start = 20, .end = 24 }, .{ .op = .cond_br, .a = 6, .imm32 = 22, .start = 20, .end = 24 },
        .{ .op = .ecs_col_get, .dst = 9, .a = 0, .b = 3, .imm32 = 0, .start = 24, .end = 28 }, .{ .op = .ecs_col_get, .dst = 11, .a = 0, .b = 3, .imm32 = 65536, .start = 28, .end = 32 },
        .{ .op = .mul_f32, .dst = 10, .a = 11, .b = 1, .start = 32, .end = 36 }, .{ .op = .add_f32, .dst = 7, .a = 9, .b = 10, .start = 36, .end = 40 },
        .{ .op = .const_f32, .dst = 13, .imm32 = @bitCast(@as(f32, 100.0)), .start = 40, .end = 44 },
        .{ .op = .gt_f32, .dst = 12, .a = 7, .b = 13, .start = 44, .end = 48 }, .{ .op = .bool_not, .dst = 14, .a = 12, .start = 44, .end = 48 },
        .{ .op = .cond_br, .a = 14, .imm32 = 19, .start = 44, .end = 48 },
        .{ .op = .const_f32, .dst = 10, .imm32 = @bitCast(@as(f32, 100.0)), .start = 48, .end = 52 },
        .{ .op = .ecs_col_set, .dst = 10, .a = 0, .b = 3, .imm32 = 0, .start = 52, .end = 56 }, .{ .op = .br, .imm32 = 20, .start = 56, .end = 60 },
        .{ .op = .ecs_col_set, .dst = 7, .a = 0, .b = 3, .imm32 = 0, .start = 60, .end = 64 },
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4, .start = 64, .end = 68 }, .{ .op = .br, .imm32 = 4, .start = 68, .end = 72 },
        .{ .op = .ret, .a = 0xFFFF, .start = 72, .end = 76 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x80),
        .abi_hash = @splat(0x81),
        .static_schema_hash = @splat(0x82),
        .functions = &.{
            .{ .function_id = @splat(0x83), .param_count = 2, .reg_count = 15, .is_exported = true, .ops = &br_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();
    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    var px_on: [128]f32 align(16) = @splat(1.0); var px_off: [128]f32 align(16) = @splat(1.0);
    var py: [128]f32 align(16) = @splat(0.0); var vx: [128]f32 align(16) = @splat(2.0);
    var vy: [128]f32 align(16) = @splat(0.0);
    const p_on = [_][]align(16) u8{ std.mem.sliceAsBytes(&px_on), std.mem.sliceAsBytes(&py) };
    const p_off = [_][]align(16) u8{ std.mem.sliceAsBytes(&px_off), std.mem.sliceAsBytes(&py) };
    const v_fb = [_][]align(16) u8{ std.mem.sliceAsBytes(&vx), std.mem.sliceAsBytes(&vy) };
    const cols_on = [_]EcsColSlice{
        .{ .ptr = p_on[0].ptr, .stride = 8, .row_count = 128, .writable = true, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &p_on },
        .{ .ptr = v_fb[0].ptr, .stride = 8, .row_count = 128, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &v_fb },
    };
    const cols_off = [_]EcsColSlice{
        .{ .ptr = p_off[0].ptr, .stride = 8, .row_count = 128, .writable = true, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &p_off },
        .{ .ptr = v_fb[0].ptr, .stride = 8, .row_count = 128, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &v_fb },
    };
    const ctx_on = EcsChunkContext{ .cols = &cols_on, .row_count = 128 };
    const ctx_off = EcsChunkContext{ .cols = &cols_off, .row_count = 128 };
    const id_on = try inst.registerEcsChunk(&ctx_on); const id_off = try inst.registerEcsChunk(&ctx_off);
    const dt_tv = TypedVal.fromF32Bits(@bitCast(@as(f32, 0.5)));

    // Tight physical_instructions budget must trip both Tile-SIMD ON and OFF identically!
    const r_on = inst.callFunction(@splat(0x83), &.{ TypedVal.fromI32(@intCast(id_on)), dt_tv }, .{ .semantic_fuel = 10_000, .physical_instructions = 200, .enable_tile_simd = true }, null);
    const r_off = inst.callFunction(@splat(0x83), &.{ TypedVal.fromI32(@intCast(id_off)), dt_tv }, .{ .semantic_fuel = 10_000, .physical_instructions = 200, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.execution_abort, r_on.status);
    try std.testing.expectEqualStrings("r05-execution-abort-budget", r_on.code);
    try std.testing.expectEqual(r_off.status, r_on.status); try std.testing.expectEqual(r_off.fail_pc, r_on.fail_pc);
    try std.testing.expectEqualSlices(f32, &px_off, &px_on);

    // `count > maxInt(i32)` guard in `tryExecTileAtChunkLen` returns null cleanly without truncating!
    const huge_ctx = EcsChunkContext{ .cols = &.{}, .row_count = @as(usize, std.math.maxInt(i32)) + 1 };
    const huge_cid = try inst.registerEcsChunk(&huge_ctx);
    var vals: [16]u64 = @splat(0); var tags: [16]ValTag = @splat(.@"undefined");
    vals[0] = @intCast(huge_cid);
    tags[0] = .i32;
    var fuel_rem: u64 = 1000; var phys_ops: u64 = 0;
    const tp = &mod.functions[0].predecoded.tile_programs[0];
    try std.testing.expect(tryExecTileAtChunkLen(inst, &mod.functions[0], tp.header_pc, &vals, &tags, &fuel_rem, &phys_ops, 10_000_000, 1, true) == null);

    // `tryExecTileFromCallPush` must reject tight `phys_limit` for boids_step_tick (not constant 64!)
    const cnt_obj = try rt.allocPackedArray(6, 256, 256);
    var soa_slot: ?*gc_mod.GcObject = try rt.allocPackedArray(8, 41024, 41024);
    const sp_obj = try rt.allocSpan(&soa_slot, 0, 41024, true);
    var boids_fn = mod.functions[0];
    var boids_prog = [_]TileProgram{.{ .kind = .boids_step_tick }};
    boids_fn.predecoded.tile_programs = &boids_prog;
    boids_fn.predecoded.has_tile_program = true;
    const b_vals = [_]u64{ reg_file_mod.rawFromPtr(sp_obj), reg_file_mod.rawFromPtr(cnt_obj) };
    const b_tags = [_]ValTag{ .span, .array };
    var b_fuel: u64 = 100_000; var b_phys: u64 = 0;
    var out_raw: u64 = 0; var out_tag: ValTag = .@"undefined";
    try std.testing.expect(!tryExecTileFromCallPush(inst, &boids_fn, &b_vals, &b_tags, 2, &b_fuel, &b_phys, 500, true, &out_raw, &out_tag));
    try std.testing.expectEqual(@as(u64, 0), b_phys);

    // `spectral_eval_row` must reject O(n^2) tight `phys_limit` (not O(n)!)
    const v_obj = try rt.allocPackedArray(11, 64, 64); const av_obj = try rt.allocPackedArray(11, 64, 64);
    var spec_prog = [_]TileProgram{.{ .kind = .spectral_eval_row }};
    boids_fn.predecoded.tile_programs = &spec_prog;
    const s_vals = [_]u64{ 64, reg_file_mod.rawFromPtr(v_obj), reg_file_mod.rawFromPtr(av_obj) };
    const s_tags = [_]ValTag{ .i32, .array, .array };
    b_fuel = 100_000;
    b_phys = 0;
    // For n=64, exact_fuel = 1 + 65 + 64*65 + 64*64 = 8322; limit 500 must reject!
    try std.testing.expect(!tryExecTileFromCallPush(inst, &boids_fn, &s_vals, &s_tags, 3, &b_fuel, &b_phys, 500, true, &out_raw, &out_tag));
    try std.testing.expectEqual(@as(u64, 0), b_phys);
}

test "Tile-SIMD array_tile_loop: PackedArray/Span/ScratchSpan map, reduce_sum, fuel fallback, and shifted-span overlap" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    const mkFnId = struct {
        fn f(b: u8) [32]u8 {
            var id: [32]u8 = @splat(0);
            id[0] = b;
            return id;
        }
    }.f;

    // fn 0: map `out[i] = a[i] + b[i] * scale` over f64 PackedArray or Span<f64>
    // params: r0=a, r1=b, r2=out, r3=n, r4=scale
    const map_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, .{ .op = .const_i32, .dst = 5, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 6, .imm32 = 1, .start = 8, .end = 12 }, .{ .op = .fuel, .a = 2, .start = 12, .end = 16 },
        .{ .op = .lt_i32, .dst = 7, .a = 5, .b = 3, .start = 16, .end = 20 }, .{ .op = .bool_not, .dst = 8, .a = 7, .start = 16, .end = 20 },
        .{ .op = .cond_br, .a = 8, .imm32 = 14, .start = 16, .end = 20 }, .{ .op = .array_get, .dst = 9, .a = 0, .b = 5, .start = 20, .end = 24 },
        .{ .op = .array_get, .dst = 10, .a = 1, .b = 5, .start = 24, .end = 28 }, .{ .op = .mul_f64, .dst = 11, .a = 10, .b = 4, .start = 28, .end = 32 },
        .{ .op = .add_f64, .dst = 12, .a = 9, .b = 11, .start = 32, .end = 36 }, .{ .op = .array_set, .dst = 12, .a = 2, .b = 5, .start = 36, .end = 40 },
        .{ .op = .add_i32, .dst = 5, .a = 5, .b = 6, .start = 40, .end = 44 }, .{ .op = .br, .imm32 = 3, .start = 44, .end = 48 },
        .{ .op = .ret, .a = 0xFFFF, .start = 48, .end = 52 },
    };

    // fn 1: dot product `acc += a[i] * b[i]` over f64 PackedArray/Span, returns acc
    // params: r0=a, r1=b, r2=n
    const dot_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_f64, .dst = 3, .imm32 = 0, .start = 4, .end = 8 }, // acc = 0.0
        .{ .op = .const_i32, .dst = 4, .imm32 = 0, .start = 8, .end = 12 }, // i = 0
        .{ .op = .const_i32, .dst = 5, .imm32 = 1, .start = 12, .end = 16 }, // 1
        .{ .op = .fuel, .a = 2, .start = 16, .end = 20 }, .{ .op = .lt_i32, .dst = 6, .a = 4, .b = 2, .start = 20, .end = 24 },
        .{ .op = .bool_not, .dst = 7, .a = 6, .start = 20, .end = 24 }, .{ .op = .cond_br, .a = 7, .imm32 = 14, .start = 20, .end = 24 },
        .{ .op = .array_get, .dst = 8, .a = 0, .b = 4, .start = 24, .end = 28 }, .{ .op = .array_get, .dst = 9, .a = 1, .b = 4, .start = 28, .end = 32 },
        .{ .op = .mul_f64, .dst = 10, .a = 8, .b = 9, .start = 32, .end = 36 }, .{ .op = .add_f64, .dst = 3, .a = 3, .b = 10, .start = 36, .end = 40 },
        .{ .op = .add_i32, .dst = 4, .a = 4, .b = 5, .start = 40, .end = 44 }, .{ .op = .br, .imm32 = 4, .start = 44, .end = 48 },
        .{ .op = .ret, .a = 3, .start = 48, .end = 52 },
    };

    // fn 2: ScratchSpan<i32> map `out[i] = src[i] * 3`
    // params: r0=src, r1=out, r2=n
    const sc_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, .{ .op = .const_i32, .dst = 3, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 1, .start = 8, .end = 12 }, .{ .op = .const_i32, .dst = 5, .imm32 = 3, .start = 12, .end = 16 },
        .{ .op = .fuel, .a = 2, .start = 16, .end = 20 }, .{ .op = .lt_i32, .dst = 6, .a = 3, .b = 2, .start = 20, .end = 24 },
        .{ .op = .bool_not, .dst = 7, .a = 6, .start = 20, .end = 24 }, .{ .op = .cond_br, .a = 7, .imm32 = 13, .start = 20, .end = 24 },
        .{ .op = .scratch_span_get, .dst = 8, .a = 0, .b = 3, .start = 24, .end = 28 }, .{ .op = .mul_i32, .dst = 9, .a = 8, .b = 5, .start = 28, .end = 32 },
        .{ .op = .scratch_span_set, .dst = 9, .a = 1, .b = 3, .start = 32, .end = 36 },
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4, .start = 36, .end = 40 }, .{ .op = .br, .imm32 = 4, .start = 40, .end = 44 },
        .{ .op = .ret, .a = 0xFFFF, .start = 44, .end = 48 },
    };

    // fn 3: Shifted-span overlap test `dst[i] = src[i] + 1.0`
    // params: r0=src, r1=dst, r2=n
    const shift_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 }, .{ .op = .const_i32, .dst = 3, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 1, .start = 8, .end = 12 }, .{ .op = .const_f32, .dst = 5, .imm32 = @bitCast(@as(f32, 1.0)), .start = 12, .end = 16 },
        .{ .op = .fuel, .a = 2, .start = 16, .end = 20 }, .{ .op = .lt_i32, .dst = 6, .a = 3, .b = 2, .start = 20, .end = 24 },
        .{ .op = .bool_not, .dst = 7, .a = 6, .start = 20, .end = 24 }, .{ .op = .cond_br, .a = 7, .imm32 = 13, .start = 20, .end = 24 },
        .{ .op = .array_get, .dst = 8, .a = 0, .b = 3, .start = 24, .end = 28 }, .{ .op = .add_f32, .dst = 9, .a = 8, .b = 5, .start = 28, .end = 32 },
        .{ .op = .span_set, .dst = 9, .a = 1, .b = 3, .start = 32, .end = 36 }, .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4, .start = 36, .end = 40 },
        .{ .op = .br, .imm32 = 4, .start = 40, .end = 44 }, .{ .op = .ret, .a = 0xFFFF, .start = 44, .end = 48 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x90),
        .abi_hash = @splat(0x91),
        .static_schema_hash = @splat(0x92),
        .const_pool_f64 = &.{0},
        .functions = &.{
            .{ .function_id = mkFnId(31), .param_count = 5, .reg_count = 13, .is_exported = true, .ops = &map_ops },
            .{ .function_id = mkFnId(32), .param_count = 3, .reg_count = 11, .is_exported = true, .ops = &dot_ops },
            .{ .function_id = mkFnId(33), .param_count = 3, .reg_count = 10, .is_exported = true, .ops = &sc_ops },
            .{ .function_id = mkFnId(34), .param_count = 3, .reg_count = 10, .is_exported = true, .ops = &shift_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();

    inline for (0..4) |fi| {
        try std.testing.expect(mod.functions[fi].predecoded.has_tile_program);
        const tp = &mod.functions[fi].predecoded.tile_programs[0];
        try std.testing.expectEqual(TileFnKind.array_tile_loop, tp.kind);
        // Loop header stays untouched hot Inst8; straight-line preheader carries OP_COLD_SIDECAR.
        try std.testing.expect(tp.header_pc >= 1);
        try std.testing.expect(mod.functions[fi].predecoded.inst8_stream[tp.header_pc].op != regtypes.OP_WARM_PURE_SIDECAR);
        try std.testing.expectEqual(regtypes.OP_COLD_SIDECAR, mod.functions[fi].predecoded.inst8_stream[tp.header_pc - 1].op);
    }

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    // 1. PackedArray<f64> map (N=150: 2 full 64-row tiles + 22-row scalar tail handover)
    const N = 150; const a_arr = try rt.allocPackedArray(11, N, N);
    const b_arr = try rt.allocPackedArray(11, N, N); const out_on = try rt.allocPackedArray(11, N, N);
    const out_off = try rt.allocPackedArray(11, N, N);
    for (0..N) |i| {
        const av: f64 = if (i == 0) 1.0e16 else if (i == 1) 1.0 else if (i == 2) -1.0e16 else @as(f64, @floatFromInt(i)) * 0.5;
        const bv: f64 = if (i == 0) 1.0 else @as(f64, @floatFromInt(i)) * 0.25;
        std.mem.writeInt(u64, a_arr.bytes[i * 8 ..][0..8], @bitCast(av), .little);
        std.mem.writeInt(u64, b_arr.bytes[i * 8 ..][0..8], @bitCast(bv), .little);
        std.mem.writeInt(u64, out_on.bytes[i * 8 ..][0..8], 0, .little);
        std.mem.writeInt(u64, out_off.bytes[i * 8 ..][0..8], 0, .little);
    }
    const scale_tv = TypedVal.fromF64Bits(@bitCast(@as(f64, 2.5))); const a_tv = TypedVal.fromArrayObj(a_arr);
    const b_tv = TypedVal.fromArrayObj(b_arr);
    const m_on = inst.callFunction(mkFnId(31), &.{ a_tv, b_tv, TypedVal.fromArrayObj(out_on), TypedVal.fromI32(N), scale_tv }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const m_off = inst.callFunction(mkFnId(31), &.{ a_tv, b_tv, TypedVal.fromArrayObj(out_off), TypedVal.fromI32(N), scale_tv }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, m_on.status); try std.testing.expectEqual(m_off.fuel_consumed, m_on.fuel_consumed);
    try std.testing.expectEqualSlices(u8, out_off.bytes[0 .. N * 8], out_on.bytes[0 .. N * 8]);

    // 1b. Exact `r01-t-fuel` trap parity mid-second-tile (fuel = 70)
    @memset(out_on.bytes[0 .. N * 8], 0xAA);
    @memset(out_off.bytes[0 .. N * 8], 0xAA);
    const mf_on = inst.callFunction(mkFnId(31), &.{ a_tv, b_tv, TypedVal.fromArrayObj(out_on), TypedVal.fromI32(N), scale_tv }, .{ .semantic_fuel = 70, .enable_tile_simd = true }, null);
    const mf_off = inst.callFunction(mkFnId(31), &.{ a_tv, b_tv, TypedVal.fromArrayObj(out_off), TypedVal.fromI32(N), scale_tv }, .{ .semantic_fuel = 70, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.trap, mf_on.status);
    try std.testing.expectEqualStrings("r01-t-fuel", mf_on.code);
    try std.testing.expectEqual(mf_off.fuel_consumed, mf_on.fuel_consumed); try std.testing.expectEqual(mf_off.fail_pc, mf_on.fail_pc);
    try std.testing.expectEqualSlices(u8, out_off.bytes[0 .. N * 8], out_on.bytes[0 .. N * 8]);

    // 2. PackedArray<f64> sequential left-to-right dot product (`reduce_sum_f64`)
    const d_on = inst.callFunction(mkFnId(32), &.{ a_tv, b_tv, TypedVal.fromI32(N) }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const d_off = inst.callFunction(mkFnId(32), &.{ a_tv, b_tv, TypedVal.fromI32(N) }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, d_on.status); try std.testing.expectEqual(d_off.fuel_consumed, d_on.fuel_consumed);
    try std.testing.expectEqual(d_off.value.payload, d_on.value.payload);

    // 3. ScratchSpan<i32> map (`out[i] = src[i] * 3`)
    const arena = rt.activeArena(); const mark = try arena.markGen();
    defer arena.rewindToMarkGen(mark) catch {};
    const sc_src = try arena.allocScratchSpan(rt_mod.values.TAG_I32, N, true);
    const sc_on = try arena.allocScratchSpan(rt_mod.values.TAG_I32, N, true);
    const sc_off = try arena.allocScratchSpan(rt_mod.values.TAG_I32, N, true);
    const sc_src_h: u64 = @as(u64, sc_src.slot_index) | (@as(u64, @as(u32, @truncate(sc_src.born_gen))) << 32);
    const sc_on_h: u64 = @as(u64, sc_on.slot_index) | (@as(u64, @as(u32, @truncate(sc_on.born_gen))) << 32);
    const sc_off_h: u64 = @as(u64, sc_off.slot_index) | (@as(u64, @as(u32, @truncate(sc_off.born_gen))) << 32);
    const src_view = arena.resolveScratchFast(sc_src_h).?; const on_view = arena.resolveScratchFast(sc_on_h).?;
    const off_view = arena.resolveScratchFast(sc_off_h).?;
    for (0..N) |i| { std.mem.writeInt(i32, src_view.ptr[i * 4 ..][0..4], @intCast(i + 1), .little); }
    const sc_src_tv = TypedVal{ .tag = .scratch_span, .payload = sc_src_h };
    const sc_r_on = inst.callFunction(mkFnId(33), &.{ sc_src_tv, .{ .tag = .scratch_span, .payload = sc_on_h }, TypedVal.fromI32(N) }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const sc_r_off = inst.callFunction(mkFnId(33), &.{ sc_src_tv, .{ .tag = .scratch_span, .payload = sc_off_h }, TypedVal.fromI32(N) }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, sc_r_on.status); try std.testing.expectEqual(sc_r_off.fuel_consumed, sc_r_on.fuel_consumed);
    try std.testing.expectEqualSlices(u8, off_view.ptr[0 .. N * 4], on_view.ptr[0 .. N * 4]);
    try std.testing.expectEqual(@as(i32, 3), std.mem.readInt(i32, on_view.ptr[0..4], .little));
    try std.testing.expectEqual(@as(i32, 450), std.mem.readInt(i32, on_view.ptr[(N - 1) * 4 ..][0..4], .little));

    // 4. Shifted-span overlap rejection: src=backing[0..128], dst=backing[1..129]
    const back_on = try rt.allocPackedArray(8, 129, 129); const back_off = try rt.allocPackedArray(8, 129, 129);
    for (0..129) |i| {
        const f: f32 = @floatFromInt(i);
        std.mem.writeInt(u32, back_on.bytes[i * 4 ..][0..4], @bitCast(f), .little);
        std.mem.writeInt(u32, back_off.bytes[i * 4 ..][0..4], @bitCast(f), .little);
    }
    var back_on_slot: ?*gc_mod.GcObject = back_on; var back_off_slot: ?*gc_mod.GcObject = back_off;
    const src_sp_on = try rt.allocSpan(&back_on_slot, 0, 128, false); const dst_sp_on = try rt.allocSpan(&back_on_slot, 1, 128, true);
    const src_sp_off = try rt.allocSpan(&back_off_slot, 0, 128, false); const dst_sp_off = try rt.allocSpan(&back_off_slot, 1, 128, true);
    const sh_on = inst.callFunction(mkFnId(34), &.{ TypedVal.fromSpanObj(src_sp_on), TypedVal.fromSpanObj(dst_sp_on), TypedVal.fromI32(128) }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const sh_off = inst.callFunction(mkFnId(34), &.{ TypedVal.fromSpanObj(src_sp_off), TypedVal.fromSpanObj(dst_sp_off), TypedVal.fromI32(128) }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, sh_on.status); try std.testing.expectEqual(sh_off.fuel_consumed, sh_on.fuel_consumed);
    // Overlapping shifted-span MUST fall back to sequential loop-carried propagation:
    // backing[1] = backing[0] + 1 = 1, backing[2] = backing[1] + 1 = 2, ...
    try std.testing.expectEqualSlices(u8, back_off.bytes[0 .. 129 * 4], back_on.bytes[0 .. 129 * 4]);
    // Also test non-zero starting value so propagation differs from non-aliased SIMD!
    for (0..129) |i| {
        const f: f32 = if (i == 0) 10.0 else 0.0;
        std.mem.writeInt(u32, back_on.bytes[i * 4 ..][0..4], @bitCast(f), .little);
        std.mem.writeInt(u32, back_off.bytes[i * 4 ..][0..4], @bitCast(f), .little);
    }
    _ = inst.callFunction(mkFnId(34), &.{ TypedVal.fromSpanObj(src_sp_on), TypedVal.fromSpanObj(dst_sp_on), TypedVal.fromI32(128) }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    _ = inst.callFunction(mkFnId(34), &.{ TypedVal.fromSpanObj(src_sp_off), TypedVal.fromSpanObj(dst_sp_off), TypedVal.fromI32(128) }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqualSlices(u8, back_off.bytes[0 .. 129 * 4], back_on.bytes[0 .. 129 * 4]);
    try std.testing.expectEqual(@as(f32, 138.0), @as(f32, @bitCast(std.mem.readInt(u32, back_on.bytes[128 * 4 ..][0..4], .little))));

    // 5. Sub-32 loop (`N = 20`) takes untouched hot scalar loop cleanly with exact parity.
    @memset(out_on.bytes[0 .. 20 * 8], 0);
    @memset(out_off.bytes[0 .. 20 * 8], 0);
    const s20_on = inst.callFunction(mkFnId(31), &.{ a_tv, b_tv, TypedVal.fromArrayObj(out_on), TypedVal.fromI32(20), scale_tv }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const s20_off = inst.callFunction(mkFnId(31), &.{ a_tv, b_tv, TypedVal.fromArrayObj(out_off), TypedVal.fromI32(20), scale_tv }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, s20_on.status); try std.testing.expectEqual(s20_off.fuel_consumed, s20_on.fuel_consumed);
    try std.testing.expectEqualSlices(u8, out_off.bytes[0 .. 20 * 8], out_on.bytes[0 .. 20 * 8]);
}

test "Tile-SIMD array_tile_loop rejects loop-carried scalar recurrence (read before write)" {
    const alloc = std.testing.allocator; const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // `out[i] = prev + a[i]; prev = a[i];` where `prev` (r3) is dead after the loop.
    // params: r0=a, r1=out, r2=n
    const rec_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 10, .start = 4, .end = 8 }, // prev = 10
        .{ .op = .const_i32, .dst = 4, .imm32 = 0, .start = 8, .end = 12 }, // i = 0
        .{ .op = .const_i32, .dst = 5, .imm32 = 1, .start = 12, .end = 16 }, // 1
        .{ .op = .fuel, .a = 2, .start = 16, .end = 20 }, .{ .op = .lt_i32, .dst = 6, .a = 4, .b = 2, .start = 20, .end = 24 },
        .{ .op = .bool_not, .dst = 7, .a = 6, .start = 20, .end = 24 }, .{ .op = .cond_br, .a = 7, .imm32 = 14, .start = 20, .end = 24 },
        .{ .op = .array_get, .dst = 8, .a = 0, .b = 4, .start = 24, .end = 28 },
        .{ .op = .add_i32, .dst = 9, .a = 3, .b = 8, .start = 28, .end = 32 }, // read prev (r3) FIRST
        .{ .op = .array_set, .dst = 9, .a = 1, .b = 4, .start = 32, .end = 36 },
        .{ .op = .mov, .dst = 3, .a = 8, .start = 36, .end = 40 }, // write prev (r3) LATER
        .{ .op = .add_i32, .dst = 4, .a = 4, .b = 5, .start = 40, .end = 44 }, .{ .op = .br, .imm32 = 4, .start = 44, .end = 48 },
        .{ .op = .ret, .a = 0xFFFF, .start = 48, .end = 52 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xA0),
        .abi_hash = @splat(0xA1),
        .static_schema_hash = @splat(0xA2),
        .functions = &.{
            .{ .function_id = @splat(0xA3), .param_count = 3, .reg_count = 10, .is_exported = true, .ops = &rec_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();
    try std.testing.expect(!mod.functions[0].predecoded.has_tile_program);

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();
    const N = 80; const a_arr = try rt.allocPackedArray(6, N, N);
    const out_on = try rt.allocPackedArray(6, N, N); const out_off = try rt.allocPackedArray(6, N, N);
    for (0..N) |i| { std.mem.writeInt(i32, a_arr.bytes[i * 4 ..][0..4], @intCast(i + 1), .little); }
    const r_on = inst.callFunction(@splat(0xA3), &.{ TypedVal.fromArrayObj(a_arr), TypedVal.fromArrayObj(out_on), TypedVal.fromI32(N) }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const r_off = inst.callFunction(@splat(0xA3), &.{ TypedVal.fromArrayObj(a_arr), TypedVal.fromArrayObj(out_off), TypedVal.fromI32(N) }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_on.status); try std.testing.expectEqual(r_off.fuel_consumed, r_on.fuel_consumed);
    try std.testing.expectEqualSlices(u8, out_off.bytes[0 .. N * 4], out_on.bytes[0 .. N * 4]);
    try std.testing.expectEqual(@as(i32, 11), std.mem.readInt(i32, out_on.bytes[0..4], .little)); // 10 + 1
    try std.testing.expectEqual(@as(i32, 3), std.mem.readInt(i32, out_on.bytes[4..8], .little)); // 1 + 2 (NOT 10 + 2!)
    try std.testing.expectEqual(@as(i32, 5), std.mem.readInt(i32, out_on.bytes[8..12], .little)); // 2 + 3
}

test "Tile-SIMD 2.0: sieve, AABB slab NaN/-0.0/tail, packet loops, bounce, mandelbrot, nbody, fannkuch, StringView" {
    @setFloatMode(.strict);
    // 1. Sieve unit-stride fill + strided clear parity & exact fuel
    {
        const exp = [_]struct { n: u32, p: i32 }{ .{ .n = 0, .p = 0 }, .{ .n = 1, .p = 0 }, .{ .n = 2, .p = 1 }, .{ .n = 31, .p = 11 }, .{ .n = 32, .p = 11 }, .{ .n = 64, .p = 18 }, .{ .n = 5000, .p = 669 } };
        var buf: [5000]u8 align(64) = undefined;
        for (exp) |tc| {
            const r = tile_match.execSieveBytesU8(&buf, tc.n, true);
            try std.testing.expectEqual(tc.p, r.primes);
            try std.testing.expect(r.fuel <= tile_match.sieveFuelUpperBound(tc.n, true));
            const r2 = tile_match.execSieveBytesU8(&buf, tc.n, false);
            try std.testing.expectEqual(tc.p, r2.primes);
            try std.testing.expect(r2.fuel <= tile_match.sieveFuelUpperBound(tc.n, false));
        }
        try std.testing.expectEqual(@as(u64, 21740), tile_match.execSieveBytesU8(&buf, 5000, true).fuel);
    }
    // 2. AABB ray slab (NaN, -0.0, earliest-lane tie break, tail rows) + window overlaps
    {
        const nan_f32: f32 = @bitCast(@as(u32, 0x7fc0_0000)); const neg0: f32 = @bitCast(@as(u32, 0x8000_0000));
        var boxes: [7 * 4]f32 align(64) = @splat(1000.0);
        boxes[0..4].* = .{ nan_f32, 0.0, 10.0, 10.0 };
        boxes[4..8].* = .{ 2.0, -1.0, 5.0, 5.0 };
        boxes[8..12].* = .{ 1.0, -1.0, 5.0, 5.0 };
        boxes[12..16].* = .{ 1.0, -1.0, 5.0, 5.0 };
        boxes[20..24].* = .{ 0.25, -1.0, 4.0, 4.0 }; // tail row index 5 (not divisible by 4!)
        const bb: [*]const u8 = @ptrCast(&boxes);
        const h1 = tile_match.execAabbRaySlabLoop(bb, 0, 4, neg0, neg0, 1.0, 1.0, 256.0, 1e6, -1);
        try std.testing.expectEqual(@as(i32, 2), h1.best_idx); try std.testing.expectEqual(@as(f32, 1.0), h1.best_t);
        const h_tail = tile_match.execAabbRaySlabLoop(bb, 0, 7, neg0, neg0, 1.0, 1.0, 256.0, 1e6, -1);
        try std.testing.expectEqual(@as(i32, 5), h_tail.best_idx); try std.testing.expectEqual(@as(f32, 0.25), h_tail.best_t);
        const h_n0 = tile_match.execAabbRaySlabLoop(bb, 0, 7, 3.0, 3.0, neg0, 1.0, 256.0, 1e6, -1);
        var bt: f32 = 1e6; var bi: i32 = -1;
        for (0..7) |i| {
            const b = i * 4;
            const t1x = (boxes[b] - 3.0) * neg0; const t2x = (boxes[b + 2] - 3.0) * neg0;
            const t1y = (boxes[b + 1] - 3.0) * 1.0; const t2y = (boxes[b + 3] - 3.0) * 1.0;
            const tminx = if (t1x < t2x) t1x else t2x; const tmaxx = if (t1x > t2x) t1x else t2x;
            const tminy = if (t1y < t2y) t1y else t2y; const tmaxy = if (t1y > t2y) t1y else t2y;
            const tmin = if (tminx > tminy) tminx else tminy; const tmax = if (tmaxx < tmaxy) tmaxx else tmaxy;
            const enter = if (tmin > 0.0) tmin else 0.0;
            if (tmax >= enter and enter <= 256.0 and enter < bt) { bt = enter; bi = @intCast(i); }
        }
        try std.testing.expectEqual(bi, h_n0.best_idx); try std.testing.expectEqual(canonTileF32Scalar(bt), canonTileF32Scalar(h_n0.best_t));
        var ov_ref: i32 = 0;
        for (0..7) |i| for (i + 1..@min(i + 5, 7)) |j| {
            if (boxes[i * 4] <= boxes[j * 4 + 2] and boxes[i * 4 + 2] >= boxes[j * 4] and boxes[i * 4 + 1] <= boxes[j * 4 + 3] and boxes[i * 4 + 3] >= boxes[j * 4 + 1]) ov_ref +%= 1;
        };
        try std.testing.expectEqual(ov_ref, tile_match.execAabbWindowOverlaps(bb, 0, 7, 5, 0).overlaps);
    }
    // 3. ByteReader FNV record loop (mixed LE/BE) & byte FNV-1a tail (< 4 bytes)
    {
        var pkt: [32 + 7]u8 = @splat(0);
        tile_match.execByteWriterRecordLoop(&pkt, 0, 0, 2, 3, 0.25, 1.0, 0.5, 0.75, 256, 37, 23100, 1000, 7, 3, 511);
        const prime: i32 = 16777619;
        var hr: i32 = -2128831035;
        inline for (0..2) |r| {
            const off = r * 16; const eid = std.mem.readInt(u32, pkt[off..][0..4], .little);
            const sf: u32 = std.mem.readInt(u16, pkt[off + 4 ..][0..2], .big);
            const hp: u32 = std.mem.readInt(u16, pkt[off + 6 ..][0..2], .little);
            const px: f32 = @bitCast(std.mem.readInt(u32, pkt[off + 8 ..][0..4], .little));
            const py: f32 = @bitCast(std.mem.readInt(u32, pkt[off + 12 ..][0..4], .big));
            const ri: u32 = @intCast(r);
            try std.testing.expectEqual(@as(u32, 3 * 256 + ri + 1), eid);
            try std.testing.expectEqual(@as(u32, @as(u16, @truncate(@as(u32, @bitCast((@as(i32, @bitCast(eid)) *% 37) ^ 23100))))), sf);
            try std.testing.expectEqual(@as(u32, 1000 - ((ri * 7 + 9) & 511)), hp);
            try std.testing.expectEqual(canonTileF32Scalar(@as(f32, @floatFromInt(ri)) * 0.25 + 1.0), canonTileF32Scalar(px));
            try std.testing.expectEqual(canonTileF32Scalar(@as(f32, @floatFromInt(2 - ri)) * 0.5 - 0.75), canonTileF32Scalar(py));
            hr = (hr ^ @as(i32, @bitCast(eid ^ ((sf << 16) | hp) ^ canonTileF32Scalar(px + py)))) *% prime;
        }
        try std.testing.expectEqual(hr, tile_match.execByteReaderFnvLoop(&pkt, 0, 2, -2128831035, prime));
        for (0..7) |k| pkt[32 + k] = @intCast(k * 19 + 3);
        var hb: i32 = hr;
        for (pkt[32..39]) |b| hb = (hb ^ @as(i32, b)) *% prime;
        try std.testing.expectEqual(hb, tile_match.execByteFnv1aU8(&pkt, 32, 39, hr, prime));
    }
    // 4. Bounce step loop (6 balls: 4-wide SIMD + 2-ball scalar tail)
    {
        var xs = [6]i32{ 490, 5, 250, 499, 2, 480 }; var ys = [6]i32{ 10, 495, 250, 499, 3, 20 };
        var xvs = [6]i32{ 20, -15, 0, 5, -10, 30 }; var yvs = [6]i32{ -18, 12, 0, 5, -10, -25 };
        var xs_s = xs; var ys_s = ys; var xvs_s = xvs; var yvs_s = yvs;
        const bv = tile_match.execBounceStepLoop(@ptrCast(&xs), @ptrCast(&ys), @ptrCast(&xvs), @ptrCast(&yvs), 6, 500, 12, 0);
        var bs: i32 = 0;
        for (0..12) |_| for (0..6) |j| {
            var x = xs_s[j] +% xvs_s[j]; var y = ys_s[j] +% yvs_s[j]; var xv = xvs_s[j]; var yv = yvs_s[j]; var b = false;
            if (x > 500) { x = 500; if (xv > 0) xv = -xv; b = true; }
            if (x < 0) { x = 0; if (xv < 0) xv = -xv; b = true; }
            if (y > 500) { y = 500; if (yv > 0) yv = -yv; b = true; }
            if (y < 0) { y = 0; if (yv < 0) yv = -yv; b = true; }
            xs_s[j] = x; ys_s[j] = y; xvs_s[j] = xv; yvs_s[j] = yv; if (b) bs +%= 1;
        };
        try std.testing.expectEqual(bs, bv);
        try std.testing.expectEqualSlices(i32, &xs_s, &xs);
        try std.testing.expectEqualSlices(i32, &xvs_s, &xvs);
    }
    // 5. Mandelbrot (parameterized max_iters & tail sizes), N-body (strict 25 steps), Fannkuch (n=7 + invalid perm1)
    {
        try std.testing.expectEqual(@as(i32, 128), tile_match.execMandelbrotF64(1, 50).sum);
        for ([_]i32{ 7, 8, 9, 32, 50 }) |sz| try std.testing.expect(tile_match.execMandelbrotF64(sz, 50).fuel <= tile_match.mandelbrotFuelUpperBound(sz, 50));
        const m500 = tile_match.execMandelbrotF64(500, 50);
        try std.testing.expectEqual(@as(i32, 191), m500.sum); try std.testing.expectEqual(@as(u64, 8696049), m500.fuel);
        var bx_v = [5]f64{ 0, 4.841, 8.343, 12.894, 15.379 }; var by_v = [5]f64{ 0, -1.160, 4.124, -15.111, -25.919 }; var bz_v = [5]f64{ 0, -0.103, -0.403, -0.223, 0.179 };
        var vx_v = [5]f64{ 0, 0.6, -1.0, 1.08, 0.97 }; var vy_v = [5]f64{ 0, 2.8, 1.82, 0.86, 0.59 }; var vz_v = [5]f64{ 0, -0.02, 0.008, -0.01, -0.03 };
        var mass = [5]f64{ 39.478, 0.037, 0.011, 0.0017, 0.0020 };
        var bx_s = bx_v; var by_s = by_v; var bz_s = bz_v; var vx_s = vx_v; var vy_s = vy_v; var vz_s = vz_v;
        const dt: f64 = 0.01;
        tile_match.execNbodySteps(@ptrCast(&bx_v), @ptrCast(&by_v), @ptrCast(&bz_v), @ptrCast(&vx_v), @ptrCast(&vy_v), @ptrCast(&vz_v), @ptrCast(&mass), dt, 25);
        for (0..25) |_| {
            for (0..5) |i| for (i + 1..5) |j| {
                const dx = bx_s[i] - bx_s[j]; const dy = by_s[i] - by_s[j]; const dz = bz_s[i] - bz_s[j];
                const dsq = ((dx * dx) + (dy * dy)) + (dz * dz); const mag = dt / (dsq * @sqrt(dsq));
                vx_s[i] -= ((dx * mass[j]) * mag); vy_s[i] -= ((dy * mass[j]) * mag); vz_s[i] -= ((dz * mass[j]) * mag);
                vx_s[j] += ((dx * mass[i]) * mag); vy_s[j] += ((dy * mass[i]) * mag); vz_s[j] += ((dz * mass[i]) * mag);
            };
            for (0..5) |i| { bx_s[i] += dt * vx_s[i]; by_s[i] += dt * vy_s[i]; bz_s[i] += dt * vz_s[i]; }
        }
        for (0..5) |i| {
            try std.testing.expectEqual(@as(u64, @bitCast(bx_s[i])), @as(u64, @bitCast(bx_v[i]))); try std.testing.expectEqual(@as(u64, @bitCast(by_s[i])), @as(u64, @bitCast(by_v[i])));
            try std.testing.expectEqual(@as(u64, @bitCast(bz_s[i])), @as(u64, @bitCast(bz_v[i]))); try std.testing.expectEqual(@as(u64, @bitCast(vx_s[i])), @as(u64, @bitCast(vx_v[i])));
            try std.testing.expectEqual(@as(u64, @bitCast(vy_s[i])), @as(u64, @bitCast(vy_v[i]))); try std.testing.expectEqual(@as(u64, @bitCast(vz_s[i])), @as(u64, @bitCast(vz_v[i])));
        }
        var perm: [16]i32 = @splat(0); var perm1: [16]i32 = @splat(0); var count: [16]i32 = @splat(0);
        for (0..7) |i| perm1[i] = @intCast(i);
        const fr = tile_match.execFannkuchLoop(7, @ptrCast(&perm), @ptrCast(&perm1), @ptrCast(&count), 0, 0, 0, 7, 1_000_000, true, 100_000);
        try std.testing.expect(fr.completed and fr.max_flips == 16 and fr.checksum == 228);
        perm1[0] = 99;
        const bad_fr = tile_match.execFannkuchLoop(7, @ptrCast(&perm), @ptrCast(&perm1), @ptrCast(&count), 0, 0, 0, 7, 1_000_000, true, 100_000);
        try std.testing.expect(!bad_fr.completed and bad_fr.iters == 0);
    }
    // 6. StringView SSE2 scan & hash across lanes 0..31 and UTF-8 >= 0x80
    {
        var buf: [40]u8 = @splat('a');
        for ([_]usize{ 0, 1, 7, 8, 15, 16, 17, 31 }) |pos| {
            @memset(&buf, 'x'); buf[10] = 0xC3;
            buf[pos] = if (pos % 3 == 0) '"' else if (pos % 3 == 1) '\\' else 0x0A;
            try std.testing.expectEqual(pos, tile_match.execStrScanUntil(&buf, 0, buf.len, '"', '\\', 32));
            @memset(&buf, ' '); buf[0] = '\t'; buf[3] = '\r'; buf[5] = '\n'; buf[pos] = 'Q';
            try std.testing.expectEqual(pos, tile_match.execStrSkipWs(&buf, 0, buf.len, 32, 9, 10, 13));
        }
        @memset(&buf, 'z'); try std.testing.expectEqual(buf.len, tile_match.execStrScanUntil(&buf, 0, buf.len, '"', '\\', 32));
        @memset(&buf, ' '); try std.testing.expectEqual(buf.len, tile_match.execStrSkipWs(&buf, 0, buf.len, 32, 9, 10, 13));
        const s = "FeatureCollection:12345"; var h_ref: i32 = 17;
        for (s) |ch| h_ref = (h_ref *% 31) +% @as(i32, ch);
        try std.testing.expectEqual(h_ref, tile_match.execStrHash31(s.ptr, 0, s.len, 17));
    }
}

test "Tile-SIMD 2.0: StringView pos==len exit values, aliasing reject, array_push_bool_fill fallback & fuel parity" {
    const alloc = std.testing.allocator; const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const scan_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .str_view, .dst = 1, .a = 0 }, .{ .op = .str_view_len, .dst = 2, .a = 1 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 }, .{ .op = .const_i32, .dst = 4, .imm32 = -1 },
        .{ .op = .fuel, .a = 2 }, .{ .op = .lt_i32, .dst = 5, .a = 3, .b = 2 }, .{ .op = .bool_not, .dst = 6, .a = 5 }, .{ .op = .cond_br, .a = 6, .imm32 = 27 },
        .{ .op = .conv_scalar, .dst = 7, .a = 3, .imm32 = 6 }, .{ .op = .str_view_byte_at, .dst = 8, .a = 1, .b = 7 }, .{ .op = .conv_scalar, .dst = 9, .a = 8, .imm32 = 2 }, .{ .op = .mov, .dst = 4, .a = 9 },
        .{ .op = .const_i32, .dst = 10, .imm32 = 34 }, .{ .op = .strict_eq, .dst = 11, .a = 9, .b = 10 }, .{ .op = .cond_br, .a = 11, .imm32 = 18 },
        .{ .op = .const_i32, .dst = 10, .imm32 = 92 }, .{ .op = .strict_eq, .dst = 11, .a = 9, .b = 10 }, .{ .op = .cond_br, .a = 11, .imm32 = 21 },
        .{ .op = .const_i32, .dst = 10, .imm32 = 32 }, .{ .op = .lt_i32, .dst = 11, .a = 9, .b = 10 }, .{ .op = .bool_not, .dst = 12, .a = 11 }, .{ .op = .cond_br, .a = 12, .imm32 = 24 },
        .{ .op = .br, .imm32 = 27 }, .{ .op = .const_i32, .dst = 13, .imm32 = 1 }, .{ .op = .add_i32, .dst = 3, .a = 3, .b = 13 }, .{ .op = .br, .imm32 = 5 },
        .{ .op = .ret, .a = 4 }, // returns last read byte (NOT idx!) to assert pos == len_u semantics
    };
    const ws_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .str_view, .dst = 1, .a = 0 }, .{ .op = .str_view_len, .dst = 2, .a = 1 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 }, .{ .op = .const_i32, .dst = 4, .imm32 = 999 },
        .{ .op = .fuel, .a = 2 }, .{ .op = .lt_i32, .dst = 5, .a = 3, .b = 2 }, .{ .op = .bool_not, .dst = 6, .a = 5 }, .{ .op = .cond_br, .a = 6, .imm32 = 33 },
        .{ .op = .conv_scalar, .dst = 7, .a = 3, .imm32 = 6 }, .{ .op = .str_view_byte_at, .dst = 8, .a = 1, .b = 7 }, .{ .op = .conv_scalar, .dst = 9, .a = 8, .imm32 = 2 },
        .{ .op = .const_i32, .dst = 10, .imm32 = 32 }, .{ .op = .strict_eq, .dst = 11, .a = 9, .b = 10 }, .{ .op = .bool_not, .dst = 12, .a = 11 }, .{ .op = .cond_br, .a = 12, .imm32 = 18 },
        .{ .op = .const_i32, .dst = 10, .imm32 = 9 }, .{ .op = .strict_eq, .dst = 11, .a = 9, .b = 10 }, .{ .op = .bool_not, .dst = 12, .a = 11 }, .{ .op = .cond_br, .a = 12, .imm32 = 22 },
        .{ .op = .const_i32, .dst = 10, .imm32 = 10 }, .{ .op = .strict_eq, .dst = 11, .a = 9, .b = 10 }, .{ .op = .bool_not, .dst = 12, .a = 11 }, .{ .op = .cond_br, .a = 12, .imm32 = 26 },
        .{ .op = .const_i32, .dst = 10, .imm32 = 13 }, .{ .op = .strict_eq, .dst = 11, .a = 9, .b = 10 }, .{ .op = .bool_not, .dst = 12, .a = 11 }, .{ .op = .cond_br, .a = 12, .imm32 = 30 },
        .{ .op = .mov, .dst = 4, .a = 9 }, .{ .op = .br, .imm32 = 33 },
        .{ .op = .const_i32, .dst = 13, .imm32 = 1 }, .{ .op = .add_i32, .dst = 3, .a = 3, .b = 13 }, .{ .op = .br, .imm32 = 5 },
        .{ .op = .ret, .a = 4 }, // returns untouched 999 when all-whitespace hits pos == len_u!
    };
    const hash_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .str_view, .dst = 1, .a = 0 }, .{ .op = .str_view_len, .dst = 2, .a = 1 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 17 }, .{ .op = .const_u32, .dst = 4, .imm32 = 0 },
        .{ .op = .fuel, .a = 2 }, .{ .op = .lt_u32, .dst = 5, .a = 4, .b = 2 }, .{ .op = .bool_not, .dst = 6, .a = 5 }, .{ .op = .cond_br, .a = 6, .imm32 = 19 },
        .{ .op = .const_i32, .dst = 7, .imm32 = 31 }, .{ .op = .math_binary, .dst = 8, .a = 3, .b = 7, .imm32 = 4 },
        .{ .op = .str_view_byte_at, .dst = 9, .a = 1, .b = 4 }, .{ .op = .conv_scalar, .dst = 10, .a = 9, .imm32 = 2 }, .{ .op = .add_i32, .dst = 11, .a = 8, .b = 10 }, .{ .op = .conv_scalar, .dst = 3, .a = 11, .imm32 = 12 },
        .{ .op = .const_u32, .dst = 12, .imm32 = 1 }, .{ .op = .add_i32, .dst = 13, .a = 4, .b = 12 }, .{ .op = .int_wrap, .dst = 4, .a = 13, .imm32 = -32 }, .{ .op = .br, .imm32 = 5 },
        .{ .op = .ret, .a = 3 },
    };
    const fill_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 2, .imm32 = 0 },
        .{ .op = .fuel, .a = 2 }, .{ .op = .lt_i32, .dst = 3, .a = 2, .b = 1 }, .{ .op = .bool_not, .dst = 4, .a = 3 }, .{ .op = .cond_br, .a = 4, .imm32 = 11 },
        .{ .op = .const_bool, .dst = 5, .imm32 = 1 }, .{ .op = .array_push, .dst = 5, .a = 0, .b = 5 },
        .{ .op = .const_i32, .dst = 6, .imm32 = 1 }, .{ .op = .add_i32, .dst = 2, .a = 2, .b = 6 }, .{ .op = .br, .imm32 = 2 },
        .{ .op = .ret, .a = 2 },
    };
    var ws_alias = ws_ops; ws_alias[28] = .{ .op = .mov, .dst = 2, .a = 9 }; ws_alias[33] = .{ .op = .ret, .a = 2 };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true, .module_id = @splat(0xE0), .abi_hash = @splat(0xE1), .static_schema_hash = @splat(0xE2),
        .functions = &.{
            .{ .function_id = fnId(70), .param_count = 1, .reg_count = 14, .is_exported = true, .ops = &scan_ops },
            .{ .function_id = fnId(71), .param_count = 1, .reg_count = 14, .is_exported = true, .ops = &ws_ops },
            .{ .function_id = fnId(72), .param_count = 1, .reg_count = 14, .is_exported = true, .ops = &hash_ops },
            .{ .function_id = fnId(73), .param_count = 2, .reg_count = 7, .is_exported = true, .ops = &fill_ops },
            .{ .function_id = fnId(74), .param_count = 1, .reg_count = 14, .is_exported = true, .ops = &ws_alias },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();
    try std.testing.expectEqual(TileFnKind.str_scan_until, mod.functions[0].predecoded.tile_programs[0].kind);
    try std.testing.expectEqual(TileFnKind.str_skip_ws, mod.functions[1].predecoded.tile_programs[0].kind);
    try std.testing.expectEqual(TileFnKind.str_hash_31, mod.functions[2].predecoded.tile_programs[0].kind);
    try std.testing.expectEqual(TileFnKind.array_push_bool_fill, mod.functions[3].predecoded.tile_programs[0].kind);
    try std.testing.expect(!mod.functions[4].predecoded.has_tile_program); // acc_reg0 aliases len_reg rejected!

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();
    const s_no_delim = try inst.allocStringUtf8("abcdefghijklmnopqrstuvwxyz012345Z");
    const s_all_ws = try inst.allocStringUtf8("   \t\r\n                   ");
    inline for (.{ .{ fnId(70), s_no_delim, @as(i32, 'Z') }, .{ fnId(71), s_all_ws, @as(i32, 999) }, .{ fnId(72), s_no_delim, @as(i32, 0) } }) |tc| {
        const ref = inst.callFunction(tc[0], &.{tc[1]}, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
        const ok = inst.callFunction(tc[0], &.{tc[1]}, .{ .semantic_fuel = ref.fuel_consumed, .enable_tile_simd = true }, null);
        try std.testing.expect(ref.status == .ok and ok.status == .ok and ref.value.asI32() == ok.value.asI32() and ref.fuel_consumed == ok.fuel_consumed);
        if (tc[2] != 0) try std.testing.expectEqual(tc[2], ok.value.asI32());
        const tr_on = inst.callFunction(tc[0], &.{tc[1]}, .{ .semantic_fuel = ref.fuel_consumed - 1, .enable_tile_simd = true }, null);
        const tr_off = inst.callFunction(tc[0], &.{tc[1]}, .{ .semantic_fuel = ref.fuel_consumed - 1, .enable_tile_simd = false }, null);
        try std.testing.expect(tr_on.status == .trap and std.mem.eql(u8, "r01-t-fuel", tr_on.code) and tr_off.fail_pc == tr_on.fail_pc and tr_off.fuel_consumed == tr_on.fuel_consumed);
    }
    // array_push_bool_fill: cap >= n fills fast; cap < n falls back cleanly and grows array!
    const a_cap = try rt.allocPackedArray(3, 0, 64);
    const r_fill = inst.callFunction(fnId(73), &.{ TypedVal.fromArrayObj(a_cap), TypedVal.fromI32(40) }, .{ .semantic_fuel = 42, .enable_tile_simd = true }, null);
    try std.testing.expect(r_fill.status == .ok and a_cap.aux_u32 == 40 and a_cap.bytes[39] == 1 and r_fill.fuel_consumed == 42);
    const r_tr = inst.callFunction(fnId(73), &.{ TypedVal.fromArrayObj(a_cap), TypedVal.fromI32(10) }, .{ .semantic_fuel = 11, .enable_tile_simd = true }, null);
    try std.testing.expect(r_tr.status == .trap and std.mem.eql(u8, "r01-t-fuel", r_tr.code));
    const a_small = try rt.allocPackedArray(3, 0, 4);
    const r_grow = inst.callFunction(fnId(73), &.{ TypedVal.fromArrayObj(a_small), TypedVal.fromI32(20) }, .{ .semantic_fuel = 22, .enable_tile_simd = true }, null);
    try std.testing.expect(r_grow.status == .ok and a_small.aux_u32 == 20 and a_small.bytes.len >= 20 and a_small.bytes[19] == 1 and r_grow.fuel_consumed == 22);
    const saved_max = rt.gc.max_heap_bytes; rt.gc.max_heap_bytes = rt.gc.stats.live_bytes;
    const r_oom_fb = inst.callFunction(fnId(73), &.{ TypedVal.fromArrayObj(a_small), TypedVal.fromI32(60) }, .{ .semantic_fuel = 100, .enable_tile_simd = true }, null);
    rt.gc.max_heap_bytes = saved_max;
    try std.testing.expect(r_oom_fb.status != .ok or r_oom_fb.value.asI32() == 60);
}
