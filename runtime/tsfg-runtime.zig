// SPDX-License-Identifier: MIT
//! Unified Zero-Compiler-Dependency Cross-Platform `tsfg` Runtime Engine (`tsfg_runtime.lib`).
//! Consolidates ALL runtime subsystems into a single cohesive host library with C-ABI exports:
//!   - R04 Canonical Identity, Win64 ABI Validation & Versioned Protocols
//!   - R05 Predecoded Register Bytecode Verifier (v1/v2/v3), Contiguous-Frame `VmInstance`,
//!     Live Debug Hooks, Field/Method Inline Caches & Cross-Tier Bridges
//!   - R06 Incremental Generational Moving GC (Chained AOT Shadow Frames + ALL Managed Heap
//!     Objects + HandleTable + ValueArena + Capabilities)
//!   - R09 FunctionCell 3-Phase Hot-Reload Runtime & Transactional Schema Migration
//!   - R10 Dynamic Archetype ECS World & Persistent Work-Stealing CPU JobSystem
//!   - R11 Hardware-First Windows Vulkan 1.3 Compute Device & Async Kernel Hot-Reload
//!   - Real Win32 QPC Runtime Profiler (`tsfg-profiler.zig`)
//!   - Complete C-ABI AOT Runtime (`tsfg_rt_*`, `TsfgVal`, `TsfgAotShadowFrame`, `tsfg_rt_call_hot`)
const std = @import("std");

pub const r04_identity = @import("identity.zig");
pub const r04_abi = @import("abi.zig");
pub const r04_protocols = @import("protocols.zig");
pub const bytecode = @import("tsfg-bytecode.zig");
pub const vm = @import("tsfg-vm.zig");
pub const gc = @import("gen-gc.zig");
pub const core_rt = @import("tsfg-core-runtime.zig");
pub const platform = @import("tsfg-platform.zig");
pub const hot_reload = @import("hot-reload.zig");
pub const ecs = @import("ecs-jobs.zig");
pub const gpu = @import("vulkan-gpu.zig");
pub const profiler = @import("tsfg-profiler.zig");

pub const ABI_VERSION: u32 = 1;
pub const TsfgVal = core_rt.TsfgVal;
pub const TsfgAotShadowFrame = gc.CAotShadowFrame;
pub const TsfgStringView = core_rt.StringView;

pub const TsfgHotNativeFn = core_rt.TsfgHotNativeFn;
pub const TsfgHostApi = core_rt.TsfgHostApi;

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

/// Persistent AOT execution context attached to `TsfgEngine`, with live GC root hook
/// so AOT globals and active exception values survive moving young-gen GC cleanly!
pub const AotExecState = struct {
    fuel: u64 = 100_000,
    max_depth: u32 = 64,
    cur_depth: u32 = 0,
    trap_code: i32 = TRAP_NONE,
    has_exc: bool = false,
    exc_val: TsfgVal = TsfgVal.undef(),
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

    pub fn setTrap(self: *AotExecState, code: i32) void {
        if (self.trap_code == TRAP_NONE and code != TRAP_NONE) {
            self.trap_code = code;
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

/// Reusable loaded module + persistent VM instance handle for C-ABI callers.
pub const TsfgModule = struct {
    engine: *TsfgEngine,
    mod: *bytecode.VerifiedModule,
    inst: *vm.VmInstance,
};

/// Unified in-process tsfg Engine owning GC/Runtime, Hot-Reload FunctionCells,
/// AOT Execution Context, Dynamic ECS World, Work-Stealing JobSystem, optional Vulkan GPU Device,
/// and QPC Profiler.
pub const TsfgEngine = struct {
    allocator: std.mem.Allocator,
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
        eng.hot.setEngineHandle(eng);
        eng.hot.setHostApi(&HOST_API_TABLE);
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

    pub fn loadBytecodeInstance(self: *TsfgEngine, bytes: []const u8, expected_abi: ?[32]u8) !*vm.VmInstance {
        const mod_ptr = try self.allocator.create(bytecode.VerifiedModule);
        errdefer self.allocator.destroy(mod_ptr);
        mod_ptr.* = try bytecode.verifyAndPredecode(self.allocator, bytes, expected_abi);
        errdefer mod_ptr.deinit();
        try self.vm_modules.append(self.allocator, mod_ptr);

        const inst = try vm.VmInstance.create(self.rt, mod_ptr, &self.rt.capabilities, .{});
        errdefer inst.destroy();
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
        const pc = mod.functions[fn_idx].param_count;
        const args = [_]vm.TypedVal{ vm.TypedVal.fromI32(arg0), vm.TypedVal.fromI32(arg1) };
        const out = inst.callFunction(mod.functions[fn_idx].function_id, args[0..@min(pc, 2)], .{}, null);
        if (out.status != .ok) return .{ .status = @intFromEnum(out.status), .value = 0 };
        return .{ .status = 0, .value = out.value.asI32() };
    }

    pub fn exportChromeTraceJsonAlloc(self: *TsfgEngine, allocator: std.mem.Allocator) ![]u8 {
        return self.rt.trace.toChromeTraceJsonAlloc(allocator);
    }
};

// ============================================================================
// C-ABI Host & AOT Runtime Exports (`include/tsfg_runtime.h`)
// ============================================================================
var c_gpa = std.heap.DebugAllocator(.{}){};

inline fn unwrapEngine(handle: ?*anyopaque) ?*TsfgEngine {
    const raw = handle orelse return null;
    return @ptrCast(@alignCast(raw));
}

inline fn unwrapObj(ptr: ?*anyopaque) ?*gc.GcObject {
    const raw = ptr orelse return null;
    return @ptrCast(@alignCast(raw));
}

pub export fn tsfg_runtime_abi_version() callconv(.c) u32 {
    return ABI_VERSION;
}

pub export fn tsfg_engine_create(max_heap_bytes: usize, arena_bytes: usize, worker_threads: u32) callconv(.c) ?*anyopaque {
    const default_schema = "sha256:0000000000000000000000000000000000000000000000000000000000000000";
    const eng = TsfgEngine.create(
        c_gpa.allocator(),
        if (max_heap_bytes == 0) 16 * 1024 * 1024 else max_heap_bytes,
        if (arena_bytes == 0) 65536 else arena_bytes,
        if (worker_threads == 0) 4 else worker_threads,
        default_schema,
    ) catch return null;
    return eng;
}

pub export fn tsfg_engine_destroy(handle: ?*anyopaque) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    eng.destroy();
}

pub export fn tsfg_engine_enable_profiling(handle: ?*anyopaque, enabled: u8) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    eng.enableProfiling(enabled != 0);
}

/// Leak-free one-shot bytecode evaluation (destroys temporary VerifiedModule & VmInstance cleanly!).
pub export fn tsfg_engine_eval_i32(
    handle: ?*anyopaque,
    bc_ptr: [*]const u8,
    bc_len: usize,
    fn_idx: u32,
    arg0: i32,
    arg1: i32,
    out_val: *i32,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const res = eng.evalOneShotI32(bc_ptr[0..bc_len], fn_idx, arg0, arg1) catch return -4;
    if (res.status == 0) out_val.* = res.value;
    return res.status;
}

pub export fn tsfg_engine_load_module(handle: ?*anyopaque, bc_ptr: [*]const u8, bc_len: usize) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    const mod_ptr = eng.allocator.create(bytecode.VerifiedModule) catch return null;
    errdefer eng.allocator.destroy(mod_ptr);
    mod_ptr.* = bytecode.verifyAndPredecode(eng.allocator, bc_ptr[0..bc_len], null) catch return null;
    errdefer mod_ptr.deinit();
    const inst = vm.VmInstance.create(eng.rt, mod_ptr, &eng.rt.capabilities, .{}) catch return null;
    errdefer inst.destroy();
    const mh = eng.allocator.create(TsfgModule) catch return null;
    mh.* = .{ .engine = eng, .mod = mod_ptr, .inst = inst };
    return mh;
}

pub export fn tsfg_engine_unload_module(handle: ?*anyopaque, mod_handle: ?*anyopaque) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    const raw_m = mod_handle orelse return;
    const mh: *TsfgModule = @ptrCast(@alignCast(raw_m));
    mh.inst.destroy();
    mh.mod.deinit();
    eng.allocator.destroy(mh.mod);
    eng.allocator.destroy(mh);
}

pub export fn tsfg_module_eval_i32(
    mod_handle: ?*anyopaque,
    fn_idx: u32,
    arg0: i32,
    arg1: i32,
    out_val: *i32,
) callconv(.c) i32 {
    const raw_m = mod_handle orelse return -1;
    const mh: *TsfgModule = @ptrCast(@alignCast(raw_m));
    if (fn_idx >= mh.mod.functions.len) return -3;
    const pc = mh.mod.functions[fn_idx].param_count;
    const args = [_]vm.TypedVal{ vm.TypedVal.fromI32(arg0), vm.TypedVal.fromI32(arg1) };
    const out = mh.inst.callFunction(mh.mod.functions[fn_idx].function_id, args[0..@min(pc, 2)], .{}, null);
    if (out.status != .ok) return @intFromEnum(out.status);
    out_val.* = out.value.asI32();
    return 0;
}

// ----------------------------------------------------------------------------
// AOT Execution Context & Trap/Exception State
// ----------------------------------------------------------------------------
pub export fn tsfg_rt_reset_call(handle: ?*anyopaque, fuel: u64, max_depth: u32) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    eng.aot.fuel = fuel;
    eng.aot.max_depth = if (max_depth == 0) 64 else max_depth;
    eng.aot.trap_code = TRAP_NONE;
    eng.aot.has_exc = false;
    eng.aot.exc_val = TsfgVal.undef();
}

pub export fn tsfg_rt_enter_nested_budget(handle: ?*anyopaque, fuel: u64, rem_depth: u32) callconv(.c) u32 {
    const eng = unwrapEngine(handle) orelse return 64;
    const prev_max = eng.aot.max_depth;
    eng.aot.fuel = fuel;
    const capped = eng.aot.cur_depth +| rem_depth;
    eng.aot.max_depth = @min(prev_max, capped);
    return prev_max;
}

pub export fn tsfg_rt_leave_nested_budget(handle: ?*anyopaque, prev_max_depth: u32) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    eng.aot.max_depth = prev_max_depth;
}

pub export fn tsfg_rt_get_fuel(handle: ?*anyopaque) callconv(.c) u64 {
    const eng = unwrapEngine(handle) orelse return 0;
    return eng.aot.fuel;
}

pub export fn tsfg_rt_fuel_step(handle: ?*anyopaque, cost: u32) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return TRAP_INVALID_HANDLE;
    if (eng.aot.trap_code != TRAP_NONE) return eng.aot.trap_code;
    const c: u64 = cost;
    if (eng.aot.fuel < c) {
        eng.aot.fuel = 0;
        eng.aot.setTrap(TRAP_FUEL);
        return TRAP_FUEL;
    }
    eng.aot.fuel -= c;
    return TRAP_NONE;
}

pub export fn tsfg_rt_set_trap(handle: ?*anyopaque, trap_code: i32) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    eng.aot.setTrap(trap_code);
}

pub export fn tsfg_rt_get_trap(handle: ?*anyopaque) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return TRAP_INVALID_HANDLE;
    return eng.aot.trap_code;
}

pub export fn tsfg_rt_throw(handle: ?*anyopaque, payload: TsfgVal) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    eng.aot.has_exc = true;
    eng.aot.exc_val = payload;
}

pub export fn tsfg_rt_has_exc(handle: ?*anyopaque) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    return if (eng.aot.has_exc) 1 else 0;
}

pub export fn tsfg_rt_take_exc(handle: ?*anyopaque) callconv(.c) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    const out = eng.aot.exc_val;
    eng.aot.has_exc = false;
    eng.aot.exc_val = TsfgVal.undef();
    return out;
}

// ----------------------------------------------------------------------------
// GC & Shadow Frames
// ----------------------------------------------------------------------------
pub export fn tsfg_rt_push_shadow_frame(handle: ?*anyopaque, frame: ?*TsfgAotShadowFrame) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    const sf = frame orelse return;
    eng.rt.gc.pushCAotShadowFrame(sf);
}

pub export fn tsfg_rt_pop_shadow_frame(handle: ?*anyopaque, frame: ?*TsfgAotShadowFrame) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    const sf = frame orelse return;
    eng.rt.gc.popCAotShadowFrame(sf);
}

pub export fn tsfg_rt_gc_safepoint(handle: ?*anyopaque) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    eng.rt.gc.collectMinor() catch {
        eng.aot.setTrap(TRAP_OOM);
    };
}

// ----------------------------------------------------------------------------
// Managed Objects (with Write Barriers)
// ----------------------------------------------------------------------------
pub export fn tsfg_rt_alloc_obj(handle: ?*anyopaque, type_id: u64, scalar_fields: u32, ref_fields: u32) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const obj = eng.rt.gc.alloc(type_id, .class_instance, scalar_fields, ref_fields) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return obj;
}

pub export fn tsfg_rt_obj_type_id(obj_raw: ?*anyopaque) callconv(.c) u64 {
    const obj = unwrapObj(obj_raw) orelse return 0;
    return obj.type_id;
}

pub export fn tsfg_rt_obj_get_scalar(obj_raw: ?*anyopaque, idx: u32) callconv(.c) u64 {
    const obj = unwrapObj(obj_raw) orelse return 0;
    if (idx >= obj.scalars.len) return 0;
    return obj.scalars[idx];
}

pub export fn tsfg_rt_obj_set_scalar(obj_raw: ?*anyopaque, idx: u32, val: u64) callconv(.c) void {
    const obj = unwrapObj(obj_raw) orelse return;
    if (idx >= obj.scalars.len) return;
    obj.scalars[idx] = val;
}

pub export fn tsfg_rt_obj_get_ref(obj_raw: ?*anyopaque, idx: u32) callconv(.c) ?*anyopaque {
    const obj = unwrapObj(obj_raw) orelse return null;
    if (idx >= obj.edges.len) return null;
    return obj.edges[idx];
}

pub export fn tsfg_rt_obj_set_ref(handle: ?*anyopaque, obj_raw: ?*anyopaque, idx: u32, child_raw: ?*anyopaque) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    const obj = unwrapObj(obj_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    const child = unwrapObj(child_raw);
    eng.rt.gc.writeEdge(obj, idx, child) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_BOUNDS);
    };
}

// ----------------------------------------------------------------------------
// Managed Arrays under GenGc
// ----------------------------------------------------------------------------
pub export fn tsfg_rt_alloc_array(handle: ?*anyopaque, initial_len: u32) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const arr = eng.rt.allocArray(initial_len, initial_len) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return arr;
}

pub export fn tsfg_rt_array_len(arr_raw: ?*anyopaque) callconv(.c) u32 {
    const arr = unwrapObj(arr_raw) orelse return 0;
    if (arr.kind == .array_backing) return core_rt.R06Runtime.arrayLen(arr);
    if (arr.kind == .span_obj) return core_rt.R06Runtime.spanLen(arr) catch 0;
    return 0;
}

pub export fn tsfg_rt_array_get(handle: ?*anyopaque, arr_raw: ?*anyopaque, idx: u32) callconv(.c) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    const arr = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
    if (arr.kind == .span_obj) {
        return core_rt.R06Runtime.spanGet(arr, idx) catch |err| {
            const tc = switch (err) {
                error.SpanExpired => TRAP_SPAN_EXPIRED,
                error.IndexOutOfBounds => TRAP_BOUNDS,
                else => TRAP_INVALID_HANDLE,
            };
            eng.aot.setTrap(tc);
            return TsfgVal.undef();
        };
    }
    return core_rt.R06Runtime.arrayGet(arr, idx) catch |err| {
        const tc = switch (err) {
            error.IndexOutOfBounds => TRAP_BOUNDS,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return TsfgVal.undef();
    };
}

pub export fn tsfg_rt_array_set(handle: ?*anyopaque, arr_raw: ?*anyopaque, idx: u32, val: TsfgVal) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var arr_slot: ?*gc.GcObject = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    if (arr_slot.?.kind == .span_obj) {
        eng.rt.spanSet(arr_slot.?, idx, val) catch |err| {
            const tc = switch (err) {
                error.SpanExpired => TRAP_SPAN_EXPIRED,
                error.SpanReadOnly => TRAP_SPAN_READONLY,
                error.IndexOutOfBounds => TRAP_BOUNDS,
                error.OutOfMemory => TRAP_OOM,
                else => TRAP_INVALID_HANDLE,
            };
            eng.aot.setTrap(tc);
        };
        return;
    }
    eng.rt.arraySet(&arr_slot, idx, val) catch |err| {
        const tc = switch (err) {
            error.BorrowConflict => TRAP_BORROW_CONFLICT,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
    };
}

pub export fn tsfg_rt_array_push(handle: ?*anyopaque, arr_raw: ?*anyopaque, val: TsfgVal) callconv(.c) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    var arr_slot: ?*gc.GcObject = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return eng.rt.arrayPush(&arr_slot, val) catch |err| {
        const tc = switch (err) {
            error.BorrowConflict => TRAP_BORROW_CONFLICT,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return 0;
    };
}

pub export fn tsfg_rt_array_pop(handle: ?*anyopaque, arr_raw: ?*anyopaque) callconv(.c) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    const arr = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
    return eng.rt.arrayPop(arr) catch |err| {
        const tc = switch (err) {
            error.BorrowConflict => TRAP_BORROW_CONFLICT,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return TsfgVal.undef();
    };
}

pub export fn tsfg_rt_array_resize(handle: ?*anyopaque, arr_raw: ?*anyopaque, new_len: u32) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var arr_slot: ?*gc.GcObject = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.arrayResize(&arr_slot, new_len, null) catch |err| {
        const tc = switch (err) {
            error.BorrowConflict => TRAP_BORROW_CONFLICT,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
    };
}

// ----------------------------------------------------------------------------
// Managed Frame-Scoped Spans under GenGc (with Borrow Tracking)
// ----------------------------------------------------------------------------
pub export fn tsfg_rt_alloc_span(handle: ?*anyopaque, arr_raw: ?*anyopaque, start: u32, len: u32, is_mut: u32) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var arr_slot: ?*gc.GcObject = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    const sp = eng.rt.allocSpan(&arr_slot, start, len, is_mut != 0) catch |err| {
        const tc = switch (err) {
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return null;
    };
    return sp;
}

pub export fn tsfg_rt_span_release(handle: ?*anyopaque, span_raw: ?*anyopaque) callconv(.c) void {
    _ = unwrapEngine(handle) orelse return;
    const sp = unwrapObj(span_raw) orelse return;
    core_rt.R06Runtime.spanRelease(sp);
}

pub export fn tsfg_rt_span_len(handle: ?*anyopaque, span_raw: ?*anyopaque) callconv(.c) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const sp = unwrapObj(span_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return core_rt.R06Runtime.spanLen(sp) catch |err| {
        eng.aot.setTrap(if (err == error.SpanExpired) TRAP_SPAN_EXPIRED else TRAP_INVALID_HANDLE);
        return 0;
    };
}

pub export fn tsfg_rt_span_get(handle: ?*anyopaque, span_raw: ?*anyopaque, idx: u32) callconv(.c) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    const sp = unwrapObj(span_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
    return core_rt.R06Runtime.spanGet(sp, idx) catch |err| {
        const tc = switch (err) {
            error.SpanExpired => TRAP_SPAN_EXPIRED,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return TsfgVal.undef();
    };
}

pub export fn tsfg_rt_span_set(handle: ?*anyopaque, span_raw: ?*anyopaque, idx: u32, val: TsfgVal) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    const sp = unwrapObj(span_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.spanSet(sp, idx, val) catch |err| {
        const tc = switch (err) {
            error.SpanExpired => TRAP_SPAN_EXPIRED,
            error.SpanReadOnly => TRAP_SPAN_READONLY,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
    };
}

// ----------------------------------------------------------------------------
// Managed Canonical WTF-8 Strings under GenGc
// ----------------------------------------------------------------------------
pub export fn tsfg_rt_alloc_string_u16(handle: ?*anyopaque, units: ?[*]const u16, len: u32) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const slice: []const u16 = if (len == 0 or units == null) &.{} else units.?[0..len];
    const obj = eng.rt.allocStringU16(slice) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return obj;
}

pub export fn tsfg_rt_string_len(str_raw: ?*anyopaque) callconv(.c) u32 {
    const obj = unwrapObj(str_raw) orelse return 0;
    if (obj.kind != .string_obj) return 0;
    return core_rt.stringLenU16(obj);
}

pub export fn tsfg_rt_string_char_code_at(handle: ?*anyopaque, str_raw: ?*anyopaque, idx: u32) callconv(.c) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const obj = unwrapObj(str_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const cu = core_rt.stringCharCodeAt(obj, idx) catch {
        eng.aot.setTrap(TRAP_BOUNDS);
        return 0;
    };
    return cu;
}

pub export fn tsfg_rt_string_concat(handle: ?*anyopaque, a_raw: ?*anyopaque, b_raw: ?*anyopaque) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var a_slot: ?*gc.GcObject = unwrapObj(a_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    var b_slot: ?*gc.GcObject = unwrapObj(b_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.stringConcat(&a_slot, &b_slot) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub export fn tsfg_rt_string_slice(handle: ?*anyopaque, s_raw: ?*anyopaque, start: i32, end: i32) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var s_slot: ?*gc.GcObject = unwrapObj(s_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.stringSlice(&s_slot, start, end) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub export fn tsfg_rt_string_to_case(handle: ?*anyopaque, s_raw: ?*anyopaque, to_upper: i32) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var s_slot: ?*gc.GcObject = unwrapObj(s_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.stringCaseConvert(&s_slot, to_upper != 0) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub export fn tsfg_rt_console_write(handle: ?*anyopaque, str_raw: ?*anyopaque, level: i32) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    if (unwrapObj(str_raw)) |obj| {
        if (obj.kind == .string_obj) {
            platform.writeConsole(level, obj.bytes);
            platform.writeConsole(level, "\n");
            return;
        }
    }
    platform.writeConsole(level, "\n");
}

pub export fn tsfg_rt_string_to_strict_view(handle: ?*anyopaque, str_raw: ?*anyopaque, out_view: ?*TsfgStringView) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return TRAP_INVALID_HANDLE;
    const obj = unwrapObj(str_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TRAP_INVALID_HANDLE;
    };
    const sv = core_rt.stringToStrictView(obj) catch {
        eng.aot.setTrap(TRAP_INVALID_UTF8);
        return TRAP_INVALID_UTF8;
    };
    if (out_view) |dst| dst.* = sv;
    return TRAP_NONE;
}

pub export fn tsfg_rt_string_to_lossy_view(handle: ?*anyopaque, str_raw: ?*anyopaque) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var s_slot: ?*gc.GcObject = unwrapObj(str_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.stringToLossyUtf8(&s_slot) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub export fn tsfg_rt_string_view_byte_len(handle: ?*anyopaque, str_raw: ?*anyopaque) callconv(.c) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const obj = unwrapObj(str_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return core_rt.stringViewByteLen(obj) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
}

pub export fn tsfg_rt_string_view_byte_at(handle: ?*anyopaque, str_raw: ?*anyopaque, idx: i32) callconv(.c) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const obj = unwrapObj(str_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    if (idx < 0) {
        eng.aot.setTrap(TRAP_BOUNDS);
        return 0;
    }
    const b = core_rt.stringViewByteAt(obj, @intCast(idx)) catch |err| {
        eng.aot.setTrap(if (err == error.IndexOutOfBounds) TRAP_BOUNDS else TRAP_INVALID_HANDLE);
        return 0;
    };
    return b;
}

pub export fn tsfg_rt_map_entries(handle: ?*anyopaque, map_raw: ?*anyopaque) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var m_slot: ?*gc.GcObject = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.mapEntriesArray(&m_slot) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub export fn tsfg_rt_set_values(handle: ?*anyopaque, set_raw: ?*anyopaque) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var s_slot: ?*gc.GcObject = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.setValuesArray(&s_slot) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub export fn tsfg_rt_round_f16(val: f64) callconv(.c) f32 {
    @setFloatMode(.strict);
    const h: f16 = @floatCast(val);
    const f: f32 = @floatCast(h);
    if (std.math.isNan(f)) return @bitCast(@as(u32, 0x7FC0_0000));
    return f;
}

pub export fn tsfg_rt_f16_to_u16_bits(val: f32) callconv(.c) u32 {
    @setFloatMode(.strict);
    const h: f16 = @floatCast(val);
    const bits: u16 = @bitCast(h);
    return @as(u32, bits);
}

pub export fn tsfg_rt_u16_bits_to_f16(bits: u32) callconv(.c) f32 {
    @setFloatMode(.strict);
    const h: f16 = @bitCast(@as(u16, @truncate(bits)));
    const f: f32 = @floatCast(h);
    if (std.math.isNan(f)) return @bitCast(@as(u32, 0x7FC0_0000));
    return f;
}

pub export fn tsfg_rt_val_to_string_parts(handle: ?*anyopaque, tag: u16, payload: u64) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const obj = eng.rt.formatValToStringObj(.{ .tag = tag, .payload = payload }) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return obj;
}

pub export fn tsfg_rt_val_to_string(handle: ?*anyopaque, val: TsfgVal) callconv(.c) ?*anyopaque {
    return tsfg_rt_val_to_string_parts(handle, val.tag, val.payload);
}

// ----------------------------------------------------------------------------
// Managed Lexical Environments, Closures, Maps, Sets, and Globals under GenGc
// ----------------------------------------------------------------------------
pub export fn tsfg_rt_alloc_env(handle: ?*anyopaque, slot_count: u32, parent_raw: ?*anyopaque) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var parent_slot: ?*gc.GcObject = unwrapObj(parent_raw);
    const env = eng.rt.allocEnv(slot_count, &parent_slot) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return env;
}

pub export fn tsfg_rt_alloc_closure(handle: ?*anyopaque, fn_id: u32, env_raw: ?*anyopaque) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var env_slot: ?*gc.GcObject = unwrapObj(env_raw);
    const clean_id: u32 = fn_id & 0x7FFF_FFFF;
    const cl = eng.rt.allocClosure(clean_id, 0, &env_slot) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    cl.scalars[0] = @as(u64, clean_id) | 0x8000_0000;
    return cl;
}

pub export fn tsfg_rt_alloc_map(handle: ?*anyopaque) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    return eng.rt.allocMap() catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
}

pub export fn tsfg_rt_map_get(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal) callconv(.c) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
    return core_rt.R06Runtime.mapGet(m, key) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
}

pub export fn tsfg_rt_map_set(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal, val: TsfgVal) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var m_slot: ?*gc.GcObject = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.mapSet(&m_slot, key, val) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub export fn tsfg_rt_map_has(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const found = core_rt.R06Runtime.mapHas(m, key) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (found) 1 else 0;
}

pub export fn tsfg_rt_map_delete(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const removed = eng.rt.mapDelete(m, key) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (removed) 1 else 0;
}

pub export fn tsfg_rt_map_size(map_raw: ?*anyopaque) callconv(.c) u32 {
    const m = unwrapObj(map_raw) orelse return 0;
    if (m.kind != .map_obj) return 0;
    return core_rt.R06Runtime.mapSize(m);
}

pub export fn tsfg_rt_map_clear(handle: ?*anyopaque, map_raw: ?*anyopaque) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.mapClear(m) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub export fn tsfg_rt_alloc_set(handle: ?*anyopaque) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    return eng.rt.allocSet() catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
}

pub export fn tsfg_rt_set_add(handle: ?*anyopaque, set_raw: ?*anyopaque, val: TsfgVal) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var s_slot: ?*gc.GcObject = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.setAdd(&s_slot, val) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub export fn tsfg_rt_set_has(handle: ?*anyopaque, set_raw: ?*anyopaque, val: TsfgVal) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const s = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const found = core_rt.R06Runtime.setHas(s, val) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (found) 1 else 0;
}

pub export fn tsfg_rt_set_delete(handle: ?*anyopaque, set_raw: ?*anyopaque, val: TsfgVal) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const s = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const removed = eng.rt.setDelete(s, val) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (removed) 1 else 0;
}

pub export fn tsfg_rt_set_size(set_raw: ?*anyopaque) callconv(.c) u32 {
    const s = unwrapObj(set_raw) orelse return 0;
    if (s.kind != .set_obj) return 0;
    return core_rt.R06Runtime.setSize(s);
}

pub export fn tsfg_rt_set_clear(handle: ?*anyopaque, set_raw: ?*anyopaque) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    const s = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.setClear(s) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub export fn tsfg_rt_global_get(handle: ?*anyopaque, slot: u32) callconv(.c) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.hot.attached_vm) |vm_inst| {
        if (slot < vm_inst.globals.len) {
            if (slot >= vm_inst.global_init.len or !vm_inst.global_init[slot]) {
                eng.aot.setTrap(TRAP_TDZ);
                return TsfgVal.undef();
            }
            return vm_inst.globals[slot].toTsfgVal();
        }
        eng.aot.setTrap(TRAP_TDZ);
        return TsfgVal.undef();
    }
    if (slot >= eng.aot.global_init.items.len or !eng.aot.global_init.items[slot]) {
        eng.aot.setTrap(TRAP_TDZ);
        return TsfgVal.undef();
    }
    if (slot >= eng.aot.globals.items.len) {
        eng.aot.setTrap(TRAP_TDZ);
        return TsfgVal.undef();
    }
    return eng.aot.globals.items[slot];
}

pub export fn tsfg_rt_global_set(handle: ?*anyopaque, slot: u32, val: TsfgVal) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.hot.attached_vm) |vm_inst| {
        if (slot < vm_inst.globals.len) {
            vm_inst.globals[slot] = vm.TypedVal.fromTsfgVal(val);
            vm_inst.global_init[slot] = true;
        }
        return;
    }
    const needed: usize = @as(usize, slot) + 1;
    if (needed > eng.aot.globals.items.len) {
        const old_len = eng.aot.globals.items.len;
        eng.aot.globals.resize(eng.allocator, needed) catch {
            eng.aot.setTrap(TRAP_OOM);
            return;
        };
        @memset(eng.aot.globals.items[old_len..needed], TsfgVal.undef());
    }
    if (needed > eng.aot.global_init.items.len) {
        const old_init = eng.aot.global_init.items.len;
        eng.aot.global_init.resize(eng.allocator, needed) catch {
            eng.aot.setTrap(TRAP_OOM);
            return;
        };
        @memset(eng.aot.global_init.items[old_init..needed], false);
    }
    eng.aot.globals.items[slot] = val;
    eng.aot.global_init.items[slot] = true;
}

// ----------------------------------------------------------------------------
// Exact R01 Integer Division, Remainder, and Shift-Count Checks
// ----------------------------------------------------------------------------
pub export fn tsfg_rt_div_i32(handle: ?*anyopaque, a: i32, b: i32) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (b == 0) {
        eng.aot.setTrap(TRAP_DIVIDE_ZERO);
        return 0;
    }
    if (a == std.math.minInt(i32) and b == -1) return std.math.minInt(i32);
    return @divTrunc(a, b);
}

pub export fn tsfg_rt_rem_i32(handle: ?*anyopaque, a: i32, b: i32) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (b == 0) {
        eng.aot.setTrap(TRAP_REMAINDER_ZERO);
        return 0;
    }
    if (a == std.math.minInt(i32) and b == -1) return 0;
    return @rem(a, b);
}

pub export fn tsfg_rt_div_i64(handle: ?*anyopaque, a: i64, b: i64) callconv(.c) i64 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (b == 0) {
        eng.aot.setTrap(TRAP_DIVIDE_ZERO);
        return 0;
    }
    if (a == std.math.minInt(i64) and b == -1) return std.math.minInt(i64);
    return @divTrunc(a, b);
}

pub export fn tsfg_rt_rem_i64(handle: ?*anyopaque, a: i64, b: i64) callconv(.c) i64 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (b == 0) {
        eng.aot.setTrap(TRAP_REMAINDER_ZERO);
        return 0;
    }
    if (a == std.math.minInt(i64) and b == -1) return 0;
    return @rem(a, b);
}

pub export fn tsfg_rt_shift_check(handle: ?*anyopaque, count: i64, bit_width: u32) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (count < 0 or count >= @as(i64, bit_width)) {
        eng.aot.setTrap(TRAP_SHIFT_COUNT);
        return 0;
    }
    return 1;
}

// ----------------------------------------------------------------------------
// Unified FunctionCell Hot-Reload Dispatch
// ----------------------------------------------------------------------------
fn mapTrapNameToCode(code: []const u8, fallback: i32) i32 {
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
    if (std.mem.eql(u8, code, "r05-execution-abort-oom")) return TRAP_OOM;
    if (std.mem.eql(u8, code, "r01-t-invalid-handle")) return TRAP_INVALID_HANDLE;
    if (std.mem.eql(u8, code, "r01-t-remainder-zero")) return TRAP_REMAINDER_ZERO;
    if (std.mem.eql(u8, code, "r01-t-shift-count")) return TRAP_SHIFT_COUNT;
    if (std.mem.eql(u8, code, "r01-t-invalid-utf8")) return TRAP_INVALID_UTF8;
    return if (fallback != 0) fallback else TRAP_INVALID_HANDLE;
}

pub export fn tsfg_rt_register_hot_native(handle: ?*anyopaque, fn_id: u32, fn_ptr: ?TsfgHotNativeFn) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const clean_id = fn_id & 0x7FFF_FFFF;
    const fp = fn_ptr orelse {
        _ = eng.aot.hot_native_cells.remove(clean_id);
        return 0;
    };
    eng.aot.hot_native_cells.put(eng.allocator, clean_id, fp) catch return -2;
    return 0;
}

pub export fn tsfg_rt_register_dynamic_hot_fn(handle: ?*anyopaque, fn_ptr: ?TsfgHotNativeFn) callconv(.c) u32 {
    const eng = unwrapEngine(handle) orelse return 0xFFFF_FFFF;
    const fp = fn_ptr orelse return 0xFFFF_FFFF;
    return eng.hot.registerOrReuseDynamicHotNative(@ptrCast(fp)) catch 0xFFFF_FFFF;
}

pub export fn tsfg_rt_call_hot_local(
    handle: ?*anyopaque,
    fn_ptr: ?TsfgHotNativeFn,
    env_obj: ?*anyopaque,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32 {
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

pub export fn tsfg_rt_call_hot(
    handle: ?*anyopaque,
    fn_id: u32,
    env_obj: ?*anyopaque,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32 {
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
            eng.aot.setTrap(tc);
            return tc;
        }
    }

    eng.aot.setTrap(TRAP_INVALID_HANDLE);
    return TRAP_INVALID_HANDLE;
}

pub const HOST_API_TABLE = TsfgHostApi{
    .abi_version = core_rt.TSFG_HOST_API_ABI_VERSION,
    .struct_size = @sizeOf(TsfgHostApi),
    .reset_call = &tsfg_rt_reset_call,
    .get_fuel = &tsfg_rt_get_fuel,
    .fuel_step = &tsfg_rt_fuel_step,
    .set_trap = &tsfg_rt_set_trap,
    .get_trap = &tsfg_rt_get_trap,
    .throw_val = &tsfg_rt_throw,
    .has_exc = &tsfg_rt_has_exc,
    .take_exc = &tsfg_rt_take_exc,
    .push_shadow_frame = &tsfg_rt_push_shadow_frame,
    .pop_shadow_frame = &tsfg_rt_pop_shadow_frame,
    .gc_safepoint = &tsfg_rt_gc_safepoint,
    .alloc_obj = &tsfg_rt_alloc_obj,
    .obj_type_id = &tsfg_rt_obj_type_id,
    .obj_get_scalar = &tsfg_rt_obj_get_scalar,
    .obj_set_scalar = &tsfg_rt_obj_set_scalar,
    .obj_get_ref = &tsfg_rt_obj_get_ref,
    .obj_set_ref = &tsfg_rt_obj_set_ref,
    .alloc_array = &tsfg_rt_alloc_array,
    .array_len = &tsfg_rt_array_len,
    .array_get = &tsfg_rt_array_get,
    .array_set = &tsfg_rt_array_set,
    .array_push = &tsfg_rt_array_push,
    .array_pop = &tsfg_rt_array_pop,
    .array_resize = &tsfg_rt_array_resize,
    .alloc_span = &tsfg_rt_alloc_span,
    .span_release = &tsfg_rt_span_release,
    .span_len = &tsfg_rt_span_len,
    .span_get = &tsfg_rt_span_get,
    .span_set = &tsfg_rt_span_set,
    .alloc_string_u16 = &tsfg_rt_alloc_string_u16,
    .string_len = &tsfg_rt_string_len,
    .string_char_code_at = &tsfg_rt_string_char_code_at,
    .string_concat = &tsfg_rt_string_concat,
    .string_slice = &tsfg_rt_string_slice,
    .string_to_strict_view = &tsfg_rt_string_to_strict_view,
    .val_to_string_parts = &tsfg_rt_val_to_string_parts,
    .alloc_env = &tsfg_rt_alloc_env,
    .alloc_closure = &tsfg_rt_alloc_closure,
    .alloc_map = &tsfg_rt_alloc_map,
    .map_get = &tsfg_rt_map_get,
    .map_set = &tsfg_rt_map_set,
    .map_has = &tsfg_rt_map_has,
    .map_delete = &tsfg_rt_map_delete,
    .map_size = &tsfg_rt_map_size,
    .alloc_set = &tsfg_rt_alloc_set,
    .set_add = &tsfg_rt_set_add,
    .set_has = &tsfg_rt_set_has,
    .set_delete = &tsfg_rt_set_delete,
    .set_size = &tsfg_rt_set_size,
    .global_get = &tsfg_rt_global_get,
    .global_set = &tsfg_rt_global_set,
    .div_i32 = &tsfg_rt_div_i32,
    .rem_i32 = &tsfg_rt_rem_i32,
    .div_i64 = &tsfg_rt_div_i64,
    .rem_i64 = &tsfg_rt_rem_i64,
    .shift_check = &tsfg_rt_shift_check,
    .register_hot_native = &tsfg_rt_register_hot_native,
    .register_dynamic_hot_fn = &tsfg_rt_register_dynamic_hot_fn,
    .call_hot = &tsfg_rt_call_hot,
    .map_clear = &tsfg_rt_map_clear,
    .set_clear = &tsfg_rt_set_clear,
    .enter_nested_budget = &tsfg_rt_enter_nested_budget,
    .leave_nested_budget = &tsfg_rt_leave_nested_budget,
    .call_hot_local = &tsfg_rt_call_hot_local,
    .string_to_case = &tsfg_rt_string_to_case,
    .console_write = &tsfg_rt_console_write,
    .string_view_byte_len = &tsfg_rt_string_view_byte_len,
    .string_view_byte_at = &tsfg_rt_string_view_byte_at,
    .string_to_lossy_view = &tsfg_rt_string_to_lossy_view,
    .map_entries = &tsfg_rt_map_entries,
    .set_values = &tsfg_rt_set_values,
    .round_f16 = &tsfg_rt_round_f16,
    .f16_to_u16_bits = &tsfg_rt_f16_to_u16_bits,
    .u16_bits_to_f16 = &tsfg_rt_u16_bits_to_f16,
};

// ============================================================================
// Embedded Unified Engine + C-ABI + Moving-GC Shadow Frame + Leak-Free Tests
// ============================================================================
test "Unified TsfgEngine: persistent multi-frame VM + GC relocation + ECS + Profiler in ONE process" {
    const alloc = std.testing.allocator;
    const schema = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 2, schema);
    defer eng.destroy();
    eng.enableProfiling(true);

    var fid0: [32]u8 = [_]u8{0} ** 32;
    fid0[0] = 1;
    var fid1: [32]u8 = [_]u8{0} ** 32;
    fid1[0] = 2;

    const bytes = try bytecode.encodeModule(alloc, .{
        .module_id = [_]u8{7} ** 32,
        .abi_hash = [_]u8{8} ** 32,
        .static_schema_hash = [_]u8{9} ** 32,
        .global_count = 1,
        .functions = &.{
            .{
                .function_id = fid0,
                .param_count = 1,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .new_obj, .dst = 1, .a = 2, .b = 0, .imm32 = 10 },
                    .{ .op = .field_set, .a = 1, .b = 0, .dst = 0, .imm32 = 0 },
                    .{ .op = .global_set, .a = 1, .imm32 = 0 },
                    .{ .op = .ret, .a = 0 },
                },
            },
            .{
                .function_id = fid1,
                .param_count = 1,
                .reg_count = 5,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .global_get, .dst = 1, .imm32 = 0 },
                    .{ .op = .gc_safepoint },
                    .{ .op = .field_get, .dst = 2, .a = 1, .b = 0, .imm32 = 1 },
                    .{ .op = .add_i32, .dst = 3, .a = 2, .b = 0 },
                    .{ .op = .field_set, .a = 1, .b = 0, .dst = 3, .imm32 = 1 },
                    .{ .op = .ret, .a = 3 },
                },
            },
        },
    });
    defer alloc.free(bytes);

    const inst = try eng.loadBytecodeInstance(bytes, null);
    const r0 = inst.callFunction(fid0, &.{vm.TypedVal.fromI32(40)}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, r0.status);

    try eng.rt.gc.collectMinor();
    try std.testing.expect(eng.rt.gc.stats.objects_relocated >= 1);

    const r1 = inst.callFunction(fid1, &.{vm.TypedVal.fromI32(2)}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, r1.status);
    try std.testing.expectEqual(@as(i32, 42), r1.value.asI32());

    const r2 = inst.callFunction(fid1, &.{vm.TypedVal.fromI32(8)}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, r2.status);
    try std.testing.expectEqual(@as(i32, 50), r2.value.asI32());

    const trace_json = try eng.exportChromeTraceJsonAlloc(alloc);
    defer alloc.free(trace_json);
    try std.testing.expect(std.mem.indexOf(u8, trace_json, "\"gc_minor\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace_json, "\"vm_call\"") != null);
}

test "C-ABI tsfg_rt_*: AotShadowFrame moving-GC relocation, WTF-8 strings, collections, R01 div/rem/shift, call_hot, and leak-free eval_i32" {
    const alloc = std.testing.allocator;
    const schema = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 32768, 2, schema);
    defer eng.destroy();
    const h: ?*anyopaque = eng;

    // 1. Leak-free `tsfg_engine_eval_i32`: run 100 one-shot evals and verify vm_modules/vm_instances stay 0!
    var fid: [32]u8 = [_]u8{0} ** 32;
    fid[0] = 9;
    const bc_bytes = try bytecode.encodeModule(alloc, .{
        .module_id = [_]u8{3} ** 32,
        .abi_hash = [_]u8{4} ** 32,
        .static_schema_hash = [_]u8{5} ** 32,
        .functions = &.{.{
            .function_id = fid,
            .param_count = 2,
            .reg_count = 4,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
                .{ .op = .ret, .a = 2 },
            },
        }},
    });
    defer alloc.free(bc_bytes);

    for (0..100) |iter| {
        var out_i32: i32 = 0;
        const st = tsfg_engine_eval_i32(h, bc_bytes.ptr, bc_bytes.len, 0, @intCast(iter), 7, &out_i32);
        try std.testing.expectEqual(@as(i32, 0), st);
        try std.testing.expectEqual(@as(i32, @intCast(iter + 7)), out_i32);
    }
    try std.testing.expectEqual(@as(usize, 0), eng.vm_modules.items.len);
    try std.testing.expectEqual(@as(usize, 0), eng.vm_instances.items.len);

    // Reusable TsfgModuleHandle API
    const mh = tsfg_engine_load_module(h, bc_bytes.ptr, bc_bytes.len).?;
    defer tsfg_engine_unload_module(h, mh);
    var reused_out: i32 = 0;
    try std.testing.expectEqual(@as(i32, 0), tsfg_module_eval_i32(mh, 0, 20, 22, &reused_out));
    try std.testing.expectEqual(@as(i32, 42), reused_out);

    // 2. AotShadowFrame moving-GC relocation of objects, arrays, strings, maps, sets!
    tsfg_rt_reset_call(h, 1000, 32);
    var shadow_slots: [5]TsfgVal align(8) = [_]TsfgVal{TsfgVal.undef()} ** 5;
    var sf = TsfgAotShadowFrame{
        .code_id = 0, // packed TsfgVal frame mode
        .pc_offset = 0,
        .reserved = 0,
        .frame_mem = std.mem.sliceAsBytes(&shadow_slots).ptr,
        .frame_len = @sizeOf(@TypeOf(shadow_slots)),
        .prev = null,
    };
    tsfg_rt_push_shadow_frame(h, &sf);
    defer tsfg_rt_pop_shadow_frame(h, &sf);

    const obj0 = tsfg_rt_alloc_obj(h, 77, 2, 1).?;
    tsfg_rt_obj_set_scalar(obj0, 0, 0x1234);
    const arr0 = tsfg_rt_alloc_array(h, 0).?;
    _ = tsfg_rt_array_push(h, arr0, TsfgVal.fromI32(99));
    const u16_hi = [_]u16{ 'A', 0xD800 }; // lone surrogate preserved losslessly!
    const str0 = tsfg_rt_alloc_string_u16(h, &u16_hi, u16_hi.len).?;
    const map0 = tsfg_rt_alloc_map(h).?;
    const set0 = tsfg_rt_alloc_set(h).?;

    shadow_slots[0] = TsfgVal.fromManaged(core_rt.TAG_REF, @ptrCast(@alignCast(obj0)));
    shadow_slots[1] = TsfgVal.fromManaged(core_rt.TAG_ARRAY, @ptrCast(@alignCast(arr0)));
    shadow_slots[2] = TsfgVal.fromManaged(core_rt.TAG_STRING, @ptrCast(@alignCast(str0)));
    shadow_slots[3] = TsfgVal.fromManaged(core_rt.TAG_MAP, @ptrCast(@alignCast(map0)));
    shadow_slots[4] = TsfgVal.fromManaged(core_rt.TAG_SET, @ptrCast(@alignCast(set0)));

    tsfg_rt_map_set(h, map0, shadow_slots[2], TsfgVal.fromI32(555));
    tsfg_rt_set_add(h, set0, TsfgVal.fromI32(888));

    const before_obj = shadow_slots[0].payload;
    const before_arr = shadow_slots[1].payload;
    const before_str = shadow_slots[2].payload;
    const before_map = shadow_slots[3].payload;
    const before_set = shadow_slots[4].payload;

    // Trigger moving minor GC through C-ABI safepoint!
    tsfg_rt_gc_safepoint(h);

    // Every young object MUST have genuinely relocated to a fresh address!
    try std.testing.expect(shadow_slots[0].payload != before_obj);
    try std.testing.expect(shadow_slots[1].payload != before_arr);
    try std.testing.expect(shadow_slots[2].payload != before_str);
    try std.testing.expect(shadow_slots[3].payload != before_map);
    try std.testing.expect(shadow_slots[4].payload != before_set);

    // Every relocated object's contents & strict-UTF8 rejection MUST be intact!
    try std.testing.expectEqual(@as(u64, 0x1234), tsfg_rt_obj_get_scalar(shadow_slots[0].asGcPtr().?, 0));
    try std.testing.expectEqual(@as(i32, 99), tsfg_rt_array_get(h, shadow_slots[1].asGcPtr().?, 0).asI32());
    try std.testing.expectEqual(@as(u32, 2), tsfg_rt_string_len(shadow_slots[2].asGcPtr().?));
    try std.testing.expectEqual(@as(u32, 0xD800), tsfg_rt_string_char_code_at(h, shadow_slots[2].asGcPtr().?, 1));
    try std.testing.expectEqual(@as(i32, 555), tsfg_rt_map_get(h, shadow_slots[3].asGcPtr().?, shadow_slots[2]).asI32());
    try std.testing.expectEqual(@as(i32, 1), tsfg_rt_set_has(h, shadow_slots[4].asGcPtr().?, TsfgVal.fromI32(888)));

    // Lone surrogate fails strict StringView with TRAP_INVALID_UTF8!
    var sv: TsfgStringView = undefined;
    try std.testing.expectEqual(TRAP_INVALID_UTF8, tsfg_rt_string_to_strict_view(h, shadow_slots[2].asGcPtr().?, &sv));
    try std.testing.expectEqual(TRAP_INVALID_UTF8, tsfg_rt_get_trap(h));

    // 3. Exact R01 div / rem / shift checks (MIN / -1 == MIN, MIN % -1 == 0, /0, %0, shift OOB)
    tsfg_rt_reset_call(h, 100, 32);
    try std.testing.expectEqual(std.math.minInt(i32), tsfg_rt_div_i32(h, std.math.minInt(i32), -1));
    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_rem_i32(h, std.math.minInt(i32), -1));
    try std.testing.expectEqual(std.math.minInt(i64), tsfg_rt_div_i64(h, std.math.minInt(i64), -1));
    try std.testing.expectEqual(@as(i64, 0), tsfg_rt_rem_i64(h, std.math.minInt(i64), -1));
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));
    try std.testing.expectEqual(@as(i32, 1), tsfg_rt_shift_check(h, 31, 32));
    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_shift_check(h, 32, 32));
    try std.testing.expectEqual(TRAP_SHIFT_COUNT, tsfg_rt_get_trap(h));

    tsfg_rt_reset_call(h, 100, 32);
    _ = tsfg_rt_div_i32(h, 10, 0);
    try std.testing.expectEqual(TRAP_DIVIDE_ZERO, tsfg_rt_get_trap(h));

    tsfg_rt_reset_call(h, 100, 32);
    _ = tsfg_rt_rem_i32(h, 10, 0);
    try std.testing.expectEqual(TRAP_REMAINDER_ZERO, tsfg_rt_get_trap(h));

    // 4. Unified `tsfg_rt_call_hot` via `TsfgHotNativeFn` + live hot swap!
    tsfg_rt_reset_call(h, 100, 32);
    const HotFns = struct {
        fn v1(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            if (out) |o| o.* = TsfgVal.fromI32(x + 10);
            return 0;
        }
        fn v2(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            if (out) |o| o.* = TsfgVal.fromI32(x * 10);
            return 0;
        }
    };
    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_register_hot_native(h, 42, &HotFns.v1));
    const call_args = [_]TsfgVal{TsfgVal.fromI32(5)};
    var hot_out: TsfgVal = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_call_hot(h, 42, null, &call_args, 1, &hot_out));
    try std.testing.expectEqual(@as(i32, 15), hot_out.asI32());
    // Hot-replace cell 42 with v2
    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_register_hot_native(h, 42, &HotFns.v2));
    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_call_hot(h, 42, null, &call_args, 1, &hot_out));
    try std.testing.expectEqual(@as(i32, 50), hot_out.asI32());

    // 5. Real Span borrow tracking, readonly/expired traps, and array_resize via C-ABI
    tsfg_rt_reset_call(h, 100, 32);
    const sp_arr = tsfg_rt_alloc_array(h, 0).?;
    _ = tsfg_rt_array_push(h, sp_arr, TsfgVal.fromI32(10));
    _ = tsfg_rt_array_push(h, sp_arr, TsfgVal.fromI32(20));
    _ = tsfg_rt_array_push(h, sp_arr, TsfgVal.fromI32(30));

    const ro_sp = tsfg_rt_alloc_span(h, sp_arr, 1, 2, 0).?;
    try std.testing.expectEqual(@as(u32, 2), tsfg_rt_span_len(h, ro_sp));
    try std.testing.expectEqual(@as(i32, 20), tsfg_rt_span_get(h, ro_sp, 0).asI32());
    try std.testing.expectEqual(@as(i32, 30), tsfg_rt_array_get(h, ro_sp, 1).asI32());

    // Structural push during active borrow MUST trap TRAP_BORROW_CONFLICT!
    _ = tsfg_rt_array_push(h, sp_arr, TsfgVal.fromI32(40));
    try std.testing.expectEqual(TRAP_BORROW_CONFLICT, tsfg_rt_get_trap(h));

    // Readonly write MUST trap TRAP_SPAN_READONLY!
    tsfg_rt_reset_call(h, 100, 32);
    tsfg_rt_span_set(h, ro_sp, 0, TsfgVal.fromI32(99));
    try std.testing.expectEqual(TRAP_SPAN_READONLY, tsfg_rt_get_trap(h));

    // Release span -> expired span traps TRAP_SPAN_EXPIRED, while array push & resize succeed!
    tsfg_rt_reset_call(h, 100, 32);
    tsfg_rt_span_release(h, ro_sp);
    _ = tsfg_rt_span_get(h, ro_sp, 0);
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_get_trap(h));

    tsfg_rt_reset_call(h, 100, 32);
    _ = tsfg_rt_array_push(h, sp_arr, TsfgVal.fromI32(40));
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));
    try std.testing.expectEqual(@as(u32, 4), tsfg_rt_array_len(sp_arr));
    tsfg_rt_array_resize(h, sp_arr, 2);
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));
    try std.testing.expectEqual(@as(u32, 2), tsfg_rt_array_len(sp_arr));
    try std.testing.expectEqual(@as(i32, 20), tsfg_rt_array_get(h, sp_arr, 1).asI32());
    tsfg_rt_array_resize(h, sp_arr, 5);
    try std.testing.expectEqual(TRAP_BOUNDS, tsfg_rt_get_trap(h));
}
