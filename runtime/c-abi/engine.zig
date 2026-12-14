// SPDX-License-Identifier: MIT

const std = @import("std");
const bytecode = @import("../tsfg-bytecode.zig");
const vm = @import("../tsfg-vm.zig");
const gc = @import("../gen-gc.zig");
const core_rt = @import("../tsfg-core-runtime.zig");
const platform = @import("../tsfg-platform.zig");
const hot_reload = @import("../hot-reload.zig");
const ecs = @import("../ecs-jobs.zig");
const gpu = @import("../vulkan-gpu.zig");
const rt_facade = @import("../tsfg-runtime.zig");

pub const ABI_VERSION: u32 = 1;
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
pub const TSFG_LOAD_AUTO_INIT = core_rt.TSFG_LOAD_AUTO_INIT;
pub const TSFG_HOT_MODULE_DESC_MAGIC = core_rt.TSFG_HOT_MODULE_DESC_MAGIC;
pub const TSFG_HOT_MODULE_DESC_VERSION = core_rt.TSFG_HOT_MODULE_DESC_VERSION;
pub const TSFG_MAX_TRAP_FRAMES = core_rt.TSFG_MAX_TRAP_FRAMES;

const NativeLibSpinLock = struct {
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    fn lock(self: *NativeLibSpinLock) void {
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *NativeLibSpinLock) void {
        self.state.store(0, .release);
    }
};

const NativeLibRefEntry = struct {
    refcount: u32 = 0,
    cell_ids: []u32 = &.{},
};

var g_native_lib_lock: NativeLibSpinLock = .{};
var g_native_lib_refs: std.AutoHashMapUnmanaged(usize, NativeLibRefEntry) = .empty;
var g_next_aot_cell_base: std.atomic.Value(u32) = std.atomic.Value(u32).init(0x2000_0000);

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

    pub fn appendTrapFrame(
        self: *AotExecState,
        fn_name: []const u8,
        file: []const u8,
        line: u32,
        column: u32,
        pc: u32,
    ) void {
        if (self.last_trap_frame_count >= TSFG_MAX_TRAP_FRAMES) return;
        const idx: usize = self.last_trap_frame_count;
        var slot = &self.last_trap_frames[idx];
        _ = copyCStrBuf(&slot.fn_buf, fn_name);
        _ = copyCStrBuf(&slot.file_buf, file);
        slot.line = line;
        slot.column = column;
        slot.pc = pc;
        self.last_trap_frame_count += 1;
    }

    pub fn recordTrapInfoWithFile(
        self: *AotExecState,
        code: i32,
        pc: u32,
        line: u32,
        column: u32,
        file: []const u8,
        fn_name: []const u8,
    ) void {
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

    pub fn recordTrapInfo(
        self: *AotExecState,
        code: i32,
        pc: u32,
        line: u32,
        column: u32,
        fn_name: []const u8,
    ) void {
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

    fn visitRoots(ctx: *anyopaque, updater: *const fn (*gc.GenGc, *?*gc.GcObject) gc.GcError!void, gc_inst: *gc.GenGc) gc.GcError!void {
        const self: *AotExecState = @ptrCast(@alignCast(ctx));
        for (self.globals.items) |*gv| {
            if (gv.isManaged()) {
                var ptr = gv.asGcPtr();
                if (ptr != null) {
                    try updater(gc_inst, &ptr);
                    gv.* = gv.withGcPtr(ptr);
                }
            }
        }
        if (self.has_exc and self.exc_val.isManaged()) {
            var ptr = self.exc_val.asGcPtr();
            if (ptr != null) {
                try updater(gc_inst, &ptr);
                self.exc_val = self.exc_val.withGcPtr(ptr);
            }
        }
    }
};

pub const TsfgModuleKind = enum(u8) {
    vm_bytecode = 0,
    aot_hot_lib = 1,
};

pub const AotExportCacheEntry = struct {
    name: []u8,
    fn_ptr: TsfgHotNativeFn,
};

/// Reusable loaded module handle unified across VM `.tbc` and AOT `hot-dll`/`hot-so`.
pub const TsfgModule = struct {
    kind: TsfgModuleKind = .vm_bytecode,
    engine: *TsfgEngine,
    init_done: bool = false,
    mod: ?*bytecode.VerifiedModule = null,
    inst: ?*vm.VmInstance = null,
    native_lib: ?platform.DynLibHandle = null,
    hot_desc: ?*const TsfgHotModuleDesc = null,
    aot_cell_ids: std.ArrayListUnmanaged(u32) = .empty,
    aot_fallback_exports: std.ArrayListUnmanaged(AotExportCacheEntry) = .empty,
};

/// Unified in-process tsfg Engine owning GC/Runtime, Hot-Reload FunctionCells,
/// AOT Execution Context, Dynamic ECS World, Work-Stealing JobSystem, optional Vulkan GPU Device,
/// and QPC Profiler.
pub const TsfgEngine = struct {
    allocator: std.mem.Allocator,
    user_data: ?*anyopaque = null,
    loaded_module_count: u32 = 0,
    rt: *core_rt.R06Runtime,
    hot: hot_reload.HotReloadRuntime,
    aot: AotExecState = .{},
    world: ecs.EcsWorld,
    dynamic_world: ecs.DynamicEcsWorld,
    jobs: ecs.WorkStealingJobSystem,
    pool: ?*ecs.PersistentThreadPool = null,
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

        const world = ecs.EcsWorld.init(allocator);
        const dynamic_world = ecs.DynamicEcsWorld.init(allocator);
        const jobs = ecs.WorkStealingJobSystem.init(allocator, worker_threads, false);

        eng.* = .{
            .allocator = allocator,
            .rt = rt,
            .hot = hot,
            .aot = .{},
            .world = world,
            .dynamic_world = dynamic_world,
            .jobs = jobs,
            .pool = null,
            .worker_threads = if (worker_threads == 0) 1 else worker_threads,
            .gpu_device = null,
        };
        eng.rt.log_engine_handle = eng;
        eng.hot.setEngineHandle(eng);
        eng.hot.setHostApi(&rt_facade.HOST_API_TABLE);
        eng.hot.setAotCurDepthPtr(&eng.aot.cur_depth);
        try eng.rt.gc.registerHandleHook(.{
            .ctx = &eng.aot,
            .visit_fn = &AotExecState.visitRoots,
        });
        eng.aot.hook_attached = true;
        return eng;
    }

    pub fn ensureThreadPool(self: *TsfgEngine) !*ecs.PersistentThreadPool {
        if (self.pool) |p| return p;
        const p = try ecs.PersistentThreadPool.create(self.allocator, self.worker_threads);
        self.pool = p;
        return p;
    }

    pub fn destroy(self: *TsfgEngine) void {
        const alloc = self.allocator;
        if (self.aot.hook_attached) {
            self.rt.gc.unregisterHandleHook(&self.aot);
            self.aot.hook_attached = false;
        }
        var hfn_it = self.host_native_fns.keyIterator();
        while (hfn_it.next()) |kp| alloc.free(kp.*);
        self.host_native_fns.deinit(alloc);
        var buf_it = self.owned_c_buffers.iterator();
        while (buf_it.next()) |kv| {
            const p: [*]u8 = @ptrFromInt(kv.key_ptr.*);
            alloc.free(p[0..kv.value_ptr.*]);
        }
        self.owned_c_buffers.deinit(alloc);
        self.aot.deinit(alloc);
        self.hot.detachVmInstance();
        for (self.vm_instances.items) |inst| inst.destroy();
        self.vm_instances.deinit(alloc);
        for (self.vm_modules.items) |m| {
            m.deinit();
            alloc.destroy(m);
        }
        self.vm_modules.deinit(alloc);
        if (self.gpu_device) |*dev| {
            dev.deinit();
            self.gpu_device = null;
        }
        if (self.pool) |p| {
            p.destroy();
            self.pool = null;
        }
        self.dynamic_world.deinit();
        self.world.deinit();
        self.hot.deinit();
        self.rt.destroy();
        alloc.destroy(self);
    }

    pub fn enableProfiling(self: *TsfgEngine, enabled: bool) void {
        self.rt.trace.setEnabled(enabled);
    }

    pub fn attachVmHooks(self: *TsfgEngine, inst: *vm.VmInstance) void {
        inst.hot_dispatch_hook = .{
            .ctx = self,
            .dispatch_fn = &vmEngineHotDispatchHook,
            .register_bc_closure_fn = &vmEngineRegisterBcClosure,
        };
        inst.host_fn_hook = .{
            .ctx = self,
            .call_fn = &vmEngineHostFnHook,
        };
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
        switch (out.status) {
            .ok => return .{ .status = 0, .value = out.value.asI32() },
            .managed_exception => {
                self.aot.has_exc = true;
                self.aot.exc_val = out.value.toTsfgVal();
                return .{ .status = @intFromEnum(out.status), .value = 0 };
            },
            .trap, .execution_abort => {
                const tc = mapTrapNameToCode(out.code, TRAP_INVALID_HANDLE);
                recordVmTrapOutcome(&self.aot, &mod, fn_idx, &out, tc);
                self.aot.setTrap(tc);
                return .{ .status = @intFromEnum(out.status), .value = 0 };
            },
            .invalid_request => return .{ .status = @intFromEnum(out.status), .value = 0 },
        }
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
    return switch (code) {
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
        else => "r01-t-invalid-handle",
    };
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

pub fn getStats(handle: ?*anyopaque, out_stats: ?*TsfgEngineStats) bool {
    const dst = out_stats orelse return false;
    dst.* = .{};
    const eng = unwrapEngine(handle) orelse return false;
    dst.gc_alloc_count = eng.rt.gc.next_id -| 1;
    dst.gc_heap_bytes = eng.rt.gc.stats.live_bytes;
    dst.gc_collection_count = eng.rt.gc.stats.minor_collections + eng.rt.gc.stats.major_collections;
    dst.scratch_peak_bytes = eng.rt.arena.peakBytes();
    dst.loaded_module_count = eng.loaded_module_count +| @as(u32, @intCast(eng.vm_modules.items.len));
    dst.total_fuel_consumed = eng.rt.total_fuel_consumed;
    return true;
}

pub fn recordAotFrame(
    handle: ?*anyopaque,
    file_raw: ?[*:0]const u8,
    line: u32,
    column: u32,
    fn_name_raw: ?[*:0]const u8,
) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code == TRAP_NONE) return;
    const file_slice: []const u8 = if (file_raw) |p| std.mem.span(p) else "";
    const fn_slice: []const u8 = if (fn_name_raw) |p| std.mem.span(p) else "";
    if (eng.aot.last_trap_frame_count == 0) {
        eng.aot.recordTrapInfoWithFile(eng.aot.trap_code, 0, line, column, file_slice, fn_slice);
    }
    eng.aot.appendTrapFrame(fn_slice, file_slice, line, column, 0);
}

fn recordVmTrapOutcome(
    aot_state: *AotExecState,
    default_mod: *const bytecode.VerifiedModule,
    entry_fn_idx: u32,
    out: *const vm.ExecutionOutcome,
    trap_code: i32,
) void {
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

const LocalRootSliceHook = struct {
    env_ptr: ?*?*gc.GcObject = null,
    slice: []TsfgVal = &.{},

    fn visit(ctx: *anyopaque, updater: *const fn (*gc.GenGc, *?*gc.GcObject) gc.GcError!void, gc_inst: *gc.GenGc) gc.GcError!void {
        const h: *@This() = @ptrCast(@alignCast(ctx));
        if (h.env_ptr) |ep| {
            if (ep.* != null) try updater(gc_inst, ep);
        }
        for (h.slice) |*av| {
            if (av.isManaged()) {
                var ptr = av.asGcPtr();
                if (ptr != null) {
                    try updater(gc_inst, &ptr);
                    av.* = av.withGcPtr(ptr);
                }
            }
        }
    }
};

fn invokeEngineNativeFn(
    eng: *TsfgEngine,
    vm_inst: *vm.VmInstance,
    native_fn: TsfgHotNativeFn,
    env_obj: ?*gc.GcObject,
    args: []const vm.TypedVal,
) vm.HotDispatchResult {
    if (vm_inst.depth >= vm_inst.limits.call_depth) {
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-depth" };
    }
    const rem_depth = vm_inst.limits.call_depth -| vm_inst.depth;
    if (rem_depth == 0 or eng.aot.cur_depth >= eng.aot.max_depth) {
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-depth" };
    }

    var stack_args: [64]TsfgVal = undefined;
    var heap_args: ?[]TsfgVal = null;
    defer if (heap_args) |ha| eng.allocator.free(ha);
    const local_args: []TsfgVal = if (args.len <= stack_args.len)
        stack_args[0..args.len]
    else blk: {
        const ha = eng.allocator.alloc(TsfgVal, args.len) catch {
            return .{ .handled = true, .trapped = true, .trap_code = "r05-execution-abort-oom" };
        };
        heap_args = ha;
        break :blk ha;
    };

    var has_managed = (env_obj != null);
    for (args, 0..) |a, i| {
        local_args[i] = a.toTsfgVal();
        if (local_args[i].isManaged()) has_managed = true;
    }

    var env_slot: ?*gc.GcObject = env_obj;
    var root_hook = LocalRootSliceHook{
        .env_ptr = if (env_obj != null) &env_slot else null,
        .slice = local_args,
    };
    const hooked = if (has_managed) blk: {
        eng.rt.gc.registerHandleHook(.{
            .ctx = &root_hook,
            .visit_fn = &LocalRootSliceHook.visit,
        }) catch break :blk false;
        break :blk true;
    } else false;
    defer if (hooked) eng.rt.gc.unregisterHandleHook(&root_hook);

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
    const raw_args: ?[*]const TsfgVal = if (local_args.len > 0) local_args.ptr else null;
    const raw_env: ?*anyopaque = if (env_slot) |ep| ep else null;
    const rc = native_fn(eng, raw_env, raw_args, @intCast(local_args.len), &out_val);
    vm_inst.fuel = eng.aot.fuel;

    const tr = eng.aot.trap_code;
    if (tr != TRAP_NONE) {
        if (was_outer) {
            eng.aot.trap_code = TRAP_NONE;
            eng.aot.has_exc = false;
            eng.aot.exc_val = TsfgVal.undef();
        }
        return .{
            .handled = true,
            .trapped = true,
            .trap_code = trapCodeToName(tr),
        };
    }
    if (eng.aot.has_exc) {
        const exc = eng.aot.exc_val;
        eng.aot.has_exc = false;
        eng.aot.exc_val = TsfgVal.undef();
        if (!was_outer) {
            eng.aot.trap_code = prev_trap;
        }
        return .{
            .handled = true,
            .threw = true,
            .exc_val = vm.TypedVal.fromTsfgVal(exc),
        };
    }
    if (!was_outer) {
        eng.aot.trap_code = prev_trap;
        eng.aot.has_exc = prev_has_exc;
        eng.aot.exc_val = prev_exc_val;
    }
    if (rc != 0) {
        return .{
            .handled = true,
            .trapped = true,
            .trap_code = trapCodeToName(rc),
        };
    }
    return .{
        .handled = true,
        .value = vm.TypedVal.fromTsfgVal(out_val),
    };
}

fn vmEngineHotDispatchHook(
    ctx: *anyopaque,
    vm_inst: *vm.VmInstance,
    cell_id: u32,
    env_obj: ?*gc.GcObject,
    args: []const vm.TypedVal,
    is_explicit_hot: bool,
) vm.HotDispatchResult {
    const eng: *TsfgEngine = @ptrCast(@alignCast(ctx));
    const clean_id = cell_id & 0x7FFF_FFFF;
    if (eng.aot.hot_native_cells.get(clean_id)) |native_fn| {
        return invokeEngineNativeFn(eng, vm_inst, native_fn, env_obj, args);
    }
    return eng.hot.dispatchVmHotCell(vm_inst, cell_id, env_obj, args, is_explicit_hot);
}

fn vmEngineRegisterBcClosure(
    ctx: *anyopaque,
    mod_ptr: *const bytecode.VerifiedModule,
    local_fn_idx: u32,
) ?u32 {
    const eng: *TsfgEngine = @ptrCast(@alignCast(ctx));
    return eng.hot.registerOrReuseDynamicHotBytecode(mod_ptr, local_fn_idx) catch null;
}

fn vmEngineHostFnHook(
    ctx: *anyopaque,
    vm_inst: *vm.VmInstance,
    name_u16: []const u16,
    args: []const vm.TypedVal,
) vm.HotDispatchResult {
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

pub fn callHostFn(
    handle: ?*anyopaque,
    name_ptr: ?[*]const u8,
    name_len: usize,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) i32 {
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

    const n: usize = @intCast(argc);
    var has_managed = false;
    if (n > 0 and args_ptr != null) {
        for (0..n) |i| {
            if (args_ptr.?[i].isManaged()) {
                has_managed = true;
                break;
            }
        }
    }
    if (!has_managed) {
        const status = fn_ptr(handle, null, args_ptr, argc, out_val);
        if (eng.aot.trap_code != TRAP_NONE) return eng.aot.trap_code;
        if (eng.aot.has_exc) return 1;
        if (status != 0) {
            eng.aot.setTrap(status);
            return status;
        }
        return 0;
    }

    var stack_args: [64]TsfgVal = undefined;
    var heap_args: ?[]TsfgVal = null;
    defer if (heap_args) |ha| eng.allocator.free(ha);
    const local_args: []TsfgVal = if (n <= stack_args.len)
        stack_args[0..n]
    else blk: {
        const ha = eng.allocator.alloc(TsfgVal, n) catch {
            eng.aot.setTrap(TRAP_OOM);
            return TRAP_OOM;
        };
        heap_args = ha;
        break :blk ha;
    };
    for (0..n) |i| local_args[i] = args_ptr.?[i];

    var root_hook = LocalRootSliceHook{ .env_ptr = null, .slice = local_args };
    const hooked = blk: {
        eng.rt.gc.registerHandleHook(.{
            .ctx = &root_hook,
            .visit_fn = &LocalRootSliceHook.visit,
        }) catch break :blk false;
        break :blk true;
    };
    defer if (hooked) eng.rt.gc.unregisterHandleHook(&root_hook);

    const status = fn_ptr(handle, null, local_args.ptr, argc, out_val);
    if (eng.aot.trap_code != TRAP_NONE) return eng.aot.trap_code;
    if (eng.aot.has_exc) return 1;
    if (status != 0) {
        eng.aot.setTrap(status);
        return status;
    }
    return 0;
}

pub fn exportProfileJson(
    handle: ?*anyopaque,
    out_json_ptr: ?*?[*]u8,
    out_json_len: ?*usize,
) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const dst_ptr = out_json_ptr orelse return -1;
    const raw = eng.exportChromeTraceJsonAlloc(eng.allocator) catch return -2;
    defer eng.allocator.free(raw);
    const nul_buf = eng.allocator.alloc(u8, raw.len + 1) catch return -2;
    if (raw.len > 0) @memcpy(nul_buf[0..raw.len], raw);
    nul_buf[raw.len] = 0;
    eng.owned_c_buffers.put(eng.allocator, @intFromPtr(nul_buf.ptr), nul_buf.len) catch {
        eng.allocator.free(nul_buf);
        return -2;
    };
    dst_ptr.* = nul_buf.ptr;
    if (out_json_len) |lp| lp.* = raw.len;
    return 0;
}

pub fn freeBuffer(handle: ?*anyopaque, ptr: ?*anyopaque, len: usize) void {
    const eng = unwrapEngine(handle) orelse return;
    const raw = ptr orelse return;
    const addr = @intFromPtr(raw);
    if (eng.owned_c_buffers.fetchRemove(addr)) |kv| {
        const p: [*]u8 = @ptrFromInt(kv.key);
        eng.allocator.free(p[0..kv.value]);
        return;
    }
    if (len > 0) {
        const p: [*]u8 = @ptrCast(raw);
        eng.allocator.free(p[0..len]);
    }
}

fn isModuleInitName(name: []const u8) bool {
    if (std.mem.eql(u8, name, "$moduleInit")) return true;
    return std.mem.endsWith(u8, name, "::$moduleInit");
}

fn isEmptyInitFunction(f: *const bytecode.VerifiedFunction) bool {
    const ops = f.unfused_ops;
    if (ops.len == 2 and
        ops[0].op == @intFromEnum(bytecode.Op.fuel) and
        ops[1].op == @intFromEnum(bytecode.Op.ret))
    {
        return true;
    }
    if (ops.len == 3 and
        ops[0].op == @intFromEnum(bytecode.Op.fuel) and
        (ops[1].op == @intFromEnum(bytecode.Op.const_undef) or ops[1].op == @intFromEnum(bytecode.Op.mov)) and
        ops[2].op == @intFromEnum(bytecode.Op.ret))
    {
        return true;
    }
    return false;
}

fn activeVmDepth(eng: *TsfgEngine, current_vm: ?*vm.VmInstance) u32 {
    var total: u32 = 0;
    if (current_vm) |inst| {
        total +|= inst.depth;
    }
    if (eng.hot.attached_vm) |attached| {
        if (current_vm == null or attached != current_vm.?) {
            total +|= attached.depth;
        }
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

const CallBudgetGuard = struct {
    eng: *TsfgEngine,
    nested: bool = false,
    prev_max_depth: u32 = 64,

    fn enter(eng: *TsfgEngine, active_vm_depth: u32, preserve_armed: bool) CallBudgetGuard {
        const armed = eng.aot.explicit_call_budget_armed;
        if (!preserve_armed) {
            eng.aot.explicit_call_budget_armed = false;
        }
        var guard = CallBudgetGuard{ .eng = eng };
        const combined_depth = eng.aot.cur_depth +| active_vm_depth;
        const is_reentrant = (eng.aot.call_depth > 0 or combined_depth > 0);
        if (!is_reentrant) {
            if (!armed) {
                eng.aot.fuel = eng.aot.default_fuel;
                eng.aot.max_depth = if (eng.aot.default_max_depth == 0) 64 else eng.aot.default_max_depth;
                eng.aot.trap_code = TRAP_NONE;
                eng.aot.has_exc = false;
                eng.aot.exc_val = TsfgVal.undef();
                eng.aot.clearLastTrapInfo();
            }
        } else {
            guard.nested = true;
            guard.prev_max_depth = eng.aot.max_depth;
            const rem_depth: u32 = @min(if (eng.aot.default_max_depth == 0) @as(u32, 64) else eng.aot.default_max_depth, 32);
            const capped = combined_depth +| rem_depth;
            eng.aot.max_depth = @min(guard.prev_max_depth, capped);
        }
        eng.aot.call_depth += 1;
        return guard;
    }

    fn leave(self: *CallBudgetGuard) void {
        if (self.eng.aot.call_depth > 0) {
            self.eng.aot.call_depth -= 1;
        }
        if (self.nested) {
            self.eng.aot.max_depth = self.prev_max_depth;
        }
    }
};

fn invokeAotNativeFn(
    eng: *TsfgEngine,
    fn_ptr: TsfgHotNativeFn,
    export_name: []const u8,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) i32 {
    if (out_val) |dst| dst.* = TsfgVal.undef();

    const vm_depth = activeVmDepth(eng, null);
    var budget = CallBudgetGuard.enter(eng, vm_depth, false);
    defer budget.leave();

    if (budget.nested and eng.aot.trap_code != TRAP_NONE) {
        return if (eng.aot.trap_code == TRAP_OOM)
            @intFromEnum(vm.OutcomeStatus.execution_abort)
        else
            @intFromEnum(vm.OutcomeStatus.trap);
    }

    if ((eng.aot.cur_depth +| vm_depth) >= eng.aot.max_depth) {
        eng.aot.recordTrapInfo(TRAP_DEPTH, 0, 0, 0, export_name);
        eng.aot.setTrap(TRAP_DEPTH);
        return @intFromEnum(vm.OutcomeStatus.trap);
    }

    // Save/restore active function name for trap diagnostics
    var prev_fn_buf: [128]u8 = undefined;
    const prev_fn_len = eng.aot.active_fn_len;
    if (prev_fn_len > 0) @memcpy(prev_fn_buf[0..prev_fn_len], eng.aot.active_fn_buf[0..prev_fn_len]);
    const copy_len = @min(export_name.len, eng.aot.active_fn_buf.len - 1);
    if (copy_len > 0) @memcpy(eng.aot.active_fn_buf[0..copy_len], export_name[0..copy_len]);
    eng.aot.active_fn_buf[copy_len] = 0;
    eng.aot.active_fn_len = copy_len;
    defer {
        if (prev_fn_len > 0) @memcpy(eng.aot.active_fn_buf[0..prev_fn_len], prev_fn_buf[0..prev_fn_len]);
        eng.aot.active_fn_buf[prev_fn_len] = 0;
        eng.aot.active_fn_len = prev_fn_len;
    }

    const n: usize = @intCast(argc);
    var has_managed = false;
    if (n > 0 and args_ptr != null) {
        for (0..n) |i| {
            if (args_ptr.?[i].isManaged()) {
                has_managed = true;
                break;
            }
        }
    }

    var stack_args: [64]TsfgVal = undefined;
    var heap_args: ?[]TsfgVal = null;
    defer if (heap_args) |ha| eng.allocator.free(ha);
    var call_args_ptr: ?[*]const TsfgVal = args_ptr;
    var root_hook = LocalRootSliceHook{};
    var hooked = false;
    if (has_managed) {
        const local_args: []TsfgVal = if (n <= stack_args.len)
            stack_args[0..n]
        else blk: {
            const ha = eng.allocator.alloc(TsfgVal, n) catch {
                eng.aot.recordTrapInfo(TRAP_OOM, 0, 0, 0, export_name);
                eng.aot.setTrap(TRAP_OOM);
                return @intFromEnum(vm.OutcomeStatus.execution_abort);
            };
            heap_args = ha;
            break :blk ha;
        };
        for (0..n) |i| local_args[i] = args_ptr.?[i];
        root_hook = .{ .env_ptr = null, .slice = local_args };
        hooked = blk: {
            eng.rt.gc.registerHandleHook(.{
                .ctx = &root_hook,
                .visit_fn = &LocalRootSliceHook.visit,
            }) catch break :blk false;
            break :blk true;
        };
        call_args_ptr = local_args.ptr;
    }
    defer if (hooked) eng.rt.gc.unregisterHandleHook(&root_hook);

    var local_out = TsfgVal.undef();
    const out_ptr: *TsfgVal = out_val orelse &local_out;

    eng.aot.cur_depth += 1;
    defer eng.aot.cur_depth -= 1;

    const rc = fn_ptr(eng, null, call_args_ptr, argc, out_ptr);

    if (eng.aot.trap_code != TRAP_NONE) {
        if (!eng.aot.has_last_trap or eng.aot.last_trap_fn_buf[0] == 0) {
            eng.aot.recordTrapInfo(eng.aot.trap_code, 0, 0, 0, export_name);
        }
        return if (eng.aot.trap_code == TRAP_OOM)
            @intFromEnum(vm.OutcomeStatus.execution_abort)
        else
            @intFromEnum(vm.OutcomeStatus.trap);
    }
    if (eng.aot.has_exc) {
        return @intFromEnum(vm.OutcomeStatus.managed_exception);
    }
    if (rc != 0) {
        eng.aot.recordTrapInfo(rc, 0, 0, 0, export_name);
        eng.aot.setTrap(rc);
        return if (rc == TRAP_OOM)
            @intFromEnum(vm.OutcomeStatus.execution_abort)
        else
            @intFromEnum(vm.OutcomeStatus.trap);
    }
    return 0;
}

fn invokeModuleFn(
    mh: *TsfgModule,
    fn_idx: u32,
    call_args: []const vm.TypedVal,
    out_val: ?*TsfgVal,
) i32 {
    const eng = mh.engine;
    if (out_val) |dst| dst.* = TsfgVal.undef();
    const vm_mod = mh.mod orelse return -1;
    const vm_inst = mh.inst orelse return -1;
    if (fn_idx >= vm_mod.functions.len) return -3;

    const vm_depth = activeVmDepth(eng, vm_inst);
    var budget = CallBudgetGuard.enter(eng, vm_depth, false);
    defer budget.leave();

    if (budget.nested and eng.aot.trap_code != TRAP_NONE) {
        return if (eng.aot.trap_code == TRAP_OOM)
            @intFromEnum(vm.OutcomeStatus.execution_abort)
        else
            @intFromEnum(vm.OutcomeStatus.trap);
    }
    const max_d = if (eng.aot.max_depth == 0) 64 else eng.aot.max_depth;
    const used_depth = eng.aot.cur_depth +| vm_depth;
    const eff_depth = max_d -| used_depth;
    if (eff_depth == 0) {
        eng.aot.recordTrapInfo(TRAP_DEPTH, 0, 0, 0, vm_mod.functions[fn_idx].name);
        eng.aot.setTrap(TRAP_DEPTH);
        return @intFromEnum(vm.OutcomeStatus.trap);
    }
    const limits = vm.RequestLimits{
        .semantic_fuel = eng.aot.fuel,
        .physical_instructions = @max(@as(u64, 10_000_000), eng.aot.fuel *| 64),
        .call_depth = eff_depth,
    };
    const fid = vm_mod.functions[fn_idx].function_id;
    var saved_vm_max_depth: u32 = 0;
    var vm_depth_capped = false;
    if (vm_inst.depth > 0) {
        vm_inst.fuel = eng.aot.fuel;
        saved_vm_max_depth = vm_inst.limits.call_depth;
        vm_inst.limits.call_depth = @min(saved_vm_max_depth, vm_inst.depth +| eff_depth);
        vm_depth_capped = true;
    }
    defer if (vm_depth_capped) {
        vm_inst.limits.call_depth = saved_vm_max_depth;
    };
    const out = if (vm_inst.depth > 0)
        vm_inst.callFunctionReentrant(fid, call_args, limits, null)
    else
        vm_inst.callFunction(fid, call_args, limits, null);
    eng.aot.fuel = out.fuel_remaining;
    if (vm_inst.depth > 0) {
        vm_inst.fuel = eng.aot.fuel;
    }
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
            recordVmTrapOutcome(&eng.aot, vm_mod, fn_idx, &out, tc);
            eng.aot.setTrap(tc);
            return @intFromEnum(out.status);
        },
        .invalid_request => {
            return @intFromEnum(out.status);
        },
    }
}

fn sanitizeSymBuf(name: []const u8, out: []u8) usize {
    const n = @min(name.len, out.len);
    for (0..n) |i| {
        const c = name[i];
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_') {
            out[i] = c;
        } else {
            out[i] = '_';
        }
    }
    return n;
}

fn lookupAotExportFn(mh: *TsfgModule, name: []const u8, out_idx: ?*u32) ?TsfgHotNativeFn {
    var base_idx: u32 = 0;
    if (mh.hot_desc) |desc| {
        base_idx = desc.export_count;
        if (desc.exports) |arr| {
            for (0..desc.export_count) |i| {
                const ename_ptr = arr[i].name orelse continue;
                const ename = std.mem.span(ename_ptr);
                if (std.mem.eql(u8, ename, name)) {
                    const fp = arr[i].fn_ptr orelse continue;
                    if (out_idx) |dst| dst.* = @intCast(i);
                    return fp;
                }
            }
        }
    }
    for (mh.aot_fallback_exports.items, 0..) |entry, i| {
        if (std.mem.eql(u8, entry.name, name)) {
            if (out_idx) |dst| dst.* = base_idx + @as(u32, @intCast(i));
            return entry.fn_ptr;
        }
    }
    const hmod = mh.native_lib orelse return null;
    var sym_buf: [512]u8 = undefined;
    const prefixes = [_][]const u8{ "tsfg_hot_export_", "tsfg_hot_entry_", "tsfg_hot_" };
    for (prefixes) |pfx| {
        if (pfx.len + name.len + 1 > sym_buf.len) continue;
        @memcpy(sym_buf[0..pfx.len], pfx);
        const slen = sanitizeSymBuf(name, sym_buf[pfx.len .. sym_buf.len - 1]);
        sym_buf[pfx.len + slen] = 0;
        const csym: [*:0]const u8 = @ptrCast(&sym_buf[0]);
        if (platform.lookupSymbol(hmod, csym)) |raw| {
            const fp: TsfgHotNativeFn = @ptrCast(@alignCast(raw));
            const owned_name = mh.engine.allocator.dupe(u8, name) catch {
                if (out_idx) |dst| dst.* = base_idx;
                return fp;
            };
            mh.aot_fallback_exports.append(mh.engine.allocator, .{
                .name = owned_name,
                .fn_ptr = fp,
            }) catch {
                mh.engine.allocator.free(owned_name);
                if (out_idx) |dst| dst.* = base_idx;
                return fp;
            };
            if (out_idx) |dst| dst.* = base_idx + @as(u32, @intCast(mh.aot_fallback_exports.items.len - 1));
            return fp;
        }
    }
    return null;
}

pub fn loadModuleEx(
    handle: ?*anyopaque,
    bc_ptr: ?[*]const u8,
    bc_len: usize,
    flags: u32,
) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    const ptr = bc_ptr orelse return null;
    if (bc_len == 0) return null;

    const mod_ptr = eng.allocator.create(bytecode.VerifiedModule) catch return null;
    errdefer eng.allocator.destroy(mod_ptr);
    mod_ptr.* = bytecode.verifyAndPredecode(eng.allocator, ptr[0..bc_len], null) catch return null;
    errdefer mod_ptr.deinit();
    const inst = vm.VmInstance.create(eng.rt, mod_ptr, &eng.rt.capabilities, .{}) catch return null;
    errdefer inst.destroy();
    eng.attachVmHooks(inst);
    const mh = eng.allocator.create(TsfgModule) catch return null;
    mh.* = .{
        .kind = .vm_bytecode,
        .engine = eng,
        .init_done = false,
        .mod = mod_ptr,
        .inst = inst,
    };
    eng.loaded_module_count +|= 1;
    if ((flags & TSFG_LOAD_AUTO_INIT) != 0) {
        if (moduleRunInit(handle, mh) != 0) {
            unloadModule(handle, mh);
            return null;
        }
    }
    return mh;
}

pub fn loadHotLibraryEx(
    handle: ?*anyopaque,
    path_raw: ?[*:0]const u8,
    flags: u32,
) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    const raw_p = path_raw orelse return null;
    const path = std.mem.span(raw_p);
    if (path.len == 0) return null;

    const hmod = platform.openLibrary(eng.allocator, path) orelse return null;
    var keep_lib = false;
    defer if (!keep_lib) platform.closeLibrary(hmod);

    const BindHostApiFn = *const fn (*const TsfgHostApi) callconv(.c) i32;
    const bind_raw = platform.lookupSymbol(hmod, "tsfg_hot_bind_host_api") orelse
        platform.lookupSymbol(hmod, "tsfg_module_register_host_api") orelse return null;
    const bind_fn: BindHostApiFn = @ptrCast(@alignCast(bind_raw));
    if (bind_fn(&rt_facade.HOST_API_TABLE) != 0) return null;

    const mh = eng.allocator.create(TsfgModule) catch return null;
    mh.* = .{
        .kind = .aot_hot_lib,
        .engine = eng,
        .init_done = false,
        .native_lib = hmod,
    };

    // Bind local module function cell map for closure dispatch (shared safely across multiple engines).
    const BindCellMapFn = *const fn (?[*]const u32, u32) callconv(.c) void;
    const GetFnCountFn = *const fn () callconv(.c) i32;
    const GetFnByIdxFn = *const fn (i32) callconv(.c) ?TsfgHotNativeFn;

    const bind_map_opt: ?BindCellMapFn = if (platform.lookupSymbol(hmod, "tsfg_hot_bind_cell_map")) |p| @ptrCast(@alignCast(p)) else null;
    const get_cnt_opt: ?GetFnCountFn = if (platform.lookupSymbol(hmod, "tsfg_hot_module_fn_count")) |p| @ptrCast(@alignCast(p)) else null;
    const get_fn_opt: ?GetFnByIdxFn = if (platform.lookupSymbol(hmod, "tsfg_hot_module_get_fn")) |p| @ptrCast(@alignCast(p)) else null;

    const lib_key: usize = @intFromPtr(hmod);
    var shared_cell_ids: []u32 = &.{};
    {
        g_native_lib_lock.lock();
        defer g_native_lib_lock.unlock();
        const gop = g_native_lib_refs.getOrPut(c_gpa.allocator(), lib_key) catch {
            eng.allocator.destroy(mh);
            return null;
        };
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .refcount = 1, .cell_ids = &.{} };
            if (bind_map_opt) |bind_cell_map| {
                const fn_count: i32 = if (get_cnt_opt) |gc_fn| gc_fn() else 0;
                if (get_fn_opt != null and fn_count > 0 and fn_count <= 65536) {
                    const ucount: usize = @intCast(fn_count);
                    const get_fn = get_fn_opt.?;
                    const cell_map = c_gpa.allocator().alloc(u32, ucount) catch {
                        _ = g_native_lib_refs.remove(lib_key);
                        eng.allocator.destroy(mh);
                        return null;
                    };
                    var base = g_next_aot_cell_base.fetchAdd(@intCast(ucount + 16), .monotonic);
                    if (base >= 0x7000_0000) {
                        base = 0x2000_0000;
                        g_next_aot_cell_base.store(base + @as(u32, @intCast(ucount + 16)), .monotonic);
                    }
                    @memset(cell_map, 0xFFFF_FFFF);
                    for (0..ucount) |i| {
                        if (get_fn(@intCast(i)) != null) {
                            cell_map[i] = base + @as(u32, @intCast(i));
                        }
                    }
                    gop.value_ptr.cell_ids = cell_map;
                    bind_cell_map(cell_map.ptr, @intCast(ucount));
                } else {
                    bind_cell_map(null, 0);
                }
            }
        } else {
            gop.value_ptr.refcount += 1;
        }
        shared_cell_ids = gop.value_ptr.cell_ids;
        keep_lib = true;
    }

    if (get_fn_opt) |get_fn| {
        for (shared_cell_ids, 0..) |cid, i| {
            if (cid == 0xFFFF_FFFF) continue;
            if (get_fn(@intCast(i))) |fp| {
                if (registerHotNative(handle, cid, fp) == 0) {
                    mh.aot_cell_ids.append(eng.allocator, cid) catch {};
                }
            }
        }
    }

    // Resolve optional exported `tsfg_hot_module_desc` data symbol.
    if (platform.lookupSymbol(hmod, "tsfg_hot_module_desc")) |desc_raw| {
        const desc: *const TsfgHotModuleDesc = @ptrCast(@alignCast(desc_raw));
        if (desc.magic == TSFG_HOT_MODULE_DESC_MAGIC and desc.version == TSFG_HOT_MODULE_DESC_VERSION) {
            mh.hot_desc = desc;
        }
    }

    eng.loaded_module_count +|= 1;
    if ((flags & TSFG_LOAD_AUTO_INIT) != 0) {
        if (moduleRunInit(handle, mh) != 0) {
            unloadModule(handle, mh);
            return null;
        }
    }
    return mh;
}

pub fn loadHotLibrary(handle: ?*anyopaque, path_raw: ?[*:0]const u8) ?*anyopaque {
    return loadHotLibraryEx(handle, path_raw, 0);
}

pub fn unloadModule(handle: ?*anyopaque, mod_handle: ?*anyopaque) void {
    const eng = unwrapEngine(handle) orelse return;
    const raw_m = mod_handle orelse return;
    const mh: *TsfgModule = @ptrCast(@alignCast(raw_m));
    eng.loaded_module_count -|= 1;

    switch (mh.kind) {
        .vm_bytecode => {
            if (mh.inst) |inst| inst.destroy();
            if (mh.mod) |m| {
                m.deinit();
                eng.allocator.destroy(m);
            }
        },
        .aot_hot_lib => {
            for (mh.aot_cell_ids.items) |cid| {
                _ = registerHotNative(handle, cid, null);
            }
            mh.aot_cell_ids.deinit(eng.allocator);
            for (mh.aot_fallback_exports.items) |entry| {
                eng.allocator.free(entry.name);
            }
            mh.aot_fallback_exports.deinit(eng.allocator);
            if (mh.native_lib) |hmod| {
                const lib_key: usize = @intFromPtr(hmod);
                {
                    g_native_lib_lock.lock();
                    defer g_native_lib_lock.unlock();
                    var clear_dll_map = false;
                    var freed_cell_ids: []u32 = &.{};
                    if (g_native_lib_refs.getPtr(lib_key)) |entry| {
                        if (entry.refcount <= 1) {
                            freed_cell_ids = entry.cell_ids;
                            _ = g_native_lib_refs.remove(lib_key);
                            clear_dll_map = true;
                        } else {
                            entry.refcount -= 1;
                        }
                    } else {
                        clear_dll_map = true;
                    }
                    if (clear_dll_map) {
                        if (platform.lookupSymbol(hmod, "tsfg_hot_bind_cell_map")) |p| {
                            const BindCellMapFn = *const fn (?[*]const u32, u32) callconv(.c) void;
                            const bind_cell_map: BindCellMapFn = @ptrCast(@alignCast(p));
                            bind_cell_map(null, 0);
                        }
                        if (freed_cell_ids.len > 0) {
                            c_gpa.allocator().free(freed_cell_ids);
                        }
                    }
                }
                platform.closeLibrary(hmod);
            }
        },
    }
    eng.allocator.destroy(mh);
}

pub fn moduleRunInit(handle: ?*anyopaque, mod_handle: ?*anyopaque) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const raw_m = mod_handle orelse return -1;
    const mh: *TsfgModule = @ptrCast(@alignCast(raw_m));
    if (mh.engine != eng) return -1;
    if (mh.init_done) return 0;

    switch (mh.kind) {
        .vm_bytecode => {
            const vm_mod = mh.mod orelse return -1;
            for (vm_mod.functions, 0..) |*f, fi| {
                if (!isModuleInitName(f.name)) continue;
                if (isEmptyInitFunction(f)) continue;
                var dummy = TsfgVal.undef();
                const st = invokeModuleFn(mh, @intCast(fi), &.{}, &dummy);
                if (st != 0) return st;
            }
            mh.init_done = true;
            return 0;
        },
        .aot_hot_lib => {
            if (mh.hot_desc) |desc| {
                if (desc.init_count > 0) {
                    if (desc.init_fns) |fns| {
                        for (0..desc.init_count) |i| {
                            var dummy = TsfgVal.undef();
                            const st = invokeAotNativeFn(eng, fns[i], "$moduleInit", null, 0, &dummy);
                            if (st != 0) return st;
                        }
                    }
                }
            }
            mh.init_done = true;
            return 0;
        },
    }
}

pub fn moduleEvalI32(
    mod_handle: ?*anyopaque,
    fn_idx: u32,
    arg0: i32,
    arg1: i32,
    out_val: ?*i32,
) i32 {
    const raw_m = mod_handle orelse return -1;
    const mh: *TsfgModule = @ptrCast(@alignCast(raw_m));
    if (mh.kind != .vm_bytecode) return -1;
    const vm_mod = mh.mod orelse return -1;
    if (fn_idx >= vm_mod.functions.len) return -3;
    const pc = vm_mod.functions[fn_idx].param_count;
    const args = [_]vm.TypedVal{ vm.TypedVal.fromI32(arg0), vm.TypedVal.fromI32(arg1) };
    var tv_out = TsfgVal.undef();
    const st = invokeModuleFn(mh, fn_idx, args[0..@min(pc, 2)], &tv_out);
    if (st != 0) return st;
    if (out_val) |dst| dst.* = tv_out.asI32();
    return 0;
}

pub fn moduleFindExport(
    mod_handle: ?*anyopaque,
    export_name: ?[*:0]const u8,
    out_fn_idx: ?*u32,
) i32 {
    const raw_m = mod_handle orelse return -1;
    const raw_name = export_name orelse return -1;
    const name_slice = std.mem.span(raw_name);
    if (name_slice.len == 0) return -1;
    const mh: *TsfgModule = @ptrCast(@alignCast(raw_m));
    switch (mh.kind) {
        .vm_bytecode => {
            const vm_mod = mh.mod orelse return -1;
            const fn_idx = vm_mod.findExportByName(name_slice) orelse return -2;
            if (out_fn_idx) |dst| dst.* = fn_idx;
            return 0;
        },
        .aot_hot_lib => {
            _ = lookupAotExportFn(mh, name_slice, out_fn_idx) orelse return -2;
            return 0;
        },
    }
}

pub fn moduleCall(
    mod_handle: ?*anyopaque,
    export_name: ?[*:0]const u8,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) i32 {
    const raw_m = mod_handle orelse return -1;
    const raw_name = export_name orelse return -1;
    const name_slice = std.mem.span(raw_name);
    if (name_slice.len == 0) return -1;
    if (argc > 0 and args_ptr == null) return -1;
    const mh: *TsfgModule = @ptrCast(@alignCast(raw_m));

    switch (mh.kind) {
        .vm_bytecode => {
            const vm_mod = mh.mod orelse return -1;
            const fn_idx = vm_mod.findExportByName(name_slice) orelse return -2;

            const n: usize = @intCast(argc);
            var stack_args: [64]vm.TypedVal = undefined;
            var heap_args: ?[]vm.TypedVal = null;
            defer if (heap_args) |ha| mh.engine.allocator.free(ha);
            const call_args: []vm.TypedVal = if (n <= stack_args.len)
                stack_args[0..n]
            else blk: {
                const ha = mh.engine.allocator.alloc(vm.TypedVal, n) catch {
                    mh.engine.aot.recordTrapInfo(TRAP_OOM, 0, 0, 0, name_slice);
                    mh.engine.aot.setTrap(TRAP_OOM);
                    return @intFromEnum(vm.OutcomeStatus.execution_abort);
                };
                heap_args = ha;
                break :blk ha;
            };
            if (n > 0) {
                for (0..n) |i| {
                    call_args[i] = vm.TypedVal.fromTsfgVal(args_ptr.?[i]);
                }
            }
            return invokeModuleFn(mh, fn_idx, call_args, out_val);
        },
        .aot_hot_lib => {
            const fn_ptr = lookupAotExportFn(mh, name_slice, null) orelse return -2;
            return invokeAotNativeFn(mh.engine, fn_ptr, name_slice, args_ptr, argc, out_val);
        },
    }
}

pub fn registerHotNative(handle: ?*anyopaque, fn_id: u32, fn_ptr: ?TsfgHotNativeFn) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const clean_id = fn_id & 0x7FFF_FFFF;
    const fp = fn_ptr orelse {
        _ = eng.aot.hot_native_cells.remove(clean_id);
        return 0;
    };
    eng.aot.hot_native_cells.put(eng.allocator, clean_id, fp) catch return -2;
    return 0;
}

pub fn registerDynamicHotFn(handle: ?*anyopaque, fn_ptr: ?TsfgHotNativeFn) u32 {
    const eng = unwrapEngine(handle) orelse return 0xFFFF_FFFF;
    const fp = fn_ptr orelse return 0xFFFF_FFFF;
    return eng.hot.registerOrReuseDynamicHotNative(@ptrCast(fp)) catch 0xFFFF_FFFF;
}

pub fn callHotLocal(
    handle: ?*anyopaque,
    fn_ptr: ?TsfgHotNativeFn,
    env_obj: ?*anyopaque,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) i32 {
    const eng = unwrapEngine(handle) orelse return TRAP_INVALID_HANDLE;
    if (eng.aot.trap_code != TRAP_NONE) return eng.aot.trap_code;
    if (eng.aot.cur_depth + 1 >= eng.aot.max_depth) {
        eng.aot.setTrap(TRAP_DEPTH);
        return TRAP_DEPTH;
    }
    const f = fn_ptr orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TRAP_INVALID_HANDLE;
    };
    eng.aot.cur_depth += 1;
    defer eng.aot.cur_depth -= 1;
    const status = f(handle, env_obj, args_ptr, argc, out_val);
    if (status != 0) return status;
    if (eng.aot.trap_code != TRAP_NONE) return eng.aot.trap_code;
    if (eng.aot.has_exc) return 1;
    return 0;
}

pub fn callHot(
    handle: ?*anyopaque,
    fn_id: u32,
    env_obj: ?*anyopaque,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) i32 {
    const eng = unwrapEngine(handle) orelse return TRAP_INVALID_HANDLE;
    if (eng.aot.trap_code != TRAP_NONE) return eng.aot.trap_code;
    if (eng.aot.cur_depth >= eng.aot.max_depth) {
        eng.aot.setTrap(TRAP_DEPTH);
        return TRAP_DEPTH;
    }
    eng.aot.cur_depth += 1;
    defer eng.aot.cur_depth -= 1;

    const actual_fn_id: u32 = fn_id & 0x7FFF_FFFF;

    // 1. Registered unified C-ABI TsfgHotNativeFn cell (supports arbitrary TsfgVal args & closures!)
    if (eng.aot.hot_native_cells.get(actual_fn_id)) |native_fn| {
        const status = native_fn(handle, env_obj, args_ptr, argc, out_val);
        if (status != 0) return status;
        if (eng.aot.trap_code != TRAP_NONE) return eng.aot.trap_code;
        if (eng.aot.has_exc) return 1;
        return 0;
    }

    // 2. R09 HotReloadRuntime FunctionCell (Native DLL or Verified Bytecode tier — arbitrary TsfgVal & closures!)
    if (eng.hot.cells.contains(actual_fn_id)) {
        const hot_args: []const hot_reload.TsfgVal = if (argc > 0 and args_ptr != null)
            @as([*]const hot_reload.TsfgVal, @ptrCast(args_ptr.?))[0..argc]
        else
            &.{};
        const rem_depth = eng.aot.max_depth -| eng.aot.cur_depth;
        if (rem_depth == 0) {
            eng.aot.setTrap(TRAP_DEPTH);
            return TRAP_DEPTH;
        }
        var saved_vm_max_depth: u32 = 0;
        var vm_depth_capped = false;
        if (eng.hot.attached_vm) |vm_inst| {
            if (vm_inst.depth > 0) {
                vm_inst.fuel = eng.aot.fuel;
                saved_vm_max_depth = vm_inst.limits.call_depth;
                vm_inst.limits.call_depth = @min(saved_vm_max_depth, vm_inst.depth +| rem_depth);
                vm_depth_capped = true;
            }
        }
        defer if (vm_depth_capped) {
            if (eng.hot.attached_vm) |vm_inst| {
                vm_inst.limits.call_depth = saved_vm_max_depth;
            }
        };
        const res = eng.hot.invokeValWithLimits(actual_fn_id, unwrapObj(env_obj), hot_args, .{
            .semantic_fuel = eng.aot.fuel,
            .physical_instructions = @max(@as(u64, 10_000_000), eng.aot.fuel *| 64),
            .call_depth = rem_depth,
        }) catch {
            eng.aot.setTrap(TRAP_INVALID_HANDLE);
            return TRAP_INVALID_HANDLE;
        };
        eng.aot.fuel = res.fuel_remaining;
        if (eng.hot.attached_vm) |vm_inst| {
            if (vm_inst.depth > 0) vm_inst.fuel = eng.aot.fuel;
        }
        switch (res.status) {
            .ok => {
                if (out_val) |dst| dst.* = @bitCast(res.value);
                return 0;
            },
            .managed_exception => {
                eng.aot.has_exc = true;
                eng.aot.exc_val = @bitCast(res.value);
                return 1;
            },
            .trap, .execution_abort => {
                const tc = mapTrapNameToCode(res.code, res.trap_code);
                if (eng.hot.attached_vm) |vm_inst| {
                    if (vm_inst.fail_outcome.status == .trap or vm_inst.fail_outcome.status == .execution_abort) {
                        recordVmTrapOutcome(&eng.aot, vm_inst.mod, actual_fn_id, &vm_inst.fail_outcome, tc);
                    }
                }
                eng.aot.setTrap(tc);
                return tc;
            },
        }
    }

    // 3. Loaded VM instance fallback by function index
    if (eng.vm_instances.items.len > 0) {
        const inst = eng.vm_instances.items[eng.vm_instances.items.len - 1];
        if (actual_fn_id < inst.mod.functions.len) {
            const env_gc = unwrapObj(env_obj);
            const has_env = env_gc != null and inst.mod.functions[actual_fn_id].param_count == argc + 1;
            const total_n: usize = @as(usize, argc) + (if (has_env) @as(usize, 1) else 0);
            var stack_args: [32]vm.TypedVal = undefined;
            if (total_n > stack_args.len) {
                eng.aot.setTrap(TRAP_INVALID_HANDLE);
                return TRAP_INVALID_HANDLE;
            }
            var idx: usize = 0;
            if (has_env) {
                stack_args[idx] = vm.TypedVal.fromObj(env_gc.?);
                idx += 1;
            }
            if (args_ptr) |ap| {
                for (0..argc) |k| {
                    stack_args[idx] = vm.TypedVal.fromTsfgVal(ap[k]);
                    idx += 1;
                }
            }
            const res = inst.callFunctionReentrant(inst.mod.functions[actual_fn_id].function_id, stack_args[0..idx], .{
                .semantic_fuel = eng.aot.fuel,
                .physical_instructions = @max(@as(u64, 10_000_000), eng.aot.fuel *| 64),
                .call_depth = eng.aot.max_depth -| eng.aot.cur_depth,
            }, null);
            eng.aot.fuel = res.fuel_remaining;
            if (res.status == .ok) {
                if (out_val) |dst| dst.* = res.value.toTsfgVal();
                return 0;
            }
            if (res.status == .managed_exception) {
                eng.aot.has_exc = true;
                eng.aot.exc_val = res.value.toTsfgVal();
                return 1;
            }
            const tc = mapTrapNameToCode(res.code, TRAP_INVALID_HANDLE);
            recordVmTrapOutcome(&eng.aot, inst.mod, actual_fn_id, &res, tc);
            eng.aot.setTrap(tc);
            return tc;
        }
    }

    eng.aot.setTrap(TRAP_INVALID_HANDLE);
    return TRAP_INVALID_HANDLE;
}

// ============================================================================
// Epoch-Guarded Value-Plane Scratch Arena (Zero GenGc Allocation)
// ============================================================================
const INVALID_ARENA_MARK = TsfgArenaMark{
    .offset = 0,
    .slot_count = 0,
    .reserved = 0,
    .mark_gen = 0,
};

const INVALID_SCRATCH_SPAN = TsfgScratchSpan{
    .slot_index = 0,
    .len = 0,
    .born_gen = 0,
    .elem_tag = 0,
    .is_mut = 0,
    .reserved = 0,
};

pub fn arenaMark(handle: ?*anyopaque) TsfgArenaMark {
    const eng = unwrapEngine(handle) orelse return INVALID_ARENA_MARK;
    if (eng.aot.trap_code != TRAP_NONE) return INVALID_ARENA_MARK;
    return eng.rt.activeArena().mark() catch {
        eng.aot.setTrap(TRAP_OOM);
        return INVALID_ARENA_MARK;
    };
}

pub fn arenaRewind(handle: ?*anyopaque, mark: TsfgArenaMark) i32 {
    const eng = unwrapEngine(handle) orelse return TRAP_INVALID_HANDLE;
    if (eng.aot.trap_code != TRAP_NONE) return eng.aot.trap_code;
    eng.rt.activeArena().rewindToMark(mark) catch |err| {
        const tc = switch (err) {
            error.SpanExpired => TRAP_SPAN_EXPIRED,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return tc;
    };
    return TRAP_NONE;
}

pub fn arenaReset(handle: ?*anyopaque) void {
    const eng = unwrapEngine(handle) orelse return;
    eng.rt.activeArena().reset();
}

pub fn arenaUsedBytes(handle: ?*anyopaque) usize {
    const eng = unwrapEngine(handle) orelse return 0;
    return eng.rt.activeArena().usedBytes();
}

pub fn arenaPeakBytes(handle: ?*anyopaque) usize {
    const eng = unwrapEngine(handle) orelse return 0;
    return eng.rt.activeArena().peakBytes();
}

pub fn arenaAllocSpan(handle: ?*anyopaque, elem_tag: u16, len: u32, is_mut: u32) TsfgScratchSpan {
    const eng = unwrapEngine(handle) orelse return INVALID_SCRATCH_SPAN;
    if (eng.aot.trap_code != TRAP_NONE) return INVALID_SCRATCH_SPAN;
    return eng.rt.activeArena().allocScratchSpan(elem_tag, len, is_mut != 0) catch |err| {
        const tc = switch (err) {
            error.ArenaOverflow, error.OutOfMemory => TRAP_OOM,
            error.InvalidHandle => TRAP_INVALID_HANDLE,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return INVALID_SCRATCH_SPAN;
    };
}

pub fn arenaSpanGet(handle: ?*anyopaque, span: TsfgScratchSpan, idx: u32) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    return eng.rt.activeArena().scratchSpanGet(span, idx) catch |err| {
        const tc = switch (err) {
            error.SpanExpired => TRAP_SPAN_EXPIRED,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.InvalidHandle => TRAP_INVALID_HANDLE,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return TsfgVal.undef();
    };
}

pub fn arenaSpanSet(handle: ?*anyopaque, span: TsfgScratchSpan, idx: u32, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    eng.rt.activeArena().scratchSpanSet(span, idx, val) catch |err| {
        const tc = switch (err) {
            error.SpanExpired => TRAP_SPAN_EXPIRED,
            error.SpanReadOnly => TRAP_SPAN_READONLY,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.InvalidHandle => TRAP_INVALID_HANDLE,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
    };
}

