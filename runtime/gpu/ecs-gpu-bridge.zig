// SPDX-License-Identifier: MIT
//! E6 Zero-Glue `DynamicEcsWorld` SoA <-> Multi-Pass Vulkan Compute Pipeline Bridge.
//! Batch-gathers matching Archetype SoA `field_buffers` into Vulkan `StorageBuffer`s,
//! dispatches ordered multi-pass Vulkan Compute Pipelines with explicit `VkBufferMemoryBarrier`s,
//! stages all GPU readbacks before touching host memory, and atomically commits dual-layer
//! writeback (SoA `field_buffers` + packed AoS `col.data` + optional `last_changed_tick`)
//! with guaranteed zero-partial-write rollback on OOM, `DeviceLost`, or borrow conflicts.
const std = @import("std");
const ecs_legacy = @import("../ecs/legacy-world.zig");
const ecs_storage = @import("../ecs/archetype-storage.zig");
const types = @import("types.zig");
const pipeline_mod = @import("pipeline.zig");
const dispatch = @import("compute-dispatch.zig");
const shared_atomics = @import("shared-atomics.zig");
const host_types = @import("../core/host-types.zig");
const vtable_mod = @import("vulkan-backend-vtable.zig");
const mirror_mod = @import("mirror-columns.zig");

const GpuError = types.GpuError;
const GpuBuffer = types.GpuBuffer;
const BoundBuffer = types.BoundBuffer;
const KernelVersion = types.KernelVersion;
const MAX_KERNEL_BINDINGS = types.MAX_KERNEL_BINDINGS;
const VulkanGpuDevice = dispatch.VulkanGpuDevice;
const ComputePassDesc = shared_atomics.ComputePassDesc;
const MAX_MULTI_PASS_COUNT = shared_atomics.MAX_MULTI_PASS_COUNT;

const EcsError = ecs_legacy.EcsError;
const DynamicEcsWorld = ecs_storage.DynamicEcsWorld;
const DynamicChunk = ecs_storage.DynamicChunk;
const DynamicColumn = ecs_storage.DynamicColumn;

pub const BridgeError = GpuError || EcsError;

pub const ColumnAccessMode = enum(u8) {
    read_only = 0,
    read_write = 1,
    write_only = 2,

    pub fn isWritable(self: ColumnAccessMode) bool {
        return self == .read_write or self == .write_only;
    }
};

pub const EcsColumnSlot = struct {
    comp_id: u32,
    field_idx: usize,
    access: ColumnAccessMode,
    /// Optional host-owned external `VkBuffer` handle (from `importExternalBuffer`).
    /// When set, binds the host buffer zero-copy without CPU staging upload/readback or destruction.
    external_buffer_handle: ?u32 = null,
};

pub const PassBufferSource = union(enum) {
    ecs_column: usize,
    aux_buffer: GpuBuffer,
    external_buffer: u32,
};

pub const EcsPassBinding = struct {
    binding: u32,
    source: PassBufferSource,
};

pub const EcsGpuPass = struct {
    kernel: *KernelVersion,
    bindings: []const EcsPassBinding,
    /// When null, dispatches 1D `ceil_div(total_entities, kernel.workgroup_size[0])`.
    groups: ?[3]u32 = null,
    push_constants: []const u8 = &.{},
};

pub const EcsGpuBridgeOptions = struct {
    /// Deterministic fault-injection hook for testing zero-partial-write rollback right before host commit.
    inject_device_loss_before_commit: bool = false,
};

pub const EcsGpuBridgeStats = struct {
    entities_processed: usize = 0,
    chunks_processed: usize = 0,
    columns_uploaded: usize = 0,
    columns_written_back: usize = 0,
    external_columns_bound: usize = 0,
    passes_executed: u32 = 0,
    barriers_emitted: u32 = 0,
    change_tick_updated: bool = false,
};

pub const BackendEcsGpuPass = struct {
    pipeline: u64,
    bindings: []const EcsPassBinding,
    workgroup_size: [3]u32 = .{ 64, 1, 1 },
    /// When null, dispatches 1D `ceil_div(total_entities, workgroup_size[0])`.
    groups: ?[3]u32 = null,
    push_constants: []const u8 = &.{},
    /// Optional `TsfgComputeBackendDesc` buffer handles for `.aux_buffer` / `.external_buffer`.
    aux_handles: []const u64 = &.{},
};

/// Execute a multi-pass ECS compute pipeline through the pure-C 7-function `TsfgComputeBackendDesc`
/// delegate (automatically pairing with `GpuMirrorTable` when provided so GPU-authoritative columns
/// skip redundant host uploads and lazy readbacks remain explicit).
pub fn executeEcsMultiPassWithBackend(
    allocator: std.mem.Allocator,
    backend: host_types.TsfgComputeBackendDesc,
    world: *DynamicEcsWorld,
    required_mask: u64,
    excluded_mask: u64,
    column_slots: []const EcsColumnSlot,
    passes: []const BackendEcsGpuPass,
    mirror_opt: ?*mirror_mod.GpuMirrorTable,
    opts: EcsGpuBridgeOptions,
) BridgeError!EcsGpuBridgeStats {
    if (backend.struct_size < @sizeOf(host_types.TsfgComputeBackendDesc) or
        backend.ensure_buffer == null or backend.upload_slice == null or
        backend.dispatch_3d == null or backend.memory_barrier == null or
        backend.readback_slice == null)
    {
        return error.InvalidLayout;
    }
    if (required_mask == 0 or column_slots.len == 0 or passes.len == 0 or passes.len > MAX_MULTI_PASS_COUNT) {
        return error.InvalidLayout;
    }

    const slot_elem_sizes = allocator.alloc(usize, column_slots.len) catch return error.OutOfMemory;
    defer allocator.free(slot_elem_sizes);
    for (column_slots, 0..) |slot, si| {
        const schema = world.getSchema(slot.comp_id) orelse return error.UnknownComponent;
        if (slot.field_idx >= schema.fields.len) return error.FieldOutOfBounds;
        if ((required_mask & DynamicEcsWorld.maskFor(slot.comp_id)) == 0) return error.ComponentMissing;
        for (column_slots[0..si]) |prev| {
            if (prev.comp_id == slot.comp_id and prev.field_idx == slot.field_idx and
                (prev.access.isWritable() or slot.access.isWritable()))
            {
                return error.BorrowConflict;
            }
        }
        slot_elem_sizes[si] = schema.fields[slot.field_idx].kind.byteSize();
    }

    var matched_chunks: std.ArrayList(ChunkRef) = .empty;
    defer matched_chunks.deinit(allocator);
    var total_entities: usize = 0;
    for (world.archetypes.items, 0..) |arch, ai| {
        if ((arch.mask & required_mask) != required_mask) continue;
        if ((arch.mask & excluded_mask) != 0) continue;
        for (arch.chunks.items, 0..) |chunk, ci| {
            if (chunk.len == 0) continue;
            matched_chunks.append(allocator, .{ .arch_idx = ai, .chunk_idx = ci, .chunk = chunk }) catch return error.OutOfMemory;
            total_entities += chunk.len;
        }
    }
    if (total_entities == 0) return .{};

    var locks: std.ArrayList(ColumnLock) = .empty;
    defer locks.deinit(allocator);
    for (matched_chunks.items) |cref| {
        for (column_slots) |slot| {
            const col = cref.chunk.findColumn(slot.comp_id) orelse return error.ComponentMissing;
            if (slot.field_idx >= col.field_buffers.len) return error.FieldOutOfBounds;
            locks.append(allocator, .{
                .comp_id = slot.comp_id,
                .arch_idx = cref.arch_idx,
                .chunk_idx = cref.chunk_idx,
                .col = col,
                .write = slot.access.isWritable(),
            }) catch return error.OutOfMemory;
        }
    }
    std.mem.sort(ColumnLock, locks.items, {}, ColumnLock.lessThan);
    var unique_lock_count: usize = 0;
    for (locks.items) |lk| {
        if (unique_lock_count == 0 or !ColumnLock.sameColumn(locks.items[unique_lock_count - 1], lk)) {
            locks.items[unique_lock_count] = lk;
            unique_lock_count += 1;
        } else if (lk.write) {
            locks.items[unique_lock_count - 1].write = true;
        }
    }
    const active_locks = locks.items[0..unique_lock_count];
    var acquired: usize = 0;
    defer {
        for (active_locks[0..acquired]) |lk| {
            if (lk.write) lk.col.releaseWrite() else lk.col.releaseRead();
        }
    }
    for (active_locks) |lk| {
        if (lk.write) try lk.col.acquireWrite() else try lk.col.acquireRead();
        acquired += 1;
    }

    const slot_handles = allocator.alloc(u64, column_slots.len) catch return error.OutOfMemory;
    defer allocator.free(slot_handles);
    const mirror_indices = allocator.alloc(?usize, column_slots.len) catch return error.OutOfMemory;
    defer allocator.free(mirror_indices);
    @memset(mirror_indices, null);

    var columns_uploaded: usize = 0;
    var uploaded_any = false;
    var chunk_key: u32 = @truncate(matched_chunks.items[0].chunk_idx);
    if (matched_chunks.items.len > 1) {
        var h: u64 = 0x9E37_79B9_7F4A_7C15;
        for (matched_chunks.items) |cref| {
            const pair = (@as(u64, @intCast(cref.arch_idx)) << 32) ^ @as(u64, @intCast(cref.chunk_idx));
            h = (h ^ pair) *% 0xBF58_476D_1CE4_E5B9;
            h ^= h >> 30;
        }
        chunk_key = @truncate(h ^ (h >> 32));
    }
    const world_tag: u64 = @intFromPtr(world);
    for (column_slots, 0..) |slot, si| {
        const esz = slot_elem_sizes[si];
        const total_bytes = std.math.mul(usize, total_entities, esz) catch return error.InvalidBufferRange;
        const buf_bytes = @max(total_bytes, 4);
        const key = mirror_mod.MirrorColumnKey{
            .world_tag = world_tag,
            .comp_id = slot.comp_id,
            .field_idx = @intCast(slot.field_idx),
            .chunk_idx = chunk_key,
        };
        var skip_upload = false;
        if (mirror_opt) |mt| {
            const mi = mt.registerColumn(key, buf_bytes, 0) catch return error.VulkanCallFailed;
            mirror_indices[si] = mi;
            slot_handles[si] = mt.columns.items[mi].gpu_buffer;
            if (!mt.columns.items[mi].cpu_dirty and mt.columns.items[mi].authority == .gpu_authoritative) {
                skip_upload = true;
            }
        } else {
            var h: u64 = 0;
            const rc = backend.ensure_buffer.?(
                backend.user_ctx,
                key.toBufferKey(),
                buf_bytes,
                host_types.TSFG_GPU_BUF_STORAGE | host_types.TSFG_GPU_BUF_UPLOAD | host_types.TSFG_GPU_BUF_READBACK,
                &h,
            );
            if (rc != 0 or h == 0) return error.VulkanCallFailed;
            slot_handles[si] = h;
        }
        if (slot.access != .write_only and !skip_upload) {
            const stage = allocator.alloc(u8, buf_bytes) catch return error.OutOfMemory;
            defer allocator.free(stage);
            @memset(stage, 0);
            var cursor: usize = 0;
            for (matched_chunks.items) |cref| {
                const col = cref.chunk.findColumn(slot.comp_id).?;
                const chunk_bytes = cref.chunk.len * esz;
                @memcpy(stage[cursor .. cursor + chunk_bytes], col.field_buffers[slot.field_idx][0..chunk_bytes]);
                cursor += chunk_bytes;
            }
            if (backend.upload_slice.?(backend.user_ctx, null, slot_handles[si], 0, stage.ptr, stage.len) != 0) {
                return error.VulkanCallFailed;
            }
            if (mirror_indices[si]) |mi| {
                mirror_opt.?.columns.items[mi].cpu_dirty = false;
                if (!mirror_opt.?.columns.items[mi].gpu_dirty) mirror_opt.?.columns.items[mi].authority = .synced;
                mirror_opt.?.telemetry.cpu_to_gpu_bytes += stage.len;
                mirror_opt.?.telemetry.upload_calls += 1;
            }
            columns_uploaded += 1;
            uploaded_any = true;
        }
    }

    var barriers_emitted: u32 = 0;
    if (uploaded_any) {
        if (backend.memory_barrier.?(backend.user_ctx, null, host_types.TSFG_GPU_BARRIER_TRANSFER_TO_COMPUTE) != 0) {
            return error.VulkanCallFailed;
        }
        barriers_emitted += 1;
    }

    for (passes, 0..) |p, pi| {
        if (p.bindings.len == 0 or p.bindings.len > 4096) return error.InvalidLayout;
        const entries = allocator.alloc(host_types.TsfgGpuBindingEntry, p.bindings.len) catch return error.OutOfMemory;
        defer allocator.free(entries);
        for (p.bindings, 0..) |pb, bi| {
            const buf_h: u64 = switch (pb.source) {
                .ecs_column => |ci| blk: {
                    if (ci >= slot_handles.len) return error.InvalidLayout;
                    break :blk slot_handles[ci];
                },
                .aux_buffer => if (bi < p.aux_handles.len and p.aux_handles[bi] != 0) p.aux_handles[bi] else return error.InvalidLayout,
                .external_buffer => |eh| eh,
            };
            entries[bi] = .{
                .binding = pb.binding,
                .kind = 0,
                .access = 2,
                .is_bindless = 0,
                .buffer_handle = buf_h,
                .offset = 0,
                .size = 0,
            };
        }
        const bg = host_types.TsfgGpuBindGroupDesc{
            .struct_size = @sizeOf(host_types.TsfgGpuBindGroupDesc),
            .binding_count = @intCast(entries.len),
            .push_constants_len = @intCast(p.push_constants.len),
            .entries = entries.ptr,
            .push_constants_ptr = if (p.push_constants.len > 0) p.push_constants.ptr else null,
        };
        const groups = if (p.groups) |g| g else try shared_atomics.computeDispatchGroups3D(
            .{ @intCast(total_entities), 1, 1 },
            p.workgroup_size,
        );
        if (backend.dispatch_3d.?(backend.user_ctx, null, p.pipeline, &bg, groups[0], groups[1], groups[2]) != 0) {
            return error.VulkanCallFailed;
        }
        if (pi + 1 < passes.len) {
            if (backend.memory_barrier.?(backend.user_ctx, null, host_types.TSFG_GPU_BARRIER_COMPUTE_TO_COMPUTE) != 0) {
                return error.VulkanCallFailed;
            }
            barriers_emitted += 1;
        }
    }

    if (mirror_opt) |mt| {
        // Check simulated device loss BEFORE mutating mirror dirty flags or telemetry.
        if (opts.inject_device_loss_before_commit) return error.DeviceLost;
        mt.telemetry.frame_count += 1;
        mt.telemetry.dispatch_3d_calls += passes.len;
        mt.telemetry.barrier_calls += barriers_emitted;
        for (column_slots, 0..) |slot, si| {
            if (!slot.access.isWritable()) continue;
            if (mirror_indices[si]) |mi| {
                mt.columns.items[mi].authority = .gpu_authoritative;
                mt.columns.items[mi].gpu_dirty = true;
                mt.columns.items[mi].cpu_dirty = false;
                mt.columns.items[mi].last_touch_frame = mt.telemetry.frame_count;
            }
        }
        return .{
            .entities_processed = total_entities,
            .chunks_processed = matched_chunks.items.len,
            .columns_uploaded = columns_uploaded,
            .columns_written_back = 0,
            .passes_executed = @intCast(passes.len),
            .barriers_emitted = barriers_emitted,
            .change_tick_updated = false,
        };
    }

    const staged_downloads = allocator.alloc(?[]u8, column_slots.len) catch return error.OutOfMemory;
    @memset(staged_downloads, null);
    defer {
        for (staged_downloads) |ms| if (ms) |buf| allocator.free(buf);
        allocator.free(staged_downloads);
    }
    var writable_count: usize = 0;
    for (column_slots, 0..) |slot, si| {
        if (!slot.access.isWritable()) continue;
        const total_bytes = total_entities * slot_elem_sizes[si];
        const tmp = allocator.alloc(u8, total_bytes) catch return error.OutOfMemory;
        staged_downloads[si] = tmp;
        if (backend.readback_slice.?(backend.user_ctx, null, slot_handles[si], 0, tmp.ptr, total_bytes) != 0) {
            return error.VulkanCallFailed;
        }
        writable_count += 1;
    }
    if (opts.inject_device_loss_before_commit) return error.DeviceLost;

    // Release column borrows before CoW snapshot detach (`notifyColWrite` rejects borrowed columns).
    for (active_locks[0..acquired]) |lk| {
        if (lk.write) lk.col.releaseWrite() else lk.col.releaseRead();
    }
    acquired = 0;
    for (active_locks) |lk| {
        if (!lk.write) continue;
        const chunk = world.archetypes.items[lk.arch_idx].chunks.items[lk.chunk_idx];
        const col_idx = chunk.findColumnIndex(lk.comp_id) orelse return error.ComponentMissing;
        try world.notifyColWrite(chunk, col_idx);
    }

    const commit_tick: ?u64 = if (writable_count > 0) advanceWorldTickIfPresent(world) else null;
    var tick_updated = false;
    for (column_slots, 0..) |slot, si| {
        if (!slot.access.isWritable()) continue;
        const src = staged_downloads[si].?;
        const esz = slot_elem_sizes[si];
        var cursor: usize = 0;
        for (matched_chunks.items) |cref| {
            const col = cref.chunk.findColumn(slot.comp_id).?;
            const chunk_bytes = cref.chunk.len * esz;
            @memcpy(col.field_buffers[slot.field_idx][0..chunk_bytes], src[cursor .. cursor + chunk_bytes]);
            cursor += chunk_bytes;
        }
    }
    for (active_locks) |lk| {
        if (!lk.write) continue;
        const chunk = world.archetypes.items[lk.arch_idx].chunks.items[lk.chunk_idx];
        lk.col.syncAllToPacked(chunk.len);
        if (markColumnChangedTickIfPresent(lk.col, commit_tick)) tick_updated = true;
    }
    return .{
        .entities_processed = total_entities,
        .chunks_processed = matched_chunks.items.len,
        .columns_uploaded = columns_uploaded,
        .columns_written_back = writable_count,
        .passes_executed = @intCast(passes.len),
        .barriers_emitted = barriers_emitted,
        .change_tick_updated = tick_updated,
    };
}

/// Engine-friendly helper selecting `external_backend` when set, otherwise automatically wrapping
/// `fallback_vk_dev` inside a `VulkanBackendVtableCtx` `TsfgComputeBackendDesc`.
pub fn executeEcsMultiPassAutoBackend(
    allocator: std.mem.Allocator,
    external_backend: ?host_types.TsfgComputeBackendDesc,
    fallback_vk_dev: ?*VulkanGpuDevice,
    world: *DynamicEcsWorld,
    required_mask: u64,
    excluded_mask: u64,
    column_slots: []const EcsColumnSlot,
    passes: []const BackendEcsGpuPass,
    mirror_opt: ?*mirror_mod.GpuMirrorTable,
    opts: EcsGpuBridgeOptions,
) BridgeError!EcsGpuBridgeStats {
    if (external_backend) |eb| {
        return executeEcsMultiPassWithBackend(allocator, eb, world, required_mask, excluded_mask, column_slots, passes, mirror_opt, opts);
    }
    // Persistent mirror handles must not alias a temporary local VulkanBackendVtableCtx destroyed on return.
    if (mirror_opt != null) return error.InvalidLayout;
    const vk_dev = fallback_vk_dev orelse return error.NoGpuDevice;
    var vctx = vtable_mod.VulkanBackendVtableCtx.init(allocator, vk_dev);
    defer vctx.deinit();
    return executeEcsMultiPassWithBackend(allocator, vctx.fillDesc(), world, required_mask, excluded_mask, column_slots, passes, mirror_opt, opts);
}

const ChunkRef = struct {
    arch_idx: usize,
    chunk_idx: usize,
    chunk: *DynamicChunk,
};

const ColumnLock = struct {
    comp_id: u32,
    arch_idx: usize,
    chunk_idx: usize,
    col: *DynamicColumn,
    write: bool,

    fn lessThan(_: void, a: ColumnLock, b: ColumnLock) bool {
        if (a.comp_id != b.comp_id) return a.comp_id < b.comp_id;
        if (a.arch_idx != b.arch_idx) return a.arch_idx < b.arch_idx;
        if (a.chunk_idx != b.chunk_idx) return a.chunk_idx < b.chunk_idx;
        // Place write locks before read locks for the same column so deduplication keeps write.
        return a.write and !b.write;
    }

    fn sameColumn(a: ColumnLock, b: ColumnLock) bool {
        return a.comp_id == b.comp_id and a.arch_idx == b.arch_idx and a.chunk_idx == b.chunk_idx;
    }
};

fn advanceWorldTickIfPresent(world: *DynamicEcsWorld) ?u64 {
    if (@hasDecl(DynamicEcsWorld, "nextTick")) {
        return world.nextTick();
    }
    if (@hasField(DynamicEcsWorld, "current_tick")) {
        world.current_tick += 1;
        return world.current_tick;
    }
    return null;
}

fn markColumnChangedTickIfPresent(col: *DynamicColumn, tick: ?u64) bool {
    if (@hasField(DynamicColumn, "last_changed_tick")) {
        if (tick) |t| {
            col.last_changed_tick = t;
            return true;
        }
        col.last_changed_tick += 1;
        return true;
    }
    return false;
}

/// Execute a multi-pass Vulkan compute pipeline directly over `DynamicEcsWorld` SoA field columns.
/// Guarantees transactional all-or-nothing dual-layer host writeback (SoA `field_buffers` + packed
/// AoS `col.data` + optional `last_changed_tick`): any OOM, `DeviceLost`, layout error, or
/// `BorrowConflict` leaves host ECS memory 100% untouched.
pub fn executeEcsMultiPassPipeline(
    allocator: std.mem.Allocator,
    dev: *VulkanGpuDevice,
    world: *DynamicEcsWorld,
    required_mask: u64,
    excluded_mask: u64,
    column_slots: []const EcsColumnSlot,
    passes: []const EcsGpuPass,
    opts: EcsGpuBridgeOptions,
) BridgeError!EcsGpuBridgeStats {
    if (dev.device_lost) return error.DeviceLost;
    if (required_mask == 0 or column_slots.len == 0) return error.InvalidLayout;
    if (passes.len == 0 or passes.len > MAX_MULTI_PASS_COUNT) return error.InvalidLayout;

    // 1. Validate column slots and pass binding references.
    const slot_elem_sizes = allocator.alloc(usize, column_slots.len) catch return error.OutOfMemory;
    defer allocator.free(slot_elem_sizes);

    for (column_slots, 0..) |slot, si| {
        const schema = world.getSchema(slot.comp_id) orelse return error.UnknownComponent;
        if (slot.field_idx >= schema.fields.len) return error.FieldOutOfBounds;
        if ((required_mask & DynamicEcsWorld.maskFor(slot.comp_id)) == 0) return error.ComponentMissing;
        for (column_slots[0..si]) |prev| {
            if (prev.comp_id == slot.comp_id and prev.field_idx == slot.field_idx and
                (prev.access.isWritable() or slot.access.isWritable()))
            {
                return error.BorrowConflict;
            }
        }
        if (slot.external_buffer_handle) |ext_h| {
            const eb = try dev.getExternalBuffer(ext_h);
            if (slot.access.isWritable() and eb.is_readonly) return error.ExternalBufferReadOnly;
        }
        slot_elem_sizes[si] = schema.fields[slot.field_idx].kind.byteSize();
    }
    for (passes) |p| {
        if (p.bindings.len == 0 or p.bindings.len > MAX_KERNEL_BINDINGS) return error.InvalidLayout;
        for (p.bindings) |pb| {
            switch (pb.source) {
                .ecs_column => |ci| if (ci >= column_slots.len) return error.InvalidLayout,
                .aux_buffer => |ab| if (ab.buffer == 0) return error.InvalidBufferRange,
                .external_buffer => |eh| _ = try dev.getExternalBuffer(eh),
            }
        }
    }

    // 2. Collect all matching chunks across archetypes.
    var matched_chunks: std.ArrayList(ChunkRef) = .empty;
    defer matched_chunks.deinit(allocator);
    var total_entities: usize = 0;

    for (world.archetypes.items, 0..) |arch, ai| {
        if ((arch.mask & required_mask) != required_mask) continue;
        if ((arch.mask & excluded_mask) != 0) continue;
        for (arch.chunks.items, 0..) |chunk, ci| {
            if (chunk.len == 0) continue;
            matched_chunks.append(allocator, .{ .arch_idx = ai, .chunk_idx = ci, .chunk = chunk }) catch return error.OutOfMemory;
            total_entities += chunk.len;
        }
    }
    if (total_entities == 0) return .{};

    // 3. Build canonical deduplicated lock set across `(comp_id, arch_idx, chunk_idx)` and acquire borrows.
    var locks: std.ArrayList(ColumnLock) = .empty;
    defer locks.deinit(allocator);
    for (matched_chunks.items) |cref| {
        for (column_slots) |slot| {
            const col = cref.chunk.findColumn(slot.comp_id) orelse return error.ComponentMissing;
            if (slot.field_idx >= col.field_buffers.len) return error.FieldOutOfBounds;
            locks.append(allocator, .{
                .comp_id = slot.comp_id,
                .arch_idx = cref.arch_idx,
                .chunk_idx = cref.chunk_idx,
                .col = col,
                .write = slot.access.isWritable() and slot.external_buffer_handle == null,
            }) catch return error.OutOfMemory;
        }
    }
    std.mem.sort(ColumnLock, locks.items, {}, ColumnLock.lessThan);
    var unique_lock_count: usize = 0;
    for (locks.items) |lk| {
        if (unique_lock_count == 0 or !ColumnLock.sameColumn(locks.items[unique_lock_count - 1], lk)) {
            locks.items[unique_lock_count] = lk;
            unique_lock_count += 1;
        } else if (lk.write) {
            locks.items[unique_lock_count - 1].write = true;
        }
    }
    const active_locks = locks.items[0..unique_lock_count];

    var acquired: usize = 0;
    defer {
        for (active_locks[0..acquired]) |lk| {
            if (lk.write) lk.col.releaseWrite() else lk.col.releaseRead();
        }
    }
    for (active_locks) |lk| {
        if (lk.write) {
            try lk.col.acquireWrite();
        } else {
            try lk.col.acquireRead();
        }
        acquired += 1;
    }

    // 4. Allocate Vulkan StorageBuffers for non-external slots; wrap external VkBuffers zero-copy.
    const gpu_bufs = allocator.alloc(GpuBuffer, column_slots.len) catch return error.OutOfMemory;
    @memset(gpu_bufs, .{});
    defer {
        for (gpu_bufs) |*gb| {
            if (gb.buffer != 0 and gb.owns_buffer) dev.destroyBuffer(gb);
        }
        allocator.free(gpu_bufs);
    }

    var columns_uploaded: usize = 0;
    var external_columns_bound: usize = 0;
    for (column_slots, 0..) |slot, si| {
        const esz = slot_elem_sizes[si];
        const total_bytes = total_entities * esz;
        if (slot.external_buffer_handle) |ext_h| {
            const eb = try dev.getExternalBuffer(ext_h);
            if (eb.byte_size < total_bytes) return error.InvalidBufferRange;
            gpu_bufs[si] = eb;
            external_columns_bound += 1;
            continue;
        }
        const buf_bytes = @max(total_bytes, 4);
        gpu_bufs[si] = try dev.createBuffer(buf_bytes);

        const stage = allocator.alloc(u8, buf_bytes) catch return error.OutOfMemory;
        defer allocator.free(stage);
        @memset(stage, 0);

        if (slot.access != .write_only) {
            var cursor: usize = 0;
            for (matched_chunks.items) |cref| {
                const col = cref.chunk.findColumn(slot.comp_id).?;
                const chunk_bytes = cref.chunk.len * esz;
                @memcpy(stage[cursor .. cursor + chunk_bytes], col.field_buffers[slot.field_idx][0..chunk_bytes]);
                cursor += chunk_bytes;
            }
            columns_uploaded += 1;
        }
        try dev.uploadBytes(gpu_bufs[si], stage);
    }

    // 5. Build multi-pass compute descriptors and dispatch with explicit VkBufferMemoryBarriers.
    var bound_storage: [MAX_MULTI_PASS_COUNT][MAX_KERNEL_BINDINGS]BoundBuffer = undefined;
    var pass_descs: [MAX_MULTI_PASS_COUNT]ComputePassDesc = undefined;
    for (passes, 0..) |p, pi| {
        for (p.bindings, 0..) |pb, bi| {
            const buf = switch (pb.source) {
                .ecs_column => |ci| gpu_bufs[ci],
                .aux_buffer => |ab| ab,
                .external_buffer => |eh| try dev.getExternalBuffer(eh),
            };
            bound_storage[pi][bi] = .{
                .binding = pb.binding,
                .buffer = buf,
                .owns_buffer = buf.owns_buffer,
            };
        }
        const groups = if (p.groups) |g| g else try shared_atomics.computeDispatchGroups3D(
            .{ @intCast(total_entities), 1, 1 },
            p.kernel.workgroup_size,
        );
        pass_descs[pi] = .{
            .kernel = p.kernel,
            .bound_buffers = bound_storage[pi][0..p.bindings.len],
            .groups = groups,
            .push_constants = p.push_constants,
        };
    }

    const mp_stats = try shared_atomics.dispatchMultiPass(dev, pass_descs[0..passes.len]);

    // 6. Staged GPU -> Host readback into temporary buffers BEFORE mutating ANY host ECS bytes!
    // External VkBuffer column slots bypass CPU readback completely (zero-copy in-place GPU result).
    const staged_downloads = allocator.alloc(?[]u8, column_slots.len) catch return error.OutOfMemory;
    @memset(staged_downloads, null);
    defer {
        for (staged_downloads) |ms| {
            if (ms) |buf| allocator.free(buf);
        }
        allocator.free(staged_downloads);
    }

    var writable_count: usize = 0;
    for (column_slots, 0..) |slot, si| {
        if (!slot.access.isWritable() or slot.external_buffer_handle != null) continue;
        const total_bytes = total_entities * slot_elem_sizes[si];
        const tmp = allocator.alloc(u8, total_bytes) catch return error.OutOfMemory;
        staged_downloads[si] = tmp;
        try dev.downloadBytes(gpu_bufs[si], tmp);
        writable_count += 1;
    }

    if (opts.inject_device_loss_before_commit) {
        dev.simulateDeviceLost();
        return error.DeviceLost;
    }

    // Release column borrows before CoW snapshot detach (`notifyColWrite` rejects borrowed columns).
    for (active_locks[0..acquired]) |lk| {
        if (lk.write) lk.col.releaseWrite() else lk.col.releaseRead();
    }
    acquired = 0;
    for (active_locks) |lk| {
        if (!lk.write) continue;
        const chunk = world.archetypes.items[lk.arch_idx].chunks.items[lk.chunk_idx];
        const col_idx = chunk.findColumnIndex(lk.comp_id) orelse return error.ComponentMissing;
        try world.notifyColWrite(chunk, col_idx);
    }

    // 7. Infallible atomic dual-layer commit: scatter SoA field_buffers + refresh packed AoS + tick.
    const commit_tick: ?u64 = if (writable_count > 0) advanceWorldTickIfPresent(world) else null;
    var tick_updated = false;

    for (column_slots, 0..) |slot, si| {
        if (!slot.access.isWritable() or slot.external_buffer_handle != null) continue;
        const src = staged_downloads[si].?;
        const esz = slot_elem_sizes[si];
        var cursor: usize = 0;
        for (matched_chunks.items) |cref| {
            const col = cref.chunk.findColumn(slot.comp_id).?;
            const chunk_bytes = cref.chunk.len * esz;
            @memcpy(col.field_buffers[slot.field_idx][0..chunk_bytes], src[cursor .. cursor + chunk_bytes]);
            cursor += chunk_bytes;
        }
    }

    // Refresh packed AoS mirror (`col.data`) and `last_changed_tick` once per written column.
    for (active_locks) |lk| {
        if (!lk.write) continue;
        const chunk = world.archetypes.items[lk.arch_idx].chunks.items[lk.chunk_idx];
        lk.col.syncAllToPacked(chunk.len);
        if (markColumnChangedTickIfPresent(lk.col, commit_tick)) {
            tick_updated = true;
        }
    }

    return .{
        .entities_processed = total_entities,
        .chunks_processed = matched_chunks.items.len,
        .columns_uploaded = columns_uploaded,
        .columns_written_back = writable_count,
        .external_columns_bound = external_columns_bound,
        .passes_executed = mp_stats.passes_executed,
        .barriers_emitted = mp_stats.barriers_emitted,
        .change_tick_updated = tick_updated,
    };
}

// ---------------------------------------------------------------------------
// Embedded Unit Tests (Multi-Pass Pos/Vel Dual-Layer Sync & OOM / DeviceLost Rollback)
// ---------------------------------------------------------------------------

/// Emit a SPIR-V 1.3 compute shader:
///   if (gid < count) dst[gid] = dst[gid] + src[gid] * scale; (or dst[gid] = dst[gid] + scale when add_const)
fn emitEcsTestSpirv(allocator: std.mem.Allocator, elem_count: u32, wg_x: u32, scale_val: f32, add_const_only: bool) ![]u8 {
    var words: std.ArrayList(u32) = .empty;
    errdefer words.deinit(allocator);
    const ins = struct {
        fn push(alloc: std.mem.Allocator, w: *std.ArrayList(u32), op: u16, ops: []const u32) !void {
            const wc: u32 = @intCast(1 + ops.len);
            try w.append(alloc, (wc << 16) | op);
            try w.appendSlice(alloc, ops);
        }
    }.push;

    const ID_FN: u32 = 1;
    const ID_VOID: u32 = 2;
    const ID_FN_TY: u32 = 3;
    const ID_U32: u32 = 4;
    const ID_I32: u32 = 5;
    const ID_F32: u32 = 6;
    const ID_BOOL: u32 = 7;
    const ID_V3U32: u32 = 8;
    const ID_PTR_IN_V3U32: u32 = 9;
    const ID_PTR_IN_U32: u32 = 10;
    const ID_ARR_F32: u32 = 11;
    const ID_SB_STRUCT: u32 = 12;
    const ID_PTR_SB_STRUCT: u32 = 13;
    const ID_PTR_SB_F32: u32 = 14;
    const ID_C0_U32: u32 = 15;
    const ID_C0_I32: u32 = 16;
    const ID_C_COUNT: u32 = 17;
    const ID_C_SCALE: u32 = 18;
    const ID_GL_GID: u32 = 19;
    const ID_VAR_DST: u32 = 20;
    const ID_VAR_SRC: u32 = 21;
    const ID_ENTRY: u32 = 22;
    const ID_GID_PTR: u32 = 23;
    const ID_GID: u32 = 24;
    const ID_IN_BOUNDS: u32 = 25;
    const ID_BODY: u32 = 26;
    const ID_MERGE: u32 = 27;
    const ID_P_DST: u32 = 28;
    const ID_P_SRC: u32 = 29;
    const ID_V_DST: u32 = 30;
    const ID_V_SRC: u32 = 31;
    const ID_STEP: u32 = 32;
    const ID_RES: u32 = 33;
    const BOUND: u32 = 34;

    try words.appendSlice(allocator, &.{ 0x07230203, 0x00010300, 0, BOUND, 0 });
    try ins(allocator, &words, 17, &.{1});
    try ins(allocator, &words, 14, &.{ 0, 1 });
    try ins(allocator, &words, 15, &.{ 5, ID_FN, 0x6e69616d, 0, ID_GL_GID });
    try ins(allocator, &words, 16, &.{ ID_FN, 17, wg_x, 1, 1 });

    try ins(allocator, &words, 71, &.{ ID_GL_GID, 11, 28 });
    try ins(allocator, &words, 71, &.{ ID_ARR_F32, 6, 4 });
    try ins(allocator, &words, 71, &.{ ID_SB_STRUCT, 2 });
    try ins(allocator, &words, 72, &.{ ID_SB_STRUCT, 0, 35, 0 });
    try ins(allocator, &words, 71, &.{ ID_VAR_DST, 34, 0 });
    try ins(allocator, &words, 71, &.{ ID_VAR_DST, 33, 0 });
    if (!add_const_only) {
        try ins(allocator, &words, 71, &.{ ID_VAR_SRC, 34, 0 });
        try ins(allocator, &words, 71, &.{ ID_VAR_SRC, 33, 1 });
        try ins(allocator, &words, 71, &.{ ID_VAR_SRC, 24 }); // NonWritable
    }

    try ins(allocator, &words, 19, &.{ID_VOID});
    try ins(allocator, &words, 33, &.{ ID_FN_TY, ID_VOID });
    try ins(allocator, &words, 21, &.{ ID_U32, 32, 0 });
    try ins(allocator, &words, 21, &.{ ID_I32, 32, 1 });
    try ins(allocator, &words, 22, &.{ ID_F32, 32 });
    try ins(allocator, &words, 20, &.{ID_BOOL});
    try ins(allocator, &words, 23, &.{ ID_V3U32, ID_U32, 3 });
    try ins(allocator, &words, 32, &.{ ID_PTR_IN_V3U32, 1, ID_V3U32 });
    try ins(allocator, &words, 32, &.{ ID_PTR_IN_U32, 1, ID_U32 });
    try ins(allocator, &words, 29, &.{ ID_ARR_F32, ID_F32 });
    try ins(allocator, &words, 30, &.{ ID_SB_STRUCT, ID_ARR_F32 });
    try ins(allocator, &words, 32, &.{ ID_PTR_SB_STRUCT, 12, ID_SB_STRUCT });
    try ins(allocator, &words, 32, &.{ ID_PTR_SB_F32, 12, ID_F32 });
    try ins(allocator, &words, 43, &.{ ID_U32, ID_C0_U32, 0 });
    try ins(allocator, &words, 43, &.{ ID_I32, ID_C0_I32, 0 });
    try ins(allocator, &words, 43, &.{ ID_U32, ID_C_COUNT, elem_count });
    try ins(allocator, &words, 43, &.{ ID_F32, ID_C_SCALE, @bitCast(scale_val) });

    try ins(allocator, &words, 59, &.{ ID_PTR_IN_V3U32, ID_GL_GID, 1 });
    try ins(allocator, &words, 59, &.{ ID_PTR_SB_STRUCT, ID_VAR_DST, 12 });
    if (!add_const_only) {
        try ins(allocator, &words, 59, &.{ ID_PTR_SB_STRUCT, ID_VAR_SRC, 12 });
    }

    try ins(allocator, &words, 54, &.{ ID_VOID, ID_FN, 0, ID_FN_TY });
    try ins(allocator, &words, 248, &.{ID_ENTRY});
    try ins(allocator, &words, 65, &.{ ID_PTR_IN_U32, ID_GID_PTR, ID_GL_GID, ID_C0_U32 });
    try ins(allocator, &words, 61, &.{ ID_U32, ID_GID, ID_GID_PTR });
    try ins(allocator, &words, 176, &.{ ID_BOOL, ID_IN_BOUNDS, ID_GID, ID_C_COUNT });
    try ins(allocator, &words, 247, &.{ ID_MERGE, 0 });
    try ins(allocator, &words, 250, &.{ ID_IN_BOUNDS, ID_BODY, ID_MERGE });

    try ins(allocator, &words, 248, &.{ID_BODY});
    try ins(allocator, &words, 65, &.{ ID_PTR_SB_F32, ID_P_DST, ID_VAR_DST, ID_C0_I32, ID_GID });
    try ins(allocator, &words, 61, &.{ ID_F32, ID_V_DST, ID_P_DST });
    if (add_const_only) {
        try ins(allocator, &words, 129, &.{ ID_F32, ID_RES, ID_V_DST, ID_C_SCALE });
    } else {
        try ins(allocator, &words, 65, &.{ ID_PTR_SB_F32, ID_P_SRC, ID_VAR_SRC, ID_C0_I32, ID_GID });
        try ins(allocator, &words, 61, &.{ ID_F32, ID_V_SRC, ID_P_SRC });
        try ins(allocator, &words, 133, &.{ ID_F32, ID_STEP, ID_V_SRC, ID_C_SCALE });
        try ins(allocator, &words, 129, &.{ ID_F32, ID_RES, ID_V_DST, ID_STEP });
    }
    try ins(allocator, &words, 62, &.{ ID_P_DST, ID_RES });
    try ins(allocator, &words, 249, &.{ID_MERGE});

    try ins(allocator, &words, 248, &.{ID_MERGE});
    try ins(allocator, &words, 253, &.{});
    try ins(allocator, &words, 56, &.{});

    const bytes = try allocator.alloc(u8, words.items.len * 4);
    for (words.items, 0..) |word, i| {
        std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    }
    words.deinit(allocator);
    return bytes;
}

test "E6 DynamicEcsWorld SoA <-> Multi-Pass Vulkan Compute Bridge dual-layer sync & OOM/DeviceLost rollback" {
    const alloc = std.testing.allocator;

    var world = DynamicEcsWorld.init(alloc);
    defer world.deinit();

    const pos_id = try world.registerComponentSchema("Pos", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const vel_id = try world.registerComponentSchema("Vel", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });

    const mask = DynamicEcsWorld.maskFor(pos_id) | DynamicEcsWorld.maskFor(vel_id);
    const entity_count: usize = 200; // Spans 4 ECS chunks (64 + 64 + 64 + 8)
    var handles: [entity_count]ecs_legacy.EntityHandle = undefined;
    for (0..entity_count) |i| {
        handles[i] = try world.spawn(mask);
        const fi: f32 = @floatFromInt(i);
        try world.setFieldF32(handles[i], pos_id, 0, fi * 1.5);
        try world.setFieldF32(handles[i], pos_id, 1, -fi * 0.5);
        try world.setFieldF32(handles[i], vel_id, 0, 2.0 + fi * 0.1);
        try world.setFieldF32(handles[i], vel_id, 1, -1.0);
    }

    const is_win = @import("builtin").target.os.tag == .windows;
    var dev = try VulkanGpuDevice.init(
        alloc,
        if (is_win) "E:\\tsfg-cache\\lavapipe\\vulkan-1.dll" else "libvulkan.so.1",
        if (is_win) "E:\\tsfg-cache\\lavapipe\\lvp_icd.x86_64.json" else "/usr/share/vulkan/icd.d/lvp_icd.x86_64.json:/usr/share/vulkan/icd.d/lvp_icd.json",
        4 * 1024 * 1024,
    );
    defer dev.deinit();

    // Pass 1: Vel.vx += 3.0; Pass 2: Vel.vy += -0.5;
    // Pass 3: Pos.x += Vel.vx * 0.5; Pass 4: Pos.y += Vel.vy * 0.5 (depends on Pass 1 & 2 via barrier!)
    const spv_accel_x = try emitEcsTestSpirv(alloc, entity_count, 64, 3.0, true);
    defer alloc.free(spv_accel_x);
    const spv_accel_y = try emitEcsTestSpirv(alloc, entity_count, 64, -0.5, true);
    defer alloc.free(spv_accel_y);
    const spv_integrate = try emitEcsTestSpirv(alloc, entity_count, 64, 0.5, false);
    defer alloc.free(spv_integrate);

    const layout1 = types.KernelLayoutSpec{
        .bindings = &.{.{ .binding = 0, .kind = .storage_readwrite }},
        .push_constant_bytes = 0,
        .workgroup_size = .{ 64, 1, 1 },
    };
    const layout2 = types.KernelLayoutSpec{
        .bindings = &.{
            .{ .binding = 0, .kind = .storage_readwrite },
            .{ .binding = 1, .kind = .storage_readonly },
        },
        .push_constant_bytes = 0,
        .workgroup_size = .{ 64, 1, 1 },
    };

    const kv_ax = try dev.compileKernelVersion(1, spv_accel_x, layout1);
    defer pipeline_mod.destroyKernelVersion(&dev, kv_ax);
    const kv_ay = try dev.compileKernelVersion(2, spv_accel_y, layout1);
    defer pipeline_mod.destroyKernelVersion(&dev, kv_ay);
    const kv_int = try dev.compileKernelVersion(3, spv_integrate, layout2);
    defer pipeline_mod.destroyKernelVersion(&dev, kv_int);

    // Slots: 0=Pos.x, 1=Pos.y, 2=Vel.vx, 3=Vel.vy
    const slots = [_]EcsColumnSlot{
        .{ .comp_id = pos_id, .field_idx = 0, .access = .read_write },
        .{ .comp_id = pos_id, .field_idx = 1, .access = .read_write },
        .{ .comp_id = vel_id, .field_idx = 0, .access = .read_write },
        .{ .comp_id = vel_id, .field_idx = 1, .access = .read_write },
    };
    const b_p1 = [_]EcsPassBinding{.{ .binding = 0, .source = .{ .ecs_column = 2 } }};
    const b_p2 = [_]EcsPassBinding{.{ .binding = 0, .source = .{ .ecs_column = 3 } }};
    const b_p3 = [_]EcsPassBinding{
        .{ .binding = 0, .source = .{ .ecs_column = 0 } },
        .{ .binding = 1, .source = .{ .ecs_column = 2 } },
    };
    const b_p4 = [_]EcsPassBinding{
        .{ .binding = 0, .source = .{ .ecs_column = 1 } },
        .{ .binding = 1, .source = .{ .ecs_column = 3 } },
    };
    const passes = [_]EcsGpuPass{
        .{ .kernel = kv_ax, .bindings = &b_p1 },
        .{ .kernel = kv_ay, .bindings = &b_p2 },
        .{ .kernel = kv_int, .bindings = &b_p3 },
        .{ .kernel = kv_int, .bindings = &b_p4 },
    };

    const stats = try executeEcsMultiPassPipeline(alloc, &dev, &world, mask, 0, &slots, &passes, .{});
    try std.testing.expectEqual(entity_count, stats.entities_processed);
    try std.testing.expectEqual(@as(usize, 4), stats.chunks_processed);
    try std.testing.expectEqual(@as(usize, 4), stats.columns_uploaded);
    try std.testing.expectEqual(@as(usize, 4), stats.columns_written_back);
    try std.testing.expectEqual(@as(u32, 4), stats.passes_executed);
    try std.testing.expect(stats.barriers_emitted >= 3);

    // Verify BOTH SoA field_buffers AND packed AoS col.data match CPU Reference Oracle!
    for (0..entity_count) |i| {
        const fi: f32 = @floatFromInt(i);
        const exp_vx = (2.0 + fi * 0.1) + 3.0;
        const exp_vy = -1.0 + (-0.5);
        const exp_x = (fi * 1.5) + exp_vx * 0.5;
        const exp_y = (-fi * 0.5) + exp_vy * 0.5;

        try std.testing.expectApproxEqAbs(exp_vx, try world.getFieldF32(handles[i], vel_id, 0), 1e-4);
        try std.testing.expectApproxEqAbs(exp_vy, try world.getFieldF32(handles[i], vel_id, 1), 1e-4);
        try std.testing.expectApproxEqAbs(exp_x, try world.getFieldF32(handles[i], pos_id, 0), 1e-4);
        try std.testing.expectApproxEqAbs(exp_y, try world.getFieldF32(handles[i], pos_id, 1), 1e-4);

        const pos_aos = try world.getComponentBytes(handles[i], pos_id);
        const aos_x: f32 = @bitCast(std.mem.readInt(u32, pos_aos[0..4], .little));
        const aos_y: f32 = @bitCast(std.mem.readInt(u32, pos_aos[4..8], .little));
        try std.testing.expectApproxEqAbs(exp_x, aos_x, 1e-4);
        try std.testing.expectApproxEqAbs(exp_y, aos_y, 1e-4);
    }

    // Snapshot host ECS state before adversarial failure tests.
    var snap_x: [entity_count]f32 = undefined;
    var snap_vx: [entity_count]f32 = undefined;
    for (0..entity_count) |i| {
        snap_x[i] = try world.getFieldF32(handles[i], pos_id, 0);
        snap_vx[i] = try world.getFieldF32(handles[i], vel_id, 0);
    }

    // Negative test 1: Active borrow conflict must abort with zero GPU mutation and zero host mutation!
    const chunk0 = world.archetypes.items[0].chunks.items[0];
    const col_pos0 = chunk0.findColumn(pos_id).?;
    try col_pos0.acquireRead();
    try std.testing.expectError(
        error.BorrowConflict,
        executeEcsMultiPassPipeline(alloc, &dev, &world, mask, 0, &slots, &passes, .{}),
    );
    col_pos0.releaseRead();

    // Negative test 2: Tight GPU OOM budget must roll back cleanly with ZERO partial writes to host ECS!
    const saved_budget = dev.memory_budget_bytes;
    dev.memory_budget_bytes = dev.memory_used_bytes + 512; // Enough for 0..1 buffers, OOM on remaining
    try std.testing.expectError(
        error.GpuOutOfMemory,
        executeEcsMultiPassPipeline(alloc, &dev, &world, mask, 0, &slots, &passes, .{}),
    );
    dev.memory_budget_bytes = saved_budget;

    // Negative test 3: Pre-commit DeviceLost must roll back cleanly with ZERO partial writes to host ECS!
    try std.testing.expectError(
        error.DeviceLost,
        executeEcsMultiPassPipeline(alloc, &dev, &world, mask, 0, &slots, &passes, .{
            .inject_device_loss_before_commit = true,
        }),
    );

    // Negative test 4: Subsequent call on lost device fails closed immediately.
    try std.testing.expectError(
        error.DeviceLost,
        executeEcsMultiPassPipeline(alloc, &dev, &world, mask, 0, &slots, &passes, .{}),
    );

    // Confirm EVERY host ECS entity (SoA & AoS) is 100% bit-identical to pre-fault snapshot!
    for (0..entity_count) |i| {
        try std.testing.expectEqual(@as(u32, @bitCast(snap_x[i])), @as(u32, @bitCast(try world.getFieldF32(handles[i], pos_id, 0))));
        try std.testing.expectEqual(@as(u32, @bitCast(snap_vx[i])), @as(u32, @bitCast(try world.getFieldF32(handles[i], vel_id, 0))));
        const pos_aos = try world.getComponentBytes(handles[i], pos_id);
        try std.testing.expectEqual(@as(u32, @bitCast(snap_x[i])), std.mem.readInt(u32, pos_aos[0..4], .little));
    }
}

test "RF-P4 ecs-gpu-bridge: CoW SnapshotRing preservation on GPU writeback and mirror_opt auto-backend guard" {
    const alloc = std.testing.allocator;
    const cow = @import("../ecs/world-snapshot-cow.zig");
    var world = DynamicEcsWorld.init(alloc);
    defer world.deinit();

    const pos_id = try world.registerComponentSchema("Pos", &.{
        .{ .name = "x", .kind = .f32 },
    });
    const mask = DynamicEcsWorld.maskFor(pos_id);
    const e0 = try world.spawn(mask);
    try world.setFieldF32(e0, pos_id, 0, 12.5);

    var ring = try cow.SnapshotRing.init(alloc, 8);
    defer ring.deinitWithWorld(&world);
    const hash_before = cow.worldStateHash(&world);
    try ring.snapshot(&world, 1);

    const is_win = @import("builtin").target.os.tag == .windows;
    var dev = VulkanGpuDevice.init(
        alloc,
        if (is_win) "E:\\tsfg-cache\\lavapipe\\vulkan-1.dll" else "libvulkan.so.1",
        if (is_win) "E:\\tsfg-cache\\lavapipe\\lvp_icd.x86_64.json" else "/usr/share/vulkan/icd.d/lvp_icd.x86_64.json:/usr/share/vulkan/icd.d/lvp_icd.json",
        4 * 1024 * 1024,
    ) catch |err| switch (err) {
        error.LoaderMissing, error.NoVulkanDevice => return,
        else => return err,
    };
    defer dev.deinit();

    const spv = try emitEcsTestSpirv(alloc, 1, 64, 7.5, true);
    defer alloc.free(spv);
    const layout1 = types.KernelLayoutSpec{
        .bindings = &.{.{ .binding = 0, .kind = .storage_readwrite }},
        .push_constant_bytes = 0,
        .workgroup_size = .{ 64, 1, 1 },
    };
    const kv = try dev.compileKernelVersion(1, spv, layout1);
    defer pipeline_mod.destroyKernelVersion(&dev, kv);

    const slots = [_]EcsColumnSlot{.{ .comp_id = pos_id, .field_idx = 0, .access = .read_write }};
    const b0 = [_]EcsPassBinding{.{ .binding = 0, .source = .{ .ecs_column = 0 } }};
    const passes = [_]EcsGpuPass{.{ .kernel = kv, .bindings = &b0 }};
    _ = try executeEcsMultiPassPipeline(alloc, &dev, &world, mask, 0, &slots, &passes, .{});
    try std.testing.expectEqual(@as(f32, 20.0), try world.getFieldF32(e0, pos_id, 0));

    // Restoring SnapshotRing tick 1 MUST recover exact pre-GPU-writeback state!
    try ring.restore(&world, 1);
    try std.testing.expectEqual(hash_before, cow.worldStateHash(&world));
    try std.testing.expectEqual(@as(f32, 12.5), try world.getFieldF32(e0, pos_id, 0));

    // executeEcsMultiPassAutoBackend rejects mirror_opt != null when external_backend == null.
    var vctx = vtable_mod.VulkanBackendVtableCtx.init(alloc, &dev);
    defer vctx.deinit();
    var mirror = try mirror_mod.GpuMirrorTable.init(alloc, vctx.fillDesc());
    defer mirror.deinit();
    const b_passes = [_]BackendEcsGpuPass{.{ .pipeline = 1, .bindings = &b0 }};
    try std.testing.expectError(
        error.InvalidLayout,
        executeEcsMultiPassAutoBackend(alloc, null, &dev, &world, mask, 0, &slots, &b_passes, &mirror, .{}),
    );
    // inject_device_loss_before_commit with mirror_opt leaves mirror telemetry untouched!
    var p_id: u64 = 0;
    const pd = host_types.TsfgGpuPipelineDesc{
        .struct_size = @sizeOf(host_types.TsfgGpuPipelineDesc),
        .target_format = host_types.TSFG_GPU_TARGET_SPIRV,
        .workgroup_size = .{ 64, 1, 1 },
        .binding_count = 1,
        .code_ptr = spv.ptr,
        .code_len = spv.len,
    };
    const bdesc = vctx.fillDesc();
    try std.testing.expectEqual(@as(i32, 0), bdesc.create_pipeline.?(bdesc.user_ctx, &pd, &p_id));
    const b_passes_ok = [_]BackendEcsGpuPass{.{ .pipeline = p_id, .bindings = &b0 }};
    try std.testing.expectError(
        error.DeviceLost,
        executeEcsMultiPassWithBackend(alloc, bdesc, &world, mask, 0, &slots, &b_passes_ok, &mirror, .{ .inject_device_loss_before_commit = true }),
    );
    try std.testing.expectEqual(@as(u64, 0), mirror.telemetry.frame_count);
    try std.testing.expectEqual(@as(u64, 0), mirror.telemetry.dispatch_3d_calls);
    try std.testing.expect(!mirror.columns.items[0].gpu_dirty);
}
