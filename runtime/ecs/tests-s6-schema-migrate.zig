// SPDX-License-Identifier: MIT
//! S6 Comprehensive Dual-Layer ECS `SoA + AoS` In-Place Schema Migration Unit & Stress Tests:
//!   1. 100,000 live entities across multiple archetypes/chunks (plus empty chunk) verifying
//!      bit-identical SoA `field_buffers` (16B-aligned) and AoS `col.data` before & after
//!      add/remove/reorder/widening migration;
//!   2. Multi-step schema evolution (`v1 -> v2 -> v3 -> v4`), no-op fast path, NaN canonicalization,
//!      and snapshot serialize/deserialize roundtrip with zero leaks (`std.testing.allocator`);
//!   3. Active-borrow guard (`error.ActiveChunkBorrow`) on read/write borrows and multi-component batches;
//!   4. Exhaustive `std.testing.FailingAllocator` OOM rollback across every staging allocation site
//!      proving 100% zero-corruption rollback and zero memory leaks;
//!   5. Fail-closed rejection of incompatible field-type mutations, duplicate/invalid layouts,
//!      stripped metadata, and batch partial-failure atomicity;
//!   6. `.tmeta` JSON-driven schema migration (`applyTmetaSchemaMigrations`).
const std = @import("std");
const ecs = @import("../ecs-jobs.zig");
const schema_mig = @import("schema-migrate.zig");

const DynamicEcsWorld = ecs.DynamicEcsWorld;
const EntityHandle = ecs.EntityHandle;
const TargetFieldSpec = schema_mig.TargetFieldSpec;
const TargetComponentSchema = schema_mig.TargetComponentSchema;

test "S6 100k-entity dual-layer SoA+AoS in-place migration across archetypes, chunks, and empty chunk" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const pos_id = try world.registerComponentSchema("Pos", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
        .{ .name = "drop_me", .kind = .i32 },
        .{ .name = "hp", .kind = .i32 },
        .{ .name = "flags", .kind = .u8 },
    });
    const vel_id = try world.registerComponentSchema("Vel", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });
    const tag_id = try world.registerComponentSchema("Tag", &.{
        .{ .name = "kind", .kind = .u16 },
    });

    const m_pos = DynamicEcsWorld.maskFor(pos_id);
    const m_vel = DynamicEcsWorld.maskFor(vel_id);
    const m_tag = DynamicEcsWorld.maskFor(tag_id);

    // Create and drain a full chunk in a dedicated `Pos`-only archetype so a real empty chunk
    // (`len == 0`) exists alongside the 3 populated archetypes during migration — verifies
    // empty-chunk `field_specs` pointer rebinding with zero UAF!
    var tmp_handles: [ecs.CHUNK_CAP]EntityHandle = undefined;
    for (0..ecs.CHUNK_CAP) |k| {
        tmp_handles[k] = try world.spawn(m_pos);
    }
    for (tmp_handles) |h| try world.despawn(h);

    const N: usize = 100_000;
    const handles = try allocator.alloc(EntityHandle, N);
    defer allocator.free(handles);

    for (0..N) |i| {
        const mask = switch (i % 3) {
            0 => m_pos | m_vel,
            1 => m_pos | m_vel | m_tag,
            else => m_pos | m_tag,
        };
        const h = try world.spawn(mask);
        handles[i] = h;

        const x_val: f32 = @as(f32, @floatFromInt(i % 4096)) * 0.25 - 100.0;
        const y_val: f32 = @as(f32, @floatFromInt((i * 7) % 2048)) * -0.5;
        const drop_val: i32 = @as(i32, @intCast(i)) * 3 - 50000;
        const hp_val: i32 = @as(i32, @intCast(i % 10000)) - 5000;
        const flags_val: u8 = @intCast(i & 0xff);

        try world.setFieldF32(h, pos_id, 0, x_val);
        try world.setFieldF32(h, pos_id, 1, y_val);
        try world.setFieldI32(h, pos_id, 2, drop_val);
        try world.setFieldI32(h, pos_id, 3, hp_val);
        try world.setFieldValue(h, pos_id, 4, .{ .u8 = flags_val });

        if ((mask & m_vel) != 0) {
            try world.setFieldF32(h, vel_id, 0, @as(f32, @floatFromInt(i % 64)) + 1.5);
            try world.setFieldF32(h, vel_id, 1, -2.5);
        }
        if ((mask & m_tag) != 0) {
            try world.setFieldValue(h, tag_id, 0, .{ .u16 = @intCast((i * 13) & 0xffff) });
        }
    }

    try std.testing.expectEqual(N, world.live_count);
    try std.testing.expectEqual(@as(usize, 0), ecs.countSoaPackedMismatches(&world));

    const tick_before = world.currentTick();
    const hash_before = world.getSchema(pos_id).?.schema_hash;

    const target_v2 = [_]TargetFieldSpec{
        .{ .name = "y", .kind = .f32 },
        .{ .name = "x", .kind = .f64 },
        .{ .name = "flags", .kind = .u8 },
        .{ .name = "z", .kind = .f32, .default_value = .{ .f32 = -12.5 } },
        .{ .name = "hp", .kind = .i64 },
        .{ .name = "layer", .kind = .u16, .default_value = .{ .u16 = 77 } },
    };

    var diff = try schema_mig.diffComponentSchema(allocator, world.getSchema(pos_id).?, &target_v2);
    defer diff.deinit(allocator);
    try std.testing.expect(diff.migratable);
    try std.testing.expect(diff.changed);
    try std.testing.expectEqual(@as(usize, 2), diff.copied_count);
    try std.testing.expectEqual(@as(usize, 2), diff.reordered_count);
    try std.testing.expectEqual(@as(usize, 2), diff.widened_count);
    try std.testing.expectEqual(@as(usize, 2), diff.added_count);
    try std.testing.expectEqual(@as(usize, 1), diff.removed_count);

    const stats = try schema_mig.migrateComponentInPlace(&world, pos_id, &target_v2);
    try std.testing.expectEqual(@as(usize, 1), stats.components_migrated);
    try std.testing.expectEqual(N, stats.entities_migrated);
    try std.testing.expectEqual(@as(usize, 1564), stats.chunks_migrated);
    try std.testing.expectEqual(@as(usize, 2), stats.fields_copied);
    try std.testing.expectEqual(@as(usize, 2), stats.fields_widened);
    try std.testing.expectEqual(@as(usize, 2), stats.fields_added);
    try std.testing.expectEqual(@as(usize, 1), stats.fields_removed);
    try std.testing.expect(stats.commit_tick > tick_before);
    try std.testing.expectEqual(@as(u64, 2), stats.last_schema_version);
    try std.testing.expect(!std.mem.eql(u8, &hash_before, &stats.last_schema_hash));

    // Dual-layer SoA === AoS invariant across ALL 100,000 entities!
    try std.testing.expectEqual(@as(usize, 0), ecs.countSoaPackedMismatches(&world));

    // Verify 16-byte SoA alignment, schema slice binding, and change ticks on EVERY chunk (including empty chunk!)
    const new_schema = world.getSchema(pos_id).?;
    try std.testing.expectEqual(@as(usize, 6), new_schema.fields.len);
    try std.testing.expectEqual(@as(usize, 8), new_schema.alignment);
    var empty_chunks_seen: usize = 0;
    for (world.archetypes.items) |*arch| {
        if ((arch.mask & m_pos) == 0) continue;
        for (arch.chunks.items) |chunk| {
            if (chunk.len == 0) empty_chunks_seen += 1;
            const col = chunk.findColumnConst(pos_id).?;
            try std.testing.expectEqual(new_schema.stride, col.stride);
            try std.testing.expectEqual(new_schema.fields.ptr, col.field_specs.ptr);
            try std.testing.expectEqual(new_schema.fields.len, col.field_buffers.len);
            try std.testing.expectEqual(stats.commit_tick, col.lastChangedTick());
            for (col.field_buffers) |fb| {
                try std.testing.expectEqual(@as(usize, 0), @intFromPtr(fb.ptr) % 16);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 1), empty_chunks_seen);

    // Verify EVERY SINGLE ONE of the 100,000 live entities in BOTH SoA and AoS byte views!
    const off_y = new_schema.fields[0].offset;
    const off_x = new_schema.fields[1].offset;
    const off_flags = new_schema.fields[2].offset;
    const off_z = new_schema.fields[3].offset;
    const off_hp = new_schema.fields[4].offset;
    const off_layer = new_schema.fields[5].offset;

    for (0..N) |i| {
        const h = handles[i];
        const exp_x_f32: f32 = @as(f32, @floatFromInt(i % 4096)) * 0.25 - 100.0;
        const exp_x_f64: f64 = @floatCast(exp_x_f32);
        const exp_y: f32 = @as(f32, @floatFromInt((i * 7) % 2048)) * -0.5;
        const exp_hp: i64 = @as(i64, @as(i32, @intCast(i % 10000)) - 5000);
        const exp_flags: u8 = @intCast(i & 0xff);

        // SoA reads
        try std.testing.expectEqual(exp_y, try world.getFieldF32(h, pos_id, 0));
        try std.testing.expectEqual(exp_x_f64, try world.getFieldF64(h, pos_id, 1));
        try std.testing.expectEqual(exp_flags, (try world.getFieldValue(h, pos_id, 2)).u8);
        try std.testing.expectEqual(@as(f32, -12.5), try world.getFieldF32(h, pos_id, 3));
        try std.testing.expectEqual(exp_hp, try world.getFieldI64(h, pos_id, 4));
        try std.testing.expectEqual(@as(u16, 77), (try world.getFieldValue(h, pos_id, 5)).u16);

        // AoS packed byte reads (must match bit-for-bit!)
        const raw = try world.getComponentBytes(h, pos_id);
        try std.testing.expectEqual(new_schema.stride, raw.len);
        const aos_y: f32 = @bitCast(std.mem.readInt(u32, raw[off_y..][0..4], .little));
        const aos_x: f64 = @bitCast(std.mem.readInt(u64, raw[off_x..][0..8], .little));
        const aos_flags: u8 = raw[off_flags];
        const aos_z: f32 = @bitCast(std.mem.readInt(u32, raw[off_z..][0..4], .little));
        const aos_hp: i64 = std.mem.readInt(i64, raw[off_hp..][0..8], .little);
        const aos_layer: u16 = std.mem.readInt(u16, raw[off_layer..][0..2], .little);
        try std.testing.expectEqual(exp_y, aos_y);
        try std.testing.expectEqual(exp_x_f64, aos_x);
        try std.testing.expectEqual(exp_flags, aos_flags);
        try std.testing.expectEqual(@as(f32, -12.5), aos_z);
        try std.testing.expectEqual(exp_hp, aos_hp);
        try std.testing.expectEqual(@as(u16, 77), aos_layer);

        // Sibling components untouched
        if ((i % 3) != 2) {
            try std.testing.expectEqual(@as(f32, @floatFromInt(i % 64)) + 1.5, try world.getFieldF32(h, vel_id, 0));
            try std.testing.expectEqual(@as(f32, -2.5), try world.getFieldF32(h, vel_id, 1));
        }
        if ((i % 3) != 0) {
            try std.testing.expectEqual(@as(u16, @intCast((i * 13) & 0xffff)), (try world.getFieldValue(h, tag_id, 0)).u16);
        }
    }

    // Spawning new entities after migration into empty/existing chunks works cleanly!
    for (0..10) |k| {
        const extra = try world.spawn(m_pos | m_vel);
        try world.setFieldF64(extra, pos_id, 1, @as(f64, @floatFromInt(k)) + 999.5);
        try std.testing.expectEqual(@as(f64, @floatFromInt(k)) + 999.5, try world.getFieldF64(extra, pos_id, 1));
    }
    try std.testing.expectEqual(@as(usize, 0), ecs.countSoaPackedMismatches(&world));
}

test "S6 repeated multi-step schema evolution v1 -> v2 -> v3 -> v4, no-op fast path, NaN canonicalization, and serialize roundtrip" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const cid = try world.registerComponentSchema("Evo", &.{
        .{ .name = "a", .kind = .i8 },
        .{ .name = "b", .kind = .f32 },
    });
    const aux = try world.registerComponentSchema("Aux", &.{.{ .name = "k", .kind = .u32 }});
    const m_c = DynamicEcsWorld.maskFor(cid);
    const m_a = DynamicEcsWorld.maskFor(aux);

    var handles: [500]EntityHandle = undefined;
    for (0..500) |i| {
        const mask = if ((i & 1) == 0) m_c else (m_c | m_a);
        handles[i] = try world.spawn(mask);
        const av: i8 = @intCast(@as(i32, @intCast(i % 200)) - 100);
        try world.setFieldValue(handles[i], cid, 0, .{ .i8 = av });
        if (i == 7) {
            // Non-canonical payload NaN to test canonical quiet NaN on f32 -> f64 widening
            const payload_nan: f32 = @bitCast(@as(u32, 0x7fc0_0123));
            try world.setFieldF32(handles[i], cid, 1, payload_nan);
        } else {
            try world.setFieldF32(handles[i], cid, 1, @as(f32, @floatFromInt(i)) * 0.125);
        }
        if ((mask & m_a) != 0) try world.setFieldU32(handles[i], aux, 0, @intCast(i * 11));
    }

    // No-op migration: exact same fields -> zero chunk migrations, version stays 1
    const noop_st = try schema_mig.migrateComponentInPlace(&world, cid, &.{
        .{ .name = "a", .kind = .i8 },
        .{ .name = "b", .kind = .f32 },
    });
    try std.testing.expectEqual(@as(usize, 0), noop_st.components_migrated);
    try std.testing.expectEqual(@as(usize, 1), noop_st.components_unchanged);
    try std.testing.expectEqual(@as(usize, 0), noop_st.chunks_migrated);
    try std.testing.expectEqual(@as(u64, 1), world.getSchema(cid).?.schema_version);

    // v1 -> v2: reorder b before a, widen a: i8 -> i16, add c: bool = true
    const st2 = try schema_mig.migrateComponentInPlace(&world, cid, &.{
        .{ .name = "b", .kind = .f32 },
        .{ .name = "a", .kind = .i16 },
        .{ .name = "c", .kind = .bool, .default_value = .{ .bool = true } },
    });
    try std.testing.expectEqual(@as(u64, 2), st2.last_schema_version);
    try std.testing.expectEqual(@as(usize, 0), ecs.countSoaPackedMismatches(&world));

    // v2 -> v3: add d: u32 = 999, widen b: f32 -> f64, widen a: i16 -> i32, reorder c first
    const st3 = try schema_mig.migrateComponentByNameInPlace(&world, "Evo", &.{
        .{ .name = "c", .kind = .bool },
        .{ .name = "d", .kind = .u32, .default_value = .{ .u32 = 999 } },
        .{ .name = "b", .kind = .f64 },
        .{ .name = "a", .kind = .i32 },
    });
    try std.testing.expectEqual(@as(u64, 3), st3.last_schema_version);
    try std.testing.expectEqual(@as(usize, 0), ecs.countSoaPackedMismatches(&world));

    // Verify canonical quiet NaN on entity 7 after f32 -> f64 widening!
    const nan_f64 = try world.getFieldF64(handles[7], cid, 2);
    try std.testing.expectEqual(@as(u64, 0x7ff8_0000_0000_0000), @as(u64, @bitCast(nan_f64)));

    // v3 -> v4: widen d: u32 -> u64, widen a: i32 -> i64, remove b and c, add zero-default e: f32
    const st4 = try schema_mig.migrateComponentInPlace(&world, cid, &.{
        .{ .name = "d", .kind = .u64 },
        .{ .name = "e", .kind = .f32 },
        .{ .name = "a", .kind = .i64 },
    });
    try std.testing.expectEqual(@as(u64, 4), st4.last_schema_version);
    try std.testing.expectEqual(@as(usize, 0), ecs.countSoaPackedMismatches(&world));

    for (0..500) |i| {
        const exp_a: i64 = @as(i64, @as(i8, @intCast(@as(i32, @intCast(i % 200)) - 100)));
        try std.testing.expectEqual(@as(u64, 999), try world.getFieldU64(handles[i], cid, 0));
        try std.testing.expectEqual(@as(f32, 0.0), try world.getFieldF32(handles[i], cid, 1));
        try std.testing.expectEqual(exp_a, try world.getFieldI64(handles[i], cid, 2));
        if ((i & 1) == 1) try std.testing.expectEqual(@as(u32, @intCast(i * 11)), try world.getFieldU32(handles[i], aux, 0));
    }

    // Serialize -> deserialize roundtrip after 4 schema generations
    const snap = try world.serialize(allocator);
    defer allocator.free(snap);
    var restored = try DynamicEcsWorld.deserialize(allocator, snap);
    defer restored.deinit();
    try std.testing.expectEqual(@as(usize, 0), ecs.countSoaPackedMismatches(&restored));
    try std.testing.expectEqualSlices(u8, &ecs.computeWorldStateDigest(&world), &ecs.computeWorldStateDigest(&restored));
}

test "S6 active-borrow guard rejects migration with error.ActiveChunkBorrow before any allocation or mutation" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const pos_id = try world.registerComponentSchema("Pos", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const vel_id = try world.registerComponentSchema("Vel", &.{
        .{ .name = "vx", .kind = .f32 },
    });

    const h = try world.spawn(DynamicEcsWorld.maskFor(pos_id) | DynamicEcsWorld.maskFor(vel_id));
    try world.setFieldF32(h, pos_id, 0, 11.5);
    try world.setFieldF32(h, pos_id, 1, -3.25);
    try world.setFieldF32(h, vel_id, 0, 4.0);

    const chunk = world.archetypes.items[0].chunks.items[0];
    const pos_col = chunk.findColumn(pos_id).?;
    const vel_col = chunk.findColumn(vel_id).?;
    const digest_before = ecs.computeWorldStateDigest(&world);

    const pos_v2 = [_]TargetFieldSpec{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
        .{ .name = "z", .kind = .f32, .default_value = .{ .f32 = 1.0 } },
    };
    const vel_v2 = [_]TargetFieldSpec{
        .{ .name = "vx", .kind = .f64 },
    };

    // 1. Active read borrow on target column -> error.ActiveChunkBorrow, world untouched
    try pos_col.acquireRead();
    try std.testing.expect(world.hasActiveBorrowsForComponent(pos_id));
    try std.testing.expectError(error.ActiveChunkBorrow, schema_mig.migrateComponentInPlace(&world, pos_id, &pos_v2));
    pos_col.releaseRead();
    try std.testing.expectEqualSlices(u8, &digest_before, &ecs.computeWorldStateDigest(&world));
    try std.testing.expectEqual(@as(u64, 1), world.getSchema(pos_id).?.schema_version);

    // 2. Active write borrow on sibling column in same chunk -> error.ActiveChunkBorrow
    try vel_col.acquireWrite();
    try std.testing.expectError(error.ActiveChunkBorrow, schema_mig.migrateComponentInPlace(&world, pos_id, &pos_v2));
    // 3. Batch where component 0 has no borrow on its own archetype but component 1 is borrowed -> entire batch rejected!
    const h2 = try world.spawn(DynamicEcsWorld.maskFor(pos_id));
    try world.setFieldF32(h2, pos_id, 0, 5.0);
    const batch = [_]TargetComponentSchema{
        .{ .comp_id = pos_id, .fields = &pos_v2 },
        .{ .comp_id = vel_id, .fields = &vel_v2 },
    };
    try std.testing.expectError(error.ActiveChunkBorrow, schema_mig.applyBatchSchemaMigrations(&world, &batch));
    vel_col.releaseWrite();

    try std.testing.expectEqual(@as(u64, 1), world.getSchema(pos_id).?.schema_version);
    try std.testing.expectEqual(@as(u64, 1), world.getSchema(vel_id).?.schema_version);

    // 4. Once borrows are released, batch succeeds cleanly!
    const st = try schema_mig.applyBatchSchemaMigrations(&world, &batch);
    try std.testing.expectEqual(@as(usize, 2), st.components_migrated);
    try std.testing.expectEqual(@as(f32, 1.0), try world.getFieldF32(h, pos_id, 2));
    try std.testing.expectEqual(@as(f64, 4.0), try world.getFieldF64(h, vel_id, 0));
    try std.testing.expectEqual(@as(usize, 0), ecs.countSoaPackedMismatches(&world));
}

test "S6 FailingAllocator exhaustive OOM rollback leaves world 100% intact with zero leaks" {
    var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    const alloc = fa.allocator();

    var world = DynamicEcsWorld.init(alloc);
    defer world.deinit();

    const pos_id = try world.registerComponentSchema("Pos", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const stats_id = try world.registerComponentSchema("Stats", &.{
        .{ .name = "hp", .kind = .i32 },
        .{ .name = "armor", .kind = .u16 },
    });

    const m_pos = DynamicEcsWorld.maskFor(pos_id);
    const m_stats = DynamicEcsWorld.maskFor(stats_id);
    var handles: [200]EntityHandle = undefined;
    for (0..200) |i| {
        const mask = if ((i % 2) == 0) (m_pos | m_stats) else m_pos;
        handles[i] = try world.spawn(mask);
        try world.setFieldF32(handles[i], pos_id, 0, @as(f32, @floatFromInt(i)) + 0.5);
        try world.setFieldF32(handles[i], pos_id, 1, @as(f32, @floatFromInt(i)) * -2.0);
        if ((mask & m_stats) != 0) {
            try world.setFieldI32(handles[i], stats_id, 0, @intCast(100 + i));
            try world.setFieldValue(handles[i], stats_id, 1, .{ .u16 = @intCast(i % 50) });
        }
    }

    const digest_before = ecs.computeWorldStateDigest(&world);
    const pos_hash_before = world.getSchema(pos_id).?.schema_hash;
    const stats_hash_before = world.getSchema(stats_id).?.schema_hash;
    const live_bytes_before = fa.allocated_bytes - fa.freed_bytes;

    const batch = [_]TargetComponentSchema{
        .{
            .comp_id = pos_id,
            .fields = &.{
                .{ .name = "y", .kind = .f64 },
                .{ .name = "x", .kind = .f32 },
                .{ .name = "z", .kind = .f32, .default_value = .{ .f32 = 42.25 } },
            },
        },
        .{
            .comp_id = stats_id,
            .fields = &.{
                .{ .name = "hp", .kind = .i64 },
                .{ .name = "shield", .kind = .u32, .default_value = .{ .u32 = 500 } },
                .{ .name = "armor", .kind = .u32 },
            },
        },
    };

    var oom_hits: usize = 0;
    var succeeded = false;
    for (0..2048) |fail_at| {
        fa.alloc_index = 0;
        fa.fail_index = fail_at;
        const result = schema_mig.applyBatchSchemaMigrations(&world, &batch);
        fa.fail_index = std.math.maxInt(usize);

        if (result) |st| {
            try std.testing.expectEqual(@as(usize, 2), st.components_migrated);
            succeeded = true;
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            oom_hits += 1;
            // After EVERY single OOM failure, world MUST be 100% bit-identical with zero leaked staged bytes!
            try std.testing.expectEqual(live_bytes_before, fa.allocated_bytes - fa.freed_bytes);
            try std.testing.expectEqual(@as(usize, 0), ecs.countSoaPackedMismatches(&world));
            try std.testing.expectEqualSlices(u8, &digest_before, &ecs.computeWorldStateDigest(&world));
            try std.testing.expectEqual(@as(u64, 1), world.getSchema(pos_id).?.schema_version);
            try std.testing.expectEqual(@as(u64, 1), world.getSchema(stats_id).?.schema_version);
            try std.testing.expectEqualSlices(u8, &pos_hash_before, &world.getSchema(pos_id).?.schema_hash);
            try std.testing.expectEqualSlices(u8, &stats_hash_before, &world.getSchema(stats_id).?.schema_hash);
        }
    }

    try std.testing.expect(succeeded);
    try std.testing.expect(oom_hits >= 15);
    try std.testing.expectEqual(@as(usize, 0), ecs.countSoaPackedMismatches(&world));
    for (0..200) |i| {
        try std.testing.expectEqual(@as(f64, @as(f32, @floatFromInt(i)) * -2.0), try world.getFieldF64(handles[i], pos_id, 0));
        try std.testing.expectEqual(@as(f32, @floatFromInt(i)) + 0.5, try world.getFieldF32(handles[i], pos_id, 1));
        try std.testing.expectEqual(@as(f32, 42.25), try world.getFieldF32(handles[i], pos_id, 2));
        if ((i % 2) == 0) {
            try std.testing.expectEqual(@as(i64, @intCast(100 + i)), try world.getFieldI64(handles[i], stats_id, 0));
            try std.testing.expectEqual(@as(u32, 500), try world.getFieldU32(handles[i], stats_id, 1));
            try std.testing.expectEqual(@as(u32, @intCast(i % 50)), try world.getFieldU32(handles[i], stats_id, 2));
        }
    }
}

test "S6 incompatible type changes, invalid layouts, stripped metadata, and batch partial-failure reject fail-closed" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const comp_a = try world.registerComponentSchema("CompA", &.{
        .{ .name = "f", .kind = .f32 },
        .{ .name = "d", .kind = .f64 },
        .{ .name = "n", .kind = .i32 },
        .{ .name = "flag", .kind = .bool },
    });
    const comp_b = try world.registerComponentSchema("CompB", &.{
        .{ .name = "v", .kind = .i64 },
    });
    const stripped_id = try world.registerComponentSchemaWithOptions("Secret", &.{
        .{ .name = "s", .kind = .i32 },
    }, true);

    const h = try world.spawn(DynamicEcsWorld.maskFor(comp_a) | DynamicEcsWorld.maskFor(comp_b));
    try world.setFieldF32(h, comp_a, 0, 3.5);
    try world.setFieldF64(h, comp_a, 1, 9.25);
    try world.setFieldI32(h, comp_a, 2, -42);
    try world.setFieldBool(h, comp_a, 3, true);
    try world.setFieldI64(h, comp_b, 0, 123456);

    const digest_before = ecs.computeWorldStateDigest(&world);

    // Incompatible type changes MUST be rejected fail-closed
    const bad_cases = [_]TargetFieldSpec{
        .{ .name = "f", .kind = .i32 }, // float -> int
        .{ .name = "d", .kind = .f32 }, // f64 -> f32 narrowing
        .{ .name = "n", .kind = .u32 }, // signed -> unsigned
        .{ .name = "n", .kind = .f32 }, // i32 -> f32 precision loss
        .{ .name = "flag", .kind = .i32 }, // bool -> int
        .{ .name = "n", .kind = .bool }, // int -> bool
    };
    for (bad_cases) |bad| {
        const single = [_]TargetFieldSpec{bad};
        var diff = try schema_mig.diffComponentSchema(allocator, world.getSchema(comp_a).?, &single);
        defer diff.deinit(allocator);
        try std.testing.expect(!diff.migratable);
        try std.testing.expectEqual(@as(?schema_mig.MigrationError, error.IncompatibleFieldType), diff.first_error);
        try std.testing.expectError(error.IncompatibleFieldType, schema_mig.migrateComponentInPlace(&world, comp_a, &single));
    }

    // Invalid schemas & defaults
    try std.testing.expectError(error.InvalidSchema, schema_mig.migrateComponentInPlace(&world, comp_a, &.{}));
    try std.testing.expectError(error.DuplicateFieldName, schema_mig.migrateComponentInPlace(&world, comp_a, &.{
        .{ .name = "f", .kind = .f32 },
        .{ .name = "f", .kind = .f32 },
    }));
    try std.testing.expectError(error.InvalidSchema, schema_mig.migrateComponentInPlace(&world, comp_a, &.{
        .{ .name = "f", .kind = .f32, .offset = 2 }, // misaligned for f32 (align 4)
    }));
    try std.testing.expectError(error.InvalidDefaultValue, schema_mig.migrateComponentInPlace(&world, comp_a, &.{
        .{ .name = "f", .kind = .f32 },
        .{ .name = "extra", .kind = .f32, .default_value = .{ .i32 = 5 } },
    }));
    try std.testing.expectError(error.StrippedMetadata, schema_mig.migrateComponentInPlace(&world, stripped_id, &.{
        .{ .name = "s", .kind = .i64 },
    }));
    try std.testing.expectError(error.UnknownComponent, schema_mig.migrateComponentByNameInPlace(&world, "MissingComp", &.{
        .{ .name = "x", .kind = .f32 },
    }));

    // Batch atomicity: CompA valid + CompB incompatible (i64 -> i32 narrowing) -> CompA MUST stay untouched!
    try std.testing.expectError(error.IncompatibleFieldType, schema_mig.applyBatchSchemaMigrations(&world, &.{
        .{ .comp_id = comp_a, .fields = &.{ .{ .name = "f", .kind = .f64 }, .{ .name = "added", .kind = .u8 } } },
        .{ .comp_id = comp_b, .fields = &.{.{ .name = "v", .kind = .i32 }} },
    }));
    try std.testing.expectError(error.DuplicateComponentInBatch, schema_mig.applyBatchSchemaMigrations(&world, &.{
        .{ .comp_id = comp_a, .fields = &.{.{ .name = "f", .kind = .f64 }} },
        .{ .comp_id = comp_a, .fields = &.{.{ .name = "f", .kind = .f32 }} },
    }));

    try std.testing.expectEqualSlices(u8, &digest_before, &ecs.computeWorldStateDigest(&world));
    try std.testing.expectEqual(@as(u64, 1), world.getSchema(comp_a).?.schema_version);
    try std.testing.expectEqual(@as(u64, 1), world.getSchema(comp_b).?.schema_version);
}

test "S6 applyTmetaSchemaMigrations drives live dual-layer SoA+AoS migration directly from .tmeta JSON" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const tf_id = try world.registerComponentSchema("Transform", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
        .{ .name = "obsolete", .kind = .i32 },
    });

    var handles: [96]EntityHandle = undefined;
    for (0..96) |i| {
        handles[i] = try world.spawn(DynamicEcsWorld.maskFor(tf_id));
        try world.setFieldF32(handles[i], tf_id, 0, @as(f32, @floatFromInt(i)) + 1.25);
        try world.setFieldF32(handles[i], tf_id, 1, @as(f32, @floatFromInt(i)) * -0.5);
        try world.setFieldI32(handles[i], tf_id, 2, @intCast(i));
    }

    const tmeta_v2 =
        \\{"family":"tsfg.tmeta","payload":"{\"types\":[{\"align\":8,\"componentId\":\"type:/src/m.ts:Transform\",\"fields\":[{\"align\":4,\"fieldIndex\":0,\"name\":\"y\",\"offset\":0,\"readonly\":false,\"size\":4,\"type\":\"f32\"},{\"align\":8,\"fieldIndex\":1,\"name\":\"x\",\"offset\":8,\"readonly\":false,\"size\":8,\"type\":\"f64\"},{\"align\":4,\"defaultVal\":2.5,\"fieldIndex\":2,\"name\":\"scale\",\"offset\":16,\"readonly\":false,\"size\":4,\"type\":\"f32\"}],\"id\":\"type:/src/m.ts:Transform\",\"isAbi\":false,\"isComponent\":true,\"kind\":\"component\",\"name\":\"Transform\",\"size\":24,\"stride\":24}]}","version":1}
    ;

    const st = try schema_mig.applyTmetaSchemaMigrations(&world, allocator, tmeta_v2);
    try std.testing.expectEqual(@as(usize, 1), st.components_migrated);
    try std.testing.expectEqual(@as(usize, 96), st.entities_migrated);
    try std.testing.expectEqual(@as(usize, 0), ecs.countSoaPackedMismatches(&world));

    for (0..96) |i| {
        try std.testing.expectEqual(@as(f32, @floatFromInt(i)) * -0.5, try world.getFieldF32(handles[i], tf_id, 0));
        try std.testing.expectEqual(@as(f64, @as(f32, @floatFromInt(i)) + 1.25), try world.getFieldF64(handles[i], tf_id, 1));
        try std.testing.expectEqual(@as(f32, 2.5), try world.getFieldF32(handles[i], tf_id, 2));
    }

    // Breaking .tmeta with Handle<Entity> field type on existing component -> fail closed!
    const digest_v2 = ecs.computeWorldStateDigest(&world);
    const tmeta_bad =
        \\{"types":[{"name":"Transform","kind":"component","isComponent":true,"fields":[{"name":"x","type":"Handle<Entity>"}]}]}
    ;
    try std.testing.expectError(error.IncompatibleFieldType, schema_mig.applyTmetaSchemaMigrations(&world, allocator, tmeta_bad));
    try std.testing.expectEqualSlices(u8, &digest_v2, &ecs.computeWorldStateDigest(&world));
}

test "S6 regressions: merge types+components, removed live component, strict layout ints, lossless u64/i64 defaults, col write lock & deserialize stride cap" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const stats_id = try world.registerComponentSchema("Stats", &.{
        .{ .name = "hp", .kind = .i32 },
    });
    const extra_id = try world.registerComponentSchema("Extra", &.{
        .{ .name = "flag", .kind = .bool },
    });
    const h = try world.spawn(DynamicEcsWorld.maskFor(stats_id) | DynamicEcsWorld.maskFor(extra_id));
    try world.setFieldI32(h, stats_id, 0, 77);
    try world.setFieldBool(h, extra_id, 0, true);

    // 1. Non-empty `types` containing a non-component `value` struct MUST NOT hide `components`!
    // Also exercises lossless `u64::MAX` decimal string default and `INT64_MIN` default!
    const tmeta_merged =
        \\{"types":[{"name":"Vec2Val","kind":"value","isComponent":false,"fields":[{"name":"x","type":"f32"}]},{"name":"Extra","kind":"component","isComponent":true,"fields":[{"name":"flag","type":"bool"}]}],"components":[{"name":"Stats","fields":[{"name":"hp","type":"i32"},{"name":"bigU64","type":"u64","defaultVal":"18446744073709551615"},{"name":"minI64","type":"i64","defaultVal":-9223372036854775808}]}]}
    ;
    const st = try schema_mig.applyTmetaSchemaMigrations(&world, allocator, tmeta_merged);
    try std.testing.expectEqual(@as(usize, 1), st.components_migrated);
    try std.testing.expectEqual(@as(i32, 77), try world.getFieldI32(h, stats_id, 0));
    try std.testing.expectEqual(std.math.maxInt(u64), try world.getFieldU64(h, stats_id, 1));
    try std.testing.expectEqual(std.math.minInt(i64), try world.getFieldI64(h, stats_id, 2));
    // Verify write locks were cleanly released after commit
    const col = world.archetypes.items[0].chunks.items[0].findColumn(stats_id).?;
    try std.testing.expect(!col.isBorrowed());

    // 2. Active reader borrow blocks migration fail-closed (via canonical `col.acquireWrite()`)
    try col.acquireRead();
    defer col.releaseRead();
    try std.testing.expectError(error.ActiveChunkBorrow, schema_mig.migrateComponentInPlace(&world, stats_id, &.{
        .{ .name = "hp", .kind = .i64 },
        .{ .name = "bigU64", .kind = .u64 },
        .{ .name = "minI64", .kind = .i64 },
    }));

    // 3. Disappearing live registered component (`Extra` omitted) MUST fail closed!
    const tmeta_missing =
        \\{"components":[{"name":"Stats","fields":[{"name":"hp","type":"i32"}]}]}
    ;
    try std.testing.expectError(error.UnknownComponent, schema_mig.applyTmetaSchemaMigrations(&world, allocator, tmeta_missing));

    // 4. Negative / float layout values in `.tmeta` MUST fail closed (`error.MalformedMetadata`)!
    const tmeta_neg_off =
        \\{"components":[{"name":"Stats","fields":[{"name":"hp","type":"i32","offset":-4}]},{"name":"Extra","fields":[{"name":"flag","type":"bool"}]}]}
    ;
    const tmeta_float_stride =
        \\{"components":[{"name":"Stats","stride":12.5,"fields":[{"name":"hp","type":"i32"}]},{"name":"Extra","fields":[{"name":"flag","type":"bool"}]}]}
    ;
    try std.testing.expectError(error.MalformedMetadata, schema_mig.applyTmetaSchemaMigrations(&world, allocator, tmeta_neg_off));
    try std.testing.expectError(error.MalformedMetadata, schema_mig.applyTmetaSchemaMigrations(&world, allocator, tmeta_float_stride));

    // 5. `DynamicEcsWorld.deserialize` rejects raw component with `stride > 65536`!
    var raw_world = DynamicEcsWorld.init(allocator);
    defer raw_world.deinit();
    _ = try raw_world.registerComponent("Blob", 16, 4);
    const snap = try raw_world.serialize(allocator);
    defer allocator.free(snap);
    // Patch stride (right after header(48) + schema_count(4) + id(4) + nlen(4) + "Blob"(4) = offset 64)
    const bad_snap = try allocator.dupe(u8, snap);
    defer allocator.free(bad_snap);
    std.mem.writeInt(u32, bad_snap[64..68], 65537, .little);
    var bad_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bad_snap[48..], &bad_digest, .{});
    @memcpy(bad_snap[16..48], &bad_digest);
    try std.testing.expectError(error.CorruptSnapshot, DynamicEcsWorld.deserialize(allocator, bad_snap));
}

test "S6 pooled chunks migrate alongside live chunks and bump schema_epoch" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const epoch_before_reg = world.schema_epoch;
    const cid = try world.registerComponentSchema("Pooled", &.{
        .{ .name = "x", .kind = .i16 },
    });
    try std.testing.expect(world.schema_epoch > epoch_before_reg);
    const mask = DynamicEcsWorld.maskFor(cid);

    // Fill chunk 0 and spawn one row into chunk 1 so batching allocates pooled chunks.
    var handles: [ecs.CHUNK_CAP + 1]EntityHandle = undefined;
    for (0..handles.len) |i| {
        handles[i] = try world.spawn(mask);
        try world.setFieldValue(handles[i], cid, 0, .{ .i16 = @intCast(i) });
    }
    try std.testing.expect(world.archetypes.items[0].pooled_chunks.items.len > 0);
    const pooled_ptr = world.archetypes.items[0].pooled_chunks.items[world.archetypes.items[0].pooled_chunks.items.len - 1];

    const epoch_before_mig = world.schema_epoch;
    const st = try schema_mig.migrateComponentInPlace(&world, cid, &.{
        .{ .name = "x", .kind = .i32 },
        .{ .name = "bonus", .kind = .f32, .default_value = .{ .f32 = 3.5 } },
    });
    try std.testing.expectEqual(@as(usize, 1), st.components_migrated);
    try std.testing.expectEqual(epoch_before_mig +% 1, world.schema_epoch);

    const new_specs = world.getSchema(cid).?.fields;
    try std.testing.expectEqual(new_specs.ptr, pooled_ptr.columns[0].field_specs.ptr);
    try std.testing.expectEqual(world.getSchema(cid).?.stride, pooled_ptr.columns[0].stride);

    // Fill chunk 1 to pop the migrated pooled chunk and verify zero UAF / valid SoA+AoS layout.
    var extra: [ecs.CHUNK_CAP]EntityHandle = undefined;
    for (0..extra.len) |i| {
        extra[i] = try world.spawn(mask);
        try world.setFieldI32(extra[i], cid, 0, @intCast(1000 + i));
        try world.setFieldF32(extra[i], cid, 1, 7.25);
    }
    try std.testing.expectEqual(@as(i32, 1000 + ecs.CHUNK_CAP - 1), try world.getFieldI32(extra[ecs.CHUNK_CAP - 1], cid, 0));
    try std.testing.expectEqual(@as(f32, 7.25), try world.getFieldF32(extra[ecs.CHUNK_CAP - 1], cid, 1));
    try std.testing.expectEqual(@as(usize, 0), ecs.countSoaPackedMismatches(&world));
}

