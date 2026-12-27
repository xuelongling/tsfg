// SPDX-License-Identifier: MIT
//! Guardrail micro-benchmark `ecs-fragmented-sub32`:
//! Benchmarks `2,000` fragmented Archetypes each containing `4..24` entities (`< 32` short-chunk
//! circuit-breaker threshold) across BOTH `integrate` (`vcol_scale_add_f32` chain) and
//! `branchingClamp` (`ecs_tile_loop`), verifying bit-for-bit parity and `>= 1.00x` vs scalar fallback.
const std = @import("std");
const rt = @import("rt");

const bc = rt.bytecode;
const vm = rt.vm;
const core_rt = rt.core_rt;
const platform = rt.platform;

fn ticksToMs(ticks: i64, freq: i64) f64 {
    return @as(f64, @floatFromInt(@max(@as(i64, 1), ticks))) * 1000.0 / @as(f64, @floatFromInt(@max(@as(i64, 1), freq)));
}

fn benchFn(
    inst: *vm.VmInstance,
    fid: [32]u8,
    cids_on: []const u32,
    cids_off: []const u32,
    dt_val: vm.TypedVal,
    frames: usize,
    repeats: usize,
    alloc: std.mem.Allocator,
    freq: i64,
) !struct { on_ms: f64, off_ms: f64 } {
    const lim_on = vm.RequestLimits{
        .semantic_fuel = 1000,
        .physical_instructions = 100_000,
        .use_superinstructions = true,
        .enable_tile_simd = true,
    };
    const lim_off = vm.RequestLimits{
        .semantic_fuel = 1000,
        .physical_instructions = 100_000,
        .use_superinstructions = true,
        .enable_tile_simd = false,
    };

    for (cids_on) |cid| {
        const res = inst.callFunction(fid, &.{ vm.TypedVal.fromI32(@intCast(cid)), dt_val }, lim_on, null);
        if (res.status != .ok) return error.WarmupOnFailed;
    }
    for (cids_off) |cid| {
        const res = inst.callFunction(fid, &.{ vm.TypedVal.fromI32(@intCast(cid)), dt_val }, lim_off, null);
        if (res.status != .ok) return error.WarmupOffFailed;
    }

    const on_samples = try alloc.alloc(f64, repeats);
    defer alloc.free(on_samples);
    const off_samples = try alloc.alloc(f64, repeats);
    defer alloc.free(off_samples);

    for (0..repeats) |ri| {
        const t0 = platform.monotonicTicks();
        for (0..frames) |_| {
            for (cids_on) |cid| {
                const res = inst.callFunction(fid, &.{ vm.TypedVal.fromI32(@intCast(cid)), dt_val }, lim_on, null);
                if (res.status != .ok) return error.TileOnFailed;
            }
        }
        const t1 = platform.monotonicTicks();
        for (0..frames) |_| {
            for (cids_off) |cid| {
                const res = inst.callFunction(fid, &.{ vm.TypedVal.fromI32(@intCast(cid)), dt_val }, lim_off, null);
                if (res.status != .ok) return error.ScalarOffFailed;
            }
        }
        const t2 = platform.monotonicTicks();
        on_samples[ri] = ticksToMs(t1 - t0, freq);
        off_samples[ri] = ticksToMs(t2 - t1, freq);
    }

    std.mem.sort(f64, on_samples, {}, std.sort.asc(f64));
    std.mem.sort(f64, off_samples, {}, std.sort.asc(f64));
    return .{
        .on_ms = on_samples[repeats / 2],
        .off_ms = off_samples[repeats / 2],
    };
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return error.InvalidArgs;
    const tbc_path = args[1];
    const num_archetypes: usize = if (args.len >= 3) try std.fmt.parseInt(usize, args[2], 10) else 2000;
    const frames: usize = if (args.len >= 4) try std.fmt.parseInt(usize, args[3], 10) else 30;
    const repeats: usize = if (args.len >= 5) try std.fmt.parseInt(usize, args[4], 10) else 7;

    const tbc_bytes = try std.Io.Dir.cwd().readFileAlloc(io, tbc_path, alloc, .limited(16 * 1024 * 1024));
    defer alloc.free(tbc_bytes);
    var mod = try bc.verifyAndPredecode(alloc, tbc_bytes, null);
    defer mod.deinit();

    const int_idx = mod.findFunctionByName("integrate") orelse return error.MissingIntegrate;
    const br_idx = mod.findFunctionByName("branchingClamp") orelse return error.MissingBranchingClamp;
    const int_fid = mod.functions[int_idx].function_id;
    const br_fid = mod.functions[br_idx].function_id;

    const r06 = try core_rt.R06Runtime.create(alloc, 4 * 1024 * 1024, 4096);
    defer r06.destroy();
    const inst = try vm.VmInstance.create(r06, &mod, &r06.capabilities, .{});
    defer inst.destroy();

    const backing_on = try alloc.alignedAlloc([24]f32, .@"16", num_archetypes * 4);
    defer alloc.free(backing_on);
    const backing_off = try alloc.alignedAlloc([24]f32, .@"16", num_archetypes * 4);
    defer alloc.free(backing_off);
    const fbs_on = try alloc.alloc([4][]align(16) u8, num_archetypes);
    defer alloc.free(fbs_on);
    const fbs_off = try alloc.alloc([4][]align(16) u8, num_archetypes);
    defer alloc.free(fbs_off);
    const cols_on = try alloc.alloc([2]vm.EcsColSlice, num_archetypes);
    defer alloc.free(cols_on);
    const cols_off = try alloc.alloc([2]vm.EcsColSlice, num_archetypes);
    defer alloc.free(cols_off);
    const ctxs_on = try alloc.alloc(vm.EcsChunkContext, num_archetypes);
    defer alloc.free(ctxs_on);
    const ctxs_off = try alloc.alloc(vm.EcsChunkContext, num_archetypes);
    defer alloc.free(ctxs_off);
    const cids_on = try alloc.alloc(u32, num_archetypes);
    defer alloc.free(cids_on);
    const cids_off = try alloc.alloc(u32, num_archetypes);
    defer alloc.free(cids_off);

    const kinds2 = [_]vm.EcsColKind{ .f32, .f32 };
    for (0..num_archetypes) |ai| {
        const cnt: usize = 4 + (ai % 21); // strictly 4..24 (< 32)
        for (0..cnt) |r| {
            const px: f32 = @floatFromInt((ai + r) % 64);
            const py: f32 = @floatFromInt((ai * 3 + r) % 64);
            backing_on[ai * 4 + 0][r] = px;
            backing_on[ai * 4 + 1][r] = py;
            backing_on[ai * 4 + 2][r] = 0.5;
            backing_on[ai * 4 + 3][r] = -0.25;
            backing_off[ai * 4 + 0][r] = px;
            backing_off[ai * 4 + 1][r] = py;
            backing_off[ai * 4 + 2][r] = 0.5;
            backing_off[ai * 4 + 3][r] = -0.25;
        }
        fbs_on[ai] = .{
            @alignCast(std.mem.sliceAsBytes(backing_on[ai * 4 + 0][0..cnt])),
            @alignCast(std.mem.sliceAsBytes(backing_on[ai * 4 + 1][0..cnt])),
            @alignCast(std.mem.sliceAsBytes(backing_on[ai * 4 + 2][0..cnt])),
            @alignCast(std.mem.sliceAsBytes(backing_on[ai * 4 + 3][0..cnt])),
        };
        fbs_off[ai] = .{
            @alignCast(std.mem.sliceAsBytes(backing_off[ai * 4 + 0][0..cnt])),
            @alignCast(std.mem.sliceAsBytes(backing_off[ai * 4 + 1][0..cnt])),
            @alignCast(std.mem.sliceAsBytes(backing_off[ai * 4 + 2][0..cnt])),
            @alignCast(std.mem.sliceAsBytes(backing_off[ai * 4 + 3][0..cnt])),
        };
        cols_on[ai] = .{
            .{ .ptr = fbs_on[ai][0].ptr, .stride = 8, .row_count = cnt, .writable = true, .field_kinds = &kinds2, .soa_field_buffers = fbs_on[ai][0..2] },
            .{ .ptr = fbs_on[ai][2].ptr, .stride = 8, .row_count = cnt, .writable = false, .field_kinds = &kinds2, .soa_field_buffers = fbs_on[ai][2..4] },
        };
        cols_off[ai] = .{
            .{ .ptr = fbs_off[ai][0].ptr, .stride = 8, .row_count = cnt, .writable = true, .field_kinds = &kinds2, .soa_field_buffers = fbs_off[ai][0..2] },
            .{ .ptr = fbs_off[ai][2].ptr, .stride = 8, .row_count = cnt, .writable = false, .field_kinds = &kinds2, .soa_field_buffers = fbs_off[ai][2..4] },
        };
        ctxs_on[ai] = .{ .cols = &cols_on[ai], .row_count = cnt };
        ctxs_off[ai] = .{ .cols = &cols_off[ai], .row_count = cnt };
        cids_on[ai] = try inst.registerEcsChunk(&ctxs_on[ai]);
        cids_off[ai] = try inst.registerEcsChunk(&ctxs_off[ai]);
    }

    const dt_val = vm.TypedVal.fromF32Bits(@bitCast(@as(f32, 0.015625)));
    const freq = platform.ticksPerSecond();

    const int_res = try benchFn(inst, int_fid, cids_on, cids_off, dt_val, frames, repeats, alloc, freq);
    var int_parity = true;
    for (0..num_archetypes) |ai| {
        const cnt: usize = 4 + (ai % 21);
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(backing_on[ai * 4 + 0][0..cnt]), std.mem.sliceAsBytes(backing_off[ai * 4 + 0][0..cnt])) or
            !std.mem.eql(u8, std.mem.sliceAsBytes(backing_on[ai * 4 + 1][0..cnt]), std.mem.sliceAsBytes(backing_off[ai * 4 + 1][0..cnt])))
        {
            int_parity = false;
            break;
        }
    }

    // Re-seed identically for `branchingClamp`
    for (0..num_archetypes) |ai| {
        const cnt: usize = 4 + (ai % 21);
        for (0..cnt) |r| {
            const px: f32 = @floatFromInt((ai + r) % 120);
            backing_on[ai * 4 + 0][r] = px;
            backing_on[ai * 4 + 2][r] = 4.0;
            backing_off[ai * 4 + 0][r] = px;
            backing_off[ai * 4 + 2][r] = 4.0;
        }
    }
    const br_res = try benchFn(inst, br_fid, cids_on, cids_off, vm.TypedVal.fromF32Bits(@bitCast(@as(f32, 0.5))), frames, repeats, alloc, freq);
    var br_parity = true;
    for (0..num_archetypes) |ai| {
        const cnt: usize = 4 + (ai % 21);
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(backing_on[ai * 4 + 0][0..cnt]), std.mem.sliceAsBytes(backing_off[ai * 4 + 0][0..cnt]))) {
            br_parity = false;
            break;
        }
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.print(
        alloc,
        "{{\"status\":\"ok\",\"archetypes\":{d},\"frames\":{d},\"repeats\":{d},\"integrateOnMs\":{d:.3},\"integrateOffMs\":{d:.3},\"integrateRatio\":{d:.4},\"integrateParityOk\":{s},\"branchingClampOnMs\":{d:.3},\"branchingClampOffMs\":{d:.3},\"branchingClampRatio\":{d:.4},\"branchingClampParityOk\":{s}}}\n",
        .{
            num_archetypes,
            frames,
            repeats,
            int_res.on_ms,
            int_res.off_ms,
            int_res.off_ms / @max(0.001, int_res.on_ms),
            if (int_parity) "true" else "false",
            br_res.on_ms,
            br_res.off_ms,
            br_res.off_ms / @max(0.001, br_res.on_ms),
            if (br_parity) "true" else "false",
        },
    );
    const stdout_file = std.Io.File.stdout();
    var wbuf: [1024]u8 = undefined;
    var writer = stdout_file.writer(io, &wbuf);
    try writer.interface.writeAll(out.items);
    try writer.interface.flush();
}
