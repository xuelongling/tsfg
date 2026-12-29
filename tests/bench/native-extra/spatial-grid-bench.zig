// SPDX-License-Identifier: MIT
// Real tsfg SpatialGrid2D ReleaseFast benchmark (100,000 points in 256x256, cellSize=4.0,
// counting-sort rebuild + 1,000 queryRadius(r=12.0) calls).
const std = @import("std");
const rt = @import("rt");

const spatial_grid = rt.ecs.spatial_grid;
const platform = rt.platform;
const ValueArena = rt.core_rt.values.ValueArena;

const N: usize = 100_000;
const QUERIES: usize = 1_000;
const CELL_SIZE: f32 = 4.0;
const RADIUS: f32 = 12.0;

inline fn nextU32(s: *u32) u32 {
    var x = s.*;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    s.* = x;
    return x;
}

fn ticksToMs(ticks: i64, freq: i64) f64 {
    return @as(f64, @floatFromInt(@max(@as(i64, 1), ticks))) * 1000.0 /
        @as(f64, @floatFromInt(@max(@as(i64, 1), freq)));
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var warmup: usize = 1;
    var iters: usize = 5;
    var i_arg: usize = 1;
    while (i_arg < args.len) : (i_arg += 1) {
        if (std.mem.eql(u8, args[i_arg], "--warmup") and i_arg + 1 < args.len) {
            i_arg += 1;
            warmup = try std.fmt.parseInt(usize, args[i_arg], 10);
        } else if (std.mem.eql(u8, args[i_arg], "--iters") and i_arg + 1 < args.len) {
            i_arg += 1;
            iters = try std.fmt.parseInt(usize, args[i_arg], 10);
        } else if (std.mem.eql(u8, args[i_arg], "--smoke")) {
            warmup = 0;
            iters = 1;
        }
    }
    if (iters < 1) iters = 1;

    const xs = try alloc.alloc(f32, N);
    defer alloc.free(xs);
    const ys = try alloc.alloc(f32, N);
    defer alloc.free(ys);
    const hs = try alloc.alloc(u64, N);
    defer alloc.free(hs);
    const qx = try alloc.alloc(f32, QUERIES);
    defer alloc.free(qx);
    const qy = try alloc.alloc(f32, QUERIES);
    defer alloc.free(qy);

    var rng: u32 = 0x12345678;
    const scale: f32 = 1.0 / 256.0;
    for (0..N) |i| {
        xs[i] = @as(f32, @floatFromInt(nextU32(&rng) & 0xFFFF)) * scale;
        ys[i] = @as(f32, @floatFromInt(nextU32(&rng) & 0xFFFF)) * scale;
        hs[i] = spatial_grid.packEntityHandle(.{ .index = @intCast(i), .generation = 1 });
    }
    for (0..QUERIES) |q| {
        qx[q] = @as(f32, @floatFromInt(nextU32(&rng) & 0xFFFF)) * scale;
        qy[q] = @as(f32, @floatFromInt(nextU32(&rng) & 0xFFFF)) * scale;
    }

    var grid = try spatial_grid.SpatialGrid2D.init(alloc, CELL_SIZE);
    defer grid.deinit();
    var arena = try ValueArena.init(alloc, 1024 * 1024);
    defer arena.deinit();

    const freq = platform.ticksPerSecond();
    var total_hits: u64 = 0;

    for (0..warmup) |_| {
        try grid.rebuild(CELL_SIZE, xs, ys, hs);
        var hits: u64 = 0;
        for (0..QUERIES) |q| {
            arena.reset();
            const sh = try grid.queryRadius(qx[q], qy[q], RADIUS, &arena);
            hits += try arena.scratchHandleLen(sh);
        }
        total_hits = hits;
    }

    const rebuild_samples = try alloc.alloc(f64, iters);
    defer alloc.free(rebuild_samples);
    const query_samples = try alloc.alloc(f64, iters);
    defer alloc.free(query_samples);
    const total_samples_ns = try alloc.alloc(f64, iters);
    defer alloc.free(total_samples_ns);

    for (0..iters) |it| {
        const t0 = platform.monotonicTicks();
        try grid.rebuild(CELL_SIZE, xs, ys, hs);
        const t1 = platform.monotonicTicks();
        var hits: u64 = 0;
        for (0..QUERIES) |q| {
            arena.reset();
            const sh = try grid.queryRadius(qx[q], qy[q], RADIUS, &arena);
            hits += try arena.scratchHandleLen(sh);
        }
        const t2 = platform.monotonicTicks();
        total_hits = hits;
        const r_ms = ticksToMs(t1 - t0, freq);
        const q_ms = ticksToMs(t2 - t1, freq);
        rebuild_samples[it] = r_ms;
        query_samples[it] = q_ms;
        total_samples_ns[it] = (r_ms + q_ms) * 1e6;
    }

    const r_sorted = try alloc.dupe(f64, rebuild_samples);
    defer alloc.free(r_sorted);
    const q_sorted = try alloc.dupe(f64, query_samples);
    defer alloc.free(q_sorted);
    std.mem.sort(f64, r_sorted, {}, std.sort.asc(f64));
    std.mem.sort(f64, q_sorted, {}, std.sort.asc(f64));
    const med_r = r_sorted[iters / 2];
    const med_q = q_sorted[iters / 2];

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.print(alloc, "{{\"status\":\"ok\",\"checksum\":{d},\"totalHits\":{d},\"rebuildMs\":{d:.4},\"queryMs\":{d:.4},\"totalMs\":{d:.4},\"samplesNs\":[", .{
        @as(i32, @bitCast(@as(u32, @truncate(total_hits)))),
        total_hits,
        med_r,
        med_q,
        med_r + med_q,
    });
    for (total_samples_ns, 0..) |ns, idx| {
        if (idx > 0) try out.append(alloc, ',');
        try out.print(alloc, "{d:.2}", .{ns});
    }
    try out.appendSlice(alloc, "]}\n");

    const stdout = std.Io.File.stdout();
    var wbuf: [4096]u8 = undefined;
    var writer = stdout.writer(io, &wbuf);
    try writer.interface.writeAll(out.items);
    try writer.interface.flush();
}
