// SPDX-License-Identifier: MIT
// Real tsfg SnapshotRing ReleaseFast benchmark (600 frames, 100,000 entities x 16 B = 1.6 MB).
// Reports us/frame & total ms for:
//   - pure CoW snapshot capture (0 mutations)
//   - 1-chunk (64-entity) mutated CoW
//   - 4,096-entity page (64-chunk) mutated CoW (apples-to-apples with 4,096-entity page-CoW refs)
const std = @import("std");
const rt = @import("rt");

const ecs = rt.ecs;
const platform = rt.platform;

const N: usize = 100_000;
const FRAMES: usize = 600;
const PAGE_SIZE: usize = 4096;
const NUM_PAGES: usize = (N + PAGE_SIZE - 1) / PAGE_SIZE; // 25
const RING_CAP: usize = 64;
const CHUNKS_PER_PAGE: usize = PAGE_SIZE / ecs.CHUNK_CAP; // 64 chunks * 64 entities = 4096

fn ticksToMs(ticks: i64, freq: i64) f64 {
    return @as(f64, @floatFromInt(@max(@as(i64, 1), ticks))) * 1000.0 /
        @as(f64, @floatFromInt(@max(@as(i64, 1), freq)));
}

fn seedWorld(alloc: std.mem.Allocator) !struct { world: ecs.DynamicEcsWorld, pos_id: u32, vel_id: u32 } {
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
    for (0..N) |i| {
        const e = try world.spawn(mask);
        const px: f32 = @as(f32, @floatFromInt(@as(i32, @intCast(i & 1023)) - 512)) * 0.25;
        const py: f32 = @as(f32, @floatFromInt(@as(i32, @intCast((i * 3) & 1023)) - 512)) * 0.125;
        try world.setFieldF32(e, pos_id, 0, px);
        try world.setFieldF32(e, pos_id, 1, py);
        try world.setFieldF32(e, vel_id, 0, 0.25);
        try world.setFieldF32(e, vel_id, 1, -0.125);
    }
    return .{ .world = world, .pos_id = pos_id, .vel_id = vel_id };
}

fn xorPosChecksum(world: *const ecs.DynamicEcsWorld, pos_id: u32) i32 {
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

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var frames: usize = FRAMES;
    var i_arg: usize = 1;
    while (i_arg < args.len) : (i_arg += 1) {
        if (std.mem.eql(u8, args[i_arg], "--frames") and i_arg + 1 < args.len) {
            i_arg += 1;
            frames = try std.fmt.parseInt(usize, args[i_arg], 10);
        } else if (std.mem.eql(u8, args[i_arg], "--smoke")) {
            frames = FRAMES;
        }
    }
    if (frames < 1) frames = 1;
    const freq = platform.ticksPerSecond();

    // 1. Pure CoW snapshot capture (0 mutations)
    var s_pure = try seedWorld(alloc);
    defer s_pure.world.deinit();
    var r_pure = try ecs.SnapshotRing.init(alloc, RING_CAP);
    defer r_pure.deinitWithWorld(&s_pure.world);
    const tp0 = platform.monotonicTicks();
    for (0..frames) |f| {
        try r_pure.snapshot(&s_pure.world, f + 1);
    }
    const tp1 = platform.monotonicTicks();
    const pure_ms = ticksToMs(tp1 - tp0, freq);

    // 2. 1-chunk (64-entity) mutated CoW
    var s_c1 = try seedWorld(alloc);
    defer s_c1.world.deinit();
    var r_c1 = try ecs.SnapshotRing.init(alloc, RING_CAP);
    defer r_c1.deinitWithWorld(&s_c1.world);
    const chunks_c1 = s_c1.world.archetypes.items[0].chunks.items;
    const tc0 = platform.monotonicTicks();
    for (0..frames) |f| {
        try r_c1.snapshot(&s_c1.world, f + 1);
        const ch = chunks_c1[f % chunks_c1.len];
        const col_idx = ch.findColumnIndex(s_c1.pos_id).?;
        try r_c1.prepareColumnWrite(&s_c1.world, ch, col_idx);
        const px = try ch.columns[col_idx].fieldSliceF32(0, ch.len);
        const py = try ch.columns[col_idx].fieldSliceF32(1, ch.len);
        for (0..ch.len) |row| {
            px[row] += 0.25;
            py[row] -= 0.125;
        }
    }
    const tc1 = platform.monotonicTicks();
    const c1_ms = ticksToMs(tc1 - tc0, freq);

    // 3. 4,096-entity page (64 consecutive chunks) mutated CoW
    var s_page = try seedWorld(alloc);
    defer s_page.world.deinit();
    var r_page = try ecs.SnapshotRing.init(alloc, RING_CAP);
    defer r_page.deinitWithWorld(&s_page.world);
    const chunks_pg = s_page.world.archetypes.items[0].chunks.items;
    const tpg0 = platform.monotonicTicks();
    for (0..frames) |f| {
        try r_page.snapshot(&s_page.world, f + 1);
        const page = f % NUM_PAGES;
        const c_start = page * CHUNKS_PER_PAGE;
        const c_end = @min(c_start + CHUNKS_PER_PAGE, chunks_pg.len);
        for (chunks_pg[c_start..c_end]) |ch| {
            const col_idx = ch.findColumnIndex(s_page.pos_id).?;
            try r_page.prepareColumnWrite(&s_page.world, ch, col_idx);
            const px = try ch.columns[col_idx].fieldSliceF32(0, ch.len);
            const py = try ch.columns[col_idx].fieldSliceF32(1, ch.len);
            for (0..ch.len) |row| {
                px[row] += 0.25;
                py[row] -= 0.125;
            }
        }
    }
    const tpg1 = platform.monotonicTicks();
    const page_ms = ticksToMs(tpg1 - tpg0, freq);
    const page_chk = xorPosChecksum(&s_page.world, s_page.pos_id);

    // Restore sanity check on oldest retained tick
    const oldest_tick: u64 = if (frames >= RING_CAP) frames - RING_CAP + 1 else 1;
    try r_page.restore(&s_page.world, oldest_tick);
    const restore_ok = (r_page.activeSnapshotCount() == 1);

    const f_frames: f64 = @floatFromInt(frames);
    var out_buf: [1024]u8 = undefined;
    const json = try std.fmt.bufPrint(
        &out_buf,
        "{{\"status\":\"ok\",\"entities\":{d},\"frames\":{d},\"ringCap\":{d},\"checksum\":{d},\"pureCowTotalMs\":{d:.4},\"pureCowUsPerFrame\":{d:.3},\"cow1ChunkTotalMs\":{d:.4},\"cow1ChunkUsPerFrame\":{d:.3},\"cow4096PageTotalMs\":{d:.4},\"cow4096PageUsPerFrame\":{d:.3},\"restoreOk\":{s}}}\n",
        .{
            N,
            frames,
            RING_CAP,
            page_chk,
            pure_ms,
            pure_ms * 1000.0 / f_frames,
            c1_ms,
            c1_ms * 1000.0 / f_frames,
            page_ms,
            page_ms * 1000.0 / f_frames,
            if (restore_ok) "true" else "false",
        },
    );
    const stdout = std.Io.File.stdout();
    var wbuf: [1024]u8 = undefined;
    var writer = stdout.writer(io, &wbuf);
    try writer.interface.writeAll(json);
    try writer.interface.flush();
}
