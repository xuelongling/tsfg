// SPDX-License-Identifier: MIT
//! Embedded R10 Unit, Borrow-Conflict, Dynamic SoA, Conflict-Graph & Pool Tests.
const std = @import("std");
const ecs = @import("../ecs-jobs.zig");
const core_values = @import("../core/values.zig");

const EcsWorld = ecs.EcsWorld;
const Chunk = ecs.Chunk;
const COMP_POS = ecs.COMP_POS;
const COMP_VEL = ecs.COMP_VEL;
const COMP_TAG = ecs.COMP_TAG;
const EntityHandle = ecs.EntityHandle;
const DynamicEcsWorld = ecs.DynamicEcsWorld;
const DynamicChunk = ecs.DynamicChunk;
const PersistentThreadPool = ecs.PersistentThreadPool;
const CancelToken = ecs.CancelToken;
const ChunkBatchOp = ecs.ChunkBatchOp;
const SystemDesc = ecs.SystemDesc;
const runBatchSimdCheckedDivI32 = ecs.runBatchSimdCheckedDivI32;
const buildConflictGraphSchedule = ecs.buildConflictGraphSchedule;
const executeSchedule = ecs.executeSchedule;

test "R10 ECS archetype storage, generation handles, structural migration, serialization, and BorrowConflict rejection" {
    const allocator = std.testing.allocator;
    var world = EcsWorld.init(allocator);
    defer world.deinit();

    const e1 = try world.spawn(COMP_POS, .{ .x = 1.5, .y = 2.5 }, null, null);
    const e2 = try world.spawn(COMP_POS | COMP_VEL, .{ .x = 10, .y = 20 }, .{ .x = 3, .y = -4 }, null);

    try world.addComponent(e1, COMP_TAG, null, .{ .kind = 42 });
    const p1 = try world.getPosition(e1);
    const t1 = try world.getTag(e1);
    try std.testing.expectEqual(@as(f32, 1.5), p1.x);
    try std.testing.expectEqual(@as(i32, 42), t1.kind);

    try world.removeComponent(e1, COMP_TAG);
    try std.testing.expectError(error.ComponentMissing, world.getTag(e1));
    try std.testing.expectEqual(@as(f32, 1.5), (try world.getPosition(e1)).x);

    try world.despawn(e1);
    try std.testing.expectError(error.StaleEntity, world.getPosition(e1));

    const e3 = try world.spawn(COMP_POS | COMP_VEL, .{ .x = 5, .y = 6 }, .{ .x = 1, .y = 2 }, null);
    try std.testing.expectEqual(e1.index, e3.index);
    try std.testing.expect(e3.generation != e1.generation);
    try std.testing.expectError(error.StaleEntity, world.getPosition(e1));

    const snap = try world.serialize(allocator);
    defer allocator.free(snap);
    var restored = try EcsWorld.deserialize(allocator, snap);
    defer restored.deinit();
    try std.testing.expectEqual(world.live_count, restored.live_count);

    const bad_snap = try allocator.dupe(u8, snap);
    defer allocator.free(bad_snap);
    std.mem.writeInt(u32, bad_snap[12..16], 0x8000, .little);
    try std.testing.expectError(error.CorruptSnapshot, EcsWorld.deserialize(allocator, bad_snap));

    var chunks: std.ArrayListUnmanaged(*Chunk) = .empty;
    defer chunks.deinit(allocator);
    try world.queryChunks(COMP_POS | COMP_VEL, &chunks);
    try std.testing.expect(chunks.items.len == 1);
    const c = chunks.items[0];
    try c.acquireWritePos();
    try std.testing.expectError(error.BorrowConflict, c.acquireReadPos());
    try std.testing.expectError(error.BorrowConflict, c.acquireWritePos());
    c.releaseWritePos();
    try c.acquireReadPos();
    try c.acquireReadPos();
    try std.testing.expectError(error.BorrowConflict, c.acquireWritePos());
    c.releaseReadPos();
    c.releaseReadPos();
    _ = e2;
}

test "R10 Batch SIMD Interpreter preserves exact first-failure index and prior writes (no post-trap pollution)" {
    var dst = [_]i32{ -1, -1, -1, -1, -1, -1, -1, -1, -1, -1 };
    const num = [_]i32{ 100, 200, 300, 400, 500, 600, 700, 800, 900, 1000 };
    const den = [_]i32{ 2, 4, 5, 8, 10, 20, 0, 40, 50, 100 };

    const out = runBatchSimdCheckedDivI32(&dst, &num, &den);
    try std.testing.expect(out.used_simd);
    try std.testing.expect(out.trapped);
    try std.testing.expectEqual(@as(usize, 6), out.first_trap_index);
    try std.testing.expectEqual(@as(i32, 50), dst[0]);
    try std.testing.expectEqual(@as(i32, 50), dst[1]);
    try std.testing.expectEqual(@as(i32, 60), dst[2]);
    try std.testing.expectEqual(@as(i32, 50), dst[3]);
    try std.testing.expectEqual(@as(i32, 50), dst[4]);
    try std.testing.expectEqual(@as(i32, 30), dst[5]);
    for (6..10) |k| try std.testing.expectEqual(@as(i32, -1), dst[k]);

    var aliased = [_]i32{ 100, 200, 300, 400, 500, 600, 700, 800 };
    const alias_out = runBatchSimdCheckedDivI32(&aliased, &aliased, den[0..8]);
    try std.testing.expect(!alias_out.used_simd);
    try std.testing.expect(alias_out.trapped);
    try std.testing.expectEqual(@as(usize, 6), alias_out.first_trap_index);
}

test "R10 PersistentThreadPool reuse (zero per-dispatch OS thread spawn), deterministic fallback, cancellation & error propagation" {
    const allocator = std.testing.allocator;
    const pool = try PersistentThreadPool.create(allocator, 4);
    defer pool.deinit();

    try std.testing.expectEqual(@as(usize, 3), pool.getSpawnedThreadCount());
    var sums = [_]std.atomic.Value(u32){std.atomic.Value(u32).init(0)} ** 64;
    const PoolCtx = struct {
        out: *[64]std.atomic.Value(u32),
        fn run(c: @This(), idx: usize) !void {
            _ = c.out[idx].fetchAdd(1, .acq_rel);
        }
    };

    // Execute 6 consecutive batches on the SAME live OS worker threads!
    var first_tids: [4]u32 = .{ 0, 0, 0, 0 };
    var total_stolen: usize = 0;
    for (0..6) |iter| {
        const st = try pool.parallelFor(64, null, PoolCtx{ .out = &sums }, PoolCtx.run);
        try std.testing.expectEqual(@as(usize, 64), st.tasks_completed);
        total_stolen += st.tasks_stolen;
        if (iter == 0) {
            for (0..4) |w| first_tids[w] = pool.getWorkerThreadId(w);
        } else {
            for (0..4) |w| {
                try std.testing.expectEqual(first_tids[w], pool.getWorkerThreadId(w));
            }
        }
    }
    try std.testing.expectEqual(@as(u64, 6), pool.getTotalDispatches());
    try std.testing.expectEqual(@as(usize, 3), pool.getSpawnedThreadCount());
    try std.testing.expect(total_stolen > 0);
    for (&sums) |*s| try std.testing.expectEqual(@as(u32, 6), s.load(.acquire));

    // Cooperative cancellation
    var ct = CancelToken{};
    ct.cancel();
    const cstats = try pool.parallelFor(64, &ct, PoolCtx{ .out = &sums }, PoolCtx.run);
    try std.testing.expect(cstats.cancelled);
    try std.testing.expectEqual(@as(usize, 0), cstats.tasks_completed);

    // Worker error propagation
    const FailCtx = struct {
        fn exec(_: @This(), idx: usize) !void {
            if (idx == 5) return error.SimulatedWorkerFault;
        }
    };
    try std.testing.expectError(error.JobFailed, pool.parallelFor(16, null, FailCtx{}, FailCtx.exec));

    // Deterministic single-thread fallback mode (0 OS background threads, exact 0..N order!)
    const det_pool = try PersistentThreadPool.createWithMode(allocator, 4, true);
    defer det_pool.deinit();
    try std.testing.expectEqual(@as(usize, 0), det_pool.getSpawnedThreadCount());
    var order: [16]usize = undefined;
    var pos: usize = 0;
    const OrderCtx = struct {
        order: *[16]usize,
        pos: *usize,
        fn run(c: @This(), idx: usize) !void {
            c.order[c.pos.*] = idx;
            c.pos.* += 1;
        }
    };
    const det_st = try det_pool.parallelFor(16, null, OrderCtx{ .order = &order, .pos = &pos }, OrderCtx.run);
    try std.testing.expect(det_st.deterministic);
    try std.testing.expectEqual(@as(usize, 1), det_st.distinct_workers);
    for (0..16) |k| try std.testing.expectEqual(k, order[k]);
}

test "R10 DynamicEcsWorld arbitrary ComponentSchema, SoA storage, structural add/remove migration, borrow conflicts & snapshot roundtrip" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    // Register arbitrary compiled @component schemas covering f32, f64, i32, u32, i64, u64, bool!
    const transform_id = try world.registerComponentSchema("Transform", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
        .{ .name = "precise_z", .kind = .f64 },
    });
    const stats_id = try world.registerComponentSchema("CombatStats", &.{
        .{ .name = "hp", .kind = .i32 },
        .{ .name = "shield", .kind = .u32 },
        .{ .name = "xp", .kind = .i64 },
        .{ .name = "flags", .kind = .u64 },
        .{ .name = "alive", .kind = .bool },
    });
    const buff_id = try world.registerComponentSchema("Buff", &.{
        .{ .name = "mult", .kind = .f32 },
    });

    // Verify DataLayout-computed field offsets & stride
    const t_schema = world.getSchema(transform_id).?;
    try std.testing.expectEqual(@as(usize, 0), t_schema.fields[0].offset);
    try std.testing.expectEqual(@as(usize, 4), t_schema.fields[1].offset);
    try std.testing.expectEqual(@as(usize, 8), t_schema.fields[2].offset);
    try std.testing.expectEqual(@as(usize, 16), t_schema.stride);
    try std.testing.expectEqual(@as(usize, 8), t_schema.alignment);

    const e0 = try world.spawn(DynamicEcsWorld.maskFor(transform_id) | DynamicEcsWorld.maskFor(stats_id));
    const e1 = try world.spawn(DynamicEcsWorld.maskFor(transform_id) | DynamicEcsWorld.maskFor(stats_id));
    try world.setFieldF32(e0, transform_id, 0, 12.5);
    try world.setFieldF32(e0, transform_id, 1, -3.25);
    try world.setFieldF64(e0, transform_id, 2, 1024.125);
    try world.setFieldI32(e0, stats_id, 0, 100);
    try world.setFieldU32(e0, stats_id, 1, 50);
    try world.setFieldI64(e0, stats_id, 2, -9000000000);
    try world.setFieldU64(e0, stats_id, 3, 0xCAFEBABE12345678);
    try world.setFieldBool(e0, stats_id, 4, true);

    try world.setFieldF32(e1, transform_id, 0, 7.0);
    try world.setFieldI32(e1, stats_id, 0, 80);

    // Structural addComponent migrating arbitrary columns (preserves ALL Transform & CombatStats fields!)
    try world.addComponent(e0, buff_id, null);
    try world.setFieldF32(e0, buff_id, 0, 2.5);
    try std.testing.expect(try world.hasComponent(e0, buff_id));
    try std.testing.expectEqual(@as(f32, 12.5), try world.getFieldF32(e0, transform_id, 0));
    try std.testing.expectEqual(@as(f64, 1024.125), try world.getFieldF64(e0, transform_id, 2));
    try std.testing.expectEqual(@as(i64, -9000000000), try world.getFieldI64(e0, stats_id, 2));
    try std.testing.expectEqual(@as(u64, 0xCAFEBABE12345678), try world.getFieldU64(e0, stats_id, 3));
    try std.testing.expectEqual(true, try world.getFieldBool(e0, stats_id, 4));
    try std.testing.expectEqual(@as(f32, 2.5), try world.getFieldF32(e0, buff_id, 0));
    // Duplicate addComponent rejected!
    try std.testing.expectError(error.ComponentAlreadyPresent, world.addComponent(e0, buff_id, null));

    // Structural removeComponent migrating back while preserving Transform & CombatStats!
    try world.removeComponent(e0, buff_id);
    try std.testing.expect(!(try world.hasComponent(e0, buff_id)));
    try std.testing.expectEqual(@as(f32, 12.5), try world.getFieldF32(e0, transform_id, 0));
    try std.testing.expectEqual(@as(u32, 50), try world.getFieldU32(e0, stats_id, 1));
    // Removing missing component rejected!
    try std.testing.expectError(error.ComponentMissing, world.removeComponent(e0, buff_id));

    // Borrow conflict guard on structural operations & concurrent column locks
    var chunks: std.ArrayListUnmanaged(*DynamicChunk) = .empty;
    defer chunks.deinit(allocator);
    try world.queryChunks(DynamicEcsWorld.maskFor(transform_id), &chunks);
    const tcol = chunks.items[0].findColumn(transform_id).?;
    try tcol.acquireWrite();
    try std.testing.expectError(error.BorrowConflict, tcol.acquireRead());
    try std.testing.expectError(error.BorrowConflict, tcol.acquireWrite());
    try std.testing.expectError(error.BorrowConflict, world.addComponent(e0, buff_id, null));
    try std.testing.expectError(error.BorrowConflict, world.despawn(e0));
    tcol.releaseWrite();

    // Deterministic snapshot serialization + deserialization + tamper rejection!
    const snap = try world.serialize(allocator);
    defer allocator.free(snap);
    var restored = try DynamicEcsWorld.deserialize(allocator, snap);
    defer restored.deinit();
    try std.testing.expectEqual(world.live_count, restored.live_count);
    try std.testing.expectEqual(world.schemas.items.len, restored.schemas.items.len);
    const re_snap = try restored.serialize(allocator);
    defer allocator.free(re_snap);
    try std.testing.expectEqualSlices(u8, snap, re_snap);

    const tampered = try allocator.dupe(u8, snap);
    defer allocator.free(tampered);
    tampered[tampered.len - 1] ^= 0xFF;
    try std.testing.expectError(error.CorruptSnapshot, DynamicEcsWorld.deserialize(allocator, tampered));

    // Stale entity generation check after despawn
    try world.despawn(e1);
    try std.testing.expectError(error.StaleEntity, world.getFieldF32(e1, transform_id, 0));
}

test "R10 Arbitrary @system conflict-graph wave scheduling, SIMD batch execution, and exact first-trap preservation" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const pos_id = try world.registerComponentSchema("Position", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const vel_id = try world.registerComponentSchema("Velocity", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });
    const hp_id = try world.registerComponentSchema("Health", &.{
        .{ .name = "hp", .kind = .i32 },
        .{ .name = "regen", .kind = .i32 },
    });
    const ratio_id = try world.registerComponentSchema("Ratio", &.{
        .{ .name = "num", .kind = .i32 },
        .{ .name = "den", .kind = .i32 },
        .{ .name = "out", .kind = .i32 },
    });

    const all_mask = DynamicEcsWorld.maskFor(pos_id) | DynamicEcsWorld.maskFor(vel_id) | DynamicEcsWorld.maskFor(hp_id);
    var handles: [256]EntityHandle = undefined;
    for (0..256) |i| {
        const e = try world.spawn(all_mask);
        handles[i] = e;
        const fi: f32 = @floatFromInt(i);
        try world.setFieldF32(e, pos_id, 0, fi);
        try world.setFieldF32(e, pos_id, 1, fi * 2.0);
        try world.setFieldF32(e, vel_id, 0, 2.0);
        try world.setFieldF32(e, vel_id, 1, -1.0);
        try world.setFieldI32(e, hp_id, 0, 50);
        try world.setFieldI32(e, hp_id, 1, 5);
    }

    // 3 systems:
    //   sys0 (integrate): Write<Position>, Read<Velocity>
    //   sys1 (regen):     Write<Health>,   Read<Velocity>  -> NO conflict with sys0 (shared Read<Velocity>!) -> SAME Wave 0!
    //   sys2 (dampen):    Write<Position>                  -> Conflicts with sys0 -> Wave 1!
    const sys0_ops = [_]ChunkBatchOp{
        .{ .kind = .f32_scale_add, .dst = .{ .access_idx = 0, .field_idx = 0 }, .a = .{ .access_idx = 1, .field_idx = 0 }, .param_idx = 0 },
        .{ .kind = .f32_scale_add, .dst = .{ .access_idx = 0, .field_idx = 1 }, .a = .{ .access_idx = 1, .field_idx = 1 }, .param_idx = 0 },
    };
    const sys1_ops = [_]ChunkBatchOp{
        .{ .kind = .i32_add, .dst = .{ .access_idx = 0, .field_idx = 0 }, .a = .{ .access_idx = 0, .field_idx = 0 }, .b = .{ .access_idx = 0, .field_idx = 1 } },
    };
    const sys2_ops = [_]ChunkBatchOp{
        .{ .kind = .f32_mul_scalar, .dst = .{ .access_idx = 0, .field_idx = 0 }, .a = .{ .access_idx = 0, .field_idx = 0 }, .param_idx = 0 },
    };

    const systems = [_]SystemDesc{
        .{
            .name = "integrate",
            .accesses = &.{ .{ .comp_id = pos_id, .access = .write }, .{ .comp_id = vel_id, .access = .read } },
            .kernel = .{ .bytecode_ops = &sys0_ops },
            .params_f32 = &.{0.5},
        },
        .{
            .name = "regen",
            .accesses = &.{ .{ .comp_id = hp_id, .access = .write }, .{ .comp_id = vel_id, .access = .read } },
            .kernel = .{ .bytecode_ops = &sys1_ops },
        },
        .{
            .name = "dampen",
            .accesses = &.{.{ .comp_id = pos_id, .access = .write }},
            .kernel = .{ .bytecode_ops = &sys2_ops },
            .params_f32 = &.{2.0},
        },
    };

    var sched = try buildConflictGraphSchedule(allocator, &systems);
    defer sched.deinit();
    try std.testing.expectEqual(@as(usize, 2), sched.waves.len);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, sched.waves[0]);
    try std.testing.expectEqualSlices(usize, &.{2}, sched.waves[1]);
    try std.testing.expectEqual(@as(usize, 1), sched.conflicts.len);

    // Reject intra-system Read/Write alias conflict statically!
    const bad_systems = [_]SystemDesc{
        .{
            .name = "bad_alias",
            .accesses = &.{ .{ .comp_id = pos_id, .access = .write }, .{ .comp_id = pos_id, .access = .read } },
            .kernel = .{ .bytecode_ops = &sys0_ops },
        },
    };
    try std.testing.expectError(error.BorrowConflict, buildConflictGraphSchedule(allocator, &bad_systems));

    const pool = try PersistentThreadPool.create(allocator, 4);
    defer pool.deinit();
    const stats = try executeSchedule(&world, pool, &sched, null);
    try std.testing.expectEqual(@as(usize, 2), stats.waves_executed);
    try std.testing.expectEqual(@as(usize, 3), stats.systems_executed);
    try std.testing.expect(stats.used_simd);
    try std.testing.expect(!stats.trapped);

    // Entity 10: pos.x = (10 + 2*0.5) * 2 = 22, pos.y = 20 + (-1)*0.5 = 19.5, hp = 55
    try std.testing.expectEqual(@as(f32, 22.0), try world.getFieldF32(handles[10], pos_id, 0));
    try std.testing.expectEqual(@as(f32, 19.5), try world.getFieldF32(handles[10], pos_id, 1));
    try std.testing.expectEqual(@as(i32, 55), try world.getFieldI32(handles[10], hp_id, 0));

    // Exact first-trap + prior-write preservation across multi-op system!
    var trap_handles: [10]EntityHandle = undefined;
    for (0..10) |i| {
        const e = try world.spawn(DynamicEcsWorld.maskFor(ratio_id));
        trap_handles[i] = e;
        try world.setFieldI32(e, ratio_id, 0, @intCast((i + 1) * 100));
        try world.setFieldI32(e, ratio_id, 1, if (i == 6) 0 else @intCast((i + 1) * 2));
        try world.setFieldI32(e, ratio_id, 2, -1);
    }
    const trap_ops = [_]ChunkBatchOp{
        .{ .kind = .i32_checked_div, .dst = .{ .access_idx = 0, .field_idx = 2 }, .a = .{ .access_idx = 0, .field_idx = 0 }, .b = .{ .access_idx = 0, .field_idx = 1 } },
    };
    const trap_sys = [_]SystemDesc{
        .{
            .name = "checked_div",
            .accesses = &.{.{ .comp_id = ratio_id, .access = .write }},
            .kernel = .{ .bytecode_ops = &trap_ops },
        },
    };
    var trap_sched = try buildConflictGraphSchedule(allocator, &trap_sys);
    defer trap_sched.deinit();
    const det_pool = try PersistentThreadPool.createWithMode(allocator, 1, true);
    defer det_pool.deinit();
    const trap_st = try executeSchedule(&world, det_pool, &trap_sched, null);
    try std.testing.expect(trap_st.trapped);
    try std.testing.expectEqual(@as(usize, 6), trap_st.first_trap_row);
    for (0..6) |k| try std.testing.expectEqual(@as(i32, 50), try world.getFieldI32(trap_handles[k], ratio_id, 2));
    for (6..10) |k| try std.testing.expectEqual(@as(i32, -1), try world.getFieldI32(trap_handles[k], ratio_id, 2));
}

test "R10 Multi-chunk deterministic post-trap isolation (70+ entities) & i32_checked_rem MIN_I32 % -1 == 0" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const ratio_id = try world.registerComponentSchema("RatioMultiChunk", &.{
        .{ .name = "num", .kind = .i32 },
        .{ .name = "den", .kind = .i32 },
        .{ .name = "out", .kind = .i32 },
    });
    const rem_id = try world.registerComponentSchema("RemEdge", &.{
        .{ .name = "num", .kind = .i32 },
        .{ .name = "den", .kind = .i32 },
        .{ .name = "out", .kind = .i32 },
    });

    // Spawn 80 entities (> CHUNK_CAP = 64 -> spans 2 chunks: [0..63] and [64..79]).
    // Row 6 in chunk 0 traps on / 0. Every entity at row >= 6 INCLUDING row 65 in chunk 1 MUST remain -1!
    var handles: [80]EntityHandle = undefined;
    for (0..80) |i| {
        const e = try world.spawn(DynamicEcsWorld.maskFor(ratio_id));
        handles[i] = e;
        try world.setFieldI32(e, ratio_id, 0, @intCast((i + 1) * 100));
        try world.setFieldI32(e, ratio_id, 1, if (i == 6) 0 else @intCast((i + 1) * 2));
        try world.setFieldI32(e, ratio_id, 2, -1);
    }

    const div_ops = [_]ChunkBatchOp{
        .{ .kind = .i32_checked_div, .dst = .{ .access_idx = 0, .field_idx = 2 }, .a = .{ .access_idx = 0, .field_idx = 0 }, .b = .{ .access_idx = 0, .field_idx = 1 } },
    };
    const div_sys = [_]SystemDesc{
        .{
            .name = "checked_div_multichunk",
            .accesses = &.{.{ .comp_id = ratio_id, .access = .write }},
            .kernel = .{ .bytecode_ops = &div_ops },
        },
    };
    var div_sched = try buildConflictGraphSchedule(allocator, &div_sys);
    defer div_sched.deinit();
    const det_pool = try PersistentThreadPool.createWithMode(allocator, 1, true);
    defer det_pool.deinit();

    const div_st = try executeSchedule(&world, det_pool, &div_sched, null);
    try std.testing.expect(div_st.trapped);
    try std.testing.expectEqual(@as(usize, 6), div_st.first_trap_row);
    try std.testing.expectEqual(@as(usize, 1), div_st.chunks_processed);
    for (0..6) |k| try std.testing.expectEqual(@as(i32, 50), try world.getFieldI32(handles[k], ratio_id, 2));
    for (6..80) |k| try std.testing.expectEqual(@as(i32, -1), try world.getFieldI32(handles[k], ratio_id, 2));
    // Specifically verify row 65 in chunk 1 was NOT overwritten!
    try std.testing.expectEqual(@as(i32, -1), try world.getFieldI32(handles[65], ratio_id, 2));

    // Verify i32_checked_rem: MIN_I32 % -1 == 0 (no trap!), while % 0 still traps with prior writes preserved!
    var rem_handles: [10]EntityHandle = undefined;
    const nums = [_]i32{ 17, std.math.minInt(i32), -25, 100, 7, std.math.minInt(i32), 42, 99, 12, 8 };
    const dens = [_]i32{ 5, -1, 4, 7, 3, -1, 0, 10, 5, 2 };
    for (0..10) |i| {
        const e = try world.spawn(DynamicEcsWorld.maskFor(rem_id));
        rem_handles[i] = e;
        try world.setFieldI32(e, rem_id, 0, nums[i]);
        try world.setFieldI32(e, rem_id, 1, dens[i]);
        try world.setFieldI32(e, rem_id, 2, -999);
    }
    const rem_ops = [_]ChunkBatchOp{
        .{ .kind = .i32_checked_rem, .dst = .{ .access_idx = 0, .field_idx = 2 }, .a = .{ .access_idx = 0, .field_idx = 0 }, .b = .{ .access_idx = 0, .field_idx = 1 } },
    };
    const rem_sys = [_]SystemDesc{
        .{
            .name = "checked_rem_r01",
            .accesses = &.{.{ .comp_id = rem_id, .access = .write }},
            .kernel = .{ .bytecode_ops = &rem_ops },
        },
    };
    var rem_sched = try buildConflictGraphSchedule(allocator, &rem_sys);
    defer rem_sched.deinit();

    const rem_st = try executeSchedule(&world, det_pool, &rem_sched, null);
    try std.testing.expect(rem_st.trapped);
    try std.testing.expectEqual(@as(usize, 6), rem_st.first_trap_row);
    try std.testing.expectEqual(@as(i32, 2), try world.getFieldI32(rem_handles[0], rem_id, 2));
    try std.testing.expectEqual(@as(i32, 0), try world.getFieldI32(rem_handles[1], rem_id, 2)); // MIN_I32 % -1 == 0!
    try std.testing.expectEqual(@as(i32, -1), try world.getFieldI32(rem_handles[2], rem_id, 2));
    try std.testing.expectEqual(@as(i32, 2), try world.getFieldI32(rem_handles[3], rem_id, 2));
    try std.testing.expectEqual(@as(i32, 1), try world.getFieldI32(rem_handles[4], rem_id, 2));
    try std.testing.expectEqual(@as(i32, 0), try world.getFieldI32(rem_handles[5], rem_id, 2)); // MIN_I32 % -1 == 0 in second stripe!
    for (6..10) |k| try std.testing.expectEqual(@as(i32, -999), try world.getFieldI32(rem_handles[k], rem_id, 2));
}

test "S1 PersistentThreadPool per-worker ValueArena: 4-thread 256-chunk batch scratch matches scalar oracle bit-for-bit" {
    const allocator = std.testing.allocator;
    const CHUNKS: usize = 256;
    const ROWS: usize = 64;
    const TOTAL: usize = CHUNKS * ROWS;

    // Verify default 64 KiB scratch capacity and custom configurable capacity
    const default_pool = try PersistentThreadPool.create(allocator, 4);
    defer default_pool.deinit();
    try std.testing.expectEqual(@as(usize, 64 * 1024), default_pool.getWorkerScratchBytes());
    for (0..4) |w| {
        const wa = default_pool.getWorkerArena(w).?;
        try std.testing.expectEqual(@as(usize, 64 * 1024), wa.capacityBytes());
    }

    const pool = try PersistentThreadPool.createWithConfig(allocator, 4, false, 32 * 1024);
    defer pool.deinit();
    try std.testing.expectEqual(@as(usize, 32 * 1024), pool.getWorkerScratchBytes());
    try std.testing.expectEqual(@as(usize, 3), pool.getSpawnedThreadCount());

    const in_pos = try allocator.alloc(f32, TOTAL);
    defer allocator.free(in_pos);
    const in_vel = try allocator.alloc(f32, TOTAL);
    defer allocator.free(in_vel);
    const in_weight = try allocator.alloc(i32, TOTAL);
    defer allocator.free(in_weight);

    const oracle_f32 = try allocator.alloc(f32, TOTAL);
    defer allocator.free(oracle_f32);
    const oracle_i32 = try allocator.alloc(i32, TOTAL);
    defer allocator.free(oracle_i32);

    const par_f32 = try allocator.alloc(f32, TOTAL);
    defer allocator.free(par_f32);
    const par_i32 = try allocator.alloc(i32, TOTAL);
    defer allocator.free(par_i32);

    const det_f32 = try allocator.alloc(f32, TOTAL);
    defer allocator.free(det_f32);
    const det_i32 = try allocator.alloc(i32, TOTAL);
    defer allocator.free(det_i32);

    for (0..TOTAL) |i| {
        const fi: f32 = @floatFromInt(@as(i32, @intCast((i * 17) % 1021)) - 510);
        const fv: f32 = @floatFromInt(@as(i32, @intCast((i * 31) % 257)) - 128);
        in_pos[i] = fi * 0.125;
        in_vel[i] = fv * 0.0625;
        in_weight[i] = @as(i32, @intCast((i * 13 + 7) % 97)) - 48;
    }

    // Scalar oracle: per-chunk two-stage computation using temporary arrays
    const dt: f32 = 0.25;
    for (0..CHUNKS) |c| {
        const base = c * ROWS;
        var tmp_pos: [ROWS]f32 = undefined;
        var tmp_acc: [ROWS]i32 = undefined;
        var chunk_bias: f32 = 0.0;
        for (0..ROWS) |r| {
            const p = in_pos[base + r] + in_vel[base + r] * dt;
            tmp_pos[r] = p;
            chunk_bias += p * 0.015625;
            tmp_acc[r] = in_weight[base + r] *% 3 +% @as(i32, @intCast(r));
        }
        for (0..ROWS) |r| {
            const prev_w: i32 = if (r == 0) 0 else tmp_acc[r - 1];
            oracle_f32[base + r] = tmp_pos[r] + chunk_bias;
            oracle_i32[base + r] = tmp_acc[r] +% prev_w;
        }
    }

    const ScratchJobCtx = struct {
        in_pos: []const f32,
        in_vel: []const f32,
        in_weight: []const i32,
        out_f32: []f32,
        out_i32: []i32,
        dt: f32,
        entry_reset_violations: *std.atomic.Value(u32),

        fn run(c: @This(), chunk_idx: usize, arena: *core_values.ValueArena) !void {
            // Arena MUST be cleanly reset to 0 bytes at every chunk batch task entry!
            if (arena.usedBytes() != 0 or PersistentThreadPool.currentWorkerArena() != arena) {
                _ = c.entry_reset_violations.fetchAdd(1, .acq_rel);
                return error.ArenaNotReset;
            }
            const base = chunk_idx * ROWS;
            const m_outer = try arena.mark();
            const sp_pos = try arena.allocScratchSpan(core_values.TAG_F32, ROWS, true);

            const m_inner = try arena.mark();
            const sp_acc = try arena.allocScratchSpan(core_values.TAG_I32, ROWS, true);

            var chunk_bias: f32 = 0.0;
            for (0..ROWS) |r| {
                const idx32: u32 = @intCast(r);
                const p = c.in_pos[base + r] + c.in_vel[base + r] * c.dt;
                try arena.scratchSpanSet(sp_pos, idx32, core_values.TsfgVal.fromF32Bits(@bitCast(p)));
                chunk_bias += p * 0.015625;
                const w = c.in_weight[base + r] *% 3 +% @as(i32, @intCast(r));
                try arena.scratchSpanSet(sp_acc, idx32, core_values.TsfgVal.fromI32(w));
            }
            for (0..ROWS) |r| {
                const idx32: u32 = @intCast(r);
                const prev_w: i32 = if (r == 0) 0 else (try arena.scratchSpanGet(sp_acc, idx32 - 1)).asI32();
                const cur_w = (try arena.scratchSpanGet(sp_acc, idx32)).asI32();
                c.out_i32[base + r] = cur_w +% prev_w;
            }

            // Rewind inner mark: sp_acc MUST expire while parent sp_pos stays live!
            try arena.rewindToMark(m_inner);
            if (arena.scratchSpanGet(sp_acc, 0)) |_| {
                return error.ExpectedExpiredScratchSpan;
            } else |err| {
                if (err != error.SpanExpired) return err;
            }

            for (0..ROWS) |r| {
                const idx32: u32 = @intCast(r);
                const p = (try arena.scratchSpanGet(sp_pos, idx32)).asF32();
                c.out_f32[base + r] = p + chunk_bias;
            }

            try arena.rewindToMark(m_outer);
            // Leave dirty allocation after m_outer to verify next chunk's automatic entry reset()!
            _ = try arena.allocScratchSpan(core_values.TAG_I32, 8, true);
        }
    };

    var violations = std.atomic.Value(u32).init(0);
    // Run 4 consecutive 256-chunk dispatches on the SAME 4-thread persistent pool!
    for (0..4) |_| {
        const st = try pool.parallelForWithScratch(CHUNKS, null, ScratchJobCtx{
            .in_pos = in_pos,
            .in_vel = in_vel,
            .in_weight = in_weight,
            .out_f32 = par_f32,
            .out_i32 = par_i32,
            .dt = dt,
            .entry_reset_violations = &violations,
        }, ScratchJobCtx.run);
        try std.testing.expectEqual(@as(usize, CHUNKS), st.tasks_completed);
        try std.testing.expect(!st.failed);
        try std.testing.expect(!st.cancelled);
    }
    try std.testing.expectEqual(@as(u32, 0), violations.load(.acquire));
    try std.testing.expectEqual(@as(u64, 4), pool.getTotalDispatches());
    try std.testing.expectEqual(@as(usize, 3), pool.getSpawnedThreadCount());

    // Bit-for-bit verification against scalar oracle!
    for (0..TOTAL) |i| {
        try std.testing.expectEqual(@as(u32, @bitCast(oracle_f32[i])), @as(u32, @bitCast(par_f32[i])));
        try std.testing.expectEqual(oracle_i32[i], par_i32[i]);
    }

    // Verify deterministic single-thread pool mode matches bit-for-bit as well!
    const det_pool = try PersistentThreadPool.createWithConfig(allocator, 4, true, 32 * 1024);
    defer det_pool.deinit();
    const det_st = try det_pool.parallelForWithScratch(CHUNKS, null, ScratchJobCtx{
        .in_pos = in_pos,
        .in_vel = in_vel,
        .in_weight = in_weight,
        .out_f32 = det_f32,
        .out_i32 = det_i32,
        .dt = dt,
        .entry_reset_violations = &violations,
    }, ScratchJobCtx.run);
    try std.testing.expect(det_st.deterministic);
    try std.testing.expectEqual(@as(usize, CHUNKS), det_st.tasks_completed);
    try std.testing.expectEqual(@as(u32, 0), violations.load(.acquire));
    try std.testing.expect(det_pool.getWorkerArena(0).?.peakBytes() > 0);
    for (0..TOTAL) |i| {
        try std.testing.expectEqual(@as(u32, @bitCast(oracle_f32[i])), @as(u32, @bitCast(det_f32[i])));
        try std.testing.expectEqual(oracle_i32[i], det_i32[i]);
    }
}

fn expectSoaAndPackedBitExact(world: *const DynamicEcsWorld) !void {
    for (world.archetypes.items) |arch| {
        for (arch.chunks.items) |chunk| {
            for (chunk.columns) |col| {
                for (0..chunk.len) |row| {
                    const base = row * col.stride;
                    for (col.field_specs, 0..) |f, fi| {
                        const fsz = f.kind.byteSize();
                        const soa = col.field_buffers[fi][row * fsz .. (row + 1) * fsz];
                        const aos = col.data[base + f.offset .. base + f.offset + fsz];
                        try std.testing.expectEqualSlices(u8, soa, aos);
                    }
                }
            }
        }
    }
}

test "S3 DynamicEcsWorld.applyComponentTweaks 1,024-entity atomic Velocity tweak syncs field_buffers & col.data bit-exact and feeds SIMD batch VM" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const pos_id = try world.registerComponentSchema("Position", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const vel_id = try world.registerComponentSchema("Velocity", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });
    const mask = DynamicEcsWorld.maskFor(pos_id) | DynamicEcsWorld.maskFor(vel_id);

    var handles: [1024]EntityHandle = undefined;
    for (0..1024) |i| {
        const e = try world.spawn(mask);
        handles[i] = e;
        const fi: f32 = @floatFromInt(i);
        try world.setFieldF32(e, pos_id, 0, fi);
        try world.setFieldF32(e, pos_id, 1, -fi);
        try world.setFieldF32(e, vel_id, 0, 1.0);
        try world.setFieldF32(e, vel_id, 1, 2.0);
    }

    var tweaks: [2048]ecs.ComponentFieldTweak = undefined;
    for (0..1024) |i| {
        tweaks[i * 2] = .{
            .entity = handles[i],
            .component_name = "Velocity",
            .field_name = "vx",
            .value = .{ .float = 12.5 },
        };
        tweaks[i * 2 + 1] = .{
            .entity = handles[i],
            .component_name = "Velocity",
            .field_name = "vy",
            .value = .{ .float = -6.0 },
        };
    }

    const tx = try world.applyComponentTweaksWithStats(&tweaks);
    try std.testing.expectEqual(@as(usize, 2048), tx.applied_count);
    try std.testing.expectEqual(@as(usize, 16), tx.locked_columns); // 1024 / 64 chunks
    try expectSoaAndPackedBitExact(&world);

    for (0..1024) |i| {
        try std.testing.expectEqual(@as(f32, 12.5), try world.getFieldF32(handles[i], vel_id, 0));
        try std.testing.expectEqual(@as(f32, -6.0), try world.getFieldF32(handles[i], vel_id, 1));
    }

    const ops = [_]ChunkBatchOp{
        .{ .kind = .f32_scale_add, .dst = .{ .access_idx = 0, .field_idx = 0 }, .a = .{ .access_idx = 1, .field_idx = 0 }, .param_idx = 0 },
        .{ .kind = .f32_scale_add, .dst = .{ .access_idx = 0, .field_idx = 1 }, .a = .{ .access_idx = 1, .field_idx = 1 }, .param_idx = 0 },
    };
    const systems = [_]SystemDesc{
        .{
            .name = "integrate_tweaked",
            .accesses = &.{ .{ .comp_id = pos_id, .access = .write }, .{ .comp_id = vel_id, .access = .read } },
            .kernel = .{ .bytecode_ops = &ops },
            .params_f32 = &.{0.5},
        },
    };
    var sched = try buildConflictGraphSchedule(allocator, &systems);
    defer sched.deinit();
    const pool = try PersistentThreadPool.create(allocator, 4);
    defer pool.deinit();
    const st = try executeSchedule(&world, pool, &sched, null);
    try std.testing.expect(st.used_simd);
    try std.testing.expect(!st.trapped);
    try std.testing.expectEqual(@as(usize, 16), st.chunks_processed);
    try expectSoaAndPackedBitExact(&world);

    for ([_]usize{ 0, 63, 64, 511, 1023 }) |idx| {
        const fi: f32 = @floatFromInt(idx);
        try std.testing.expectEqual(fi + 6.25, try world.getFieldF32(handles[idx], pos_id, 0));
        try std.testing.expectEqual(-fi - 3.0, try world.getFieldF32(handles[idx], pos_id, 1));
    }
}

test "S3 DynamicEcsWorld.applyComponentTweaks multi-entry transactional rollback writes ZERO bytes on entry 2 failure" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const vel_id = try world.registerComponentSchema("Velocity", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });
    const stats_id = try world.registerComponentSchema("Stats", &.{
        .{ .name = "hp", .kind = .i32 },
        .{ .name = "flags", .kind = .u8 },
        .{ .name = "active", .kind = .bool },
        .{ .name = "speed", .kind = .f32 },
    });
    const mask = DynamicEcsWorld.maskFor(vel_id) | DynamicEcsWorld.maskFor(stats_id);
    const e0 = try world.spawn(mask);
    const e1 = try world.spawn(mask);

    try world.setFieldF32(e0, vel_id, 0, 3.5);
    try world.setFieldF32(e0, vel_id, 1, -1.25);
    try world.setFieldI32(e0, stats_id, 0, 100);
    try world.setFieldValue(e0, stats_id, 1, .{ .u8 = 7 });
    try world.setFieldBool(e0, stats_id, 2, true);
    try world.setFieldF32(e0, stats_id, 3, 2.0);

    // 1. Out-of-range u8=256 on entry 2 -> error.TweakTypeRange + ZERO bytes written to entry 1!
    const bad_u8 = [_]ecs.ComponentFieldTweak{
        .{ .entity = e0, .component_name = "Velocity", .field_name = "vx", .value = .{ .float = 999.0 } },
        .{ .entity = e0, .component_name = "Stats", .field_name = "flags", .value = .{ .int = 256 } },
    };
    try std.testing.expectError(error.TweakTypeRange, world.applyComponentTweaks(&bad_u8));
    try std.testing.expectEqualStrings("r09-tweak-type-range", ecs.tweakErrorCode(error.TweakTypeRange));
    try std.testing.expectEqual(@as(f32, 3.5), try world.getFieldF32(e0, vel_id, 0));

    // 2. NaN/Inf for integer, f32 overflow, fractional float for int, float-to-bool, int-to-bool -> ZERO writes!
    const invalid_cases = [_]struct { field: []const u8, val: ecs.TweakRawValue }{
        .{ .field = "hp", .val = .{ .float = std.math.nan(f64) } },
        .{ .field = "hp", .val = .{ .float = std.math.inf(f64) } },
        .{ .field = "hp", .val = .{ .float = 12.5 } },
        .{ .field = "hp", .val = .{ .int = @as(i64, std.math.maxInt(i32)) + 1 } },
        .{ .field = "flags", .val = .{ .int = -1 } },
        .{ .field = "active", .val = .{ .float = 1.0 } },
        .{ .field = "active", .val = .{ .int = 1 } },
        .{ .field = "speed", .val = .{ .float = std.math.nan(f64) } },
        .{ .field = "speed", .val = .{ .float = 1.0e300 } },
    };
    for (invalid_cases) |ic| {
        const batch = [_]ecs.ComponentFieldTweak{
            .{ .entity = e0, .component_name = "Velocity", .field_name = "vx", .value = .{ .float = 777.0 } },
            .{ .entity = e0, .component_name = "Stats", .field_name = ic.field, .value = ic.val },
        };
        try std.testing.expectError(error.TweakTypeRange, world.applyComponentTweaks(&batch));
        try std.testing.expectEqual(@as(f32, 3.5), try world.getFieldF32(e0, vel_id, 0));
    }

    // 3. Stale entity handle generation after despawn (+ slot reuse!) -> error.StaleEntity + ZERO writes!
    try world.despawn(e1);
    const e1_reused = try world.spawn(mask);
    try std.testing.expectEqual(e1.index, e1_reused.index);
    try std.testing.expect(e1_reused.generation != e1.generation);
    const stale_batch = [_]ecs.ComponentFieldTweak{
        .{ .entity = e0, .component_name = "Velocity", .field_name = "vx", .value = .{ .float = 555.0 } },
        .{ .entity = e1, .component_name = "Velocity", .field_name = "vx", .value = .{ .float = 1.0 } },
    };
    try std.testing.expectError(error.StaleEntity, world.applyComponentTweaks(&stale_batch));
    try std.testing.expectEqualStrings("r01-t-invalid-handle", ecs.tweakErrorCode(error.StaleEntity));
    try std.testing.expectEqual(@as(f32, 3.5), try world.getFieldF32(e0, vel_id, 0));

    // 4. Active column borrow lock on entry 2 -> error.BorrowConflict, entry 1 unlocked & ZERO bytes written!
    var chunks: std.ArrayListUnmanaged(*DynamicChunk) = .empty;
    defer chunks.deinit(allocator);
    try world.queryChunks(mask, &chunks);
    const vel_col = chunks.items[0].findColumn(vel_id).?;
    const stats_col = chunks.items[0].findColumn(stats_id).?;
    try stats_col.acquireRead();
    const borrow_batch = [_]ecs.ComponentFieldTweak{
        .{ .entity = e0, .component_name = "Velocity", .field_name = "vx", .value = .{ .float = 888.0 } },
        .{ .entity = e0, .component_name = "Stats", .field_name = "hp", .value = .{ .int = 200 } },
    };
    try std.testing.expectError(error.BorrowConflict, world.applyComponentTweaks(&borrow_batch));
    try std.testing.expectEqualStrings("r01-t-borrow-conflict", ecs.tweakErrorCode(error.BorrowConflict));
    try std.testing.expect(!vel_col.isBorrowed());
    try std.testing.expectEqual(@as(f32, 3.5), try world.getFieldF32(e0, vel_id, 0));
    stats_col.releaseRead();

    // 5. Unknown component & unknown field -> exact error & ZERO writes!
    const unk_comp = [_]ecs.ComponentFieldTweak{
        .{ .entity = e0, .component_name = "Velocity", .field_name = "vx", .value = .{ .float = 333.0 } },
        .{ .entity = e0, .component_name = "MissingComp", .field_name = "x", .value = .{ .int = 1 } },
    };
    try std.testing.expectError(error.UnknownComponent, world.applyComponentTweaks(&unk_comp));
    try std.testing.expectEqualStrings("r09-tweak-unknown-component", ecs.tweakErrorCode(error.UnknownComponent));
    try std.testing.expectEqual(@as(f32, 3.5), try world.getFieldF32(e0, vel_id, 0));

    const unk_field = [_]ecs.ComponentFieldTweak{
        .{ .entity = e0, .component_name = "Velocity", .field_name = "vx", .value = .{ .float = 333.0 } },
        .{ .entity = e0, .component_name = "Stats", .field_name = "missing_field", .value = .{ .int = 1 } },
    };
    try std.testing.expectError(error.UnknownField, world.applyComponentTweaks(&unk_field));
    try std.testing.expectEqualStrings("r09-tweak-unknown-field", ecs.tweakErrorCode(error.UnknownField));
    try std.testing.expectEqual(@as(f32, 3.5), try world.getFieldF32(e0, vel_id, 0));
    try expectSoaAndPackedBitExact(&world);
}

test "S3 Stripped component metadata executes queries strictly by comp_id + field_idx and rejects source-name tweaks" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const pos_id = try world.registerComponentSchemaWithOptions("Position", &.{
        .{ .name = "f0", .kind = .f32 },
        .{ .name = "f1", .kind = .f32 },
    }, true);
    const vel_id = try world.registerComponentSchemaWithOptions("Velocity", &.{
        .{ .name = "f0", .kind = .f32 },
        .{ .name = "f1", .kind = .f32 },
    }, true);

    const e0 = try world.spawn(DynamicEcsWorld.maskFor(pos_id) | DynamicEcsWorld.maskFor(vel_id));
    try world.setFieldF32(e0, pos_id, 0, 10.0);
    try world.setFieldF32(e0, pos_id, 1, 20.0);
    try world.setFieldF32(e0, vel_id, 0, 4.0);
    try world.setFieldF32(e0, vel_id, 1, -2.0);

    // Query execution binds strictly by comp_id + field_idx (zero field-name dependence!)
    const ops = [_]ChunkBatchOp{
        .{ .kind = .f32_scale_add, .dst = .{ .access_idx = 0, .field_idx = 0 }, .a = .{ .access_idx = 1, .field_idx = 0 }, .param_idx = 0 },
        .{ .kind = .f32_scale_add, .dst = .{ .access_idx = 0, .field_idx = 1 }, .a = .{ .access_idx = 1, .field_idx = 1 }, .param_idx = 0 },
    };
    const systems = [_]SystemDesc{
        .{
            .name = "stripped_integrate",
            .accesses = &.{ .{ .comp_id = pos_id, .access = .write }, .{ .comp_id = vel_id, .access = .read } },
            .kernel = .{ .bytecode_ops = &ops },
            .params_f32 = &.{0.5},
        },
    };
    var sched = try buildConflictGraphSchedule(allocator, &systems);
    defer sched.deinit();
    const det_pool = try PersistentThreadPool.createWithMode(allocator, 1, true);
    defer det_pool.deinit();
    const st = try executeSchedule(&world, det_pool, &sched, null);
    try std.testing.expect(!st.trapped);
    try std.testing.expectEqual(@as(f32, 12.0), try world.getFieldF32(e0, pos_id, 0));
    try std.testing.expectEqual(@as(f32, 19.0), try world.getFieldF32(e0, pos_id, 1));

    // Source-name tweak on stripped component MUST reject with error.StrippedMetadata (`r09-tweak-stripped-metadata`)!
    const stripped_tw = [_]ecs.ComponentFieldTweak{
        .{ .entity = e0, .component_name = "Velocity", .field_name = "vx", .value = .{ .float = 99.0 } },
    };
    try std.testing.expectError(error.StrippedMetadata, world.applyComponentTweaks(&stripped_tw));
    try std.testing.expectEqualStrings("r09-tweak-stripped-metadata", ecs.tweakErrorCode(error.StrippedMetadata));
    try std.testing.expectEqual(@as(f32, 4.0), try world.getFieldF32(e0, vel_id, 0));
    try expectSoaAndPackedBitExact(&world);
}
