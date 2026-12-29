// SPDX-License-Identifier: MIT
//! C-ABI Host Delegation Entrypoints: Custom Allocator (`TsfgAllocatorDesc`),
//! External Job-System Delegation (`TsfgJobDispatcherDesc`), Parallel Batch Dispatch,
//! and ECS Chunk-Parallel Wave Dispatch with Deterministic `CommandBuffer` Replay.

const std = @import("std");
const core_rt = @import("../tsfg-core-runtime.zig");
const hot_reload = @import("../hot-reload.zig");
const ecs = @import("../ecs-jobs.zig");
const gpu = @import("../vulkan-gpu.zig");
const rt_facade = @import("../tsfg-runtime.zig");
const host_types = @import("../core/host-types.zig");
const host_alloc = @import("../core/host-allocator.zig");
const job_disp = @import("../ecs/job-dispatcher.zig");
const pool_mod = @import("../ecs/work-stealing-pool.zig");
const query_engine = @import("../ecs/query-engine.zig");
const c_eng = @import("engine.zig");
const ecs_abi = @import("ecs-abi.zig");

const TsfgEngine = c_eng.TsfgEngine;
const AotExecState = c_eng.AotExecState;
const unwrapEngine = c_eng.unwrapEngine;
const HostAllocator = host_alloc.HostAllocator;
const HostJobDispatcher = job_disp.HostJobDispatcher;

pub const TsfgAllocatorDesc = host_types.TsfgAllocatorDesc;
pub const TsfgJobDispatcherDesc = host_types.TsfgJobDispatcherDesc;
pub const TsfgBatchTaskFn = host_types.TsfgBatchTaskFn;
pub const TsfgEcsChunkView = host_types.TsfgEcsChunkView;
pub const TsfgEcsChunkKernelFn = host_types.TsfgEcsChunkKernelFn;

comptime {
    if (@sizeOf(ecs.EntityHandle) != @sizeOf(core_rt.ResourceHandle) or
        @alignOf(ecs.EntityHandle) != @alignOf(core_rt.ResourceHandle) or
        @offsetOf(ecs.EntityHandle, "index") != @offsetOf(core_rt.ResourceHandle, "index") or
        @offsetOf(ecs.EntityHandle, "generation") != @offsetOf(core_rt.ResourceHandle, "generation"))
    {
        @compileError("ecs.EntityHandle and core_rt.ResourceHandle must share identical C-ABI layout");
    }
}

fn canSwitchAllocator(eng: *const TsfgEngine) bool {
    if (eng.aot.cur_depth != 0 or eng.aot.call_depth != 0) return false;
    if (eng.hot.unified_call_depth != 0 or eng.hot.attached_vm != null) return false;
    if (eng.loaded_module_count != 0 or eng.vm_modules.items.len != 0 or eng.vm_instances.items.len != 0) return false;
    if (eng.cross_tier.activeCellCount() != 0 or eng.cross_tier.modules.count() != 0) return false;
    if (eng.hot.cells.count() != 0 or eng.hot.hasPendingBatch()) return false;
    if (eng.hot.tpak.hasActiveState()) return false;
    if (eng.dynamic_world.live_count != 0 or eng.dynamic_world.schemas.items.len != 0 or eng.world.live_count != 0) return false;
    if (eng.owned_c_buffers.count() != 0 or eng.host_native_fns.count() != 0) return false;
    if (eng.gpu_device != null) return false;
    if (eng.pool) |p| {
        if (p.isBusy()) return false;
    }
    if (eng.host_job_dispatcher) |d| {
        if (d.isBusy()) return false;
    }
    return true;
}

pub fn setAllocatorImpl(eng: *TsfgEngine, desc_opt: ?*const TsfgAllocatorDesc) !void {
    if (desc_opt) |d| try host_alloc.validateDesc(d);
    if (!canSwitchAllocator(eng)) return error.EngineBusy;

    var new_sub_ha: ?*HostAllocator = null;
    errdefer if (new_sub_ha) |sha| sha.destroySelf();
    const new_alloc: std.mem.Allocator = if (desc_opt) |d| blk: {
        const sha = try HostAllocator.createSelf(d);
        new_sub_ha = sha;
        break :blk sha.allocator();
    } else eng.base_allocator;

    const new_rt = try core_rt.R06Runtime.create(new_alloc, eng.max_heap_bytes, eng.arena_bytes);
    errdefer new_rt.destroy();
    var new_hot = try hot_reload.HotReloadRuntime.init(new_alloc, new_rt, c_eng.DEFAULT_INITIAL_SCHEMA, &.{});
    errdefer new_hot.deinit();
    var new_ct = try c_eng.CrossTierRegistry.init(new_alloc);
    errdefer new_ct.deinit(null);
    try new_rt.gc.registerHandleHook(.{ .ctx = &eng.aot, .visit_fn = &AotExecState.visitRoots });
    // Pre-reserve 1 handle_hook slot so `eng.cross_tier.attachGcHooks(&eng.rt.gc)` is infallible after swap.
    try new_rt.gc.handle_hooks.ensureUnusedCapacity(new_alloc, 1);

    var new_disp: ?*HostJobDispatcher = null;
    errdefer if (new_disp) |d| d.destroy();
    if (eng.host_job_dispatcher) |old_d| {
        new_disp = try HostJobDispatcher.create(new_alloc, &old_d.desc, old_d.worker_scratch_bytes);
    }

    // Infallible transactional swap once all new resources are ready.
    const log_cb = eng.rt.log_callback;
    const log_ud = eng.rt.log_user_data;
    const trace_enabled = eng.rt.trace.enabled;
    const def_fuel = eng.aot.default_fuel;
    const def_depth = eng.aot.default_max_depth;
    const old_sub_ha = eng.sub_host_allocator;

    eng.deinitSubsystems();
    if (old_sub_ha) |sha| sha.destroySelf();

    eng.allocator = new_alloc;
    eng.sub_host_allocator = new_sub_ha;
    eng.rt = new_rt;
    eng.hot = new_hot;
    eng.cross_tier = new_ct;
    eng.cross_tier.attachGcHooks(&eng.rt.gc) catch unreachable;
    eng.world = ecs.EcsWorld.init(new_alloc);
    eng.dynamic_world = ecs.DynamicEcsWorld.init(new_alloc);
    eng.jobs = ecs.WorkStealingJobSystem.init(new_alloc, eng.worker_threads, false);
    eng.host_job_dispatcher = new_disp;

    eng.rt.log_engine_handle = eng;
    eng.rt.log_callback = log_cb;
    eng.rt.log_user_data = log_ud;
    eng.rt.trace.setEnabled(trace_enabled);
    eng.hot.setEngineHandle(eng);
    eng.hot.setHostApi(&rt_facade.HOST_API_TABLE);
    eng.refreshFastHeader();
    eng.hot.setAotCurDepthPtr(&eng.aot.cur_depth);
    eng.aot.default_fuel = def_fuel;
    eng.aot.default_max_depth = def_depth;
    eng.aot.fuel = def_fuel;
    eng.aot.max_depth = def_depth;
    eng.aot.hook_attached = true;
}

pub fn setJobDispatcherImpl(eng: *TsfgEngine, desc_opt: ?*const TsfgJobDispatcherDesc) !void {
    if (eng.host_job_dispatcher) |cur| {
        if (cur.isBusy()) return error.DispatcherBusy;
    }
    const desc = desc_opt orelse {
        if (eng.host_job_dispatcher) |old| {
            old.destroy();
            eng.host_job_dispatcher = null;
        }
        return;
    };
    const new_disp = try HostJobDispatcher.create(eng.allocator, desc, eng.arena_bytes);
    if (eng.host_job_dispatcher) |old| old.destroy();
    eng.host_job_dispatcher = new_disp;
}

pub export fn tsfg_engine_create_with_allocator(
    max_heap_bytes: usize,
    arena_bytes: usize,
    worker_threads: u32,
    allocator_desc: ?*const TsfgAllocatorDesc,
) callconv(.c) ?*anyopaque {
    const eff_heap = if (max_heap_bytes == 0) 16 * 1024 * 1024 else max_heap_bytes;
    const eff_arena = if (arena_bytes == 0) 65536 else arena_bytes;
    const raw_workers: usize = if (worker_threads == 0) 4 else @intCast(worker_threads);
    const eff_workers: usize = @min(raw_workers, pool_mod.MAX_INTERNAL_POOL_WORKERS);

    const desc = allocator_desc orelse {
        const eng = TsfgEngine.create(
            c_eng.c_gpa.allocator(),
            eff_heap,
            eff_arena,
            eff_workers,
            c_eng.DEFAULT_INITIAL_SCHEMA,
        ) catch return null;
        return eng;
    };

    const ha = HostAllocator.createSelf(desc) catch return null;
    const eng = TsfgEngine.createWithHostAllocator(
        ha,
        eff_heap,
        eff_arena,
        eff_workers,
        c_eng.DEFAULT_INITIAL_SCHEMA,
    ) catch {
        ha.destroySelf();
        return null;
    };
    return eng;
}

pub export fn tsfg_engine_set_allocator(
    handle: ?*anyopaque,
    allocator_desc: ?*const TsfgAllocatorDesc,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    setAllocatorImpl(eng, allocator_desc) catch |err| return switch (err) {
        error.InvalidAllocatorDesc => -2,
        error.EngineBusy => -3,
        else => -4,
    };
    return 0;
}

pub export fn tsfg_engine_set_job_dispatcher(
    handle: ?*anyopaque,
    dispatcher: ?*const TsfgJobDispatcherDesc,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    setJobDispatcherImpl(eng, dispatcher) catch |err| return switch (err) {
        error.InvalidDispatcherDesc, error.InvalidWorkerSlots => -2,
        error.DispatcherBusy => -3,
        else => -4,
    };
    return 0;
}

pub export fn tsfg_engine_dispatch_parallel(
    handle: ?*anyopaque,
    batch_count: u32,
    task_fn: ?TsfgBatchTaskFn,
    user_ctx: ?*anyopaque,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const func = task_fn orelse return -2;
    if (batch_count == 0) return 0;

    const backend = eng.jobBackend() catch return -4;
    const BatchCtx = struct {
        func: TsfgBatchTaskFn,
        user_ctx: ?*anyopaque,

        fn run(c: @This(), idx: usize) anyerror!void {
            const wid: u32 = @intCast(pool_mod.PersistentThreadPool.currentWorkerId());
            const rc = c.func(c.user_ctx, @intCast(idx), wid);
            if (rc != 0) return error.JobFailed;
        }
    };

    _ = backend.parallelFor(
        @intCast(batch_count),
        null,
        BatchCtx{ .func = func, .user_ctx = user_ctx },
        BatchCtx.run,
    ) catch |err| return if (err == error.OutOfMemory) -4 else -3;
    return 0;
}

const EcsWaveBridgeCtx = struct {
    eng: *TsfgEngine,
    accesses: []const query_engine.ColumnAccess,
    kernel_fn: TsfgEcsChunkKernelFn,
    user_ctx: ?*anyopaque,
};

fn ecsWaveChunkAdapter(ctx: *const query_engine.ChunkKernelCtx, raw: ?*anyopaque) ecs.EcsError!query_engine.BatchExecOutcome {
    const bridge: *const EcsWaveBridgeCtx = @ptrCast(@alignCast(raw.?));
    const n_cols = ctx.bound_columns.len;
    if (n_cols > 16) return error.InvalidSystemKernel;

    var data_ptrs: [16][*]u8 = undefined;
    var strides: [16]usize = undefined;
    for (ctx.bound_columns, 0..) |col, i| {
        data_ptrs[i] = col.data.ptr;
        strides[i] = col.stride;
    }

    const view = TsfgEcsChunkView{
        .chunk_id = ctx.chunk_id,
        .row_count = @intCast(ctx.row_count),
        .worker_slot = @intCast(pool_mod.PersistentThreadPool.currentWorkerId()),
        .comp_count = @intCast(n_cols),
        .reserved = 0,
        .entities = @ptrCast(ctx.chunk.entities[0..ctx.row_count].ptr),
        .comp_data = &data_ptrs,
        .comp_strides = &strides,
        .cmd_queue = if (ctx.wave_cmd_queue) |q| @ptrCast(q) else null,
    };

    const rc = bridge.kernel_fn(bridge.eng, &view, bridge.user_ctx);
    if (rc != 0) return error.JobFailed;

    for (bridge.accesses, 0..) |acc, i| {
        if (acc.access == .write and ctx.bound_columns[i].field_specs.len > 0) {
            for (0..ctx.row_count) |r| {
                ctx.bound_columns[i].scatterRowFromPacked(r);
            }
        }
    }
    return .{ .processed = ctx.row_count, .used_simd = false };
}

pub export fn tsfg_ecs_dispatch_chunk_wave(
    handle: ?*anyopaque,
    sys_idx: u32,
    comp_ids: ?[*]const u32,
    is_write_flags: ?[*]const u8,
    comp_count: u32,
    kernel_fn: ?TsfgEcsChunkKernelFn,
    user_ctx: ?*anyopaque,
    out_replay_stats: ?*ecs_abi.TsfgEcsCmdReplayStats,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const cids = comp_ids orelse return -2;
    const kfn = kernel_fn orelse return -2;
    if (comp_count == 0 or comp_count > 16) return -2;

    var accesses: [16]query_engine.ColumnAccess = undefined;
    for (0..comp_count) |i| {
        const cid = cids[i];
        if (cid >= 64) return -2;
        const is_write = if (is_write_flags) |wf| wf[i] != 0 else false;
        accesses[i] = .{
            .comp_id = cid,
            .access = if (is_write) .write else .read,
        };
    }

    var bridge = EcsWaveBridgeCtx{
        .eng = eng,
        .accesses = accesses[0..comp_count],
        .kernel_fn = kfn,
        .user_ctx = user_ctx,
    };

    const systems = [_]query_engine.SystemDesc{
        .{
            .name = "c_abi_chunk_wave",
            .accesses = accesses[0..comp_count],
            .uses_command_buffer = true,
            .explicit_system_idx = sys_idx,
            .kernel = .{ .callback = .{ .func = &ecsWaveChunkAdapter, .user_data = @ptrCast(&bridge) } },
        },
    };

    var sched = query_engine.buildConflictGraphSchedule(eng.allocator, &systems) catch |err| return switch (err) {
        error.BorrowConflict => -3,
        error.OutOfMemory => -4,
        else => -2,
    };
    defer sched.deinit();

    const backend = eng.jobBackend() catch return -4;
    const st = query_engine.executeScheduleWithBackend(&eng.dynamic_world, backend, &sched, null) catch |err| return switch (err) {
        error.OutOfMemory => -4,
        else => -3,
    };
    if (st.trapped or st.cancelled) return -3;

    if (out_replay_stats) |os| {
        os.* = .{
            .recorded = st.commands_recorded,
            .replayed = st.commands_replayed,
            .spawned = st.commands_spawned,
            .despawned = st.commands_despawned,
            .added_components = st.commands_added_components,
            .updated_components = st.commands_updated_components,
            .removed_components = st.commands_removed_components,
            .rejected_stale = st.commands_rejected_stale,
            .rejected_invalid = st.commands_rejected_invalid,
            .replay_tick = st.change_tick_after,
        };
    }
    return 0;
}

// ============================================================================
// Phase 4 S8: External Vulkan 1.3 Borrowed Mode & Zero-Copy VkBuffer C-ABI
// ============================================================================
const ext_vk = @import("../gpu/external-device.zig");
const gpu_types = @import("../gpu/types.zig");

pub const TsfgExternalVulkanDesc = host_types.TsfgExternalVulkanDesc;
pub const TsfgGpuExternalBufferBinding = host_types.TsfgGpuExternalBufferBinding;
pub const TsfgGpuComputeDispatchDesc = host_types.TsfgGpuComputeDispatchDesc;

fn mapGpuErrorToC(err: gpu_types.GpuError) i32 {
    return switch (err) {
        error.InvalidExternalDesc,
        error.InvalidBufferHandle,
        error.InvalidBufferRange,
        error.InvalidSpirv,
        error.InvalidLayout,
        error.ExternalBufferReadOnly,
        => -2,
        error.SymbolMissing,
        error.NoGpuDevice,
        error.NoComputeQueue,
        error.NoVulkanDevice,
        error.LoaderMissing,
        error.FeatureUnsupported,
        => -3,
        error.OutOfMemory,
        error.GpuOutOfMemory,
        => -4,
        error.UnsupportedApiVersion => -5,
        else => -6,
    };
}

pub fn bindExternalVulkanImpl(eng: *TsfgEngine, desc_opt: ?*const TsfgExternalVulkanDesc) gpu_types.GpuError!void {
    const desc = desc_opt orelse {
        if (eng.gpu_device) |*dev| {
            dev.deinit();
            eng.gpu_device = null;
        }
        return;
    };
    const opts = try ext_vk.ExternalVulkanOptions.fromCDesc(desc);
    var new_dev = try ext_vk.initExternal(eng.allocator, opts);
    new_dev.trace_recorder = &eng.rt.trace;
    if (eng.gpu_device) |*old| {
        old.deinit();
    }
    eng.gpu_device = new_dev;
}

/// Engine-level ECS multi-pass compute entrypoint reading `eng.compute_backend` and falling back
/// automatically to `VulkanBackendVtableCtx` wrapping `eng.gpu_device` when unset.
pub fn executeEngineEcsMultiPass(
    eng: *TsfgEngine,
    required_mask: u64,
    excluded_mask: u64,
    column_slots: []const gpu.EcsColumnSlot,
    passes: []const gpu.ecs_gpu_bridge.BackendEcsGpuPass,
    mirror_opt: ?*gpu.GpuMirrorTable,
    opts: gpu.EcsGpuBridgeOptions,
) gpu.BridgeError!gpu.EcsGpuBridgeStats {
    const dev_ptr: ?*gpu.VulkanGpuDevice = if (eng.gpu_device) |*d| d else null;
    return gpu.ecs_gpu_bridge.executeEcsMultiPassAutoBackend(
        eng.allocator,
        eng.compute_backend,
        dev_ptr,
        &eng.dynamic_world,
        required_mask,
        excluded_mask,
        column_slots,
        passes,
        mirror_opt,
        opts,
    );
}

pub export fn tsfg_engine_bind_external_vulkan(
    handle: ?*anyopaque,
    vk_desc: ?*const TsfgExternalVulkanDesc,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    bindExternalVulkanImpl(eng, vk_desc) catch |err| return mapGpuErrorToC(err);
    return 0;
}

pub export fn tsfg_gpu_import_external_buffer(
    handle: ?*anyopaque,
    vk_buffer: ?*anyopaque,
    offset_bytes: u64,
    size_bytes: u64,
    flags: u32,
    out_buffer_handle: ?*u32,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const out_h = out_buffer_handle orelse return -2;
    const raw_buf = vk_buffer orelse return -2;
    const dev = if (eng.gpu_device) |*d| d else return -3;
    const buf_u64: u64 = @intFromPtr(raw_buf);
    const imported = dev.importExternalBuffer(buf_u64, offset_bytes, size_bytes, flags) catch |err| {
        return mapGpuErrorToC(err);
    };
    out_h.* = imported;
    return 0;
}

pub export fn tsfg_gpu_release_external_buffer(
    handle: ?*anyopaque,
    buffer_handle: u32,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const dev = if (eng.gpu_device) |*d| d else return -3;
    dev.releaseExternalBuffer(buffer_handle) catch |err| return mapGpuErrorToC(err);
    return 0;
}

pub export fn tsfg_gpu_dispatch_external_compute(
    handle: ?*anyopaque,
    desc: ?*const TsfgGpuComputeDispatchDesc,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const d = desc orelse return -2;
    const dev = if (eng.gpu_device) |*g| g else return -3;
    dev.dispatchExternalCompute(d) catch |err| return mapGpuErrorToC(err);
    return 0;
}

pub export fn tsfg_gpu_reclaim_recorded(handle: ?*anyopaque) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const dev = if (eng.gpu_device) |*g| g else return -3;
    dev.reclaimRecordedResources();
    return 0;
}

pub export fn tsfg_engine_set_compute_backend(
    handle: ?*anyopaque,
    desc_opt: ?*const host_types.TsfgComputeBackendDesc,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const desc = desc_opt orelse {
        eng.compute_backend = null;
        return 0;
    };
    if (desc.struct_size < @sizeOf(host_types.TsfgComputeBackendDesc)) return -2;
    if (desc.create_pipeline == null or desc.ensure_buffer == null or
        desc.upload_slice == null or desc.dispatch_3d == null or
        desc.dispatch_indirect == null or desc.memory_barrier == null or
        desc.readback_slice == null)
    {
        return -2;
    }
    eng.compute_backend = desc.*;
    return 0;
}

pub export fn tsfg_engine_has_compute_backend(handle: ?*anyopaque) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    return if (eng.compute_backend != null) 1 else 0;
}
