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

pub const ABI_VERSION: u32 = 1;
pub const TsfgVal = core_rt.TsfgVal;
pub const TsfgAotShadowFrame = gc.CAotShadowFrame;
pub const TsfgStringView = core_rt.StringView;
pub const TsfgArenaMark = core_rt.ArenaMark;
pub const TsfgScratchSpan = core_rt.ScratchSpan;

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
        eng.hot.setHostApi(&rt_facade.HOST_API_TABLE);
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

