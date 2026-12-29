// SPDX-License-Identifier: MIT
const std = @import("std");
const rt = @import("rt");

const bc = rt.bytecode;
const vm = rt.vm;
const core_rt = rt.core_rt;
const platform = rt.platform;
const ecs = rt.ecs;
const dispatch_simd = vm.interpreter.dispatch_simd;

const NativeIntegrate2DFn = *const fn ([*]f32, [*]f32, [*]const f32, [*]const f32, i32, f32) callconv(.c) i32;
const NativeCheckedDivFn = *const fn ([*]i32, [*]const i32, [*]const i32, i32) callconv(.c) i32;

fn seedWorld(alloc: std.mem.Allocator, count: usize) !struct { world: ecs.DynamicEcsWorld, pos_id: u32, vel_id: u32 } {
    var world = ecs.DynamicEcsWorld.init(alloc);
    errdefer world.deinit();
    const pos_id = try world.registerComponentSchema("Pos", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const vel_id = try world.registerComponentSchema("Vel", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });
    const mask = ecs.DynamicEcsWorld.maskFor(pos_id) | ecs.DynamicEcsWorld.maskFor(vel_id);
    for (0..count) |i| {
        const e = try world.spawn(mask);
        if (i == 0) {
            // FMA-sensitive triplet: -(1 + 2^-22) + (1 + 2^-23) * (1 + 2^-23) = 0.0 strict, 2^-46 with FMA
            try world.setFieldF32(e, pos_id, 0, @bitCast(@as(u32, 0xbf800002)));
            try world.setFieldF32(e, pos_id, 1, @bitCast(@as(u32, 0x80000000))); // -0.0
            try world.setFieldF32(e, vel_id, 0, @bitCast(@as(u32, 0x3f800001)));
            try world.setFieldF32(e, vel_id, 1, @bitCast(@as(u32, 0x80000000))); // -0.0
        } else if (i == 1) {
            // Subnormals
            try world.setFieldF32(e, pos_id, 0, @bitCast(@as(u32, 0x00000001)));
            try world.setFieldF32(e, pos_id, 1, @bitCast(@as(u32, 0x80000001)));
            try world.setFieldF32(e, vel_id, 0, @bitCast(@as(u32, 0x00000003)));
            try world.setFieldF32(e, vel_id, 1, @bitCast(@as(u32, 0x80000003)));
        } else {
            const px: f32 = @as(f32, @floatFromInt(@as(i32, @intCast(i % 512)) - 256)) * 0.25 + 1.0e-5 * @as(f32, @floatFromInt(i % 17));
            const py: f32 = @as(f32, @floatFromInt(@as(i32, @intCast((i * 7) % 512)) - 256)) * 0.125;
            const vx: f32 = @as(f32, @floatFromInt(@as(i32, @intCast((i % 11))) - 5)) * 0.5 + 0.0009765625;
            const vy: f32 = @as(f32, @floatFromInt(@as(i32, @intCast((i % 9))) - 4)) * 0.375;
            try world.setFieldF32(e, pos_id, 0, px);
            try world.setFieldF32(e, pos_id, 1, py);
            try world.setFieldF32(e, vel_id, 0, vx);
            try world.setFieldF32(e, vel_id, 1, vy);
        }
    }
    return .{ .world = world, .pos_id = pos_id, .vel_id = vel_id };
}

fn hashPosColumns(world: *const ecs.DynamicEcsWorld, pos_id: u32) [64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (world.archetypes.items[0].chunks.items) |ch| {
        const col = ch.findColumnConst(pos_id).?;
        h.update(col.field_buffers[0][0 .. ch.len * 4]);
        h.update(col.field_buffers[1][0 .. ch.len * 4]);
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn xorPosColumns(world: *const ecs.DynamicEcsWorld, pos_id: u32) i32 {
    var chk: u32 = 0;
    for (world.archetypes.items[0].chunks.items) |ch| {
        const col = ch.findColumnConst(pos_id).?;
        const px_bytes = col.field_buffers[0];
        const py_bytes = col.field_buffers[1];
        for (0..ch.len) |row| {
            const x_bits = std.mem.readInt(u32, px_bytes[row * 4 ..][0..4], .little);
            const y_bits = std.mem.readInt(u32, py_bytes[row * 4 ..][0..4], .little);
            chk = (chk *% 31) ^ x_bits ^ y_bits;
        }
    }
    return @bitCast(chk);
}

fn ticksToMs(ticks: i64, freq: i64) f64 {
    return @as(f64, @floatFromInt(@max(@as(i64, 1), ticks))) * 1000.0 / @as(f64, @floatFromInt(@max(@as(i64, 1), freq)));
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.InvalidArgs;
    const tbc_path = args[1];
    const lib_path = args[2];
    const entity_count: usize = if (args.len >= 4) try std.fmt.parseInt(usize, args[3], 10) else 100_000;
    const frames: usize = if (args.len >= 5) try std.fmt.parseInt(usize, args[4], 10) else 60;

    const tbc_bytes = try std.Io.Dir.cwd().readFileAlloc(io, tbc_path, alloc, .limited(16 * 1024 * 1024));
    defer alloc.free(tbc_bytes);
    var mod = try bc.verifyAndPredecode(alloc, tbc_bytes, null);
    defer mod.deinit();

    const int_idx = mod.findFunctionByName("integrate") orelse return error.MissingIntegrate;
    const div_idx = mod.findFunctionByName("checkedDiv") orelse return error.MissingCheckedDiv;
    const br_idx = mod.findFunctionByName("branchingClamp") orelse return error.MissingBranchingClamp;
    const int_fid = mod.functions[int_idx].function_id;
    const div_fid = mod.functions[div_idx].function_id;
    const br_fid = mod.functions[br_idx].function_id;

    const lib = platform.openLibrary(alloc, lib_path) orelse return error.OpenLibraryFailed;
    defer platform.closeLibrary(lib);
    const aot_v2: NativeIntegrate2DFn = @ptrCast(@alignCast(platform.lookupSymbol(lib, "tsfg_sys_integrate_v2") orelse return error.MissingSymV2));
    const aot_avx2: NativeIntegrate2DFn = @ptrCast(@alignCast(platform.lookupSymbol(lib, "tsfg_sys_integrate_avx2") orelse return error.MissingSymAvx2));
    const aot_div_v2: NativeCheckedDivFn = @ptrCast(@alignCast(platform.lookupSymbol(lib, "tsfg_sys_checkedDiv_v2") orelse return error.MissingSymDivV2));

    const r06 = try core_rt.R06Runtime.create(alloc, 4 * 1024 * 1024, 4096);
    defer r06.destroy();
    const inst = try vm.VmInstance.create(r06, &mod, &r06.capabilities, .{});
    defer inst.destroy();

    const dt_f32: f32 = @bitCast(@as(u32, 0x3f800001)); // 1 + 2^-23 (FMA-sensitive!)
    const dt_val = vm.TypedVal.fromF32Bits(@bitCast(dt_f32));
    const lim = vm.RequestLimits{ .semantic_fuel = 1000, .physical_instructions = 100_000, .use_superinstructions = true };
    const freq = platform.ticksPerSecond();

    // 1. Seed three identical 100,000-entity DynamicEcsWorlds
    var s_vm = try seedWorld(alloc, entity_count);
    defer s_vm.world.deinit();
    var s_v2 = try seedWorld(alloc, entity_count);
    defer s_v2.world.deinit();
    var s_av = try seedWorld(alloc, entity_count);
    defer s_av.world.deinit();

    const chunks_vm = s_vm.world.archetypes.items[0].chunks.items;
    const chunks_v2 = s_v2.world.archetypes.items[0].chunks.items;
    const chunks_av = s_av.world.archetypes.items[0].chunks.items;

    const binds = try alloc.alloc(dispatch_simd.DynamicChunkBinding, chunks_vm.len);
    defer alloc.free(binds);
    const cids = try alloc.alloc(u32, chunks_vm.len);
    defer alloc.free(cids);
    for (chunks_vm, 0..) |ch, ci| {
        binds[ci] = .{};
        const ctx = try binds[ci].bind(ch, &.{
            .{ .comp_id = s_vm.pos_id, .writable = true },
            .{ .comp_id = s_vm.vel_id, .writable = false },
        }, false);
        cids[ci] = try inst.registerEcsChunk(ctx);
    }

    // 2. Execute 60 frames on VM vcol_*, AOT x86-64-v2, and AOT AVX2 (zero-FMA)
    const t0 = platform.monotonicTicks();
    for (0..frames) |_| {
        for (cids) |cid| {
            const res = inst.callFunction(int_fid, &.{ vm.TypedVal.fromI32(@intCast(cid)), dt_val }, lim, null);
            if (res.status != .ok) return error.VmIntegrateFailed;
        }
    }
    const t1 = platform.monotonicTicks();

    for (0..frames) |_| {
        for (chunks_v2) |ch| {
            const pc = ch.findColumn(s_v2.pos_id).?;
            const vc = ch.findColumn(s_v2.vel_id).?;
            const px: [*]f32 = @ptrCast(@alignCast(pc.field_buffers[0].ptr));
            const py: [*]f32 = @ptrCast(@alignCast(pc.field_buffers[1].ptr));
            const vx: [*]const f32 = @ptrCast(@alignCast(vc.field_buffers[0].ptr));
            const vy: [*]const f32 = @ptrCast(@alignCast(vc.field_buffers[1].ptr));
            _ = aot_v2(px, py, vx, vy, @intCast(ch.len), dt_f32);
        }
    }
    const t2 = platform.monotonicTicks();

    const host_has_avx2 = ecs.isa_dispatch.probeHostIsa().hw_avx2_usable;
    var t3 = t2;
    if (host_has_avx2) {
        for (0..frames) |_| {
            for (chunks_av) |ch| {
                const pc = ch.findColumn(s_av.pos_id).?;
                const vc = ch.findColumn(s_av.vel_id).?;
                const px: [*]f32 = @ptrCast(@alignCast(pc.field_buffers[0].ptr));
                const py: [*]f32 = @ptrCast(@alignCast(pc.field_buffers[1].ptr));
                const vx: [*]const f32 = @ptrCast(@alignCast(vc.field_buffers[0].ptr));
                const vy: [*]const f32 = @ptrCast(@alignCast(vc.field_buffers[1].ptr));
                _ = aot_avx2(px, py, vx, vy, @intCast(ch.len), dt_f32);
            }
        }
        t3 = platform.monotonicTicks();
    }

    const sha_vm = hashPosColumns(&s_vm.world, s_vm.pos_id);
    const sha_v2 = hashPosColumns(&s_v2.world, s_v2.pos_id);
    const sha_av = if (host_has_avx2) hashPosColumns(&s_av.world, s_av.pos_id) else sha_v2;
    const chk_vm = xorPosColumns(&s_vm.world, s_vm.pos_id);
    const chk_v2 = xorPosColumns(&s_v2.world, s_v2.pos_id);
    const chk_av = if (host_has_avx2) xorPosColumns(&s_av.world, s_av.pos_id) else chk_v2;

    // 3. Verify checkedDiv exact first-trap lane parity (div-by-0 traps at lane 5) and R01 INT32_MIN/-1 wrap parity (lane 7 == INT32_MIN, no trap)
    var checked_div_ok = true;
    const SENTINEL: i32 = 0x5A5A5A5A;
    for ([_]struct { lane: usize, min_ov: bool }{ .{ .lane = 5, .min_ov = false }, .{ .lane = 7, .min_ov = true } }) |tc| {
        var num: [19]i32 align(16) = undefined;
        var den: [19]i32 align(16) = undefined;
        for (0..19) |i| {
            num[i] = @intCast((i + 1) * 40);
            den[i] = 4;
        }
        if (tc.min_ov) {
            num[tc.lane] = std.math.minInt(i32);
            den[tc.lane] = -1;
        } else {
            den[tc.lane] = 0;
        }
        var out_vm: [19]i32 align(16) = @splat(SENTINEL);
        var out_aot: [19]i32 align(16) = @splat(SENTINEL);
        const rc = aot_div_v2(&out_aot, &num, &den, 19);
        const aot_trap_row: usize = if (rc < 0) @intCast(-rc - 1) else 999;

        const out_fbs = [_][]align(16) u8{std.mem.sliceAsBytes(&out_vm)};
        const in_fbs = [_][]align(16) u8{ std.mem.sliceAsBytes(&num), std.mem.sliceAsBytes(&den) };
        const div_cols = [_]vm.EcsColSlice{
            .{ .ptr = out_fbs[0].ptr, .stride = 4, .row_count = 19, .writable = true, .field_kinds = &.{.i32}, .soa_field_buffers = &out_fbs },
            .{ .ptr = in_fbs[0].ptr, .stride = 8, .row_count = 19, .writable = false, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &in_fbs },
        };
        const div_ctx = vm.EcsChunkContext{ .cols = &div_cols, .row_count = 19 };
        inst.clearEcsChunks();
        const dcid = try inst.registerEcsChunk(&div_ctx);
        const dres = inst.callFunction(div_fid, &.{vm.TypedVal.fromI32(@intCast(dcid))}, lim, null);
        if (tc.min_ov) {
            if (dres.status != .ok or rc != 19 or out_vm[tc.lane] != std.math.minInt(i32) or out_aot[tc.lane] != std.math.minInt(i32)) {
                checked_div_ok = false;
            }
        } else {
            if (dres.status != .trap or !std.mem.eql(u8, dres.code, "r01-t-divide-zero") or aot_trap_row != tc.lane) {
                checked_div_ok = false;
            }
        }
        if (!std.mem.eql(i32, &out_vm, &out_aot)) checked_div_ok = false;
    }

    // 4. Verify branchingClamp (scalar fallback using OP_ECS_CHUNK_LEN 184) executes accurately
    var branching_ok = true;
    var bx: [12]f32 align(16) = .{ 90, 99, 100, 50, -20, 98, 101, 0, 80, 95, 110, 40 };
    var by: [12]f32 align(16) = @splat(0.0);
    var bvx: [12]f32 align(16) = .{ 20, 4, 2, 10, 5, 10, 5, 200, 60, 20, -40, 120 };
    var bvy: [12]f32 align(16) = @splat(0.0);
    var bx_exp = bx;
    for (0..12) |i| {
        const nx: f32 = bx_exp[i] + bvx[i] * 0.5;
        bx_exp[i] = if (nx > 100.0) 100.0 else nx;
    }
    const bp_fbs = [_][]align(16) u8{ std.mem.sliceAsBytes(&bx), std.mem.sliceAsBytes(&by) };
    const bv_fbs = [_][]align(16) u8{ std.mem.sliceAsBytes(&bvx), std.mem.sliceAsBytes(&bvy) };
    const bcols = [_]vm.EcsColSlice{
        .{ .ptr = bp_fbs[0].ptr, .stride = 8, .row_count = 12, .writable = true, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &bp_fbs },
        .{ .ptr = bv_fbs[0].ptr, .stride = 8, .row_count = 12, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &bv_fbs },
    };
    const bctx = vm.EcsChunkContext{ .cols = &bcols, .row_count = 12 };
    inst.clearEcsChunks();
    const bcid = try inst.registerEcsChunk(&bctx);
    const bres = inst.callFunction(br_fid, &.{ vm.TypedVal.fromI32(@intCast(bcid)), vm.TypedVal.fromF32Bits(@bitCast(@as(f32, 0.5))) }, lim, null);
    if (bres.status != .ok or !std.mem.eql(u8, std.mem.sliceAsBytes(&bx), std.mem.sliceAsBytes(&bx_exp))) {
        branching_ok = false;
    }

    const vm_ms = ticksToMs(t1 - t0, freq);
    const aot_v2_ms = ticksToMs(t2 - t1, freq);
    const aot_avx2_ms = if (host_has_avx2) ticksToMs(t3 - t2, freq) else aot_v2_ms;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.print(
        alloc,
        "{{\"status\":\"ok\",\"activeIsa\":\"{s}\",\"hostAvx2\":{s},\"entities\":{d},\"frames\":{d},\"sha256VmVcol\":\"{s}\",\"sha256AotV2\":\"{s}\",\"sha256AotAvx2\":\"{s}\",\"checksumVmVcol\":{d},\"checksumAotV2\":{d},\"checksumAotAvx2\":{d},\"vmVcolMs\":{d:.3},\"aotV2Ms\":{d:.3},\"aotAvx2Ms\":{d:.3},\"vmToAotV2Ratio\":{d:.3},\"vmToAotAvx2Ratio\":{d:.3},\"checkedDivOk\":{s},\"branchingFallbackOk\":{s}}}\n",
        .{
            ecs.isa_dispatch.activeIsa().name(),
            if (host_has_avx2) "true" else "false",
            entity_count,
            frames,
            sha_vm,
            sha_v2,
            sha_av,
            chk_vm,
            chk_v2,
            chk_av,
            vm_ms,
            aot_v2_ms,
            aot_avx2_ms,
            vm_ms / @max(0.001, aot_v2_ms),
            vm_ms / @max(0.001, aot_avx2_ms),
            if (checked_div_ok) "true" else "false",
            if (branching_ok) "true" else "false",
        },
    );
    const stdout_file = std.Io.File.stdout();
    var wbuf: [4096]u8 = undefined;
    var writer = stdout_file.writer(io, &wbuf);
    try writer.interface.writeAll(out.items);
    try writer.interface.flush();
}
