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
    const prof = if (eng.rt.trace.isActive()) &eng.rt.trace else null;
    const t0 = if (prof) |p| p.beginZone("ecs", "ecs.cmd_replay", 0) else 0;
    const st = q.replayDeterministic(&eng.dynamic_world) catch {
        if (prof) |p| p.endZone(t0, "ecs", "ecs.cmd_replay", 0);
        return -3;
    };
    if (prof) |p| p.endZone(t0, "ecs", "ecs.cmd_replay", st.replayed);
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

// ============================================================================
// Wave P4-1: ECS Flight Recorder, ReplayRing & `.treplay` C-ABI Helpers
// ============================================================================
fn unwrapReplayRing(ptr: ?*anyopaque) ?*ecs.ReplayRing {
    const raw = ptr orelse return null;
    return @ptrCast(@alignCast(raw));
}

pub export fn tsfg_ecs_replay_create(
    handle: ?*anyopaque,
    capacity: u32,
    world_seed: u64,
    digest_mode: u32,
) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    const mode = ecs.ReplayDigestMode.fromU32(digest_mode) orelse return null;
    const cap: usize = if (capacity == 0) ecs.DEFAULT_REPLAY_RING_CAP else @intCast(capacity);
    const ring = eng.allocator.create(ecs.ReplayRing) catch return null;
    ring.* = ecs.ReplayRing.init(eng.allocator, cap, world_seed, mode) catch {
        eng.allocator.destroy(ring);
        return null;
    };
    return ring;
}

pub export fn tsfg_ecs_replay_destroy(
    handle: ?*anyopaque,
    replay_raw: ?*anyopaque,
) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    const ring = unwrapReplayRing(replay_raw) orelse return;
    ring.deinitWithWorld(&eng.dynamic_world);
    eng.allocator.destroy(ring);
}

pub export fn tsfg_ecs_replay_set_digest_mode(
    replay_raw: ?*anyopaque,
    digest_mode: u32,
) callconv(.c) i32 {
    const ring = unwrapReplayRing(replay_raw) orelse return -1;
    const mode = ecs.ReplayDigestMode.fromU32(digest_mode) orelse return -2;
    ring.setDigestMode(mode);
    return 0;
}

pub export fn tsfg_ecs_replay_capture_base(
    handle: ?*anyopaque,
    replay_raw: ?*anyopaque,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const ring = unwrapReplayRing(replay_raw) orelse return -2;
    ring.captureBaseSnapshot(&eng.dynamic_world) catch return -3;
    return 0;
}

pub export fn tsfg_ecs_replay_record_event(
    replay_raw: ?*anyopaque,
    frame_idx: u32,
    event_kind: u16,
    key_or_id: u64,
    raw_bytes: ?[*]const u8,
    raw_len: u32,
) callconv(.c) i32 {
    const ring = unwrapReplayRing(replay_raw) orelse return -1;
    const kind = ecs.ReplayEventKind.fromU16(event_kind) orelse return -2;
    if (raw_len > 0 and raw_bytes == null) return -2;
    const slice: []const u8 = if (raw_len > 0) raw_bytes.?[0..raw_len] else &.{};
    ring.recordEvent(frame_idx, .{ .event_kind = kind, .key_or_id = key_or_id, .raw_bytes = slice }) catch return -3;
    return 0;
}

pub export fn tsfg_ecs_replay_record_frame(
    handle: ?*anyopaque,
    replay_raw: ?*anyopaque,
    frame_idx: u32,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const ring = unwrapReplayRing(replay_raw) orelse return -2;
    const prof = if (eng.rt.trace.isActive()) &eng.rt.trace else null;
    const t0 = if (prof) |p| p.beginZone("ecs", "ecs.replay_record_frame", @intCast(eng.dynamic_world.live_count)) else 0;
    defer if (prof) |p| p.endZone(t0, "ecs", "ecs.replay_record_frame", @intCast(eng.dynamic_world.live_count));
    ring.recordFrame(&eng.dynamic_world, frame_idx, &.{}) catch return -3;
    return 0;
}

pub export fn tsfg_ecs_replay_restore_frame(
    handle: ?*anyopaque,
    replay_raw: ?*anyopaque,
    frame_idx: u32,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const ring = unwrapReplayRing(replay_raw) orelse return -2;
    ring.restoreFrame(&eng.dynamic_world, frame_idx) catch |err| {
        return if (err == error.FrameNotFound) -4 else -3;
    };
    return 0;
}

pub export fn tsfg_ecs_replay_get_frame_hash(
    replay_raw: ?*anyopaque,
    frame_idx: u32,
    out_hash: ?*u64,
) callconv(.c) i32 {
    const ring = unwrapReplayRing(replay_raw) orelse return -1;
    const out = out_hash orelse return -2;
    const fd = ring.frameDigest(frame_idx) orelse return -4;
    out.* = fd.frame_hash;
    return 0;
}

pub export fn tsfg_ecs_replay_active_frames(replay_raw: ?*anyopaque) callconv(.c) u32 {
    const ring = unwrapReplayRing(replay_raw) orelse return 0;
    return @intCast(ring.activeFrameCount());
}

pub export fn tsfg_ecs_replay_export(
    handle: ?*anyopaque,
    replay_raw: ?*anyopaque,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const ring = unwrapReplayRing(replay_raw) orelse return -2;
    const dst_ptr = out_ptr orelse return -2;
    const dst_len = out_len orelse return -2;
    const encoded = ring.exportTReplay(eng.allocator) catch return -3;
    eng.owned_c_buffers.put(eng.allocator, @intFromPtr(encoded.ptr), encoded.len) catch {
        eng.allocator.free(encoded);
        return -3;
    };
    dst_ptr.* = encoded.ptr;
    dst_len.* = encoded.len;
    return 0;
}

// ============================================================================
// Wave P4-3c: Zero-Copy Read-Only Archetype Column Span Iterator C-ABI
// ============================================================================
const MAX_STACK_COLUMN_FIELDS: usize = 128;

pub const TsfgEcsColumnSpanView = extern struct {
    struct_size: u32,
    archetype_id: u32,
    chunk_id: u64,
    row_count: u32,
    comp_id: u32,
    elem_stride: u32,
    field_count: u32,
    last_changed_tick: u64,
    entities: [*]const TsfgResourceHandle,
    aos_data: ?[*]const u8,
    soa_columns: ?[*]const [*]const u8,
    soa_column_strides: ?[*]const usize,
};

pub const TsfgEcsColumnSpanVisitorFn = *const fn (
    view: *const TsfgEcsColumnSpanView,
    user_ctx: ?*anyopaque,
) callconv(.c) i32;

comptime {
    if (@sizeOf(ecs.EntityHandle) != @sizeOf(TsfgResourceHandle) or
        @offsetOf(ecs.EntityHandle, "index") != @offsetOf(TsfgResourceHandle, "index") or
        @offsetOf(ecs.EntityHandle, "generation") != @offsetOf(TsfgResourceHandle, "generation"))
    {
        @compileError("ecs.EntityHandle must match TsfgResourceHandle ABI layout");
    }
}

pub export fn tsfg_ecs_iter_component_columns_ro(
    handle: ?*anyopaque,
    comp_id: u32,
    min_changed_tick: u64,
    visitor: ?TsfgEcsColumnSpanVisitorFn,
    user_ctx: ?*anyopaque,
    out_chunks_visited: ?*u32,
    out_rows_visited: ?*u64,
) callconv(.c) i32 {
    if (out_chunks_visited) |p| p.* = 0;
    if (out_rows_visited) |p| p.* = 0;

    const eng = unwrapEngine(handle) orelse return -1;
    const visit_fn = visitor orelse return -2;
    const world = &eng.dynamic_world;
    if (comp_id >= world.schemas.items.len) return -2;

    const prof = if (eng.rt.trace.isActive()) &eng.rt.trace else null;
    const t0 = if (prof) |p| p.beginZone("ecs", "ecs.iter_component_columns_ro", comp_id) else 0;
    var chunks_visited: u32 = 0;
    var rows_visited: u64 = 0;
    defer {
        if (out_chunks_visited) |p| p.* = chunks_visited;
        if (out_rows_visited) |p| p.* = rows_visited;
        if (prof) |p| p.endZone(t0, "ecs", "ecs.iter_component_columns_ro", rows_visited);
    }

    const req_bit = ecs.DynamicEcsWorld.maskFor(comp_id);
    var soa_ptrs: [MAX_STACK_COLUMN_FIELDS][*]const u8 = undefined;
    var soa_strides: [MAX_STACK_COLUMN_FIELDS]usize = undefined;

    for (world.archetypes.items, 0..) |*arch, arch_idx| {
        if ((arch.mask & req_bit) == 0) continue;
        if (arch_idx > std.math.maxInt(u32)) return -2;
        for (arch.chunks.items) |chunk| {
            if (chunk.len == 0) continue;
            const col = chunk.findColumn(comp_id) orelse continue;
            if (col.last_changed_tick < min_changed_tick) continue;
            if (col.stride > std.math.maxInt(u32) or chunk.len > std.math.maxInt(u32)) return -2;

            const fcount = col.field_buffers.len;
            if (fcount > MAX_STACK_COLUMN_FIELDS or fcount != col.field_specs.len) return -2;

            col.acquireRead() catch return -3;
            defer col.releaseRead();

            for (0..fcount) |fi| {
                soa_ptrs[fi] = col.field_buffers[fi].ptr;
                soa_strides[fi] = col.field_specs[fi].fieldColStride();
            }

            const view = TsfgEcsColumnSpanView{
                .struct_size = @sizeOf(TsfgEcsColumnSpanView),
                .archetype_id = @intCast(arch_idx),
                .chunk_id = chunk.chunk_id,
                .row_count = @intCast(chunk.len),
                .comp_id = comp_id,
                .elem_stride = @intCast(col.stride),
                .field_count = @intCast(fcount),
                .last_changed_tick = col.last_changed_tick,
                .entities = @ptrCast(&chunk.entities[0]),
                .aos_data = if (col.data.len > 0) col.data.ptr else null,
                .soa_columns = if (fcount > 0) @ptrCast(&soa_ptrs[0]) else null,
                .soa_column_strides = if (fcount > 0) @ptrCast(&soa_strides[0]) else null,
            };

            chunks_visited += 1;
            rows_visited += chunk.len;
            const rc = visit_fn(&view, user_ctx);
            if (rc != 0) return rc;
        }
    }
    return 0;
}
