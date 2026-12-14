// SPDX-License-Identifier: MIT

const std = @import("std");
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

pub const ABI_VERSION: u32 = 1;
pub const DEFAULT_INITIAL_SCHEMA = "sha256:0000000000000000000000000000000000000000000000000000000000000000";
pub const TsfgVal = core_rt.TsfgVal;
pub const TsfgAotShadowFrame = gc.CAotShadowFrame;
pub const TsfgStringView = core_rt.StringView;
pub const TsfgArenaMark = core_rt.ArenaMark;
pub const TsfgScratchSpan = core_rt.ScratchSpan;

pub const TsfgHotNativeFn = core_rt.TsfgHotNativeFn;
pub const TsfgHotExportEntry = core_rt.TsfgHotExportEntry;
pub const TsfgHotModuleDesc = core_rt.TsfgHotModuleDesc;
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

pub const StoredTrapFrame = struct {
    fn_buf: [128]u8 = [_]u8{0} ** 128,
    file_buf: [256]u8 = [_]u8{0} ** 256,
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
    trap_code: i32 = TRAP_NONE,
    has_exc: bool = false,
    exc_val: TsfgVal = TsfgVal.undef(),
    has_last_trap: bool = false,
    last_trap_code: i32 = TRAP_NONE,
    last_trap_pc: u32 = 0,
    last_trap_line: u32 = 0,
    last_trap_column: u32 = 0,
    last_trap_fn_buf: [128]u8 = [_]u8{0} ** 128,
    last_trap_file_buf: [256]u8 = [_]u8{0} ** 256,
    last_trap_msg_buf: [256]u8 = [_]u8{0} ** 256,
    last_trap_frame_count: u32 = 0,
    last_trap_frames: [TSFG_MAX_TRAP_FRAMES]StoredTrapFrame = [_]StoredTrapFrame{.{}} ** TSFG_MAX_TRAP_FRAMES,
    active_fn_buf: [128]u8 = [_]u8{0} ** 128,
    active_fn_len: usize = 0,
    globals: std.ArrayListUnmanaged(TsfgVal) = .empty,
    global_init: std.ArrayListUnmanaged(bool) = .empty,
    hot_native_cells: std.AutoHashMapUnmanaged(u32, TsfgHotNativeFn) = .empty,
    next_dynamic_hot_id: u32 = 0x1000_0000,
    hook_attached: bool = false,

    pub fn deinit(self: *AotExecState, allocator: std.mem.Allocator) void {
        self.globals.deinit(allocator);
        self.global_init.deinit(allocator);
        self.hot_native_cells.deinit(allocator);
    }

    pub fn clearLastTrapInfo(self: *AotExecState) void {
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

    pub fn setTrap(self: *AotExecState, code: i32) void {
        if (self.trap_code == TRAP_NONE and code != TRAP_NONE) {
            self.trap_code = code;
            if (!self.has_last_trap) {
                self.recordTrapInfo(code, 0, 0, 0, self.active_fn_buf[0..self.active_fn_len]);
            }
        }
    }

    pub fn visitRoots(ctx: *anyopaque, updater: *const fn (*gc.GenGc, *?*gc.GcObject) gc.GcError!void, gc_inst: *gc.GenGc) gc.GcError!void {
        const self: *AotExecState = @ptrCast(@alignCast(ctx));
        try visitTsfgValSlice(self.globals.items, updater, gc_inst);
        if (self.has_exc) {
            try visitTsfgValSlice(@as(*[1]TsfgVal, &self.exc_val), updater, gc_inst);
        }
    }
};

pub const TsfgModuleKind = loader_abi.TsfgModuleKind;
pub const AotExportCacheEntry = loader_abi.AotExportCacheEntry;
pub const TsfgModule = loader_abi.TsfgModule;

/// Unified in-process tsfg Engine owning GC/Runtime, Hot-Reload FunctionCells,
/// AOT Execution Context, Dynamic ECS World, Work-Stealing JobSystem, optional Vulkan GPU Device,
/// and QPC Profiler.
pub const TsfgEngine = struct {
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
    aot: AotExecState = .{},
    world: ecs.EcsWorld,
    dynamic_world: ecs.DynamicEcsWorld,
    jobs: ecs.WorkStealingJobSystem,
    pool: ?*ecs.PersistentThreadPool = null,
    host_job_dispatcher: ?*HostJobDispatcher = null,
    worker_threads: usize = 4,
    gpu_device: ?gpu.VulkanGpuDevice = null,
    vm_modules: std.ArrayListUnmanaged(*bytecode.VerifiedModule) = .empty,
    vm_instances: std.ArrayListUnmanaged(*vm.VmInstance) = .empty,
    host_native_fns: std.StringHashMapUnmanaged(TsfgHotNativeFn) = .empty,
    owned_c_buffers: std.AutoHashMapUnmanaged(usize, usize) = .empty,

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

        eng.* = .{
            .allocator = allocator,
            .base_allocator = allocator,
            .max_heap_bytes = max_heap_bytes,
            .arena_bytes = arena_bytes,
            .rt = rt,
            .hot = hot,
            .aot = .{},
            .world = ecs.EcsWorld.init(allocator),
            .dynamic_world = ecs.DynamicEcsWorld.init(allocator),
            .jobs = ecs.WorkStealingJobSystem.init(allocator, worker_threads, false),
            .pool = null,
            .host_job_dispatcher = null,
            .worker_threads = if (worker_threads == 0) 1 else worker_threads,
            .gpu_device = null,
        };
        eng.rt.log_engine_handle = eng;
        eng.hot.setEngineHandle(eng);
        eng.hot.setHostApi(&rt_facade.HOST_API_TABLE);
        eng.hot.setAotCurDepthPtr(&eng.aot.cur_depth);
        try eng.rt.gc.registerHandleHook(.{ .ctx = &eng.aot, .visit_fn = &AotExecState.visitRoots });
        eng.aot.hook_attached = true;
        return eng;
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
        if (self.aot.hook_attached) {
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
        if (self.host_job_dispatcher) |d| {
            d.destroy();
            self.host_job_dispatcher = null;
        }
        if (self.pool) |p| {
            p.destroy();
            self.pool = null;
        }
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

    pub fn attachVmHooks(self: *TsfgEngine, inst: *vm.VmInstance) void {
        inst.hot_dispatch_hook = .{
            .ctx = self,
            .dispatch_fn = &loader_abi.vmEngineHotDispatchHook,
            .register_bc_closure_fn = &loader_abi.vmEngineRegisterBcClosure,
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
};

// ============================================================================
// C-ABI Host & AOT Runtime Exports (`include/tsfg_runtime.h`)
// ============================================================================
pub var c_gpa = std.heap.DebugAllocator(.{}){};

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
    return if (fallback != 0) fallback else TRAP_INVALID_HANDLE;
}

pub fn trapCodeToName(code: i32) []const u8 {
    if (code < TRAP_FUEL or code > TRAP_INVALID_UTF8) return "r01-t-invalid-handle";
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

fn visitTsfgValSlice(slice: []TsfgVal, updater: *const fn (*gc.GenGc, *?*gc.GcObject) gc.GcError!void, gc_inst: *gc.GenGc) gc.GcError!void {
    for (slice) |*av| {
        if (av.isManaged()) {
            var ptr = av.asGcPtr();
            if (ptr != null) {
                try updater(gc_inst, &ptr);
                av.* = av.withGcPtr(ptr);
            }
        }
    }
}

const LocalRootSliceHook = struct {
    env_ptr: ?*?*gc.GcObject = null,
    slice: []TsfgVal = &.{},

    fn visit(ctx: *anyopaque, updater: *const fn (*gc.GenGc, *?*gc.GcObject) gc.GcError!void, gc_inst: *gc.GenGc) gc.GcError!void {
        const h: *@This() = @ptrCast(@alignCast(ctx));
        if (h.env_ptr) |ep| {
            if (ep.* != null) try updater(gc_inst, ep);
        }
        try visitTsfgValSlice(h.slice, updater, gc_inst);
    }
};

pub const RootedArgs = struct {
    stack_buf: [64]TsfgVal = undefined,
    heap_buf: ?[]TsfgVal = null,
    env_slot: ?*gc.GcObject = null,
    hook: LocalRootSliceHook = .{},
    hooked: bool = false,
    ptr: ?[*]const TsfgVal = null,

    fn allocBuf(self: *RootedArgs, eng: *TsfgEngine, n: usize) ?[]TsfgVal {
        if (n <= self.stack_buf.len) return self.stack_buf[0..n];
        const ha = eng.allocator.alloc(TsfgVal, n) catch return null;
        self.heap_buf = ha;
        return ha;
    }

    fn attach(self: *RootedArgs, eng: *TsfgEngine, slice: []TsfgVal) void {
        self.hook = .{ .env_ptr = if (self.env_slot != null) &self.env_slot else null, .slice = slice };
        self.hooked = blk: {
            eng.rt.gc.registerHandleHook(.{ .ctx = &self.hook, .visit_fn = &LocalRootSliceHook.visit }) catch break :blk false;
            break :blk true;
        };
    }

    pub fn prepareRaw(self: *RootedArgs, eng: *TsfgEngine, args_ptr: ?[*]const TsfgVal, argc: u32) bool {
        const n: usize = @intCast(argc);
        self.ptr = args_ptr;
        var has_managed = false;
        if (n > 0 and args_ptr != null) {
            for (0..n) |i| {
                if (args_ptr.?[i].isManaged()) {
                    has_managed = true;
                    break;
                }
            }
        }
        if (!has_managed) return true;
        const slice = self.allocBuf(eng, n) orelse return false;
        for (0..n) |i| slice[i] = args_ptr.?[i];
        self.attach(eng, slice);
        self.ptr = slice.ptr;
        return true;
    }

    pub fn prepareTyped(self: *RootedArgs, eng: *TsfgEngine, env_obj: ?*gc.GcObject, args: []const vm.TypedVal) bool {
        const slice = self.allocBuf(eng, args.len) orelse return false;
        var has_managed = (env_obj != null);
        for (args, 0..) |a, i| {
            slice[i] = a.toTsfgVal();
            if (slice[i].isManaged()) has_managed = true;
        }
        self.env_slot = env_obj;
        if (has_managed) self.attach(eng, slice);
        self.ptr = if (slice.len > 0) slice.ptr else null;
        return true;
    }

    pub fn deinit(self: *RootedArgs, eng: *TsfgEngine) void {
        if (self.hooked) eng.rt.gc.unregisterHandleHook(&self.hook);
        if (self.heap_buf) |ha| eng.allocator.free(ha);
    }
};

pub fn invokeEngineNativeFn(eng: *TsfgEngine, vm_inst: *vm.VmInstance, native_fn: TsfgHotNativeFn, env_obj: ?*gc.GcObject, args: []const vm.TypedVal) vm.HotDispatchResult {
    if (vm_inst.depth >= vm_inst.limits.call_depth) {
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-depth" };
    }
    const rem_depth = vm_inst.limits.call_depth -| vm_inst.depth;
    if (rem_depth == 0 or eng.aot.cur_depth >= eng.aot.max_depth) {
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-depth" };
    }

    var rooted = RootedArgs{};
    defer rooted.deinit(eng);
    if (!rooted.prepareTyped(eng, env_obj, args)) {
        return .{ .handled = true, .trapped = true, .trap_code = "r05-execution-abort-oom" };
    }

    const prev_max_depth = eng.aot.max_depth;
    const prev_trap = eng.aot.trap_code;
    const prev_has_exc = eng.aot.has_exc;
    const prev_exc_val = eng.aot.exc_val;
    const was_outer = (eng.aot.cur_depth == 0);

    eng.aot.fuel = vm_inst.fuel;
    eng.aot.max_depth = @min(prev_max_depth, eng.aot.cur_depth +| rem_depth);
    eng.aot.trap_code = TRAP_NONE;
    eng.aot.has_exc = false;
    eng.aot.exc_val = TsfgVal.undef();
    eng.aot.cur_depth += 1;
    defer {
        eng.aot.cur_depth -= 1;
        eng.aot.max_depth = prev_max_depth;
    }

    var out_val = TsfgVal.undef();
    const raw_env: ?*anyopaque = if (rooted.env_slot) |ep| ep else null;
    const rc = native_fn(eng, raw_env, rooted.ptr, @intCast(args.len), &out_val);
    vm_inst.fuel = eng.aot.fuel;

    const tr = eng.aot.trap_code;
    if (tr != TRAP_NONE) {
        if (was_outer) {
            eng.aot.trap_code = TRAP_NONE;
            eng.aot.has_exc = false;
            eng.aot.exc_val = TsfgVal.undef();
        }
        return .{ .handled = true, .trapped = true, .trap_code = trapCodeToName(tr) };
    }
    if (eng.aot.has_exc) {
        const exc = eng.aot.exc_val;
        eng.aot.has_exc = false;
        eng.aot.exc_val = TsfgVal.undef();
        if (!was_outer) eng.aot.trap_code = prev_trap;
        return .{ .handled = true, .threw = true, .exc_val = vm.TypedVal.fromTsfgVal(exc) };
    }
    if (!was_outer) {
        eng.aot.trap_code = prev_trap;
        eng.aot.has_exc = prev_has_exc;
        eng.aot.exc_val = prev_exc_val;
    }
    if (rc != 0) {
        return .{ .handled = true, .trapped = true, .trap_code = trapCodeToName(rc) };
    }
    return .{ .handled = true, .value = vm.TypedVal.fromTsfgVal(out_val) };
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

    const fn_ptr = eng.host_native_fns.get(name_utf8) orelse {
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-invalid-handle" };
    };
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
    const fn_ptr = eng.host_native_fns.get(np[0..name_len]) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TRAP_INVALID_HANDLE;
    };
    if (eng.aot.cur_depth >= eng.aot.max_depth) {
        eng.aot.setTrap(TRAP_DEPTH);
        return TRAP_DEPTH;
    }
    eng.aot.cur_depth += 1;
    defer eng.aot.cur_depth -= 1;

    var rooted = RootedArgs{};
    defer rooted.deinit(eng);
    if (!rooted.prepareRaw(eng, args_ptr, argc)) {
        eng.aot.setTrap(TRAP_OOM);
        return TRAP_OOM;
    }

    const status = fn_ptr(handle, null, rooted.ptr, argc, out_val);
    if (eng.aot.trap_code != TRAP_NONE) return eng.aot.trap_code;
    if (eng.aot.has_exc) return 1;
    if (status != 0) {
        eng.aot.setTrap(status);
        return status;
    }
    return 0;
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
    return total;
}

// ============================================================================
// Re-exported Module Loader, Hot-Call, Stats & Scratch Arena C-ABI Entrypoints
// ============================================================================
pub const loadModuleEx = loader_abi.loadModuleEx;
pub const loadHotLibraryEx = loader_abi.loadHotLibraryEx;
pub const loadHotLibrary = loader_abi.loadHotLibrary;
pub const unloadModule = loader_abi.unloadModule;
pub const moduleRunInit = loader_abi.moduleRunInit;
pub const moduleEvalI32 = loader_abi.moduleEvalI32;
pub const moduleFindExport = loader_abi.moduleFindExport;
pub const moduleCall = loader_abi.moduleCall;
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

comptime {
    _ = loader_abi;
    _ = c_vb;
    _ = host_delegation_abi;
}
