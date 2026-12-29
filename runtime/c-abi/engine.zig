// SPDX-License-Identifier: MIT

const std = @import("std");
const platform = @import("../tsfg-platform.zig");
const web_host = @import("../web-host.zig");
const bytecode = @import("../tsfg-bytecode.zig");
const vm = @import("../tsfg-vm.zig");
const gc = @import("../gen-gc.zig");
const core_rt = @import("../tsfg-core-runtime.zig");
const hot_reload = @import("../hot-reload.zig");
const ecs = @import("../ecs-jobs.zig");
const gpu = @import("../vulkan-gpu.zig");
const rt_facade = @import("../tsfg-runtime.zig");
const loader_abi = @import("loader-abi.zig");
const c_vb = @import("vec-binary-abi.zig");
const host_types = @import("../core/host-types.zig");
const host_alloc = @import("../core/host-allocator.zig");
const job_disp = @import("../ecs/job-dispatcher.zig");
const host_delegation_abi = @import("host-delegation-abi.zig");
const hot_reload_abi = @import("hot-reload-abi.zig");
const cross_tier_globals = @import("../cross-tier/module-globals.zig");
const cross_tier_reg = @import("../cross-tier/registry.zig");
const cross_tier_thunks = @import("../cross-tier/thunks.zig");

pub const CrossTierRegistry = cross_tier_reg.CrossTierRegistry;
pub const CrossTierFnCell = cross_tier_reg.CrossTierFnCell;
pub const ModuleGlobalBlock = cross_tier_globals.ModuleGlobalBlock;
pub const ModuleGlobalTable = cross_tier_globals.ModuleGlobalTable;
pub const ABI_VERSION: u32 = 1;
pub const DEFAULT_INITIAL_SCHEMA = "sha256:0000000000000000000000000000000000000000000000000000000000000000";
pub const TsfgVal = core_rt.TsfgVal;
pub const TsfgAotShadowFrame = gc.CAotShadowFrame;
pub const TsfgStringView = core_rt.StringView;
pub const TsfgArenaMark = core_rt.ArenaMark;
pub const TsfgScratchSpan = core_rt.ScratchSpan;

pub const TsfgHotNativeFn = core_rt.TsfgHotNativeFn;
pub const TsfgUnboxedNativeFn = core_rt.TsfgUnboxedNativeFn;
pub const TsfgAotFnMetaEntry = core_rt.TsfgAotFnMetaEntry;
pub const HybridAotFnCandidate = hot_reload.cross_tier.HybridAotFnCandidate;
pub const HybridBindReport = hot_reload.cross_tier.HybridBindReport;
pub const TsfgHotExportEntry = core_rt.TsfgHotExportEntry;
pub const TsfgHotModuleDesc = core_rt.TsfgHotModuleDesc;
pub const TsfgStaticHotModuleBind = core_rt.TsfgStaticHotModuleBind;
pub const TsfgStackFrame = core_rt.TsfgStackFrame;
pub const TsfgTrapInfo = core_rt.TsfgTrapInfo;
pub const TsfgLogCallback = core_rt.TsfgLogCallback;
pub const TsfgEngineStats = core_rt.TsfgEngineStats;
pub const TsfgHostApi = core_rt.TsfgHostApi;
pub const TsfgAllocatorDesc = host_types.TsfgAllocatorDesc;
pub const TsfgJobDispatcherDesc = host_types.TsfgJobDispatcherDesc;
pub const TsfgParallelRangeFn = host_types.TsfgParallelRangeFn;
pub const TsfgBatchTaskFn = host_types.TsfgBatchTaskFn;
pub const TsfgEcsChunkView = host_types.TsfgEcsChunkView;
pub const TsfgEcsChunkKernelFn = host_types.TsfgEcsChunkKernelFn;
pub const HostAllocator = host_alloc.HostAllocator;
pub const HostJobDispatcher = job_disp.HostJobDispatcher;
pub const JobBackend = job_disp.JobBackend;
pub const TSFG_LOAD_AUTO_INIT = core_rt.TSFG_LOAD_AUTO_INIT;
pub const TSFG_HOT_MODULE_DESC_MAGIC = core_rt.TSFG_HOT_MODULE_DESC_MAGIC;
pub const TSFG_HOT_MODULE_DESC_VERSION = core_rt.TSFG_HOT_MODULE_DESC_VERSION;
pub const TSFG_MAX_TRAP_FRAMES = core_rt.TSFG_MAX_TRAP_FRAMES;

// Unified Trap Codes matching `include/tsfg_runtime.h`
pub const TRAP_NONE: i32 = 0;
pub const TRAP_FUEL: i32 = 1;
pub const TRAP_DEPTH: i32 = 2;
pub const TRAP_DIVIDE_ZERO: i32 = 3;
pub const TRAP_BOUNDS: i32 = 4;
pub const TRAP_BORROW_CONFLICT: i32 = 5;
pub const TRAP_SPAN_EXPIRED: i32 = 6;
pub const TRAP_SPAN_READONLY: i32 = 7;
pub const TRAP_SPAN_ESCAPE: i32 = 8;
pub const TRAP_UNDEF_NUMERIC: i32 = 9;
pub const TRAP_TDZ: i32 = 10;
pub const TRAP_NARROW: i32 = 11;
pub const TRAP_OOM: i32 = 12;
pub const TRAP_INVALID_HANDLE: i32 = 13;
pub const TRAP_REMAINDER_ZERO: i32 = 14;
pub const TRAP_SHIFT_COUNT: i32 = 15;
pub const TRAP_INVALID_UTF8: i32 = 16;
pub const TRAP_CAPABILITY_DENIED: i32 = 17;

pub const StoredTrapFrame = struct {
    fn_buf: [128]u8 = @splat(0),
    file_buf: [256]u8 = @splat(0),
    line: u32 = 0,
    column: u32 = 0,
    pc: u32 = 0,
};

fn copyCStrBuf(dst: []u8, src: []const u8) usize {
    const n = @min(src.len, dst.len - 1);
    if (n > 0) @memcpy(dst[0..n], src[0..n]);
    dst[n] = 0;
    return n;
}

/// Persistent AOT execution context attached to `TsfgEngine`, with live GC root hook
/// so AOT globals and active exception values survive moving young-gen GC cleanly!
pub const AotExecState = struct {
    fuel: u64 = 100_000,
    max_depth: u32 = 64,
    default_fuel: u64 = 100_000,
    default_max_depth: u32 = 64,
    cur_depth: u32 = 0,
    call_depth: u32 = 0,
    explicit_call_budget_armed: bool = false,
    active_static_global_block_idx: u32 = 0,
    active_static_cell_base: u32 = 0,
    active_static_fn_count: u32 = 0,
    active_static_mod_id: u32 = 0,
    trap_code: i32 = TRAP_NONE,
    has_exc: bool = false,
    exc_val: TsfgVal = TsfgVal.undef(),
    has_last_trap: bool = false,
    last_trap_code: i32 = TRAP_NONE,
    last_trap_pc: u32 = 0,
    last_trap_line: u32 = 0,
    last_trap_column: u32 = 0,
    last_trap_fn_buf: [128]u8 = @splat(0),
    last_trap_file_buf: [256]u8 = @splat(0),
    last_trap_msg_buf: [256]u8 = @splat(0),
    last_trap_frame_count: u32 = 0,
    last_trap_frames: [TSFG_MAX_TRAP_FRAMES]StoredTrapFrame = @splat(.{}),
    active_fn_buf: [128]u8 = @splat(0),
    active_fn_len: usize = 0,
    active_fn_slice: []const u8 = "",
    hook_attached: bool = false,

    pub fn deinit(self: *AotExecState, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }

    pub inline fn clearLastTrapInfo(self: *AotExecState) void {
        if (!self.has_last_trap and self.last_trap_code == TRAP_NONE and self.last_trap_frame_count == 0) return;
        self.has_last_trap = false;
        self.last_trap_code = TRAP_NONE;
        self.last_trap_pc = 0;
        self.last_trap_line = 0;
        self.last_trap_column = 0;
        self.last_trap_fn_buf[0] = 0;
        self.last_trap_file_buf[0] = 0;
        self.last_trap_msg_buf[0] = 0;
        self.last_trap_frame_count = 0;
    }

    fn formatTrapMessage(self: *AotExecState) void {
        const tname = std.mem.span(trapCodeNameC(self.last_trap_code));
        const fn_slice = std.mem.sliceTo(&self.last_trap_fn_buf, 0);
        const file_slice = std.mem.sliceTo(&self.last_trap_file_buf, 0);
        const written = if (fn_slice.len > 0 and file_slice.len > 0 and self.last_trap_line > 0)
            std.fmt.bufPrint(&self.last_trap_msg_buf, "{s} in {s} ({s}:{d}:{d})", .{
                tname, fn_slice, file_slice, self.last_trap_line, self.last_trap_column,
            }) catch tname
        else if (fn_slice.len > 0 and self.last_trap_line > 0)
            std.fmt.bufPrint(&self.last_trap_msg_buf, "{s} in {s} (line {d}:{d})", .{
                tname, fn_slice, self.last_trap_line, self.last_trap_column,
            }) catch tname
        else if (fn_slice.len > 0 and self.last_trap_pc > 0)
            std.fmt.bufPrint(&self.last_trap_msg_buf, "{s} in {s} (pc={d})", .{ tname, fn_slice, self.last_trap_pc }) catch tname
        else if (fn_slice.len > 0)
            std.fmt.bufPrint(&self.last_trap_msg_buf, "{s} in {s}", .{ tname, fn_slice }) catch tname
        else if (self.last_trap_pc > 0)
            std.fmt.bufPrint(&self.last_trap_msg_buf, "{s} (pc={d})", .{ tname, self.last_trap_pc }) catch tname
        else
            std.fmt.bufPrint(&self.last_trap_msg_buf, "{s}", .{tname}) catch tname;
        const msg_len = @min(written.len, self.last_trap_msg_buf.len - 1);
        self.last_trap_msg_buf[msg_len] = 0;
    }

    pub fn appendTrapFrame(self: *AotExecState, fn_name: []const u8, file: []const u8, line: u32, column: u32, pc: u32) void {
        if (self.last_trap_frame_count >= TSFG_MAX_TRAP_FRAMES) return;
        var slot = &self.last_trap_frames[self.last_trap_frame_count];
        _ = copyCStrBuf(&slot.fn_buf, fn_name);
        _ = copyCStrBuf(&slot.file_buf, file);
        slot.line = line;
        slot.column = column;
        slot.pc = pc;
        self.last_trap_frame_count += 1;
    }

    pub fn recordTrapInfoWithFile(self: *AotExecState, code: i32, pc: u32, line: u32, column: u32, file: []const u8, fn_name: []const u8) void {
        if (code == TRAP_NONE) return;
        self.has_last_trap = true;
        self.last_trap_code = code;
        self.last_trap_pc = pc;
        self.last_trap_line = line;
        self.last_trap_column = column;
        _ = copyCStrBuf(&self.last_trap_fn_buf, fn_name);
        _ = copyCStrBuf(&self.last_trap_file_buf, file);
        self.formatTrapMessage();
    }

    pub fn recordTrapInfo(self: *AotExecState, code: i32, pc: u32, line: u32, column: u32, fn_name: []const u8) void {
        self.recordTrapInfoWithFile(code, pc, line, column, "", fn_name);
    }

    pub fn recordDiagnosticTrap(self: *AotExecState, code: i32, fn_name: []const u8, message: []const u8) void {
        if (code == TRAP_NONE) return;
        self.trap_code = code;
        self.has_last_trap = true;
        self.last_trap_code = code;
        self.last_trap_pc = 0;
        self.last_trap_line = 0;
        self.last_trap_column = 0;
        self.last_trap_frame_count = 0;
        _ = copyCStrBuf(&self.last_trap_fn_buf, fn_name);
        self.last_trap_file_buf[0] = 0;
        _ = copyCStrBuf(&self.last_trap_msg_buf, message);
        if (comptime platform.IS_WASM) {
            const msg = std.mem.sliceTo(&self.last_trap_msg_buf, 0);
            web_host.onTrap(code, msg);
        }
    }

    pub fn setTrap(self: *AotExecState, code: i32) void {
        if (self.trap_code == TRAP_NONE and code != TRAP_NONE) {
            self.trap_code = code;
            if (!self.has_last_trap) {
                const fn_name = if (self.active_fn_slice.len > 0) self.active_fn_slice else self.active_fn_buf[0..self.active_fn_len];
                self.recordTrapInfo(code, 0, 0, 0, fn_name);
            }
            if (comptime platform.IS_WASM) {
                const msg = std.mem.sliceTo(&self.last_trap_msg_buf, 0);
                web_host.onTrap(code, msg);
            }
        }
    }

    pub fn visitRoots(ctx: *anyopaque, updater: *const fn (*gc.GenGc, *?*gc.GcObject) gc.GcError!void, gc_inst: *gc.GenGc) gc.GcError!void {
        const self: *AotExecState = @ptrCast(@alignCast(ctx));
        if (self.has_exc) {
            try visitTsfgValSlice(@as(*[1]TsfgVal, &self.exc_val), updater, gc_inst);
        }
    }
};

pub const TsfgModuleKind = loader_abi.TsfgModuleKind;
pub const AotExportCacheEntry = loader_abi.AotExportCacheEntry;
pub const TsfgModule = loader_abi.TsfgModule;

pub const RetiredBytecodePair = struct {
    inst: *vm.VmInstance,
    mod: *bytecode.VerifiedModule,
};

/// Unified in-process tsfg Engine owning GC/Runtime, Hot-Reload FunctionCells,
/// AOT Execution Context, Dynamic ECS World, Work-Stealing JobSystem, optional Vulkan GPU Device,
/// and QPC Profiler.
pub const FastAotHeader = extern struct {
    fuel_ptr: ?*u64 = null,
    total_fuel_ptr: ?*u64 = null,
    trap_code_ptr: ?*i32 = null,
    has_exc_ptr: ?*bool = null,
    arena_buf_ptr: ?*[*]align(16) u8 = null,
    arena_buf_len_ptr: ?*usize = null,
    arena_slots_ptr: ?*[*]core_rt.values.ScratchSlotMeta = null,
    arena_slot_count_ptr: ?*u32 = null,
    c_shadow_top_ptr: ?*?*gc.CAotShadowFrame = null,
    major_marking_ptr: ?*bool = null,
    gc_stress_ptr: ?*bool = null,
    young_bytes_ptr: ?*usize = null,
    young_thr_ptr: ?*usize = null,
    young_len_ptr: ?*usize = null,
    young_obj_thr_ptr: ?*usize = null,
    cur_depth_ptr: ?*u32 = null,
    // Tier-4 inline Nursery bump-pointer alloc & ByteCursor fast-path pointers (offsets 128..255)
    nursery_base_ptr: ?*?[*]align(16) u8 = null,
    nursery_cursor_ptr: ?*usize = null,
    nursery_cap_ptr: ?*usize = null,
    gc_next_id_ptr: ?*u64 = null,
    young_objs_ptr_ptr: ?*[*]*gc.GcObject = null,
    young_objs_cap_ptr: ?*usize = null,
    live_bytes_ptr: ?*usize = null,
    young_count_ptr: ?*usize = null,
    max_heap_bytes_ptr: ?*usize = null,
    byte_cursors_ptr_ptr: ?*[*]core_rt.binary_codec.ByteCursorSlot = null,
    byte_cursors_len_ptr: ?*usize = null,
    eff_nursery_limit_ptr: ?*usize = null,
    nursery_synced_cursor_ptr: ?*usize = null,
    rsv2: ?*anyopaque = null,
    rsv3: ?*anyopaque = null,
    rsv4: ?*anyopaque = null,
    // Track A: Lexical Region Arena bump-pointer fast-path pointers (offsets 256..279)
    region_cur_ptr: ?*?[*]align(8) u8 = null,
    region_end_ptr: ?*?[*]u8 = null,
    region_mark_ptr: ?*?[*]align(8) u8 = null,
};

pub const TsfgEngine = struct {
    fast_hdr: FastAotHeader align(128) = .{},
    allocator: std.mem.Allocator,
    base_allocator: std.mem.Allocator,
    base_host_allocator: ?*HostAllocator = null,
    sub_host_allocator: ?*HostAllocator = null,
    user_data: ?*anyopaque = null,
    loaded_module_count: u32 = 0,
    max_heap_bytes: usize = 16 * 1024 * 1024,
    arena_bytes: usize = 65536,
    rt: *core_rt.R06Runtime,
    hot: hot_reload.HotReloadRuntime,
    cross_tier: CrossTierRegistry,
    aot: AotExecState = .{},
    world: ecs.EcsWorld,
    dynamic_world: ecs.DynamicEcsWorld,
    jobs: ecs.WorkStealingJobSystem,
    pool: ?*ecs.PersistentThreadPool = null,
    host_job_dispatcher: ?*HostJobDispatcher = null,
    worker_threads: usize = 4,
    gpu_device: ?gpu.VulkanGpuDevice = null,
    compute_backend: ?host_types.TsfgComputeBackendDesc = null,
    vm_modules: std.ArrayList(*bytecode.VerifiedModule) = .empty,
    vm_instances: std.ArrayList(*vm.VmInstance) = .empty,
    loaded_modules: std.ArrayList(*TsfgModule) = .empty,
    retired_bc_modules: std.ArrayList(RetiredBytecodePair) = .empty,
    host_native_fns: std.StringHashMapUnmanaged(TsfgHotNativeFn) = .empty,
    owned_c_buffers: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    compartments: std.ArrayList(*anyopaque) = .empty,
    compartment_destroy_fn: ?*const fn (*anyopaque) void = null,

    pub fn create(
        allocator: std.mem.Allocator,
        max_heap_bytes: usize,
        arena_bytes: usize,
        worker_threads: usize,
        initial_schema_hash: []const u8,
    ) !*TsfgEngine {
        const eng = try allocator.create(TsfgEngine);
        errdefer allocator.destroy(eng);

        const rt = try core_rt.R06Runtime.create(allocator, max_heap_bytes, arena_bytes);
        errdefer rt.destroy();

        var hot = try hot_reload.HotReloadRuntime.init(allocator, rt, initial_schema_hash, &.{});
        errdefer hot.deinit();

        var ct = try CrossTierRegistry.init(allocator);
        errdefer ct.deinit(null);

        const eff_workers = @min(if (worker_threads == 0) @as(usize, 1) else worker_threads, 32);
        eng.* = .{
            .allocator = allocator,
            .base_allocator = allocator,
            .max_heap_bytes = max_heap_bytes,
            .arena_bytes = arena_bytes,
            .rt = rt,
            .hot = hot,
            .cross_tier = ct,
            .aot = .{},
            .world = ecs.EcsWorld.init(allocator),
            .dynamic_world = ecs.DynamicEcsWorld.init(allocator),
            .jobs = ecs.WorkStealingJobSystem.init(allocator, eff_workers, false),
            .pool = null,
            .host_job_dispatcher = null,
            .worker_threads = eff_workers,
            .gpu_device = null,
            .compute_backend = null,
        };
        eng.rt.log_engine_handle = eng;
        eng.rt.ecs_p4_world = &eng.dynamic_world;
        eng.rt.ecs_p4_destroy_fn = &ecs.spatial_builtins.destroyOpaqueState;
        eng.hot.setEngineHandle(eng);
        eng.hot.setHostApi(&rt_facade.HOST_API_TABLE);
        eng.hot.setAotCurDepthPtr(&eng.aot.cur_depth);
        try eng.cross_tier.attachGcHooks(&eng.rt.gc);
        try eng.rt.gc.registerHandleHook(.{ .ctx = &eng.aot, .visit_fn = &AotExecState.visitRoots });
        errdefer eng.rt.gc.unregisterHandleHook(&eng.aot);
        eng.rt.gc.setVecMarkTarget(.{
            .ctx = &eng.rt.vec_store,
            .begin_fn = &vecStoreBeginMark,
            .mark_val_fn = &vecStoreMarkVal,
            .sweep_fn = &vecStoreSweep,
        });
        try eng.rt.gc.registerVecRootHook(.{
            .ctx = eng,
            .trace_fn = &traceEngineVecRoots,
        });
        eng.aot.hook_attached = true;
        eng.refreshFastHeader();
        return eng;
    }

    fn vecStoreBeginMark(ctx: *anyopaque) bool {
        const vs: *core_rt.vec_math.VecStore = @ptrCast(@alignCast(ctx));
        return vs.beginGcMark();
    }

    fn vecStoreMarkVal(ctx: *anyopaque, tag: u16, payload: u64) void {
        const vs: *core_rt.vec_math.VecStore = @ptrCast(@alignCast(ctx));
        vs.markVal(tag, payload);
    }

    fn vecStoreSweep(ctx: *anyopaque) void {
        const vs: *core_rt.vec_math.VecStore = @ptrCast(@alignCast(ctx));
        vs.sweepUnmarkedPinned();
    }

    fn traceEngineVecRoots(ctx: *anyopaque, mark: gc.VecMarkHooks) void {
        const self: *TsfgEngine = @ptrCast(@alignCast(ctx));
        var it = self.cross_tier.globals.blocks.valueIterator();
        while (it.next()) |bp| {
            const blk = bp.*;
            if (!blk.active) continue;
            for (blk.slots.items, 0..) |slot_val, i| {
                if (i < blk.init_flags.items.len and !blk.init_flags.items[i]) continue;
                mark.mark_val_fn(mark.ctx, slot_val.tag, slot_val.payload);
            }
        }
        if (self.aot.has_exc) {
            mark.mark_val_fn(mark.ctx, self.aot.exc_val.tag, self.aot.exc_val.payload);
        }
        for (self.hot.roots.static_typed.items) |sv| {
            mark.mark_val_fn(mark.ctx, sv.tag, sv.payload);
        }
    }

    pub fn refreshFastHeader(self: *TsfgEngine) void {
        self.fast_hdr = .{
            .fuel_ptr = &self.aot.fuel,
            .total_fuel_ptr = &self.rt.total_fuel_consumed,
            .trap_code_ptr = &self.aot.trap_code,
            .has_exc_ptr = &self.aot.has_exc,
            .arena_buf_ptr = &self.rt.arena.buf.ptr,
            .arena_buf_len_ptr = &self.rt.arena.buf.len,
            .arena_slots_ptr = &self.rt.arena.slots.ptr,
            .arena_slot_count_ptr = &self.rt.arena.slot_count,
            .c_shadow_top_ptr = &self.rt.gc.c_aot_shadow_top,
            .major_marking_ptr = &self.rt.gc.major_marking_active,
            .gc_stress_ptr = &self.rt.gc.gc_stress_mode,
            .young_bytes_ptr = &self.rt.gc.young_bytes,
            .young_thr_ptr = &self.rt.gc.young_gc_threshold,
            .young_len_ptr = &self.rt.gc.young.items.len,
            .young_obj_thr_ptr = &self.rt.gc.young_gc_object_threshold,
            .cur_depth_ptr = &self.aot.cur_depth,
            .nursery_base_ptr = &self.rt.gc.nursery.cur_base,
            .nursery_cursor_ptr = &self.rt.gc.nursery.cursor,
            .nursery_cap_ptr = &self.rt.gc.nursery.cap,
            .gc_next_id_ptr = &self.rt.gc.next_id,
            .young_objs_ptr_ptr = &self.rt.gc.young.items.ptr,
            .young_objs_cap_ptr = &self.rt.gc.young.capacity,
            .live_bytes_ptr = &self.rt.gc.stats.live_bytes,
            .young_count_ptr = &self.rt.gc.stats.young_count,
            .max_heap_bytes_ptr = &self.rt.gc.max_heap_bytes,
            .byte_cursors_ptr_ptr = &self.rt.byte_cursors.slots.items.ptr,
            .byte_cursors_len_ptr = &self.rt.byte_cursors.slots.items.len,
            .eff_nursery_limit_ptr = &self.rt.gc.eff_nursery_limit,
            .nursery_synced_cursor_ptr = &self.rt.gc.nursery_synced_cursor,
            .rsv2 = @ptrCast(&self.cross_tier.globals.defaultBlock().slots.items.ptr),
            .rsv3 = @ptrCast(&self.cross_tier.globals.defaultBlock().init_flags.items.ptr),
            .rsv4 = @ptrCast(&self.cross_tier.globals.defaultBlock().slots.items.len),
            .region_cur_ptr = &self.rt.gc.region.cur_ptr,
            .region_end_ptr = &self.rt.gc.region.end_ptr,
            .region_mark_ptr = &self.rt.gc.region.mark_ptr,
        };
        self.rt.gc.flushAotNurseryAccounting();
        self.rt.gc.refreshAotNurseryLimit();
    }

    pub fn createWithHostAllocator(
        host_ha: *HostAllocator,
        max_heap_bytes: usize,
        arena_bytes: usize,
        worker_threads: usize,
        initial_schema_hash: []const u8,
    ) !*TsfgEngine {
        const eng = try create(
            host_ha.allocator(),
            max_heap_bytes,
            arena_bytes,
            worker_threads,
            initial_schema_hash,
        );
        eng.base_host_allocator = host_ha;
        return eng;
    }

    pub fn ensureThreadPool(self: *TsfgEngine) !*ecs.PersistentThreadPool {
        if (self.pool) |p| return p;
        const p = try ecs.PersistentThreadPool.create(self.allocator, self.worker_threads);
        self.pool = p;
        return p;
    }

    pub fn jobBackend(self: *TsfgEngine) !JobBackend {
        if (self.host_job_dispatcher) |d| return .{ .host_dispatcher = d };
        const p = try self.ensureThreadPool();
        return .{ .internal_pool = p };
    }

    pub fn deinitSubsystems(self: *TsfgEngine) void {
        const alloc = self.allocator;
        while (self.compartments.items.len > 0) {
            const comp_ptr = self.compartments.pop().?;
            if (self.compartment_destroy_fn) |destroy_fn| destroy_fn(comp_ptr);
        }
        self.compartments.deinit(alloc);
        self.compartments = .empty;
        self.compartment_destroy_fn = null;
        if (self.aot.hook_attached) {
            self.rt.gc.unregisterVecRootHook(self);
            self.rt.gc.unregisterHandleHook(&self.aot);
            self.aot.hook_attached = false;
        }
        var hfn_it = self.host_native_fns.keyIterator();
        while (hfn_it.next()) |kp| alloc.free(kp.*);
        self.host_native_fns.deinit(alloc);
        self.host_native_fns = .empty;
        var buf_it = self.owned_c_buffers.iterator();
        while (buf_it.next()) |kv| {
            const p: [*]u8 = @ptrFromInt(kv.key_ptr.*);
            alloc.free(p[0..kv.value_ptr.*]);
        }
        self.owned_c_buffers.deinit(alloc);
        self.owned_c_buffers = .empty;
        self.aot.deinit(alloc);
        self.aot = .{};
        self.hot.detachVmInstance();
        while (self.loaded_modules.items.len > 0) {
            const mh = self.loaded_modules.items[self.loaded_modules.items.len - 1];
            loader_abi.unloadModule(self, mh);
        }
        self.loaded_modules.deinit(alloc);
        self.loaded_modules = .empty;
        for (self.retired_bc_modules.items) |pair| {
            pair.inst.destroy();
            pair.mod.deinit();
            alloc.destroy(pair.mod);
        }
        self.retired_bc_modules.deinit(alloc);
        self.retired_bc_modules = .empty;
        self.hot.tpak.deinit(&self.hot);
        self.cross_tier.deinit(&self.rt.gc);
        for (self.vm_instances.items) |inst| inst.destroy();
        self.vm_instances.deinit(alloc);
        self.vm_instances = .empty;
        for (self.vm_modules.items) |m| {
            m.deinit();
            alloc.destroy(m);
        }
        self.vm_modules.deinit(alloc);
        self.vm_modules = .empty;
        if (self.gpu_device) |*dev| {
            dev.deinit();
            self.gpu_device = null;
        }
        self.compute_backend = null;
        if (self.host_job_dispatcher) |d| {
            d.destroy();
            self.host_job_dispatcher = null;
        }
        if (self.pool) |p| {
            p.destroy();
            self.pool = null;
        }
        ecs.spatial_builtins.detachWorld(self.rt.ecs_p4_state, &self.dynamic_world);
        self.rt.ecs_p4_world = null;
        self.dynamic_world.deinit();
        self.world.deinit();
        self.hot.deinit();
        self.rt.destroy();
    }

    pub fn destroy(self: *TsfgEngine) void {
        const base_alloc = self.base_allocator;
        const base_ha = self.base_host_allocator;
        const sub_ha = self.sub_host_allocator;
        self.deinitSubsystems();
        if (sub_ha) |sha| sha.destroySelf();
        base_alloc.destroy(self);
        if (base_ha) |bha| bha.destroySelf();
    }

    pub fn enableProfiling(self: *TsfgEngine, enabled: bool) void {
        self.rt.trace.setEnabled(enabled);
    }

    fn vmEngineDispatchVersionHook(ctx: *anyopaque) u64 {
        const eng: *TsfgEngine = @ptrCast(@alignCast(ctx));
        return eng.cross_tier.generation;
    }

    pub fn attachVmHooks(self: *TsfgEngine, inst: *vm.VmInstance) void {
        inst.hot_dispatch_hook = .{
            .ctx = self,
            .dispatch_fn = &loader_abi.vmEngineHotDispatchHook,
            .version_fn = &vmEngineDispatchVersionHook,
            .register_bc_closure_fn = &loader_abi.vmEngineRegisterBcClosure,
            .is_native_cell_fn = &loader_abi.vmEngineIsNativeCellFn,
            .dispatch_unboxed_fn = &cross_tier_thunks.vmEngineUnboxedDispatchHook,
        };
        inst.host_fn_hook = .{ .ctx = self, .call_fn = &vmEngineHostFnHook };
    }

    pub fn loadBytecodeInstance(self: *TsfgEngine, bytes: []const u8, expected_abi: ?[32]u8) !*vm.VmInstance {
        const mod_ptr = try self.allocator.create(bytecode.VerifiedModule);
        errdefer self.allocator.destroy(mod_ptr);
        mod_ptr.* = try bytecode.verifyAndPredecode(self.allocator, bytes, expected_abi);
        errdefer mod_ptr.deinit();
        try self.vm_modules.append(self.allocator, mod_ptr);

        const inst = try vm.VmInstance.create(self.rt, mod_ptr, &self.rt.capabilities, .{});
        errdefer inst.destroy();
        self.attachVmHooks(inst);
        try self.vm_instances.append(self.allocator, inst);
        return inst;
    }

    /// One-shot leak-free bytecode evaluation: verifies, runs, and destroys temporary
    /// `VerifiedModule` + `VmInstance` immediately before returning!
    pub fn evalOneShotI32(self: *TsfgEngine, bytes: []const u8, fn_idx: u32, arg0: i32, arg1: i32) !struct { status: i32, value: i32 } {
        var mod = bytecode.verifyAndPredecode(self.allocator, bytes, null) catch return .{ .status = -2, .value = 0 };
        defer mod.deinit();
        if (fn_idx >= mod.functions.len) return .{ .status = -3, .value = 0 };
        const inst = vm.VmInstance.create(self.rt, &mod, &self.rt.capabilities, .{}) catch return .{ .status = -4, .value = 0 };
        defer inst.destroy();
        self.attachVmHooks(inst);
        const pc = mod.functions[fn_idx].param_count;
        const args = [_]vm.TypedVal{ vm.TypedVal.fromI32(arg0), vm.TypedVal.fromI32(arg1) };
        const limits = vm.RequestLimits{
            .semantic_fuel = self.aot.fuel,
            .physical_instructions = @max(@as(u64, 10_000_000), self.aot.fuel *| 64),
            .call_depth = if (self.aot.max_depth == 0) 64 else self.aot.max_depth,
        };
        if (self.aot.cur_depth == 0) {
            self.aot.trap_code = TRAP_NONE;
            self.aot.has_exc = false;
            self.aot.exc_val = TsfgVal.undef();
            self.aot.clearLastTrapInfo();
        }
        const out = inst.callFunction(mod.functions[fn_idx].function_id, args[0..@min(pc, 2)], limits, null);
        self.aot.fuel = out.fuel_remaining;
        const st = finishVmOutcome(self, &mod, fn_idx, &out, null);
        return .{ .status = st, .value = if (st == 0) out.value.asI32() else 0 };
    }

    pub fn exportChromeTraceJsonAlloc(self: *TsfgEngine, allocator: std.mem.Allocator) ![]u8 {
        return self.rt.trace.toChromeTraceJsonAlloc(allocator);
    }

    pub fn bindHybridPatchBySemanticHash(
        self: *TsfgEngine,
        vm_mod: *const bytecode.VerifiedModule,
        vm_inst: *vm.VmInstance,
        aot_candidates: []const HybridAotFnCandidate,
        tmeta_hashes: ?[]const @import("../protocols.zig").TmetaFunctionHash,
        cell_base_opt: ?u32,
        code_version: u64,
    ) !HybridBindReport {
        return hot_reload.cross_tier.bindHybridPatchBySemanticHash(
            &self.hot,
            &self.cross_tier,
            vm_mod,
            vm_inst,
            aot_candidates,
            tmeta_hashes,
            cell_base_opt,
            code_version,
        );
    }

    fn hybridLoadLibCb(ctx: *anyopaque, path_z: [*:0]const u8) ?*anyopaque {
        return loader_abi.loadHotLibraryEx(ctx, path_z, 0);
    }

    fn hybridUnloadLibCb(ctx: *anyopaque, mod_handle: *anyopaque) void {
        loader_abi.unloadModule(ctx, mod_handle);
    }

    pub fn loadAndBindHybridCliSession(
        self: *TsfgEngine,
        allocator: std.mem.Allocator,
        io: std.Io,
        inst: *vm.VmInstance,
        opts: hot_reload.cross_tier.HybridCliSessionOpts,
    ) !hot_reload.cross_tier.HybridCliSession {
        return hot_reload.cross_tier.loadAndBindHybridCliSession(
            allocator,
            io,
            &self.hot,
            &self.cross_tier,
            inst,
            opts,
            .{
                .ctx = self,
                .load_lib_fn = &hybridLoadLibCb,
                .unload_lib_fn = &hybridUnloadLibCb,
                .get_lib_info_fn = &loader_abi.getHybridLibBindingInfo,
                .collect_candidates_fn = &loader_abi.collectHybridAotCandidatesFromModule,
                .rebind_cell_map_fn = &loader_abi.rebindHybridLibCellMap,
            },
        );
    }

    pub fn callHybridFunction(
        self: *TsfgEngine,
        allocator: std.mem.Allocator,
        inst: *vm.VmInstance,
        cell_base: u32,
        fn_idx: u32,
        args: []const vm.TypedVal,
        limits: vm.RequestLimits,
        out_str_utf8: ?*std.ArrayList(u8),
    ) vm.ExecutionOutcome {
        if (fn_idx >= inst.mod.functions.len) {
            return .{ .status = .invalid_request, .code = "r05-request-function", .fuel_remaining = limits.semantic_fuel };
        }
        if (args.len != inst.mod.functions[fn_idx].param_count) {
            return .{ .status = .invalid_request, .code = "r05-request-arity", .fuel_remaining = limits.semantic_fuel };
        }
        if (self.cross_tier.lookupPtr(cell_base + fn_idx)) |cell| {
            if (cell.tier == .aot and cell.active) {
                inst.limits = limits;
                inst.fuel = limits.semantic_fuel;
                inst.fuel_consumed = 0;
                inst.phys_ops = 0;
                inst.failed = false;
                inst.exc_active = false;
                inst.exc_val = vm.TypedVal.undef();
                const use_unboxed = cell.unboxed_fn != null and !cell.env_param_shift and
                    (cell.ret_tag != null or cell.vreg_ret_slots == 4);
                const hr = if (use_unboxed)
                    cross_tier_thunks.callAotUnboxedFromTypedArgs(self, inst, cell, args)
                else if (cell.aot_fn_ptr != null)
                    cross_tier_thunks.vmToAotThunk(self, inst, cell.*, null, args)
                else
                    return inst.callFunction(inst.mod.functions[fn_idx].function_id, args, limits, out_str_utf8);
                if (hr.trapped) {
                    return .{
                        .status = .trap,
                        .code = hr.trap_code,
                        .fuel_remaining = inst.fuel,
                        .fuel_consumed = inst.fuel_consumed,
                        .instructions_executed = inst.phys_ops,
                    };
                }
                if (hr.threw) {
                    return .{
                        .status = .managed_exception,
                        .value = hr.exc_val,
                        .code = "r01-e-uncaught",
                        .fuel_remaining = inst.fuel,
                        .fuel_consumed = inst.fuel_consumed,
                        .instructions_executed = inst.phys_ops,
                    };
                }
                if (hr.value.tag == .string) {
                    if (out_str_utf8) |dst_buf| {
                        if (vm.VmInstance.getStringObj(hr.value)) |sobj| {
                            const utf8 = core_rt.stringToLossyUtf8Alloc(allocator, sobj) catch null;
                            if (utf8) |u8s| {
                                defer allocator.free(u8s);
                                dst_buf.appendSlice(allocator, u8s) catch {};
                            }
                        }
                    }
                }
                return .{
                    .status = .ok,
                    .value = hr.value,
                    .fuel_remaining = inst.fuel,
                    .fuel_consumed = inst.fuel_consumed,
                    .instructions_executed = inst.phys_ops,
                };
            }
        }
        return inst.callFunction(inst.mod.functions[fn_idx].function_id, args, limits, out_str_utf8);
    }
};

// ============================================================================
// C-ABI Host & AOT Runtime Exports (`include/tsfg_runtime.h`)
// ============================================================================
const builtin = @import("builtin");

const NativeReleaseAllocator = struct {
    pub fn allocator(self: *NativeReleaseAllocator) std.mem.Allocator {
        _ = self;
        return if (comptime builtin.link_libc)
            std.heap.c_allocator
        else
            std.heap.smp_allocator;
    }
};

pub var c_gpa = if (platform.IS_WASM)
    web_host.WasmCAllocator{}
else if (builtin.optimize != .debug)
    NativeReleaseAllocator{}
else
    std.heap.SafeAllocator.init(std.heap.page_allocator, .{});

pub inline fn unwrapEngine(handle: ?*anyopaque) ?*TsfgEngine {
    const raw = handle orelse return null;
    return @ptrCast(@alignCast(raw));
}

pub inline fn unwrapObj(ptr: ?*anyopaque) ?*gc.GcObject {
    const raw = ptr orelse return null;
    return @ptrCast(@alignCast(raw));
}

pub fn mapTrapNameToCode(code: []const u8, fallback: i32) i32 {
    if (std.mem.eql(u8, code, "r01-t-fuel")) return TRAP_FUEL;
    if (std.mem.eql(u8, code, "r01-t-depth")) return TRAP_DEPTH;
    if (std.mem.eql(u8, code, "r01-t-divide-zero") or std.mem.eql(u8, code, "r01-t-div-zero")) return TRAP_DIVIDE_ZERO;
    if (std.mem.eql(u8, code, "r01-t-bounds")) return TRAP_BOUNDS;
    if (std.mem.eql(u8, code, "r01-t-borrow-conflict")) return TRAP_BORROW_CONFLICT;
    if (std.mem.eql(u8, code, "r01-t-span-expired")) return TRAP_SPAN_EXPIRED;
    if (std.mem.eql(u8, code, "r01-t-span-readonly")) return TRAP_SPAN_READONLY;
    if (std.mem.eql(u8, code, "r01-t-span-escape")) return TRAP_SPAN_ESCAPE;
    if (std.mem.eql(u8, code, "r01-t-undefined-numeric")) return TRAP_UNDEF_NUMERIC;
    if (std.mem.eql(u8, code, "r01-t-tdz")) return TRAP_TDZ;
    if (std.mem.eql(u8, code, "r01-t-narrow")) return TRAP_NARROW;
    if (std.mem.eql(u8, code, "r05-execution-abort-oom") or std.mem.eql(u8, code, "r01-t-oom")) return TRAP_OOM;
    if (std.mem.eql(u8, code, "r01-t-invalid-handle")) return TRAP_INVALID_HANDLE;
    if (std.mem.eql(u8, code, "r01-t-remainder-zero")) return TRAP_REMAINDER_ZERO;
    if (std.mem.eql(u8, code, "r01-t-shift-count")) return TRAP_SHIFT_COUNT;
    if (std.mem.eql(u8, code, "r01-t-invalid-utf8")) return TRAP_INVALID_UTF8;
    if (std.mem.eql(u8, code, "r01-t-capability-denied") or
        std.mem.eql(u8, code, "r05-verify-cap-denied") or
        std.mem.eql(u8, code, "r05-capability-denied")) return TRAP_CAPABILITY_DENIED;
    return if (fallback != 0) fallback else TRAP_INVALID_HANDLE;
}

pub fn trapCodeToName(code: i32) []const u8 {
    if (code < TRAP_FUEL or code > TRAP_CAPABILITY_DENIED) return "r01-t-invalid-handle";
    return std.mem.span(trapCodeNameC(code));
}

pub fn trapCodeNameC(code: i32) [*:0]const u8 {
    return switch (code) {
        TRAP_NONE => "none",
        TRAP_FUEL => "r01-t-fuel",
        TRAP_DEPTH => "r01-t-depth",
        TRAP_DIVIDE_ZERO => "r01-t-divide-zero",
        TRAP_BOUNDS => "r01-t-bounds",
        TRAP_BORROW_CONFLICT => "r01-t-borrow-conflict",
        TRAP_SPAN_EXPIRED => "r01-t-span-expired",
        TRAP_SPAN_READONLY => "r01-t-span-readonly",
        TRAP_SPAN_ESCAPE => "r01-t-span-escape",
        TRAP_UNDEF_NUMERIC => "r01-t-undefined-numeric",
        TRAP_TDZ => "r01-t-tdz",
        TRAP_NARROW => "r01-t-narrow",
        TRAP_OOM => "r05-execution-abort-oom",
        TRAP_INVALID_HANDLE => "r01-t-invalid-handle",
        TRAP_REMAINDER_ZERO => "r01-t-remainder-zero",
        TRAP_SHIFT_COUNT => "r01-t-shift-count",
        TRAP_INVALID_UTF8 => "r01-t-invalid-utf8",
        TRAP_CAPABILITY_DENIED => "r01-t-capability-denied",
        else => "unknown-trap",
    };
}

pub fn setUserData(handle: ?*anyopaque, user_data: ?*anyopaque) void {
    const eng = unwrapEngine(handle) orelse return;
    eng.user_data = user_data;
}

pub fn getUserData(handle: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    return eng.user_data;
}

pub fn setCallBudget(handle: ?*anyopaque, fuel: u64, max_depth: u32) void {
    const eng = unwrapEngine(handle) orelse return;
    const eff_fuel = if (fuel == 0) @as(u64, 100_000) else fuel;
    const eff_depth = if (max_depth == 0) @as(u32, 64) else max_depth;
    eng.aot.default_fuel = eff_fuel;
    eng.aot.default_max_depth = eff_depth;
    if (eng.aot.call_depth == 0 and eng.aot.cur_depth == 0 and activeVmDepth(eng, null) == 0 and !eng.aot.explicit_call_budget_armed) {
        eng.aot.fuel = eff_fuel;
        eng.aot.max_depth = eff_depth;
    }
}

pub fn setLogCallback(handle: ?*anyopaque, callback: ?TsfgLogCallback, user_data: ?*anyopaque) void {
    const eng = unwrapEngine(handle) orelse return;
    eng.rt.log_callback = callback;
    eng.rt.log_user_data = user_data;
    eng.rt.log_engine_handle = eng;
}

pub fn recordAotFrame(handle: ?*anyopaque, file_raw: ?[*:0]const u8, line: u32, column: u32, fn_name_raw: ?[*:0]const u8) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code == TRAP_NONE) return;
    const file_slice: []const u8 = if (file_raw) |p| std.mem.span(p) else "";
    const fn_slice: []const u8 = if (fn_name_raw) |p| std.mem.span(p) else "";
    if (eng.aot.last_trap_frame_count == 0) {
        eng.aot.recordTrapInfoWithFile(eng.aot.trap_code, 0, line, column, file_slice, fn_slice);
    }
    eng.aot.appendTrapFrame(fn_slice, file_slice, line, column, 0);
}

pub fn recordVmTrapOutcome(aot_state: *AotExecState, default_mod: *const bytecode.VerifiedModule, entry_fn_idx: u32, out: *const vm.ExecutionOutcome, trap_code: i32) void {
    const had_inner_frames = aot_state.last_trap_frame_count > 0;
    if (!had_inner_frames) {
        const top_mod: *const bytecode.VerifiedModule = if (out.trap_frame_count > 0 and out.trap_frames[0].mod != null)
            out.trap_frames[0].mod.?
        else
            default_mod;
        const top_fn_idx = if (out.fail_fn_idx < top_mod.functions.len) out.fail_fn_idx else entry_fn_idx;
        const top_fn_name: []const u8 = if (top_fn_idx < top_mod.functions.len and top_mod.functions[top_fn_idx].name.len > 0)
            top_mod.functions[top_fn_idx].name
        else if (entry_fn_idx < default_mod.functions.len)
            default_mod.functions[entry_fn_idx].name
        else
            "";
        if (top_mod.lookupDebugLoc(top_fn_idx, out.fail_pc)) |loc| {
            aot_state.recordTrapInfoWithFile(trap_code, out.fail_pc, loc.line, loc.column, loc.file, top_fn_name);
        } else {
            aot_state.recordTrapInfoWithFile(trap_code, out.fail_pc, 0, 0, "", top_fn_name);
        }
    }
    for (0..out.trap_frame_count) |fi| {
        const tf = out.trap_frames[fi];
        const fmod = tf.mod orelse default_mod;
        const fname: []const u8 = if (tf.fn_idx < fmod.functions.len) fmod.functions[tf.fn_idx].name else "";
        if (fmod.lookupDebugLoc(tf.fn_idx, tf.pc)) |loc| {
            aot_state.appendTrapFrame(fname, loc.file, loc.line, loc.column, tf.pc);
        } else {
            aot_state.appendTrapFrame(fname, "", 0, 0, tf.pc);
        }
    }
}

pub fn finishVmOutcome(eng: *TsfgEngine, vm_mod: *const bytecode.VerifiedModule, fn_idx: u32, out: *const vm.ExecutionOutcome, out_val: ?*TsfgVal) i32 {
    switch (out.status) {
        .ok => {
            if (out_val) |dst| dst.* = out.value.toTsfgVal();
            return 0;
        },
        .managed_exception => {
            eng.aot.has_exc = true;
            eng.aot.exc_val = out.value.toTsfgVal();
            return @intFromEnum(vm.OutcomeStatus.managed_exception);
        },
        .trap, .execution_abort => {
            const tc = mapTrapNameToCode(out.code, TRAP_INVALID_HANDLE);
            recordVmTrapOutcome(&eng.aot, vm_mod, fn_idx, out, tc);
            eng.aot.setTrap(tc);
            return @intFromEnum(out.status);
        },
        .invalid_request => return @intFromEnum(out.status),
    }
}

pub fn getLastTrapInfoSized(handle: ?*anyopaque, out_info: ?*TsfgTrapInfo, out_size: usize) bool {
    const dst = out_info orelse return false;
    if (out_size == 0) return false;
    var tmp: TsfgTrapInfo = .{};
    const ok = getLastTrapInfo(handle, &tmp);
    const copy_n = @min(out_size, @sizeOf(TsfgTrapInfo));
    const dst_bytes: [*]u8 = @ptrCast(dst);
    const src_bytes: [*]const u8 = @ptrCast(&tmp);
    @memcpy(dst_bytes[0..copy_n], src_bytes[0..copy_n]);
    return ok;
}

pub fn clearTrapIfIdle(handle: ?*anyopaque) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.cur_depth != 0) return;
    for (eng.vm_instances.items) |inst| {
        if (inst.depth != 0) return;
    }
    if (eng.hot.attached_vm) |vm_inst| {
        if (vm_inst.depth != 0) return;
    }
    if (eng.hot.tpak.activeVmDepth() != 0) return;
    eng.aot.trap_code = TRAP_NONE;
    eng.aot.has_exc = false;
    eng.aot.exc_val = TsfgVal.undef();
}

pub fn getLastTrapInfo(handle: ?*anyopaque, out_info: ?*TsfgTrapInfo) bool {
    const dst = out_info orelse return false;
    dst.* = .{};
    const eng = unwrapEngine(handle) orelse return false;
    if (!eng.aot.has_last_trap or eng.aot.last_trap_code == TRAP_NONE) return false;
    dst.trap_code = eng.aot.last_trap_code;
    dst.pc = eng.aot.last_trap_pc;
    dst.line = eng.aot.last_trap_line;
    dst.column = eng.aot.last_trap_column;
    dst.trap_name = trapCodeNameC(eng.aot.last_trap_code);
    dst.function_name = @ptrCast(&eng.aot.last_trap_fn_buf[0]);
    @memcpy(&dst.message, &eng.aot.last_trap_msg_buf);
    dst.file = @ptrCast(&eng.aot.last_trap_file_buf[0]);
    const fc = @min(eng.aot.last_trap_frame_count, @as(u32, @intCast(TSFG_MAX_TRAP_FRAMES)));
    dst.frame_count = fc;
    for (0..fc) |i| {
        dst.frames[i] = .{
            .function_name = @ptrCast(&eng.aot.last_trap_frames[i].fn_buf[0]),
            .file = @ptrCast(&eng.aot.last_trap_frames[i].file_buf[0]),
            .line = eng.aot.last_trap_frames[i].line,
            .column = eng.aot.last_trap_frames[i].column,
            .pc = eng.aot.last_trap_frames[i].pc,
            .reserved = 0,
        };
    }
    return true;
}

pub const visitTsfgValSlice = cross_tier_thunks.visitTsfgValSlice;
pub const LocalRootSliceHook = cross_tier_thunks.LocalRootSliceHook;
pub const RootedArgs = cross_tier_thunks.RootedArgs;

pub fn invokeEngineNativeFn(
    eng: *TsfgEngine,
    vm_inst: *vm.VmInstance,
    native_fn: TsfgHotNativeFn,
    env_obj: ?*gc.GcObject,
    args: []const vm.TypedVal,
) vm.HotDispatchResult {
    return cross_tier_thunks.invokeNativeFnFromVm(eng, vm_inst, native_fn, env_obj, args, false);
}

fn vmEngineHostFnHook(ctx: *anyopaque, vm_inst: *vm.VmInstance, name_u16: []const u16, args: []const vm.TypedVal) vm.HotDispatchResult {
    const eng: *TsfgEngine = @ptrCast(@alignCast(ctx));
    var stack_buf: [256]u8 = undefined;
    var heap_buf: ?[]u8 = null;
    defer if (heap_buf) |hb| eng.allocator.free(hb);

    const name_utf8: []const u8 = blk: {
        var all_ascii = name_u16.len <= stack_buf.len;
        if (all_ascii) {
            for (name_u16, 0..) |cu, i| {
                if (cu >= 0x80) {
                    all_ascii = false;
                    break;
                }
                stack_buf[i] = @intCast(cu);
            }
            if (all_ascii) break :blk stack_buf[0..name_u16.len];
        }
        const owned = std.unicode.utf16LeToUtf8Alloc(eng.allocator, name_u16) catch {
            return .{ .handled = true, .trapped = true, .trap_code = "r01-t-invalid-handle" };
        };
        heap_buf = owned;
        break :blk owned;
    };

    switch (ecs.spatial_builtins.tryCallBuiltinU16(eng.rt, name_u16, blk_args: {
        var abuf: [16]core_rt.TsfgVal = undefined;
        const n = @min(args.len, abuf.len);
        for (0..n) |i| {
            abuf[i] = .{
                .tag = @intFromEnum(args[i].tag),
                .payload = if (args[i].tag.isManagedRef()) @intFromPtr(args[i].obj_ptr) else args[i].payload,
            };
        }
        break :blk_args abuf[0..n];
    })) {
        .not_matched => {},
        .ok => |v| return .{ .handled = true, .value = vm.TypedVal{
            .tag = @enumFromInt(v.tag),
            .payload = v.payload,
            .obj_ptr = v.asGcPtr(),
        } },
        .err => |code| return .{ .handled = true, .trapped = true, .trap_code = if (code == 12) "r01-t-oom" else "r01-t-invalid-handle" },
    }
    const fn_ptr = eng.host_native_fns.get(name_utf8) orelse {
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-invalid-handle" };
    };
    const prev_static_gblk = eng.aot.active_static_global_block_idx;
    const prev_static_cbase = eng.aot.active_static_cell_base;
    const prev_static_fcount = eng.aot.active_static_fn_count;
    const prev_static_mid = eng.aot.active_static_mod_id;
    eng.aot.active_static_global_block_idx = 0;
    eng.aot.active_static_cell_base = 0;
    eng.aot.active_static_fn_count = 0;
    eng.aot.active_static_mod_id = 0;
    defer {
        eng.aot.active_static_global_block_idx = prev_static_gblk;
        eng.aot.active_static_cell_base = prev_static_cbase;
        eng.aot.active_static_fn_count = prev_static_fcount;
        eng.aot.active_static_mod_id = prev_static_mid;
    }
    return invokeEngineNativeFn(eng, vm_inst, fn_ptr, null, args);
}

pub fn registerHostFn(handle: ?*anyopaque, name_raw: ?[*:0]const u8, fn_ptr: ?TsfgHotNativeFn) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const raw_name = name_raw orelse return -1;
    const name = std.mem.span(raw_name);
    if (name.len == 0) return -1;
    const fp = fn_ptr orelse {
        if (eng.host_native_fns.fetchRemove(name)) |kv| {
            eng.allocator.free(kv.key);
        }
        return 0;
    };
    if (eng.host_native_fns.getPtr(name)) |val_ptr| {
        val_ptr.* = fp;
        return 0;
    }
    const owned = eng.allocator.dupe(u8, name) catch return -2;
    eng.host_native_fns.put(eng.allocator, owned, fp) catch {
        eng.allocator.free(owned);
        return -2;
    };
    return 0;
}

pub fn callHostFn(handle: ?*anyopaque, name_ptr: ?[*]const u8, name_len: usize, args_ptr: ?[*]const TsfgVal, argc: u32, out_val: ?*TsfgVal) i32 {
    const eng = unwrapEngine(handle) orelse return TRAP_INVALID_HANDLE;
    if (eng.aot.trap_code != TRAP_NONE) return eng.aot.trap_code;
    if (out_val) |dst| dst.* = TsfgVal.undef();
    const np = name_ptr orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TRAP_INVALID_HANDLE;
    };
    if (name_len == 0) {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TRAP_INVALID_HANDLE;
    }
    const name_slice = np[0..name_len];
    if (name_slice.len >= ecs.spatial_builtins.BuiltinPrefix.len and
        std.mem.startsWith(u8, name_slice, ecs.spatial_builtins.BuiltinPrefix))
    {
        const arg_slice: []const TsfgVal = if (args_ptr != null and argc > 0) args_ptr.?[0..argc] else &.{};
        switch (ecs.spatial_builtins.tryCallBuiltin(eng.rt, name_slice, arg_slice)) {
            .not_matched => {},
            .ok => |v| {
                if (out_val) |dst| dst.* = v;
                return 0;
            },
            .err => |code| {
                eng.aot.setTrap(code);
                return code;
            },
        }
    }
    const fn_ptr = eng.host_native_fns.get(name_slice) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TRAP_INVALID_HANDLE;
    };
    if (eng.aot.cur_depth >= eng.aot.max_depth) {
        eng.aot.setTrap(TRAP_DEPTH);
        return TRAP_DEPTH;
    }
    eng.rt.gc.flushAotNurseryAccounting();
    eng.rt.gc.refreshAotNurseryLimit();
    defer {
        eng.rt.gc.flushAotNurseryAccounting();
        eng.rt.gc.refreshAotNurseryLimit();
    }
    eng.aot.cur_depth += 1;
    defer eng.aot.cur_depth -= 1;

    const prev_static_gblk = eng.aot.active_static_global_block_idx;
    const prev_static_cbase = eng.aot.active_static_cell_base;
    const prev_static_fcount = eng.aot.active_static_fn_count;
    const prev_static_mid = eng.aot.active_static_mod_id;
    eng.aot.active_static_global_block_idx = 0;
    eng.aot.active_static_cell_base = 0;
    eng.aot.active_static_fn_count = 0;
    eng.aot.active_static_mod_id = 0;
    defer {
        eng.aot.active_static_global_block_idx = prev_static_gblk;
        eng.aot.active_static_cell_base = prev_static_cbase;
        eng.aot.active_static_fn_count = prev_static_fcount;
        eng.aot.active_static_mod_id = prev_static_mid;
    }

    var any_managed = false;
    if (argc > 0) {
        if (args_ptr) |ap| {
            for (0..argc) |i| {
                if (ap[i].isManaged()) {
                    any_managed = true;
                    break;
                }
            }
        }
    }
    const status = if (!any_managed)
        fn_ptr(handle, null, args_ptr, argc, out_val)
    else
        callHostFnManagedSlow(eng, handle, fn_ptr, args_ptr, argc, out_val);
    if (eng.aot.trap_code != TRAP_NONE) return eng.aot.trap_code;
    if (eng.aot.has_exc) return 1;
    if (status != 0) {
        eng.aot.setTrap(status);
        return status;
    }
    return 0;
}

noinline fn callHostFnManagedSlow(
    eng: *TsfgEngine,
    handle: ?*anyopaque,
    fn_ptr: TsfgHotNativeFn,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) i32 {
    var rooted = RootedArgs{};
    defer rooted.deinit(eng);
    if (!rooted.prepareRaw(eng, args_ptr, argc)) {
        eng.aot.setTrap(TRAP_OOM);
        return TRAP_OOM;
    }
    return fn_ptr(handle, null, rooted.ptr, argc, out_val);
}

pub fn activeVmDepth(eng: *TsfgEngine, current_vm: ?*vm.VmInstance) u32 {
    var total: u32 = 0;
    if (current_vm) |inst| total +|= inst.depth;
    if (eng.hot.attached_vm) |attached| {
        if (current_vm == null or attached != current_vm.?) total +|= attached.depth;
    }
    for (eng.vm_instances.items) |inst| {
        if ((current_vm != null and inst == current_vm.?) or
            (eng.hot.attached_vm != null and inst == eng.hot.attached_vm.?))
        {
            continue;
        }
        total +|= inst.depth;
    }
    total +|= eng.hot.tpak.activeVmDepth();
    return total;
}

// ============================================================================
// Re-exported Module Loader, Hot-Call, Stats & Scratch Arena C-ABI Entrypoints
// ============================================================================
pub const loadModuleEx = loader_abi.loadModuleEx;
pub const loadHotLibraryEx = loader_abi.loadHotLibraryEx;
pub const loadHotLibrary = loader_abi.loadHotLibrary;
pub const loadStaticHotModuleEx = loader_abi.loadStaticHotModuleEx;
pub const unloadModule = loader_abi.unloadModule;
pub const moduleRunInit = loader_abi.moduleRunInit;
pub const moduleEvalI32 = loader_abi.moduleEvalI32;
pub const moduleFindExport = loader_abi.moduleFindExport;
pub const moduleCall = loader_abi.moduleCall;
pub const moduleCallIdx = loader_abi.moduleCallIdx;
pub const registerHotNative = loader_abi.registerHotNative;
pub const registerDynamicHotFn = loader_abi.registerDynamicHotFn;
pub const callHotLocal = loader_abi.callHotLocal;
pub const callHot = loader_abi.callHot;

pub const getStats = c_vb.getStats;
pub const exportProfileJson = c_vb.exportProfileJson;
pub const freeBuffer = c_vb.freeBuffer;
pub const arenaMark = c_vb.arenaMark;
pub const arenaRewind = c_vb.arenaRewind;
pub const arenaReset = c_vb.arenaReset;
pub const arenaUsedBytes = c_vb.arenaUsedBytes;
pub const arenaPeakBytes = c_vb.arenaPeakBytes;
pub const arenaAllocSpan = c_vb.arenaAllocSpan;
pub const arenaSpanGet = c_vb.arenaSpanGet;
pub const arenaSpanSet = c_vb.arenaSpanSet;

pub export fn tsfg_engine_set_profiler_hooks(
    handle: ?*anyopaque,
    hooks: ?*const @import("../tsfg-profiler.zig").TsfgProfilerHooks,
) callconv(.c) i32 {
    const profiler = @import("../tsfg-profiler.zig");
    const eng = unwrapEngine(handle) orelse return -1;
    if (hooks) |h| {
        if (h.struct_size != @sizeOf(profiler.TsfgProfilerHooks)) return -2;
        eng.rt.trace.setHooks(h);
    } else {
        eng.rt.trace.setHooks(null);
    }
    return 0;
}

pub export fn tsfg_profiler_record_zone(
    handle: ?*anyopaque,
    category_z: ?[*:0]const u8,
    name_z: ?[*:0]const u8,
    duration_ns: u64,
    extra_u64: u64,
) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    if (!eng.rt.trace.isActive()) return;
    const cat = category_z orelse "custom";
    const name_ptr = name_z orelse return;
    const name = std.mem.span(name_ptr);
    eng.rt.trace.recordZoneDurationNs(cat, name, duration_ns, extra_u64);
}

pub export fn tsfg_profiler_record_counter(
    handle: ?*anyopaque,
    name_z: ?[*:0]const u8,
    value_i64: i64,
) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    if (!eng.rt.trace.isActive()) return;
    const name_ptr = name_z orelse return;
    eng.rt.trace.recordCounter(std.mem.span(name_ptr), value_i64);
}

pub export fn tsfg_profiler_frame_mark(
    handle: ?*anyopaque,
    frame_idx: u32,
    frame_ns: u64,
) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    if (!eng.rt.trace.isActive()) return;
    eng.rt.trace.recordFrameMark(frame_idx, frame_ns);
}

pub export fn tsfg_profiler_emit_compartment_counters(handle: ?*anyopaque) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    if (!eng.rt.trace.isActive()) return;
    const Compartment = @import("compartment.zig").Compartment;
    var total_fuel_rem: i64 = 0;
    var total_fuel_used: i64 = 0;
    var total_heap_bytes: i64 = 0;
    for (eng.compartments.items) |raw_ptr| {
        const comp: *Compartment = @ptrCast(@alignCast(raw_ptr));
        total_fuel_rem +|= @intCast(@min(comp.fuel_remaining, @as(u64, std.math.maxInt(i64))));
        total_fuel_used +|= @intCast(@min(comp.total_fuel_used, @as(u64, std.math.maxInt(i64))));
        if (comp.rt) |crt| {
            total_heap_bytes +|= @intCast(@min(@as(u64, crt.gc.stats.live_bytes), @as(u64, std.math.maxInt(i64))));
        }
    }
    eng.rt.trace.recordCounter("compartment.count", @intCast(eng.compartments.items.len));
    eng.rt.trace.recordCounter("compartment.fuel_remaining", total_fuel_rem);
    eng.rt.trace.recordCounter("compartment.fuel_used", total_fuel_used);
    eng.rt.trace.recordCounter("compartment.heap_live_bytes", total_heap_bytes);
}

comptime {
    _ = loader_abi;
    _ = c_vb;
    _ = host_delegation_abi;
    _ = hot_reload_abi;
}
