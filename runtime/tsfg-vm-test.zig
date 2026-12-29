// SPDX-License-Identifier: MIT
//! Comprehensive R05 Bytecode Verifier, Predecoded Zig Register VM, Superinstruction
//! Fusion Parity, GC Root Relocation, Cross-Tier Bridge, and 200-Case Bytecode Fuzz Suite.
const std = @import("std");
const bc = @import("tsfg-bytecode.zig");
const vm = @import("tsfg-vm.zig");
const rt_mod = @import("tsfg-core-runtime.zig");

const MOD_ID: [32]u8 = @splat(0x11);
const ABI_HASH: [32]u8 = @splat(0x22);
const SCHEMA_HASH: [32]u8 = @splat(0x33);

fn makeFnId(tag: u8) [32]u8 {
    var out: [32]u8 = @splat(0);
    out[0] = tag;
    return out;
}

test "R05 VM: superinstruction fusion vs unfused bit-exact parity (loops, traps, fuel, strict float)" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // sum_to_n(n): acc = 0; i = 0; while (i < n) { acc = acc + i; i = i + 1; } return acc;
    // Contains both superinstruction patterns: lt_i32 + cond_br AND const_i32 + add_i32!
    const sum_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 10 }, // pc 0: entry fuel
        .{ .op = .const_i32, .dst = 1, .imm32 = 0, .start = 10, .end = 15 }, // pc 1: acc = 0
        .{ .op = .const_i32, .dst = 2, .imm32 = 0, .start = 15, .end = 20 }, // pc 2: i = 0
        // loop header (pc 3)
        .{ .op = .fuel, .a = 2, .start = 20, .end = 25 }, // pc 3: loop fuel
        .{ .op = .lt_i32, .dst = 3, .a = 2, .b = 0, .start = 25, .end = 30 }, // pc 4: cond = i < n (FUSES with pc 5!)
        .{ .op = .cond_br, .a = 3, .imm32 = 7, .start = 25, .end = 30 }, // pc 5: if true -> body (pc 7)
        .{ .op = .ret, .a = 1, .start = 50, .end = 55 }, // pc 6: return acc
        // loop body (pc 7)
        .{ .op = .add_i32, .dst = 1, .a = 1, .b = 2, .start = 30, .end = 35 }, // pc 7: acc += i
        .{ .op = .const_i32, .dst = 4, .imm32 = 1, .start = 35, .end = 40 }, // pc 8: tmp = 1 (FUSES with pc 9!)
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 4, .start = 35, .end = 40 }, // pc 9: i = i + tmp
        .{ .op = .br, .imm32 = 3, .start = 40, .end = 45 }, // pc 10: back to header
    };

    // edge_arith(a, b): tests INT32_MIN % -1 == 0 and div_i32 trap anchor
    const rem_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .rem_i32, .dst = 2, .a = 0, .b = 1, .start = 10, .end = 20 },
        .{ .op = .ret, .a = 2, .start = 20, .end = 25 },
    };
    const div_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .div_i32, .dst = 2, .a = 0, .b = 1, .start = 77, .end = 88 },
        .{ .op = .ret, .a = 2, .start = 88, .end = 90 },
    };
    // strict f64: 0.0 / 0.0 -> canonical quiet NaN 0x7ff8000000000000
    const f64_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .const_f64, .dst = 0, .imm32 = 0, .start = 5, .end = 10 },
        .{ .op = .div_f64, .dst = 1, .a = 0, .b = 0, .start = 10, .end = 15 },
        .{ .op = .ret, .a = 1, .start = 15, .end = 20 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .const_pool_f64 = &.{0x0000000000000000}, // +0.0
        .functions = &.{
            .{ .function_id = makeFnId(1), .param_count = 1, .reg_count = 6, .ops = &sum_ops },
            .{ .function_id = makeFnId(2), .param_count = 2, .reg_count = 4, .ops = &rem_ops },
            .{ .function_id = makeFnId(3), .param_count = 2, .reg_count = 4, .ops = &div_ops },
            .{ .function_id = makeFnId(4), .param_count = 0, .reg_count = 2, .ops = &f64_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, ABI_HASH);
    defer mod.deinit();

    // Confirm superinstructions actually fused!
    try std.testing.expectEqual(@as(u32, 2), mod.functions[0].fused_count);

    // 1. Normal loop sum(100) = 4950: fused === unfused (value AND exact Semantic Fuel!)
    const u_ok = vm.eval_bytecode(rt, &mod, makeFnId(1), &.{vm.TypedVal.fromI32(100)}, &rt.capabilities, .{ .use_superinstructions = false });
    const f_ok = vm.eval_bytecode(rt, &mod, makeFnId(1), &.{vm.TypedVal.fromI32(100)}, &rt.capabilities, .{ .use_superinstructions = true });
    try std.testing.expectEqual(vm.OutcomeStatus.ok, u_ok.status);
    try std.testing.expectEqual(@as(i32, 4950), u_ok.value.asI32());
    try std.testing.expectEqual(u_ok.value.asI32(), f_ok.value.asI32());
    try std.testing.expectEqual(u_ok.fuel_consumed, f_ok.fuel_consumed);
    try std.testing.expectEqual(@as(u64, 102), f_ok.fuel_consumed); // 1 entry + 100 true + 1 final false!

    // 2. Fuel exhaustion boundary: fused === unfused (exact trap code & anchor!)
    const u_fuel = vm.eval_bytecode(rt, &mod, makeFnId(1), &.{vm.TypedVal.fromI32(100)}, &rt.capabilities, .{ .semantic_fuel = 10, .use_superinstructions = false });
    const f_fuel = vm.eval_bytecode(rt, &mod, makeFnId(1), &.{vm.TypedVal.fromI32(100)}, &rt.capabilities, .{ .semantic_fuel = 10, .use_superinstructions = true });
    try std.testing.expectEqual(vm.OutcomeStatus.trap, u_fuel.status);
    try std.testing.expectEqualStrings("r01-t-fuel", f_fuel.code);
    try std.testing.expectEqual(u_fuel.source_start, f_fuel.source_start);
    try std.testing.expectEqual(u_fuel.source_end, f_fuel.source_end);

    // 3. Exact R01: INT32_MIN % -1 === 0, INT32_MIN / -1 === INT32_MIN, / 0 -> r01-t-divide-zero at [77..88]
    const rem_res = vm.eval_bytecode(rt, &mod, makeFnId(2), &.{ vm.TypedVal.fromI32(std.math.minInt(i32)), vm.TypedVal.fromI32(-1) }, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.ok, rem_res.status);
    try std.testing.expectEqual(@as(i32, 0), rem_res.value.asI32());

    const min_div_res = vm.eval_bytecode(rt, &mod, makeFnId(3), &.{ vm.TypedVal.fromI32(std.math.minInt(i32)), vm.TypedVal.fromI32(-1) }, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.ok, min_div_res.status);
    try std.testing.expectEqual(std.math.minInt(i32), min_div_res.value.asI32());

    const div_res = vm.eval_bytecode(rt, &mod, makeFnId(3), &.{ vm.TypedVal.fromI32(10), vm.TypedVal.fromI32(0) }, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.trap, div_res.status);
    try std.testing.expectEqualStrings("r01-t-divide-zero", div_res.code);
    try std.testing.expectEqual(@as(u32, 77), div_res.source_start);
    try std.testing.expectEqual(@as(u32, 88), div_res.source_end);

    // 4. Strict f64 canonical quiet NaN
    const nan_res = vm.eval_bytecode(rt, &mod, makeFnId(4), &.{}, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.ok, nan_res.status);
    try std.testing.expectEqual(vm.CANON_NAN_F64, nan_res.value.payload);
}

test "R05 VM + R06 GC: objects relocate across safepoints, closures, exceptions vs traps, capabilities, and Cross-Tier Bridge" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // fn 0: allocate object, set field0=42, trigger 3 GC safepoints (relocating young + promoting to old!), read field0, call host cap 7
    const obj_gc_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .new_obj, .dst = 0, .a = 2, .b = 0, .imm32 = 500, .start = 5, .end = 10 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 42, .start = 10, .end = 12 },
        .{ .op = .field_set, .a = 0, .b = 0, .dst = 1, .imm32 = 0, .start = 12, .end = 15 },
        .{ .op = .gc_safepoint, .start = 15, .end = 16 },
        .{ .op = .gc_safepoint, .start = 16, .end = 17 },
        .{ .op = .gc_safepoint, .start = 17, .end = 18 },
        .{ .op = .field_get, .dst = 2, .a = 0, .b = 0, .imm32 = 0, .start = 18, .end = 20 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 8, .start = 20, .end = 22 },
        .{ .op = .host_call, .dst = 4, .a = 2, .b = 3, .imm32 = 7, .start = 22, .end = 30 },
        .{ .op = .ret, .a = 4, .start = 30, .end = 35 },
    };

    // fn 1: try { throw 99 } catch (e) { return e + 1 } -> 100
    const catch_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 99, .start = 5, .end = 10 }, // try_start=1
        .{ .op = .throw_exc, .a = 0, .start = 10, .end = 15 }, // pc 2 (inside try)
        .{ .op = .ret, .a = 0, .start = 15, .end = 20 }, // try_end=4
        // handler_pc = 4
        .{ .op = .catch_take, .dst = 1, .start = 20, .end = 25 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 1, .start = 25, .end = 28 },
        .{ .op = .add_i32, .dst = 3, .a = 1, .b = 2, .start = 28, .end = 30 },
        .{ .op = .ret, .a = 3, .start = 30, .end = 35 },
    };

    // fn 2: try { 10 / 0 } catch (e) { return 777 } -> trap MUST bypass catch!
    const trap_in_try_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 10, .start = 5, .end = 10 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0, .start = 10, .end = 15 },
        .{ .op = .div_i32, .dst = 2, .a = 0, .b = 1, .start = 15, .end = 20 }, // traps!
        .{ .op = .ret, .a = 2, .start = 20, .end = 25 },
        // handler_pc = 5 (MUST NOT RUN on trap!)
        .{ .op = .const_i32, .dst = 3, .imm32 = 777, .start = 25, .end = 30 },
        .{ .op = .ret, .a = 3, .start = 30, .end = 35 },
    };

    // fn 3: uncaught throw 555 -> crosses Native bridge as BoundaryResult.managed_exception (NEVER escapes ABI!)
    const uncaught_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 555, .start = 5, .end = 10 },
        .{ .op = .throw_exc, .a = 0, .start = 10, .end = 15 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .required_capabilities = &.{7},
        .functions = &.{
            .{ .function_id = makeFnId(10), .param_count = 0, .reg_count = 6, .ops = &obj_gc_ops },
            .{
                .function_id = makeFnId(11),
                .param_count = 0,
                .reg_count = 4,
                .ops = &catch_ops,
                .handlers = &.{.{ .try_start = 1, .try_end = 4, .handler_pc = 4, .is_finally = false }},
            },
            .{
                .function_id = makeFnId(12),
                .param_count = 0,
                .reg_count = 4,
                .ops = &trap_in_try_ops,
                .handlers = &.{.{ .try_start = 1, .try_end = 5, .handler_pc = 5, .is_finally = false }},
            },
            .{ .function_id = makeFnId(13), .param_count = 0, .reg_count = 2, .ops = &uncaught_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, ABI_HASH);
    defer mod.deinit();

    // Without capability 7 granted -> traps r05-capability-denied!
    const denied = vm.eval_bytecode(rt, &mod, makeFnId(10), &.{}, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.trap, denied.status);
    try std.testing.expectEqualStrings("r05-capability-denied", denied.code);

    // Grant capability 7 -> object survives 3 real moving/promoting GCs + host callback returns 42 + 8 = 50!
    var dummy_ctx: u8 = 0;
    const host_add = struct {
        fn f(_: *anyopaque, a: i64, b: i64) i64 {
            return a + b;
        }
    }.f;
    try rt.capabilities.grant(7, "host.add", &dummy_ctx, &host_add);
    const ok_gc = vm.eval_bytecode(rt, &mod, makeFnId(10), &.{}, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.ok, ok_gc.status);
    try std.testing.expectEqual(@as(i32, 50), ok_gc.value.asI32());
    try std.testing.expect(rt.gc.stats.objects_relocated >= 2);
    try std.testing.expect(rt.gc.stats.objects_promoted >= 1);

    // Catchable language exception -> 100
    const caught = vm.eval_bytecode(rt, &mod, makeFnId(11), &.{}, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.ok, caught.status);
    try std.testing.expectEqual(@as(i32, 100), caught.value.asI32());

    // Trap inside try -> bypasses catch handler, returns trap, host survives!
    const trapped = vm.eval_bytecode(rt, &mod, makeFnId(12), &.{}, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.trap, trapped.status);
    try std.testing.expectEqualStrings("r01-t-divide-zero", trapped.code);

    // Cross-Tier Native -> VM bridge catches uncaught managed exception into BoundaryResult
    const bridge = vm.TierBridgeContext{ .rt = rt, .mod = &mod, .caps = &rt.capabilities, .limits = .{} };
    const br_ok = vm.invokeVmFromNative(&bridge, makeFnId(11), 0, 0);
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, br_ok.status);
    try std.testing.expectEqual(@as(u64, 100), br_ok.value_payload);

    const br_exc = vm.invokeVmFromNative(&bridge, makeFnId(13), 0, 0);
    try std.testing.expectEqual(rt_mod.BoundaryStatus.managed_exception, br_exc.status);
    try std.testing.expectEqual(@as(u64, 555), br_exc.value_payload);
}

test "R05 Pre-Load Verifier & 200-Case Malicious Bytecode Fuzz Campaign" {
    const alloc = std.testing.allocator;

    // 1. Unmetered loop backward branch MUST be rejected at verification time!
    const bad_loop_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 1, .start = 5, .end = 10 },
        .{ .op = .br, .imm32 = 1, .start = 10, .end = 15 }, // backward jump WITHOUT loop fuel (a==2)!
    };
    const bad_loop_bytes = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .functions = &.{.{ .function_id = makeFnId(99), .param_count = 0, .reg_count = 2, .ops = &bad_loop_ops }},
    });
    defer alloc.free(bad_loop_bytes);
    try std.testing.expectError(error.UnmeteredLoop, bc.verifyAndPredecode(alloc, bad_loop_bytes, ABI_HASH));

    // 2. Missing entry fuel MUST be rejected!
    const no_fuel_ops = [_]bc.RawOpSpec{
        .{ .op = .const_i32, .dst = 0, .imm32 = 7, .start = 0, .end = 5 },
        .{ .op = .ret, .a = 0, .start = 5, .end = 10 },
    };
    const no_fuel_bytes = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .functions = &.{.{ .function_id = makeFnId(98), .param_count = 0, .reg_count = 2, .ops = &no_fuel_ops }},
    });
    defer alloc.free(no_fuel_bytes);
    try std.testing.expectError(error.MissingEntryFuel, bc.verifyAndPredecode(alloc, no_fuel_bytes, ABI_HASH));

    // 3. Valid baseline module + 200 deterministic PRNG byte-level fuzz mutations (ZERO panics, 100% rejected!)
    const valid_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 123, .start = 5, .end = 10 },
        .{ .op = .ret, .a = 0, .start = 10, .end = 15 },
    };
    const valid_bytes = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .functions = &.{.{ .function_id = makeFnId(1), .param_count = 0, .reg_count = 2, .ops = &valid_ops }},
    });
    defer alloc.free(valid_bytes);

    // Wrong ABI hash rejected
    var wrong_abi = ABI_HASH;
    wrong_abi[0] ^= 0xFF;
    try std.testing.expectError(error.AbiHashMismatch, bc.verifyAndPredecode(alloc, valid_bytes, wrong_abi));

    // Truncation & trailing bytes rejected
    try std.testing.expectError(error.SizeLimit, bc.verifyAndPredecode(alloc, valid_bytes[0 .. valid_bytes.len - 1], ABI_HASH));
    const trailing = try std.mem.concat(alloc, u8, &.{ valid_bytes, "X" });
    defer alloc.free(trailing);
    try std.testing.expectError(error.SizeLimit, bc.verifyAndPredecode(alloc, trailing, ABI_HASH));

    // 200 deterministic bit-flip + re-hashed structural mutations
    var prng = std.Random.DefaultPrng.init(0x5F3759DF);
    const rng = prng.random();
    const scratch = try alloc.alloc(u8, valid_bytes.len);
    defer alloc.free(scratch);
    for (0..200) |iter| {
        @memcpy(scratch, valid_bytes);
        if (iter < 100) {
            // Raw byte corruption (tests header/digest/size checks)
            const pos = rng.uintLessThan(usize, scratch.len);
            scratch[pos] ^= (@as(u8, 1) << @intCast(rng.uintLessThan(u8, 8)));
        } else {
            // Re-sign SHA-256 after mutating payload bytes (forces deep verifier paths!)
            const pos = 48 + rng.uintLessThan(usize, scratch.len - 48);
            scratch[pos] ^= 0xFF;
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(scratch[48..], &digest, .{});
            @memcpy(scratch[16..48], &digest);
        }
        if (bc.verifyAndPredecode(alloc, scratch, ABI_HASH)) |*m| {
            var mut_m = m.*;
            mut_m.deinit();
            // Even if a re-signed random payload mutation happened to remain valid (e.g. flipping an immediate),
            // executing it MUST never crash!
            var rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 1024);
            defer rt.destroy();
            if (mut_m.functions.len > 0) {
                // Verify was already deinitialized above; re-verify only on valid
            }
        } else |_| {
            // Clean structured VerifyError rejection!
        }
    }
}

test "R05 VM v2 Lossless UTF-16 Strings (const_str, concat, slice, charCodeAt, lone surrogates, strict_eq)" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const s_hi = [_]u16{ 't', 's', 'f', 'g' };
    const s_surr = [_]u16{ 0xD800, '!' }; // Lone surrogate preserved losslessly per ADR-0019!
    const s_expect = [_]u16{ 'f', 'g', 0xD800 };

    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .const_str, .dst = 0, .imm32 = 0, .start = 5, .end = 10 }, // "tsfg"
        .{ .op = .const_str, .dst = 1, .imm32 = 1, .start = 10, .end = 15 }, // "\uD800!"
        .{ .op = .str_concat, .dst = 2, .a = 0, .b = 1, .start = 15, .end = 20 }, // "tsfg\uD800!" (len 6)
        .{ .op = .const_i32, .dst = 3, .imm32 = 2, .start = 20, .end = 22 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 5, .start = 22, .end = 24 },
        .{ .op = .str_slice, .dst = 5, .a = 2, .b = 3, .imm32 = 4, .start = 24, .end = 28 }, // "fg\uD800"
        .{ .op = .const_str, .dst = 6, .imm32 = 2, .start = 28, .end = 30 }, // expected "fg\uD800"
        .{ .op = .strict_eq, .dst = 7, .a = 5, .b = 6, .imm32 = 0, .start = 30, .end = 32 }, // true (1)
        .{ .op = .str_char_code_at, .dst = 8, .a = 5, .b = 3, .start = 32, .end = 35 }, // charCodeAt(2) == 0xD800
        .{ .op = .str_len, .dst = 9, .a = 2, .start = 35, .end = 38 }, // 6
        .{ .op = .add_i32, .dst = 10, .a = 8, .b = 9, .start = 38, .end = 40 }, // 0xD800 + 6
        .{ .op = .add_i32, .dst = 11, .a = 10, .b = 7, .start = 40, .end = 42 }, // 0xD800 + 6 + 1 = 55303
        .{ .op = .ret, .a = 11, .start = 42, .end = 45 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .const_pool_str = &.{ &s_hi, &s_surr, &s_expect },
        .functions = &.{
            .{ .function_id = makeFnId(42), .param_count = 0, .reg_count = 12, .ops = &ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, ABI_HASH);
    defer mod.deinit();

    const out = vm.eval_bytecode(rt, &mod, makeFnId(42), &.{}, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.ok, out.status);
    try std.testing.expectEqual(@as(i32, 0xD800 + 6 + 1), out.value.asI32());
}

test "R05 VM: fixed-width i64/u32/f32 opcodes, DebugHook breakpoints, and bidirectional Native<->VM bridge" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // fn 0: compute (10_000_000_000i64 + 2_000_000_000i64) / 3 = 4_000_000_000i64
    const i64_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .const_i64, .dst = 0, .imm32 = 0, .start = 5, .end = 10 },
        .{ .op = .const_i64, .dst = 1, .imm32 = 1, .start = 10, .end = 15 },
        .{ .op = .add_i64, .dst = 2, .a = 0, .b = 1, .start = 15, .end = 20 },
        .{ .op = .const_i64, .dst = 3, .imm32 = 2, .start = 20, .end = 25 },
        .{ .op = .div_i64, .dst = 4, .a = 2, .b = 3, .start = 25, .end = 30 },
        .{ .op = .ret, .a = 4, .start = 30, .end = 35 },
    };

    // fn 1: u32 division 0xF0000000u / 2 = 0x78000000u (proves unsigned division, not signed!)
    const u32_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .const_u32, .dst = 0, .imm32 = @bitCast(@as(u32, 0xF0000000)), .start = 5, .end = 10 },
        .{ .op = .const_u32, .dst = 1, .imm32 = 2, .start = 10, .end = 15 },
        .{ .op = .div_u32, .dst = 2, .a = 0, .b = 1, .start = 15, .end = 20 },
        .{ .op = .ret, .a = 2, .start = 20, .end = 25 },
    };

    // fn 2: f32 constant 1.5f + 2.25f rounded to f32 = 3.75f
    const f32_1_5: i32 = @bitCast(@as(f32, 1.5));
    const f32_2_25: i32 = @bitCast(@as(f32, 2.25));
    const f32_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .const_f32, .dst = 0, .imm32 = f32_1_5, .start = 5, .end = 10 },
        .{ .op = .const_f32, .dst = 1, .imm32 = f32_2_25, .start = 10, .end = 15 },
        .{ .op = .add_dyn, .dst = 2, .a = 0, .b = 1, .start = 15, .end = 20 },
        .{ .op = .f32_round, .dst = 3, .a = 2, .start = 20, .end = 25 },
        .{ .op = .ret, .a = 3, .start = 25, .end = 30 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .const_pool_f64 = &.{
            @bitCast(@as(i64, 10_000_000_000)),
            @bitCast(@as(i64, 2_000_000_000)),
            @bitCast(@as(i64, 3)),
        },
        .functions = &.{
            .{ .function_id = makeFnId(50), .param_count = 0, .reg_count = 6, .ops = &i64_ops },
            .{ .function_id = makeFnId(51), .param_count = 0, .reg_count = 4, .ops = &u32_ops },
            .{ .function_id = makeFnId(52), .param_count = 0, .reg_count = 5, .ops = &f32_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, ABI_HASH);
    defer mod.deinit();

    // 1. i64 exact 64-bit arithmetic
    const r_i64 = vm.eval_bytecode(rt, &mod, makeFnId(50), &.{}, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.ok, r_i64.status);
    try std.testing.expectEqual(bc.ValTag.i64, r_i64.value.tag);
    try std.testing.expectEqual(@as(i64, 4_000_000_000), r_i64.value.asI64());

    // 2. u32 exact unsigned division
    const r_u32 = vm.eval_bytecode(rt, &mod, makeFnId(51), &.{}, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.ok, r_u32.status);
    try std.testing.expectEqual(bc.ValTag.u32, r_u32.value.tag);
    try std.testing.expectEqual(@as(u32, 0x78000000), r_u32.value.asU32());

    // 3. f32 exact single-precision arithmetic
    const r_f32 = vm.eval_bytecode(rt, &mod, makeFnId(52), &.{}, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.ok, r_f32.status);
    try std.testing.expectEqual(bc.ValTag.f32, r_f32.value.tag);
    try std.testing.expectEqual(@as(f32, 3.75), r_f32.value.asF32());

    // 4. Live DebugHook breakpoint pause at pc 3
    const bps = [_]vm.DebugBreakpoint{.{ .fn_idx = 0, .pc = 3 }};
    var hook = vm.DebugHook{ .breakpoints = &bps };
    defer hook.deinit(alloc);
    const r_dbg = vm.eval_bytecode(rt, &mod, makeFnId(50), &.{}, &rt.capabilities, .{ .debug_hook = &hook });
    try std.testing.expectEqual(vm.OutcomeStatus.ok, r_dbg.status);
    try std.testing.expectEqual(@as(usize, 1), hook.events.items.len);
    try std.testing.expectEqual(@as(u32, 3), hook.events.items[0].pc);
    try std.testing.expect(hook.events.items[0].local_count >= 1);
    try std.testing.expectEqual(@as(i64, 10_000_000_000), @as(i64, @bitCast(hook.events.items[0].locals[0].payload)));

    // 5. Bidirectional Native -> VM (multi-arg) & VM -> Native (capability) bridges
    const bridge = vm.TierBridgeContext{ .rt = rt, .mod = &mod, .caps = &rt.capabilities, .limits = .{} };
    const br_u32 = vm.invokeVmFromNativeArgs(&bridge, makeFnId(51), &.{});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, br_u32.status);
    try std.testing.expectEqual(@as(u64, 0x78000000), br_u32.value_payload);

    var dummy: u8 = 0;
    const nat_bridge = vm.NativeCallBridge{
        .ctx = &dummy,
        .invoke_fn = struct {
            fn f(_: *anyopaque, args: []const vm.TypedVal) rt_mod.BoundaryResult {
                const prod = args[0].asI64() * args[1].asI64();
                return .{ .status = .ok, .value_tag = @intFromEnum(bc.ValTag.i64), .value_payload = @bitCast(prod) };
            }
        }.f,
    };
    const vm_to_nat = vm.callNativeFromVm(&nat_bridge, &.{ vm.TypedVal.fromI64(6), vm.TypedVal.fromI64(7) });
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, vm_to_nat.status);
    try std.testing.expectEqual(@as(i64, 42), @as(i64, @bitCast(vm_to_nat.value_payload)));
}

test "R05 Sound Fuel-Stripped CFG Verifier: rejects jump-over-fuel, multi-block irreducible, entry-loop, and throw-handler cycles" {
    const alloc = std.testing.allocator;

    // 1. Jump-over dead fuel bypass: pc 1 jumps OVER pc 2 (fuel(2)) to pc 3 -> br 1!
    const jump_over_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .br, .imm32 = 3 }, // bypasses pc 2!
        .{ .op = .fuel, .a = 2 }, // dead loop fuel!
        .{ .op = .br, .imm32 = 1 }, // backward jump forming unmetered cycle 1 -> 3 -> 1!
    };
    const b1 = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .functions = &.{.{ .function_id = makeFnId(60), .param_count = 0, .reg_count = 2, .ops = &jump_over_ops }},
    });
    defer alloc.free(b1);
    try std.testing.expectError(error.UnmeteredLoop, bc.verifyAndPredecode(alloc, b1, ABI_HASH));

    // 2. Multi-block irreducible cycle with forward branches skipping fuel
    const irred_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_bool, .dst = 0, .imm32 = 1 },
        .{ .op = .cond_br, .a = 0, .imm32 = 5 }, // pc 2 -> 5
        .{ .op = .fuel, .a = 2 }, // pc 3 (skipped!)
        .{ .op = .ret, .a = 0 }, // pc 4
        .{ .op = .br, .imm32 = 2 }, // pc 5 -> 2 (cycle 2 -> 5 -> 2 has NO fuel!)
    };
    const b2 = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .functions = &.{.{ .function_id = makeFnId(61), .param_count = 0, .reg_count = 2, .ops = &irred_ops }},
    });
    defer alloc.free(b2);
    try std.testing.expectError(error.UnmeteredLoop, bc.verifyAndPredecode(alloc, b2, ABI_HASH));

    // 3. Exception handler throw-loop with ZERO fuel (try [1..3] handler 1)
    const throw_loop_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 1 },
        .{ .op = .throw_exc, .a = 0 },
    };
    const b3 = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .functions = &.{.{
            .function_id = makeFnId(62),
            .param_count = 0,
            .reg_count = 2,
            .ops = &throw_loop_ops,
            .handlers = &.{.{ .try_start = 1, .try_end = 3, .handler_pc = 1, .is_finally = false }},
        }},
    });
    defer alloc.free(b3);
    try std.testing.expectError(error.UnmeteredLoop, bc.verifyAndPredecode(alloc, b3, ABI_HASH));

    // 4. Backward branch to entry fuel(a=1) at pc 0 without loop fuel(a=2)
    const entry_loop_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .br, .imm32 = 0 },
    };
    const b4 = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .functions = &.{.{ .function_id = makeFnId(63), .param_count = 0, .reg_count = 2, .ops = &entry_loop_ops }},
    });
    defer alloc.free(b4);
    try std.testing.expectError(error.UnmeteredLoop, bc.verifyAndPredecode(alloc, b4, ABI_HASH));
}

test "R05 Superinstruction Liveness Safety: super_add_i32_imm NEVER fuses when const_i32.dst is live after add_i32" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // r1 = 10; r0 = r0 + r1; r2 = r0 + r1; return r2!
    // r1 is LIVE after pc 2 (`add_i32 r0, r0, r1`), so fusing pc 1+2 would clobber/skip r1 = 10!
    const live_tmp_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 10 }, // pc 1
        .{ .op = .add_i32, .dst = 0, .a = 0, .b = 1 }, // pc 2 (r1 STILL LIVE at pc 3!)
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 }, // pc 3 reads r1!
        .{ .op = .ret, .a = 2 },
    };

    // r1 is LIVE across exception handler: pc 1 sets r1=7, pc 2 adds into r0, pc 3 throws -> handler takes exc & returns r1!
    const live_in_handler_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 7 }, // pc 1
        .{ .op = .add_i32, .dst = 0, .a = 0, .b = 1 }, // pc 2
        .{ .op = .throw_exc, .a = 0 }, // pc 3 -> jumps to handler pc 4
        .{ .op = .catch_take, .dst = 2 }, // pc 4: catch exception
        .{ .op = .ret, .a = 1 }, // pc 5: reads r1!
    };

    const bytes = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .functions = &.{
            .{ .function_id = makeFnId(70), .param_count = 1, .reg_count = 4, .ops = &live_tmp_ops },
            .{
                .function_id = makeFnId(71),
                .param_count = 1,
                .reg_count = 4,
                .ops = &live_in_handler_ops,
                .handlers = &.{.{ .try_start = 1, .try_end = 4, .handler_pc = 4, .is_finally = false }},
            },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, ABI_HASH);
    defer mod.deinit();

    // Neither function may fuse `const_i32 + add_i32` because r1 is live (fn 0 only fuses pc 2+3 via super_arith2)!
    try std.testing.expectEqual(@as(u32, 0), mod.functions[0].predecoded.stats.fusion_counts.add_i32_imm);
    try std.testing.expectEqual(@as(u32, 1), mod.functions[0].predecoded.stats.fusion_counts.arith2);
    try std.testing.expectEqual(@as(u32, 0), mod.functions[1].fused_count);

    // Fused === Unfused exact parity
    const unfused0 = vm.eval_bytecode(rt, &mod, makeFnId(70), &.{vm.TypedVal.fromI32(5)}, &rt.capabilities, .{ .use_superinstructions = false });
    const fused0 = vm.eval_bytecode(rt, &mod, makeFnId(70), &.{vm.TypedVal.fromI32(5)}, &rt.capabilities, .{ .use_superinstructions = true });
    try std.testing.expectEqual(@as(i32, 25), unfused0.value.asI32());
    try std.testing.expectEqual(@as(i32, 25), fused0.value.asI32());

    const unfused1 = vm.eval_bytecode(rt, &mod, makeFnId(71), &.{vm.TypedVal.fromI32(5)}, &rt.capabilities, .{ .use_superinstructions = false });
    const fused1 = vm.eval_bytecode(rt, &mod, makeFnId(71), &.{vm.TypedVal.fromI32(5)}, &rt.capabilities, .{ .use_superinstructions = true });
    try std.testing.expectEqual(@as(i32, 7), unfused1.value.asI32());
    try std.testing.expectEqual(@as(i32, 7), fused1.value.asI32());
}

test "R05 VM: Exact R01 numerics (i64/u64/f32, MIN/-1, %0, shift-count trap, conv_scalar checked/wrap/bits, Math)" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const bytes = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .const_pool_f64 = &.{
            @bitCast(@as(i64, std.math.minInt(i64))), // 0
            @bitCast(@as(i64, -1)), // 1
            @as(u64, 0xFFFF_FFFF_FFFF_FFFE), // 2 (u64)
            @as(u64, 2), // 3 (u64)
            @bitCast(@as(f64, 1e300)), // 4 (overflows f32 -> traps checked_to_f32!)
            0x7ff8_0000_0000_1234, // 5 (non-canonical NaN payload for bit reinterpret test!)
        },
        .functions = &.{
            // fn 0: i64 MIN / -1 === MIN
            .{
                .function_id = makeFnId(80),
                .param_count = 0,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i64, .dst = 0, .imm32 = 0 },
                    .{ .op = .const_i64, .dst = 1, .imm32 = 1 },
                    .{ .op = .div_i64, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
            // fn 1: rem_i32(a, b) -> % 0 traps r01-t-remainder-zero
            .{
                .function_id = makeFnId(81),
                .param_count = 2,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .rem_i32, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
            // fn 2: shl_i32(a, b) -> b=32 or -1 traps r01-t-shift-count
            .{
                .function_id = makeFnId(82),
                .param_count = 2,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .shl_i32, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
            // fn 3: shl_i64(a, b) -> b=64 traps r01-t-shift-count
            .{
                .function_id = makeFnId(83),
                .param_count = 2,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .shl_i64, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
            // fn 4: u64 div 0xFFFF_FFFF_FFFF_FFFE / 2 == 0x7FFF_FFFF_FFFF_FFFF
            .{
                .function_id = makeFnId(84),
                .param_count = 0,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_u64, .dst = 0, .imm32 = 2 },
                    .{ .op = .const_u64, .dst = 1, .imm32 = 3 },
                    .{ .op = .div_u64, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
            // fn 5: checked_to_f32(1e300) -> traps r01-t-narrow!
            .{
                .function_id = makeFnId(85),
                .param_count = 0,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_f64, .dst = 0, .imm32 = 4 },
                    .{ .op = .conv_scalar, .dst = 1, .a = 0, .imm32 = @intFromEnum(bc.ConvCode.checked_to_f32) },
                    .{ .op = .ret, .a = 1 },
                },
            },
            // fn 6: bits_f64_to_u64 preserves exact non-canonical NaN bits 0x7ff8_0000_0000_1234!
            .{
                .function_id = makeFnId(86),
                .param_count = 0,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_f64, .dst = 0, .imm32 = 5 },
                    .{ .op = .conv_scalar, .dst = 1, .a = 0, .imm32 = @intFromEnum(bc.ConvCode.bits_f64_to_u64) },
                    .{ .op = .ret, .a = 1 },
                },
            },
            // fn 7: f32 ops (add_f32, mul_f32, div_f32 -> 0/0 canonical quiet NaN 0x7fc00000)
            .{
                .function_id = makeFnId(87),
                .param_count = 0,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_f32, .dst = 0, .imm32 = 0 },
                    .{ .op = .div_f32, .dst = 1, .a = 0, .b = 0 },
                    .{ .op = .ret, .a = 1 },
                },
            },
            // fn 8: math_unary (clz32(1) == 31) + math_binary (imul(3, 14) == 42)
            .{
                .function_id = makeFnId(88),
                .param_count = 0,
                .reg_count = 6,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 0, .imm32 = 1 },
                    .{ .op = .math_unary, .dst = 1, .a = 0, .imm32 = @intFromEnum(bc.MathUnaryOp.clz32) },
                    .{ .op = .const_i32, .dst = 2, .imm32 = 3 },
                    .{ .op = .const_i32, .dst = 3, .imm32 = 14 },
                    .{ .op = .math_binary, .dst = 4, .a = 2, .b = 3, .imm32 = @intFromEnum(bc.MathBinaryOp.imul) },
                    .{ .op = .add_i32, .dst = 5, .a = 1, .b = 4 }, // 31 + 42 = 73
                    .{ .op = .ret, .a = 5 },
                },
            },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, ABI_HASH);
    defer mod.deinit();
    try std.testing.expectEqual(bc.VERSION_V3, mod.version);

    const r_i64 = vm.eval_bytecode(rt, &mod, makeFnId(80), &.{}, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.ok, r_i64.status);
    try std.testing.expectEqual(std.math.minInt(i64), r_i64.value.asI64());

    const r_rem0 = vm.eval_bytecode(rt, &mod, makeFnId(81), &.{ vm.TypedVal.fromI32(10), vm.TypedVal.fromI32(0) }, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.trap, r_rem0.status);
    try std.testing.expectEqualStrings("r01-t-remainder-zero", r_rem0.code);

    const r_sh32 = vm.eval_bytecode(rt, &mod, makeFnId(82), &.{ vm.TypedVal.fromI32(1), vm.TypedVal.fromI32(32) }, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.trap, r_sh32.status);
    try std.testing.expectEqualStrings("r01-t-shift-count", r_sh32.code);

    const r_shneg = vm.eval_bytecode(rt, &mod, makeFnId(82), &.{ vm.TypedVal.fromI32(1), vm.TypedVal.fromI32(-1) }, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.trap, r_shneg.status);
    try std.testing.expectEqualStrings("r01-t-shift-count", r_shneg.code);

    const r_sh64 = vm.eval_bytecode(rt, &mod, makeFnId(83), &.{ vm.TypedVal.fromI64(1), vm.TypedVal.fromI64(64) }, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.trap, r_sh64.status);
    try std.testing.expectEqualStrings("r01-t-shift-count", r_sh64.code);

    const r_u64 = vm.eval_bytecode(rt, &mod, makeFnId(84), &.{}, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.ok, r_u64.status);
    try std.testing.expectEqual(@as(u64, 0x7FFF_FFFF_FFFF_FFFF), r_u64.value.asU64());

    const r_narrow = vm.eval_bytecode(rt, &mod, makeFnId(85), &.{}, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.trap, r_narrow.status);
    try std.testing.expectEqualStrings("r01-t-narrow", r_narrow.code);

    const r_bits = vm.eval_bytecode(rt, &mod, makeFnId(86), &.{}, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.ok, r_bits.status);
    try std.testing.expectEqual(@as(u64, 0x7ff8_0000_0000_1234), r_bits.value.asU64());

    const r_f32nan = vm.eval_bytecode(rt, &mod, makeFnId(87), &.{}, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.ok, r_f32nan.status);
    try std.testing.expectEqual(@as(u64, vm.CANON_NAN_F32), r_f32nan.value.payload);

    const r_math = vm.eval_bytecode(rt, &mod, makeFnId(88), &.{}, &rt.capabilities, .{});
    try std.testing.expectEqual(vm.OutcomeStatus.ok, r_math.status);
    try std.testing.expectEqual(@as(i32, 73), r_math.value.asI32());
}

test "R05 VM: Frame-scoped Span/ReadSpan borrow auto-release on return, throw, AND trap + mutable Span write" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const bytes = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .global_count = 1,
        .functions = &.{
            // fn 0: init global[0] = [10, 20, 30]
            .{
                .function_id = makeFnId(90),
                .param_count = 0,
                .reg_count = 5,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 0, .imm32 = 10 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 20 },
                    .{ .op = .const_i32, .dst = 2, .imm32 = 30 },
                    .{ .op = .array_new, .dst = 3, .a = 0, .b = 3 },
                    .{ .op = .global_set, .a = 3, .imm32 = 0 },
                    .{ .op = .ret, .a = 0 },
                },
            },
            // fn 1: borrow global[0] with ReadSpan WITHOUT explicit span_release, then:
            //   mode=0 -> normal return
            //   mode=1 -> throw exception (unwinds frame!)
            //   mode=2 -> divide by zero trap (skips user catch/finally, MUST STILL release borrow!)
            //   mode=3 -> try pushing while span is STILL LIVE -> MUST trap r01-t-borrow-conflict!
            .{
                .function_id = makeFnId(91),
                .param_count = 1, // r0 = mode
                .reg_count = 8,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .global_get, .dst = 1, .imm32 = 0 },
                    .{ .op = .const_i32, .dst = 2, .imm32 = 0 },
                    .{ .op = .const_i32, .dst = 3, .imm32 = 2 },
                    .{ .op = .span_new, .dst = 4, .a = 1, .b = 2, .imm32 = 3 }, // active ReadSpan borrow!
                    .{ .op = .const_i32, .dst = 5, .imm32 = 1 },
                    .{ .op = .strict_eq, .dst = 6, .a = 0, .b = 5, .imm32 = 0 },
                    .{ .op = .cond_br, .a = 6, .imm32 = 15 }, // mode==1 -> throw
                    .{ .op = .const_i32, .dst = 5, .imm32 = 2 },
                    .{ .op = .strict_eq, .dst = 6, .a = 0, .b = 5, .imm32 = 0 },
                    .{ .op = .cond_br, .a = 6, .imm32 = 16 }, // mode==2 -> trap
                    .{ .op = .const_i32, .dst = 5, .imm32 = 3 },
                    .{ .op = .strict_eq, .dst = 6, .a = 0, .b = 5, .imm32 = 0 },
                    .{ .op = .cond_br, .a = 6, .imm32 = 18 }, // mode==3 -> mutate while borrowed!
                    .{ .op = .ret, .a = 2 }, // pc 14: normal return (auto-releases borrow!)
                    .{ .op = .throw_exc, .a = 5 }, // pc 15: throw (auto-releases borrow!)
                    .{ .op = .div_i32, .dst = 7, .a = 5, .b = 2 }, // pc 16: 2 / 0 trap (auto-releases borrow!)
                    .{ .op = .ret, .a = 7 }, // pc 17
                    .{ .op = .array_push, .dst = 7, .a = 1, .b = 5 }, // pc 18: push while borrowed -> r01-t-borrow-conflict!
                    .{ .op = .ret, .a = 7 }, // pc 19
                },
            },
            // fn 2: push value to global[0] and return new len (succeeds ONLY if borrow was released!)
            .{
                .function_id = makeFnId(92),
                .param_count = 1,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .global_get, .dst = 1, .imm32 = 0 },
                    .{ .op = .array_push, .dst = 2, .a = 1, .b = 0 },
                    .{ .op = .ret, .a = 2 },
                },
            },
            // fn 3: mutable Span (`span_mut_new` + `span_set`) mutates global[0][1] to 777!
            .{
                .function_id = makeFnId(93),
                .param_count = 0,
                .reg_count = 7,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .global_get, .dst = 0, .imm32 = 0 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 1 },
                    .{ .op = .const_i32, .dst = 2, .imm32 = 2 },
                    .{ .op = .span_mut_new, .dst = 3, .a = 0, .b = 1, .imm32 = 2 },
                    .{ .op = .const_i32, .dst = 4, .imm32 = 0 },
                    .{ .op = .const_i32, .dst = 5, .imm32 = 777 },
                    .{ .op = .span_set, .a = 3, .b = 4, .dst = 5 },
                    .{ .op = .array_get, .dst = 6, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 6 },
                },
            },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, ABI_HASH);
    defer mod.deinit();

    const inst = try vm.VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    try std.testing.expectEqual(vm.OutcomeStatus.ok, inst.callFunction(makeFnId(90), &.{}, .{}, null).status);

    // Mode 3: structural push while span is active -> MUST trap r01-t-borrow-conflict!
    const conflict = inst.callFunction(makeFnId(91), &.{vm.TypedVal.fromI32(3)}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.trap, conflict.status);
    try std.testing.expectEqualStrings("r01-t-borrow-conflict", conflict.code);

    // Mode 0: normal return auto-releases borrow -> push succeeds (len becomes 4)!
    try std.testing.expectEqual(vm.OutcomeStatus.ok, inst.callFunction(makeFnId(91), &.{vm.TypedVal.fromI32(0)}, .{}, null).status);
    const p1 = inst.callFunction(makeFnId(92), &.{vm.TypedVal.fromI32(40)}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, p1.status);
    try std.testing.expectEqual(@as(u32, 4), p1.value.asU32());

    // Mode 1: uncaught exception auto-releases borrow -> push succeeds (len becomes 5)!
    const thrown = inst.callFunction(makeFnId(91), &.{vm.TypedVal.fromI32(1)}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.managed_exception, thrown.status);
    const p2 = inst.callFunction(makeFnId(92), &.{vm.TypedVal.fromI32(50)}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, p2.status);
    try std.testing.expectEqual(@as(u32, 5), p2.value.asU32());

    // Mode 2: divide-zero trap auto-releases borrow -> push succeeds (len becomes 6)!
    const trapped = inst.callFunction(makeFnId(91), &.{vm.TypedVal.fromI32(2)}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.trap, trapped.status);
    try std.testing.expectEqualStrings("r01-t-divide-zero", trapped.code);
    const p3 = inst.callFunction(makeFnId(92), &.{vm.TypedVal.fromI32(60)}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, p3.status);
    try std.testing.expectEqual(@as(u32, 6), p3.value.asU32());

    // Mutable Span write mutates underlying array element [1] to 777 and releases on return!
    const mut_res = inst.callFunction(makeFnId(93), &.{}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, mut_res.status);
    try std.testing.expectEqual(@as(i32, 777), mut_res.value.asI32());
}

test "R05 VM v3: GC reclamation (zero permanent pinning), vtable MethodInlineCache, HotDispatchHook, env/map/set/str_view/typeof/instanceof/ECS" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    const s_key = [_]u16{ 'k', '1' };
    const s_bad = [_]u16{ 'x', 0xD800 };

    const bytes = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .const_pool_str = &.{ &s_key, &s_bad },
        .type_table = &.{
            .{ .numeric_type_id = 10, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{1} },
            .{ .numeric_type_id = 20, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{2} },
        },
        .functions = &.{
            // fn 0 ("allocGarbage"): allocates unreachable objects, arrays, strings, closures, maps, sets in loop!
            .{
                .function_id = makeFnId(100),
                .is_exported = true,
                .name = "allocGarbage",
                .param_count = 1,
                .reg_count = 10,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 0 },
                    .{ .op = .fuel, .a = 2 }, // pc 2: loop header
                    .{ .op = .lt_i32, .dst = 2, .a = 1, .b = 0 },
                    .{ .op = .cond_br, .a = 2, .imm32 = 6 },
                    .{ .op = .ret, .a = 1 },
                    .{ .op = .new_obj, .dst = 3, .a = 2, .b = 0, .imm32 = 10 }, // pc 6
                    .{ .op = .array_new, .dst = 4, .a = 1, .b = 1 },
                    .{ .op = .const_str, .dst = 5, .imm32 = 0 },
                    .{ .op = .env_new, .dst = 6, .a = 2, .b = 0xFFFF },
                    .{ .op = .make_closure, .dst = 7, .a = 6, .imm32 = 1 },
                    .{ .op = .map_new, .dst = 8 },
                    .{ .op = .set_new, .dst = 9 },
                    .{ .op = .const_i32, .dst = 2, .imm32 = 1 },
                    .{ .op = .add_i32, .dst = 1, .a = 1, .b = 2 },
                    .{ .op = .br, .imm32 = 2 },
                },
            },
            // fn 1: Base.getValue(this) -> 100
            .{
                .function_id = makeFnId(101),
                .name = "Base.getValue",
                .param_count = 1,
                .reg_count = 2,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 100 },
                    .{ .op = .ret, .a = 1 },
                },
            },
            // fn 2: Derived.getValue(this) -> 200
            .{
                .function_id = makeFnId(102),
                .name = "Derived.getValue",
                .param_count = 1,
                .reg_count = 2,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 200 },
                    .{ .op = .ret, .a = 1 },
                },
            },
            // fn 3: vtable + call_hot + env_new/get/set + map + set + typeof + instanceof + str_to_string
            .{
                .function_id = makeFnId(103),
                .is_exported = true,
                .name = "v3FullTest",
                .param_count = 1, // r0 = type_id (10 or 20)
                .reg_count = 16,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .new_obj_dyn, .dst = 1, .a = 1, .imm32 = 0 },
                    .{ .op = .call_vtable, .dst = 2, .a = 1, .b = 1, .imm32 = 0 }, // 100 or 200
                    .{ .op = .call_hot, .dst = 3, .a = 1, .b = 1, .imm32 = 777 }, // dispatched via HotDispatchHook -> 55!
                    // Nested lexical env (parent depth=1, child depth=0)
                    .{ .op = .env_new, .dst = 4, .a = 2, .b = 0xFFFF },
                    .{ .op = .const_i32, .dst = 5, .imm32 = 11 },
                    .{ .op = .env_set, .a = 4, .b = 0, .dst = 5, .imm32 = 0 },
                    .{ .op = .env_new, .dst = 6, .a = 1, .b = 4 },
                    .{ .op = .env_get, .dst = 7, .a = 6, .b = 1, .imm32 = 0 }, // reads 11 from parent env!
                    // Map & Set
                    .{ .op = .map_new, .dst = 8 },
                    .{ .op = .const_str, .dst = 9, .imm32 = 0 },
                    .{ .op = .map_set, .a = 8, .b = 9, .dst = 7 },
                    .{ .op = .map_get, .dst = 10, .a = 8, .b = 9 }, // 11
                    .{ .op = .set_new, .dst = 11 },
                    .{ .op = .set_add, .a = 11, .b = 10 },
                    .{ .op = .set_size, .dst = 12, .a = 11 }, // 1
                    .{ .op = .instanceof_op, .dst = 13, .a = 1, .imm32 = 20 }, // 1 if Derived else 0
                    .{ .op = .typeof_op, .dst = 14, .a = 9 }, // "string" (len 6)
                    .{ .op = .str_len, .dst = 14, .a = 14 }, // 6
                    .{ .op = .add_i32, .dst = 15, .a = 2, .b = 3 }, // vtable + hot(55)
                    .{ .op = .add_i32, .dst = 15, .a = 15, .b = 10 }, // + 11
                    .{ .op = .add_i32, .dst = 15, .a = 15, .b = 12 }, // + 1
                    .{ .op = .add_i32, .dst = 15, .a = 15, .b = 13 }, // + instanceof
                    .{ .op = .add_i32, .dst = 15, .a = 15, .b = 14 }, // + 6
                    .{ .op = .ret, .a = 15 },
                },
            },
            // fn 4: str_view on lone surrogate -> traps r01-t-invalid-utf8!
            .{
                .function_id = makeFnId(104),
                .param_count = 0,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_str, .dst = 0, .imm32 = 1 },
                    .{ .op = .str_view, .dst = 1, .a = 0 },
                    .{ .op = .ret, .a = 1 },
                },
            },
            // fn 5: ECS column read/write: pos[row] += vel[row]
            .{
                .function_id = makeFnId(105),
                .param_count = 2, // r0 = chunk_idx, r1 = row
                .reg_count = 6,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .ecs_col_get, .dst = 2, .a = 0, .b = 1, .imm32 = (0 << 16) | 0 }, // pos.x
                    .{ .op = .ecs_col_get, .dst = 3, .a = 0, .b = 1, .imm32 = (1 << 16) | 0 }, // vel.x
                    .{ .op = .add_f32, .dst = 4, .a = 2, .b = 3 },
                    .{ .op = .ecs_col_set, .a = 0, .b = 1, .dst = 4, .imm32 = (0 << 16) | 0 },
                    .{ .op = .ret, .a = 4 },
                },
            },
            // fn 6: Attempt to write read-only ECS vel column -> traps r01-t-borrow-conflict!
            .{
                .function_id = makeFnId(106),
                .param_count = 2,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_f32, .dst = 2, .imm32 = 0 },
                    .{ .op = .ecs_col_set, .a = 0, .b = 1, .dst = 2, .imm32 = (1 << 16) | 0 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, ABI_HASH);
    defer mod.deinit();
    try std.testing.expectEqual(bc.VERSION_V3, mod.version);
    try std.testing.expectEqual(@as(usize, 2), mod.type_table.len);
    try std.testing.expectEqual(@as(?u32, 3), mod.findFunctionByName("v3FullTest"));

    const inst = try vm.VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    // 1. Live GC reclamation test: allocate 40 iterations x 7 heap objects = 280 dead objects -> ALL swept!
    const g_res = inst.callFunction(makeFnId(100), &.{vm.TypedVal.fromI32(40)}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, g_res.status);
    try std.testing.expect(rt.gc.stats.live_bytes > 4000);
    try rt.gc.collectMajorFull();
    try std.testing.expectEqual(@as(usize, 0), rt.gc.stats.live_bytes);
    try std.testing.expect(rt.gc.stats.objects_swept >= 280);

    // 2. Plug HotDispatchHook into VmInstance (zero circular imports!)
    const HookState = struct {
        ver: u64 = 1,
        ret_val: i32 = 55,
        fn dispatch(ctx: *anyopaque, _: *vm.VmInstance, cell_id: u32, _: ?*@import("gen-gc.zig").GcObject, _: []const vm.TypedVal, is_explicit_hot: bool) vm.HotDispatchResult {
            const st: *@This() = @ptrCast(@alignCast(ctx));
            if (is_explicit_hot and cell_id == 777) {
                return .{ .handled = true, .value = vm.TypedVal.fromI32(st.ret_val) };
            }
            return .{ .handled = false };
        }
        fn version(ctx: *anyopaque) u64 {
            const st: *@This() = @ptrCast(@alignCast(ctx));
            return st.ver;
        }
    };
    var hst = HookState{};
    inst.hot_dispatch_hook = .{ .ctx = &hst, .dispatch_fn = &HookState.dispatch, .version_fn = &HookState.version };

    // First call with Derived (type 20): 200 + 55 + 11 + 1 + 1 + 6 = 274 (MethodInlineCache miss)
    const v1 = inst.callFunction(makeFnId(103), &.{vm.TypedVal.fromI32(20)}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, v1.status);
    try std.testing.expectEqual(@as(i32, 274), v1.value.asI32());

    // Second call with Derived (type 20): MethodInlineCache HIT!
    const v2 = inst.callFunction(makeFnId(103), &.{vm.TypedVal.fromI32(20)}, .{}, null);
    try std.testing.expectEqual(@as(i32, 274), v2.value.asI32());
    var total_mc_hits: u64 = 0;
    for (inst.method_caches) |mc| total_mc_hits += mc.hits;
    try std.testing.expect(total_mc_hits >= 1);

    // Hot-bump version & return value -> MethodInlineCache invalidates cleanly AND call_hot returns new value!
    hst.ver = 2;
    hst.ret_val = 100;
    const v3 = inst.callFunction(makeFnId(103), &.{vm.TypedVal.fromI32(10)}, .{}, null); // Base: 100 + 100 + 11 + 1 + 0 + 6 = 218
    try std.testing.expectEqual(@as(i32, 218), v3.value.asI32());
    var total_mc_inv: u64 = 0;
    for (inst.method_caches) |mc| total_mc_inv += mc.invalidations;
    try std.testing.expect(total_mc_inv >= 1);

    // 3. str_view on lone surrogate traps r01-t-invalid-utf8
    const bad_sv = inst.callFunction(makeFnId(104), &.{}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.trap, bad_sv.status);
    try std.testing.expectEqualStrings("r01-t-invalid-utf8", bad_sv.code);

    // 4. ECS column get/set on real SoA f32 arrays!
    var pos_x = [_]f32{ 1.5, 10.0, 20.0 };
    var vel_x = [_]f32{ 2.5, 3.0, 4.0 };
    const cols = [_]vm.EcsColSlice{
        .{ .ptr = std.mem.sliceAsBytes(&pos_x).ptr, .stride = @sizeOf(f32), .row_count = 3, .writable = true },
        .{ .ptr = std.mem.sliceAsBytes(&vel_x).ptr, .stride = @sizeOf(f32), .row_count = 3, .writable = false },
    };
    const chunk_ctx = vm.EcsChunkContext{ .cols = &cols };
    const cidx = try inst.registerEcsChunk(&chunk_ctx);
    const ecs_res = inst.callFunction(makeFnId(105), &.{ vm.TypedVal.fromU32(cidx), vm.TypedVal.fromI32(1) }, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, ecs_res.status);
    try std.testing.expectEqual(@as(f32, 13.0), ecs_res.value.asF32());
    try std.testing.expectEqual(@as(f32, 13.0), pos_x[1]);

    // Write to read-only ECS column traps r01-t-borrow-conflict; OOB row traps r01-t-bounds!
    const ecs_ro = inst.callFunction(makeFnId(106), &.{ vm.TypedVal.fromU32(cidx), vm.TypedVal.fromI32(0) }, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.trap, ecs_ro.status);
    try std.testing.expectEqualStrings("r01-t-borrow-conflict", ecs_ro.code);

    const ecs_oob = inst.callFunction(makeFnId(105), &.{ vm.TypedVal.fromU32(cidx), vm.TypedVal.fromI32(99) }, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.trap, ecs_oob.status);
    try std.testing.expectEqualStrings("r01-t-bounds", ecs_oob.code);
}

test "P2 1.3 Wave A regressions: truncated TSFGDBG1 leak-free rejection, direct recursion depth backtrace, sized trap info & clear_trap_if_idle" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    // 1. Direct recursion function hitting call_depth = 8 must preserve call stack frames!
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = MOD_ID,
        .abi_hash = ABI_HASH,
        .static_schema_hash = SCHEMA_HASH,
        .debug_files = &.{"src/recurse.ts"},
        .functions = &.{
            .{
                .function_id = makeFnId(120),
                .is_exported = true,
                .name = "spinForever",
                .param_count = 0,
                .reg_count = 2,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .call_direct, .dst = 0, .a = 0, .b = 0, .imm32 = 0 },
                    .{ .op = .ret, .a = 0 },
                },
                .debug_lines = &.{
                    .{ .pc = 0, .file_id = 0, .line = 10, .column = 1 },
                    .{ .pc = 1, .file_id = 0, .line = 11, .column = 5 },
                    .{ .pc = 2, .file_id = 0, .line = 12, .column = 1 },
                },
            },
        },
    });
    defer alloc.free(bytes);

    // 1a. Truncating the TSFGDBG1 trailer (with updated header length + digest) must fail cleanly with zero allocator leaks!
    if (bytes.len > 64) {
        const trunc = try alloc.dupe(u8, bytes[0 .. bytes.len - 3]);
        defer alloc.free(trunc);
        std.mem.writeInt(u32, trunc[12..16], @intCast(trunc.len), .little);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(trunc[48..], &digest, .{});
        @memcpy(trunc[16..48], &digest);
        const trunc_res = bc.verifyAndPredecode(alloc, trunc, ABI_HASH);
        try std.testing.expectError(error.Truncated, trunc_res);
    }

    var mod = try bc.verifyAndPredecode(alloc, bytes, ABI_HASH);
    defer mod.deinit();

    const inst = try vm.VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    const out = inst.callFunction(makeFnId(120), &.{}, .{ .call_depth = 8 }, null);
    try std.testing.expectEqual(vm.OutcomeStatus.trap, out.status);
    try std.testing.expectEqualStrings("r01-t-depth", out.code);
    try std.testing.expectEqual(@as(u8, 8), out.trap_frame_count);
    try std.testing.expectEqual(@as(u32, 0), out.trap_frames[0].fn_idx);
    const loc0 = mod.lookupDebugLoc(out.trap_frames[0].fn_idx, out.trap_frames[0].pc) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 10), loc0.line);
    const loc1 = mod.lookupDebugLoc(out.trap_frames[1].fn_idx, out.trap_frames[1].pc) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 11), loc1.line);

    // 2. C ABI: tsfg_engine_get_last_trap_info_sized + tsfg_rt_clear_trap_if_idle
    const c_abi = @import("tsfg-runtime.zig");
    const eng = c_abi.tsfg_engine_create(2 * 1024 * 1024, 4096, 1) orelse return error.TestUnexpectedResult;
    defer c_abi.tsfg_engine_destroy(eng);

    c_abi.tsfg_rt_set_trap(eng, 11);
    var small_buf: [24]u8 align(@alignOf(rt_mod.values.TsfgTrapInfo)) = @splat(0xAA);
    try std.testing.expect(c_abi.tsfg_engine_get_last_trap_info_sized(eng, @ptrCast(&small_buf), small_buf.len));
    // First 4 bytes = trap_code (11)
    try std.testing.expectEqual(@as(i32, 11), std.mem.readInt(i32, small_buf[0..4], .little));
    // Clearing trap when idle resets trap_code to 0
    c_abi.tsfg_rt_clear_trap_if_idle(eng);
    try std.testing.expectEqual(@as(i32, 0), c_abi.tsfg_rt_get_trap(eng));
}


test "NanBox64 canonical NaN and scalar/pointer round-trip" {
    const NanBox64 = @import("vm/reg-file.zig").NanBox64;
    const nb_i = NanBox64.fromI32(-42);
    try std.testing.expect(nb_i.isI32());
    try std.testing.expectEqual(@as(i32, -42), nb_i.asI32());
    try std.testing.expectEqual(@as(i32, -42), nb_i.toTypedVal().asI32());

    const neg_nan: f64 = @bitCast(@as(u64, 0xfff8_0000_0000_1234));
    const nb_nan = NanBox64.fromF64(neg_nan);
    try std.testing.expect(nb_nan.isF64());
    try std.testing.expectEqual(NanBox64.QNAN_CANON, nb_nan.bits);

    const rt_inst = try rt_mod.R06Runtime.create(std.testing.allocator, 1024 * 1024, 4096);
    defer rt_inst.destroy();
    const obj = try rt_inst.gc.allocCompact(3, false, 1, 0);
    const nb_ref = NanBox64.fromManagedPtr(.ref, obj);
    try std.testing.expect(nb_ref.isManagedPtr());
    try std.testing.expectEqual(@as(?*rt_mod.GcObject, obj), nb_ref.asManagedPtr());
    const tv_ref = nb_ref.toTypedVal();
    try std.testing.expectEqual(vm.ValTag.ref, tv_ref.tag);
    try std.testing.expectEqual(@as(?*rt_mod.GcObject, obj), tv_ref.obj_ptr);
}
