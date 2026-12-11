// SPDX-License-Identifier: MIT
//! E5 C-ABI Host Exports for `DynamicEcsWorld` (`change_tick`, component storage, deterministic
//! world SHA-256 digest) and Multi-Worker Deterministic `WaveCommandQueue` (`CommandBuffer`).
const std = @import("std");
const c_eng = @import("engine.zig");
const ecs = @import("../ecs-jobs.zig");

const unwrapEngine = c_eng.unwrapEngine;

pub const TsfgResourceHandle = extern struct {
    index: u32,
    generation: u32,
};

pub const TsfgEcsCmdReplayStats = extern struct {
    recorded: u64,
    replayed: u64,
    spawned: u64,
    despawned: u64,
    added_components: u64,
    updated_components: u64,
    removed_components: u64,
    rejected_stale: u64,
    rejected_invalid: u64,
    replay_tick: u64,
};

fn unwrapCmdQueue(ptr: ?*anyopaque) ?*ecs.WaveCommandQueue {
    const raw = ptr orelse return null;
    return @ptrCast(@alignCast(raw));
}

pub export fn tsfg_ecs_change_tick(handle: ?*anyopaque) callconv(.c) u64 {
    const eng = unwrapEngine(handle) orelse return 0;
    return eng.dynamic_world.currentTick();
}

pub export fn tsfg_ecs_advance_tick(handle: ?*anyopaque) callconv(.c) u64 {
    const eng = unwrapEngine(handle) orelse return 0;
    return eng.dynamic_world.nextTick();
}

pub export fn tsfg_ecs_live_count(handle: ?*anyopaque) callconv(.c) usize {
    const eng = unwrapEngine(handle) orelse return 0;
    return eng.dynamic_world.live_count;
}

pub export fn tsfg_ecs_register_component(
    handle: ?*anyopaque,
    name_z: ?[*:0]const u8,
    stride: usize,
    alignment: usize,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const raw_name = name_z orelse return -2;
    const name = std.mem.span(raw_name);
    const cid = eng.dynamic_world.registerComponent(name, stride, alignment) catch return -3;
    return @intCast(cid);
}

pub export fn tsfg_ecs_spawn(
    handle: ?*anyopaque,
    mask: u64,
    out_handle: ?*TsfgResourceHandle,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const h = eng.dynamic_world.spawn(mask) catch return -2;
    if (out_handle) |oh| oh.* = .{ .index = h.index, .generation = h.generation };
    return 0;
}

pub export fn tsfg_ecs_despawn(
    handle: ?*anyopaque,
    entity: TsfgResourceHandle,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    eng.dynamic_world.despawn(.{ .index = entity.index, .generation = entity.generation }) catch |err| {
        return if (err == error.StaleEntity) -3 else -2;
    };
    return 0;
}

pub export fn tsfg_ecs_set_component_bytes(
    handle: ?*anyopaque,
    entity: TsfgResourceHandle,
    comp_id: u32,
    bytes: ?[*]const u8,
    len: usize,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const ptr = bytes orelse return -2;
    eng.dynamic_world.setComponentBytes(
        .{ .index = entity.index, .generation = entity.generation },
        comp_id,
        ptr[0..len],
    ) catch |err| {
        return if (err == error.StaleEntity) -3 else -2;
    };
    return 0;
}

pub export fn tsfg_ecs_get_component_bytes(
    handle: ?*anyopaque,
    entity: TsfgResourceHandle,
    comp_id: u32,
    out_bytes: ?[*]u8,
    len: usize,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const dst = out_bytes orelse return -2;
    const src = eng.dynamic_world.getComponentBytes(
        .{ .index = entity.index, .generation = entity.generation },
        comp_id,
    ) catch |err| {
        return if (err == error.StaleEntity) -3 else -2;
    };
    if (len < src.len) return -4;
    @memcpy(dst[0..src.len], src);
    return 0;
}

pub export fn tsfg_ecs_world_digest(
    handle: ?*anyopaque,
    out_sha256: ?*[32]u8,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const out = out_sha256 orelse return -2;
    out.* = ecs.computeWorldStateDigest(&eng.dynamic_world);
    return 0;
}

pub export fn tsfg_ecs_cmd_queue_create(
    handle: ?*anyopaque,
    worker_count: u32,
) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    const q = eng.allocator.create(ecs.WaveCommandQueue) catch return null;
    q.* = ecs.WaveCommandQueue.init(eng.allocator, @max(worker_count, 1)) catch {
        eng.allocator.destroy(q);
        return null;
    };
    return q;
}

pub export fn tsfg_ecs_cmd_queue_destroy(
    handle: ?*anyopaque,
    queue_raw: ?*anyopaque,
) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    const q = unwrapCmdQueue(queue_raw) orelse return;
    q.deinit();
    eng.allocator.destroy(q);
}

pub export fn tsfg_ecs_cmd_spawn(
    queue_raw: ?*anyopaque,
    worker_idx: u32,
    sys_idx: u32,
    chunk_id: u64,
    row_idx: u32,
    local_seq: u32,
    comp_ids: ?[*]const u32,
    payloads: ?[*]const ?[*]const u8,
    payload_lens: ?[*]const usize,
    comp_count: u32,
    out_placeholder: ?*TsfgResourceHandle,
) callconv(.c) i32 {
    const q = unwrapCmdQueue(queue_raw) orelse return -1;
    const ids = comp_ids orelse return -2;
    if (comp_count == 0 or comp_count > 64) return -2;
    var stack_buf: [64]ecs.ComponentPayload = undefined;
    for (0..comp_count) |i| {
        var opt_bytes: ?[]const u8 = null;
        if (payloads) |ps| {
            if (ps[i]) |p| {
                const plen = if (payload_lens) |ls| ls[i] else 0;
                opt_bytes = p[0..plen];
            }
        }
        stack_buf[i] = .{ .comp_id = ids[i], .bytes = opt_bytes };
    }
    const ph = q.workerBuffer(worker_idx).recordSpawn(
        .{ .system_idx = sys_idx, .chunk_id = chunk_id, .row_idx = row_idx, .local_seq = local_seq },
        stack_buf[0..comp_count],
    ) catch return -3;
    if (out_placeholder) |oh| oh.* = .{ .index = ph.index, .generation = ph.generation };
    return 0;
}

pub export fn tsfg_ecs_cmd_despawn(
    queue_raw: ?*anyopaque,
    worker_idx: u32,
    sys_idx: u32,
    chunk_id: u64,
    row_idx: u32,
    local_seq: u32,
    entity: TsfgResourceHandle,
) callconv(.c) i32 {
    const q = unwrapCmdQueue(queue_raw) orelse return -1;
    q.workerBuffer(worker_idx).recordDespawn(
        .{ .system_idx = sys_idx, .chunk_id = chunk_id, .row_idx = row_idx, .local_seq = local_seq },
        .{ .index = entity.index, .generation = entity.generation },
    ) catch return -3;
    return 0;
}

pub export fn tsfg_ecs_cmd_add_component(
    queue_raw: ?*anyopaque,
    worker_idx: u32,
    sys_idx: u32,
    chunk_id: u64,
    row_idx: u32,
    local_seq: u32,
    entity: TsfgResourceHandle,
    comp_id: u32,
    bytes: ?[*]const u8,
    len: usize,
) callconv(.c) i32 {
    const q = unwrapCmdQueue(queue_raw) orelse return -1;
    const opt_bytes: ?[]const u8 = if (bytes) |p| p[0..len] else null;
    q.workerBuffer(worker_idx).recordAddComponent(
        .{ .system_idx = sys_idx, .chunk_id = chunk_id, .row_idx = row_idx, .local_seq = local_seq },
        .{ .index = entity.index, .generation = entity.generation },
        comp_id,
        opt_bytes,
    ) catch return -3;
    return 0;
}

pub export fn tsfg_ecs_cmd_remove_component(
    queue_raw: ?*anyopaque,
    worker_idx: u32,
    sys_idx: u32,
    chunk_id: u64,
    row_idx: u32,
    local_seq: u32,
    entity: TsfgResourceHandle,
    comp_id: u32,
) callconv(.c) i32 {
    const q = unwrapCmdQueue(queue_raw) orelse return -1;
    q.workerBuffer(worker_idx).recordRemoveComponent(
        .{ .system_idx = sys_idx, .chunk_id = chunk_id, .row_idx = row_idx, .local_seq = local_seq },
        .{ .index = entity.index, .generation = entity.generation },
        comp_id,
    ) catch return -3;
    return 0;
}

pub export fn tsfg_ecs_cmd_replay(
    handle: ?*anyopaque,
    queue_raw: ?*anyopaque,
    out_stats: ?*TsfgEcsCmdReplayStats,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const q = unwrapCmdQueue(queue_raw) orelse return -2;
    const st = q.replayDeterministic(&eng.dynamic_world) catch return -3;
    if (out_stats) |os| {
        os.* = .{
            .recorded = st.recorded,
            .replayed = st.replayed,
            .spawned = st.spawned,
            .despawned = st.despawned,
            .added_components = st.added_components,
            .updated_components = st.updated_components,
            .removed_components = st.removed_components,
            .rejected_stale = st.rejected_stale,
            .rejected_invalid = st.rejected_invalid,
            .replay_tick = st.replay_tick,
        };
    }
    return 0;
}
