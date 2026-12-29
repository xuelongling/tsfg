// SPDX-License-Identifier: MIT
//! E5 Comprehensive Zig Unit & Concurrency Tests:
//!   1. `With<T>` / `Without<T>` exact archetype filtering & zero spurious conflict edges;
//!   2. `Changed<T>` O(1) steady-frame chunk skipping, partial-chunk S3 tweak wake-up,
//!      rolled-back tweak non-dirtying, and `Write<T>` wave ordering;
//!   3. 1-thread vs 8-thread deterministic equivalence across 100 frames of heavy concurrent
//!      `CommandBuffer` (`spawn`/`despawn`/`addComponent`/`removeComponent`) -> bit-exact
//!      `EntityHandle` generations, SoA/AoS sync, and world state SHA-256 digest;
//!   4. Adversarial stale-handle / double-despawn / bogus-pending-handle / invalid-op rejection;
//!   5. C-ABI `tsfg_ecs_*` host exports (`change_tick`, `CommandBuffer` replay, world digest).
const std = @import("std");
const ecs = @import("../ecs-jobs.zig");

const DynamicEcsWorld = ecs.DynamicEcsWorld;
const EntityHandle = ecs.EntityHandle;
const PersistentThreadPool = ecs.PersistentThreadPool;
const SystemDesc = ecs.SystemDesc;
const ChunkBatchOp = ecs.ChunkBatchOp;
const ChunkKernelCtx = ecs.ChunkKernelCtx;
const BatchExecOutcome = ecs.BatchExecOutcome;
const EcsError = ecs.EcsError;
const ComponentPayload = ecs.ComponentPayload;
const WaveCommandQueue = ecs.WaveCommandQueue;

test "E5 With/Without exact archetype filtering and zero spurious write-conflict edges" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const pos_id = try world.registerComponentSchema("Pos", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const vel_id = try world.registerComponentSchema("Vel", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });
    const alive_id = try world.registerComponentSchema("Alive", &.{
        .{ .name = "ticks", .kind = .i32 },
    });
    const dead_id = try world.registerComponentSchema("Dead", &.{
        .{ .name = "reason", .kind = .u8 },
    });

    const m_pos = DynamicEcsWorld.maskFor(pos_id);
    const m_vel = DynamicEcsWorld.maskFor(vel_id);
    const m_alive = DynamicEcsWorld.maskFor(alive_id);
    const m_dead = DynamicEcsWorld.maskFor(dead_id);

    var alive_only: [100]EntityHandle = undefined;
    var alive_and_dead: [100]EntityHandle = undefined;
    var dead_only: [100]EntityHandle = undefined;
    var plain: [100]EntityHandle = undefined;

    for (0..100) |i| {
        const fi: f32 = @floatFromInt(i);
        alive_only[i] = try world.spawn(m_pos | m_vel | m_alive);
        try world.setFieldF32(alive_only[i], pos_id, 0, fi);
        try world.setFieldF32(alive_only[i], vel_id, 0, 2.0);
        try world.setFieldI32(alive_only[i], alive_id, 0, 10);

        alive_and_dead[i] = try world.spawn(m_pos | m_vel | m_alive | m_dead);
        try world.setFieldF32(alive_and_dead[i], pos_id, 0, fi);
        try world.setFieldF32(alive_and_dead[i], vel_id, 0, 2.0);
        try world.setFieldI32(alive_and_dead[i], alive_id, 0, 10);

        dead_only[i] = try world.spawn(m_pos | m_vel | m_dead);
        try world.setFieldF32(dead_only[i], pos_id, 0, fi);
        try world.setFieldF32(dead_only[i], vel_id, 0, 2.0);

        plain[i] = try world.spawn(m_pos | m_vel);
        try world.setFieldF32(plain[i], pos_id, 0, fi);
        try world.setFieldF32(plain[i], vel_id, 0, 2.0);
    }

    // System 0: Write<Pos>, Read<Vel>, With<Alive>, Without<Dead>
    // System 1: Write<Alive> (MUST NOT conflict with System 0's With<Alive>!)
    const move_ops = [_]ChunkBatchOp{
        .{ .kind = .f32_scale_add, .dst = .{ .access_idx = 0, .field_idx = 0 }, .a = .{ .access_idx = 1, .field_idx = 0 }, .param_idx = 0 },
    };
    const tick_ops = [_]ChunkBatchOp{
        .{ .kind = .i32_add_const, .dst = .{ .access_idx = 0, .field_idx = 0 }, .a = .{ .access_idx = 0, .field_idx = 0 }, .param_idx = 0 },
    };
    const systems = [_]SystemDesc{
        .{
            .name = "move_alive_not_dead",
            .accesses = &.{
                .{ .comp_id = pos_id, .access = .write },
                .{ .comp_id = vel_id, .access = .read },
            },
            .with_components = &.{alive_id},
            .without_components = &.{dead_id},
            .params_f32 = &.{0.5},
            .kernel = .{ .bytecode_ops = &move_ops },
        },
        .{
            .name = "tick_alive",
            .accesses = &.{
                .{ .comp_id = alive_id, .access = .write },
            },
            .params_i32 = &.{1},
            .kernel = .{ .bytecode_ops = &tick_ops },
        },
    };

    var sched = try ecs.buildConflictGraphSchedule(allocator, &systems);
    defer sched.deinit();

    // Zero spurious conflict edges on With<Alive> -> BOTH systems run concurrently in Wave 0!
    try std.testing.expectEqual(@as(usize, 0), sched.conflicts.len);
    try std.testing.expectEqual(@as(usize, 1), sched.waves.len);
    try std.testing.expectEqual(@as(usize, 2), sched.waves[0].len);

    const pool = try PersistentThreadPool.create(allocator, 4);
    defer pool.deinit();

    const st = try ecs.executeSchedule(&world, pool, &sched, null);
    try std.testing.expect(!st.trapped);
    try std.testing.expectEqual(@as(usize, 1), st.waves_executed);
    try std.testing.expectEqual(@as(usize, 0), ecs.countSoaPackedMismatches(&world));

    for (0..100) |i| {
        const fi: f32 = @floatFromInt(i);
        // Only Alive & !Dead moved by +1.0!
        try std.testing.expectEqual(fi + 1.0, try world.getFieldF32(alive_only[i], pos_id, 0));
        try std.testing.expectEqual(@as(i32, 11), try world.getFieldI32(alive_only[i], alive_id, 0));
        // Alive & Dead: Pos untouched, Alive incremented in parallel!
        try std.testing.expectEqual(fi, try world.getFieldF32(alive_and_dead[i], pos_id, 0));
        try std.testing.expectEqual(@as(i32, 11), try world.getFieldI32(alive_and_dead[i], alive_id, 0));
        // Dead-only & plain: Pos untouched!
        try std.testing.expectEqual(fi, try world.getFieldF32(dead_only[i], pos_id, 0));
        try std.testing.expectEqual(fi, try world.getFieldF32(plain[i], pos_id, 0));
    }
}

test "E5 Changed<T> skips 100% unchanged chunks on steady frames and triggers immediately on S3 tweak or Write<T>" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const pos_id = try world.registerComponentSchema("Pos", &.{.{ .name = "x", .kind = .f32 }});
    const cfg_id = try world.registerComponentSchema("Config", &.{
        .{ .name = "boost", .kind = .f32 },
        .{ .name = "mode", .kind = .u8 },
    });

    const mask = DynamicEcsWorld.maskFor(pos_id) | DynamicEcsWorld.maskFor(cfg_id);
    // 192 entities = 3 full chunks (CHUNK_CAP = 64): chunk 0 (0..63), chunk 1 (64..127), chunk 2 (128..191)
    var handles: [192]EntityHandle = undefined;
    for (0..192) |i| {
        handles[i] = try world.spawn(mask);
        try world.setFieldF32(handles[i], pos_id, 0, 10.0);
        try world.setFieldF32(handles[i], cfg_id, 0, 2.0);
        try world.setFieldValue(handles[i], cfg_id, 1, .{ .u8 = 1 });
    }

    const sync_ops = [_]ChunkBatchOp{
        .{ .kind = .f32_add, .dst = .{ .access_idx = 0, .field_idx = 0 }, .a = .{ .access_idx = 0, .field_idx = 0 }, .b = .{ .access_idx = 1, .field_idx = 0 } },
    };
    const sync_sys = [_]SystemDesc{
        .{
            .name = "apply_changed_cfg",
            .accesses = &.{
                .{ .comp_id = pos_id, .access = .write },
                .{ .comp_id = cfg_id, .access = .read },
            },
            .changed_components = &.{cfg_id},
            .kernel = .{ .bytecode_ops = &sync_ops },
        },
    };

    var sched = try ecs.buildConflictGraphSchedule(allocator, &sync_sys);
    defer sched.deinit();

    const pool = try PersistentThreadPool.create(allocator, 4);
    defer pool.deinit();

    // Frame 1: newly spawned entities -> all 3 chunks match Changed<Config>
    const st1 = try ecs.executeSchedule(&world, pool, &sched, null);
    try std.testing.expectEqual(@as(usize, 3), st1.chunks_processed);
    try std.testing.expectEqual(@as(usize, 0), st1.chunks_skipped_unchanged);
    try std.testing.expectEqual(@as(f32, 12.0), try world.getFieldF32(handles[0], pos_id, 0));
    try std.testing.expectEqual(@as(f32, 12.0), try world.getFieldF32(handles[70], pos_id, 0));
    try std.testing.expectEqual(@as(f32, 12.0), try world.getFieldF32(handles[150], pos_id, 0));

    // Frame 2: steady frame -> 100% of unchanged chunks skipped in O(1)!
    const st2 = try ecs.executeSchedule(&world, pool, &sched, null);
    try std.testing.expectEqual(@as(usize, 0), st2.chunks_processed);
    try std.testing.expectEqual(@as(usize, 3), st2.chunks_skipped_unchanged);

    // Failed S3 transactional tweak MUST NOT dirty change_tick or columns!
    const tick_before_fail = world.currentTick();
    const bad_tweak = [_]ecs.ComponentFieldTweak{
        .{ .entity = handles[70], .component_name = "Config", .field_name = "boost", .value = .{ .float = 5.0 } },
        .{ .entity = handles[70], .component_name = "Config", .field_name = "mode", .value = .{ .int = 300 } },
    };
    try std.testing.expectError(error.TweakTypeRange, world.applyComponentTweaks(&bad_tweak));
    try std.testing.expectEqual(tick_before_fail, world.currentTick());

    const st3 = try ecs.executeSchedule(&world, pool, &sched, null);
    try std.testing.expectEqual(@as(usize, 0), st3.chunks_processed);
    try std.testing.expectEqual(@as(usize, 3), st3.chunks_skipped_unchanged);

    // Valid S3 tweak mutating Config ONLY on entity 70 (in chunk 1) -> ONLY chunk 1 triggers!
    const good_tweak = [_]ecs.ComponentFieldTweak{
        .{ .entity = handles[70], .component_name = "Config", .field_name = "boost", .value = .{ .float = 5.0 } },
    };
    const tx = try world.applyComponentTweaksWithStats(&good_tweak);
    try std.testing.expect(tx.change_tick > tick_before_fail);

    const st4 = try ecs.executeSchedule(&world, pool, &sched, null);
    try std.testing.expectEqual(@as(usize, 1), st4.chunks_processed);
    try std.testing.expectEqual(@as(usize, 2), st4.chunks_skipped_unchanged);
    try std.testing.expectEqual(@as(f32, 12.0), try world.getFieldF32(handles[0], pos_id, 0));
    try std.testing.expectEqual(@as(f32, 17.0), try world.getFieldF32(handles[70], pos_id, 0));
    try std.testing.expectEqual(@as(f32, 12.0), try world.getFieldF32(handles[150], pos_id, 0));

    // Frame 5: steady again -> 100% skipped!
    const st5 = try ecs.executeSchedule(&world, pool, &sched, null);
    try std.testing.expectEqual(@as(usize, 0), st5.chunks_processed);
    try std.testing.expectEqual(@as(usize, 3), st5.chunks_skipped_unchanged);

    // Write<Config> system in Wave 0 automatically orders before Changed<Config> system in Wave 1 and wakes all 3 chunks!
    const bump_cfg_ops = [_]ChunkBatchOp{
        .{ .kind = .f32_add_scalar, .dst = .{ .access_idx = 0, .field_idx = 0 }, .a = .{ .access_idx = 0, .field_idx = 0 }, .param_idx = 0 },
    };
    const two_sys = [_]SystemDesc{
        .{
            .name = "bump_cfg",
            .accesses = &.{.{ .comp_id = cfg_id, .access = .write }},
            .params_f32 = &.{1.0},
            .kernel = .{ .bytecode_ops = &bump_cfg_ops },
        },
        .{
            .name = "react_cfg",
            .accesses = &.{
                .{ .comp_id = pos_id, .access = .write },
                .{ .comp_id = cfg_id, .access = .read },
            },
            .changed_components = &.{cfg_id},
            .initial_last_seen_tick = world.currentTick(),
            .kernel = .{ .bytecode_ops = &sync_ops },
        },
    };
    var sched2 = try ecs.buildConflictGraphSchedule(allocator, &two_sys);
    defer sched2.deinit();
    try std.testing.expectEqual(@as(usize, 2), sched2.waves.len);
    try std.testing.expectEqual(@as(usize, 1), sched2.conflicts.len);

    const st6 = try ecs.executeSchedule(&world, pool, &sched2, null);
    try std.testing.expectEqual(@as(usize, 6), st6.chunks_processed); // 3 from bump_cfg + 3 from react_cfg
    try std.testing.expectEqual(@as(usize, 0), st6.chunks_skipped_unchanged);
    try std.testing.expectEqual(@as(f32, 15.0), try world.getFieldF32(handles[0], pos_id, 0)); // 12 + (2 + 1)
    try std.testing.expectEqual(@as(f32, 23.0), try world.getFieldF32(handles[70], pos_id, 0)); // 17 + (5 + 1)
    try std.testing.expectEqual(@as(usize, 0), ecs.countSoaPackedMismatches(&world));
}

const SimEnv = struct {
    pos_id: u32,
    vel_id: u32,
    life_id: u32,
    buff_id: u32,
    tag_id: u32,
    frame: u32,
};

fn packF32Pair(a: f32, b: f32) [8]u8 {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u32, buf[0..4], @bitCast(a), .little);
    std.mem.writeInt(u32, buf[4..8], @bitCast(b), .little);
    return buf;
}

fn packI32(v: i32) [4]u8 {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(i32, &buf, v, .little);
    return buf;
}

fn simLifecycleCb(ctx: *const ChunkKernelCtx, raw: ?*anyopaque) EcsError!BatchExecOutcome {
    const env: *const SimEnv = @ptrCast(@alignCast(raw.?));
    const cmds = ctx.cmds orelse return error.InvalidSystemKernel;
    const px = try ctx.bound_columns[0].fieldSliceF32(0, ctx.row_count);
    const py = try ctx.bound_columns[0].fieldSliceF32(1, ctx.row_count);
    const vx = try ctx.bound_columns[1].fieldSliceF32(0, ctx.row_count);
    const vy = try ctx.bound_columns[1].fieldSliceF32(1, ctx.row_count);
    const ttl = try ctx.bound_columns[2].fieldSliceI32(0, ctx.row_count);

    const has_buff = (ctx.chunk.mask & DynamicEcsWorld.maskFor(env.buff_id)) != 0;
    const has_tag = (ctx.chunk.mask & DynamicEcsWorld.maskFor(env.tag_id)) != 0;

    for (0..ctx.row_count) |r| {
        const row_u32: u32 = @intCast(r);
        const e = ctx.chunk.entities[r];
        px[r] = px[r] + vx[r] * 0.25;
        py[r] = py[r] + vy[r] * 0.25;
        ttl[r] -= 1;

        if (ttl[r] <= 0) {
            try cmds.despawn(row_u32, e);
            // Spawn replacement entity and immediately attach Tag via pending placeholder handle!
            const new_pos = packF32Pair(px[r] * 0.5, py[r] * 0.5);
            const new_vel = packF32Pair(-vx[r], vy[r] + 0.5);
            const new_life = packI32(@intCast(4 + ((e.index +% env.frame) % 7)));
            const child = try cmds.spawn(row_u32, &[_]ComponentPayload{
                .{ .comp_id = env.pos_id, .bytes = &new_pos },
                .{ .comp_id = env.vel_id, .bytes = &new_vel },
                .{ .comp_id = env.life_id, .bytes = &new_life },
            });
            const tag_bytes = packI32(@intCast((e.index ^ env.frame) & 0xff));
            try cmds.addComponent(row_u32, child, env.tag_id, &tag_bytes);
            if (((e.index +% env.frame) & 3) == 0) {
                const buff_bytes = packI32(3);
                try cmds.addComponent(row_u32, child, env.buff_id, &buff_bytes);
            }
            // Intentional duplicate despawn on same handle to stress deterministic stale rejection
            if ((e.index & 7) == 0) {
                try cmds.despawn(row_u32, e);
            }
        } else {
            if (!has_buff and ((e.index +% env.frame) % 5) == 0) {
                const buff_bytes = packI32(4);
                try cmds.addComponent(row_u32, e, env.buff_id, &buff_bytes);
            } else if (has_buff and ((e.index +% env.frame) % 7) == 0) {
                try cmds.removeComponent(row_u32, e, env.buff_id);
            }
            if (has_tag and ((e.index +% env.frame) % 11) == 0) {
                try cmds.removeComponent(row_u32, e, env.tag_id);
            }
        }
    }
    return .{ .processed = ctx.row_count, .used_simd = false };
}

fn simBuffDecayCb(ctx: *const ChunkKernelCtx, raw: ?*anyopaque) EcsError!BatchExecOutcome {
    const env: *const SimEnv = @ptrCast(@alignCast(raw.?));
    const cmds = ctx.cmds orelse return error.InvalidSystemKernel;
    const power = try ctx.bound_columns[0].fieldSliceI32(0, ctx.row_count);
    for (0..ctx.row_count) |r| {
        power[r] -= 1;
        if (power[r] <= 0) {
            try cmds.removeComponent(@intCast(r), ctx.chunk.entities[r], env.buff_id);
        }
    }
    return .{ .processed = ctx.row_count, .used_simd = false };
}

fn runDeterministic100FrameSim(
    allocator: std.mem.Allocator,
    workers: usize,
    deterministic_mode: bool,
) !struct {
    digest: [32]u8,
    snapshot: []u8,
    live_count: usize,
    record_count: usize,
    replayed_cmds: usize,
    stale_rejected: usize,
    soa_mismatches: usize,
} {
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const pos_id = try world.registerComponentSchema("Pos", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const vel_id = try world.registerComponentSchema("Vel", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });
    const life_id = try world.registerComponentSchema("Life", &.{
        .{ .name = "ttl", .kind = .i32 },
    });
    const buff_id = try world.registerComponentSchema("Buff", &.{
        .{ .name = "power", .kind = .i32 },
    });
    const tag_id = try world.registerComponentSchema("Tag", &.{
        .{ .name = "kind", .kind = .i32 },
    });

    const base_mask = DynamicEcsWorld.maskFor(pos_id) | DynamicEcsWorld.maskFor(vel_id) | DynamicEcsWorld.maskFor(life_id);
    // 320 initial entities = 5 full chunks so 8 worker threads steal and process chunks concurrently
    for (0..320) |i| {
        const extra = if ((i % 3) == 0) DynamicEcsWorld.maskFor(buff_id) else 0;
        const e = try world.spawn(base_mask | extra);
        const fi: f32 = @floatFromInt(i);
        try world.setFieldF32(e, pos_id, 0, fi * 0.5);
        try world.setFieldF32(e, pos_id, 1, -fi * 0.25);
        try world.setFieldF32(e, vel_id, 0, @floatFromInt(@as(i32, @intCast((i % 9))) - 4));
        try world.setFieldF32(e, vel_id, 1, @floatFromInt(@as(i32, @intCast((i % 7))) - 3));
        try world.setFieldI32(e, life_id, 0, @intCast(2 + (i % 6)));
        if (extra != 0) try world.setFieldI32(e, buff_id, 0, @intCast(2 + (i % 4)));
    }

    var env = SimEnv{
        .pos_id = pos_id,
        .vel_id = vel_id,
        .life_id = life_id,
        .buff_id = buff_id,
        .tag_id = tag_id,
        .frame = 0,
    };

    const systems = [_]SystemDesc{
        .{
            .name = "lifecycle_sys",
            .accesses = &.{
                .{ .comp_id = pos_id, .access = .write },
                .{ .comp_id = vel_id, .access = .read },
                .{ .comp_id = life_id, .access = .write },
            },
            .uses_command_buffer = true,
            .kernel = .{ .callback = .{ .func = simLifecycleCb, .user_data = &env } },
        },
        .{
            .name = "buff_decay_sys",
            .accesses = &.{
                .{ .comp_id = buff_id, .access = .write },
            },
            // With<Life> + Without<Tag> introduces ZERO conflict with lifecycle_sys's Write<Life>!
            .with_components = &.{life_id},
            .without_components = &.{tag_id},
            .uses_command_buffer = true,
            .kernel = .{ .callback = .{ .func = simBuffDecayCb, .user_data = &env } },
        },
    };

    var sched = try ecs.buildConflictGraphSchedule(allocator, &systems);
    defer sched.deinit();
    // Both systems run concurrently in Wave 0!
    try std.testing.expectEqual(@as(usize, 1), sched.waves.len);
    try std.testing.expectEqual(@as(usize, 0), sched.conflicts.len);

    const pool = try PersistentThreadPool.createWithMode(allocator, workers, deterministic_mode);
    defer pool.deinit();

    var replayed_cmds: usize = 0;
    var stale_rejected: usize = 0;
    for (0..100) |f| {
        env.frame = @intCast(f);
        const st = try ecs.executeSchedule(&world, pool, &sched, null);
        try std.testing.expect(!st.trapped);
        replayed_cmds += st.commands_replayed;
        stale_rejected += st.commands_rejected_stale;
    }

    const digest = ecs.computeWorldStateDigest(&world);
    const snap = try world.serialize(allocator);
    return .{
        .digest = digest,
        .snapshot = snap,
        .live_count = world.live_count,
        .record_count = world.records.items.len,
        .replayed_cmds = replayed_cmds,
        .stale_rejected = stale_rejected,
        .soa_mismatches = ecs.countSoaPackedMismatches(&world),
    };
}

test "E5 1-thread vs 8-thread deterministic equivalence across 100 frames of heavy CommandBuffer churn" {
    const allocator = std.testing.allocator;
    const run1 = try runDeterministic100FrameSim(allocator, 1, true);
    defer allocator.free(run1.snapshot);
    const run8 = try runDeterministic100FrameSim(allocator, 8, false);
    defer allocator.free(run8.snapshot);

    // Ensure heavy real structural churn occurred across 100 frames
    try std.testing.expect(run1.replayed_cmds > 5000);
    try std.testing.expect(run1.stale_rejected > 100);
    try std.testing.expectEqual(@as(usize, 0), run1.soa_mismatches);
    try std.testing.expectEqual(@as(usize, 0), run8.soa_mismatches);

    // 1-thread and 8-thread runs MUST match identically on counts, generations, component bytes & SHA-256!
    try std.testing.expectEqual(run1.live_count, run8.live_count);
    try std.testing.expectEqual(run1.record_count, run8.record_count);
    try std.testing.expectEqual(run1.replayed_cmds, run8.replayed_cmds);
    try std.testing.expectEqual(run1.stale_rejected, run8.stale_rejected);
    try std.testing.expectEqualSlices(u8, &run1.digest, &run8.digest);
    try std.testing.expectEqualSlices(u8, run1.snapshot, run8.snapshot);
}

test "E5 Adversarial CommandBuffer rejects stale handles, double-despawn, bogus pending handles & invalid ops with zero corruption" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const pos_id = try world.registerComponentSchema("Pos", &.{.{ .name = "x", .kind = .f32 }});
    const buff_id = try world.registerComponentSchema("Buff", &.{.{ .name = "lvl", .kind = .i32 }});

    const e1 = try world.spawn(DynamicEcsWorld.maskFor(pos_id));
    try world.setFieldF32(e1, pos_id, 0, 42.0);
    try world.despawn(e1);

    // Reuse slot e1.index with bumped generation -> e1 is now STALE!
    const e2 = try world.spawn(DynamicEcsWorld.maskFor(pos_id));
    try std.testing.expectEqual(e1.index, e2.index);
    try std.testing.expect(e2.generation != e1.generation);
    try world.setFieldF32(e2, pos_id, 0, 99.0);

    const e3 = try world.spawn(DynamicEcsWorld.maskFor(pos_id));
    try world.setFieldF32(e3, pos_id, 0, 77.0);

    var queue = try WaveCommandQueue.init(allocator, 4);
    defer queue.deinit();

    const buff_bytes = packI32(7);
    // Record out-of-order across workers 3, 1, 0, 2 to also verify composite-key sorting!
    var rec3 = queue.recorderForWorker(3, 0, 1);
    try rec3.addComponent(0, e1, buff_id, &buff_bytes); // stale addComponent -> rejected
    try rec3.removeComponent(1, e1, pos_id); // stale removeComponent -> rejected
    try rec3.despawn(2, e1); // stale despawn -> rejected
    // Bogus pending handle never spawned in this wave
    const bogus_pending = EntityHandle{ .index = 0x00FF_1234, .generation = ecs.PENDING_HANDLE_GENERATION };
    try rec3.addComponent(3, bogus_pending, buff_id, &buff_bytes); // rejected stale
    // Invalid empty spawn & remove sole component of e2
    _ = try rec3.spawn(4, &.{}); // rejected invalid
    try rec3.removeComponent(5, e2, pos_id); // rejected invalid (would leave empty mask)

    // Worker 1 despawns e3 at row 6, Worker 2 tries to addComponent & despawn e3 at row 7 (sorts AFTER row 6!)
    var rec2 = queue.recorderForWorker(2, 0, 1);
    try rec2.addComponent(7, e3, buff_id, &buff_bytes);
    try rec2.despawn(7, e3);
    var rec1 = queue.recorderForWorker(1, 0, 1);
    try rec1.despawn(6, e3);

    const rstats = try queue.replayDeterministic(&world);
    try std.testing.expectEqual(@as(usize, 9), rstats.recorded);
    try std.testing.expectEqual(@as(usize, 1), rstats.despawned);
    try std.testing.expectEqual(@as(usize, 6), rstats.rejected_stale); // 4 from e1/bogus + 2 on e3 after row 6 despawn
    try std.testing.expectEqual(@as(usize, 2), rstats.rejected_invalid); // empty spawn + remove sole component

    // e2 MUST remain 100% intact with zero corruption!
    try std.testing.expectEqual(@as(usize, 1), world.live_count);
    try std.testing.expectEqual(@as(f32, 99.0), try world.getFieldF32(e2, pos_id, 0));
    try std.testing.expect(!(try world.hasComponent(e2, buff_id)));
    try std.testing.expectError(error.StaleEntity, world.getFieldF32(e1, pos_id, 0));
    try std.testing.expectError(error.StaleEntity, world.getFieldF32(e3, pos_id, 0));
    try std.testing.expectEqual(@as(usize, 0), ecs.countSoaPackedMismatches(&world));
}

test {
    _ = @import("tests-s7-host-jobs.zig");
    _ = @import("tests-s6-schema-migrate.zig");
}
