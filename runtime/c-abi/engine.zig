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
            .call_depth = if (self.aot.max_depth == 0) 64 else self.aot.max_depth,
        };
        if (self.aot.cur_depth == 0) {
            self.aot.trap_code = TRAP_NONE;
            self.aot.has_exc = false;
            self.aot.exc_val = TsfgVal.undef();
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
                self.aot.setTrap(mapTrapNameToCode(out.code, TRAP_INVALID_HANDLE));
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

fn invokeModuleFn(
    mh: *TsfgModule,
    fn_idx: u32,
    call_args: []const vm.TypedVal,
    out_val: ?*TsfgVal,
) i32 {
    const eng = mh.engine;
    if (out_val) |dst| dst.* = TsfgVal.undef();
    if (fn_idx >= mh.mod.functions.len) return -3;
    const is_reentrant_aot = (eng.aot.cur_depth > 0);
    if (is_reentrant_aot and eng.aot.trap_code != TRAP_NONE) {
        return @intFromEnum(vm.OutcomeStatus.trap);
    }
    const max_d = if (eng.aot.max_depth == 0) 64 else eng.aot.max_depth;
    const eff_depth = if (is_reentrant_aot) max_d -| eng.aot.cur_depth else max_d;
    if (eff_depth == 0) {
        eng.aot.setTrap(TRAP_DEPTH);
        return @intFromEnum(vm.OutcomeStatus.trap);
    }
    if (!is_reentrant_aot) {
        eng.aot.trap_code = TRAP_NONE;
        eng.aot.has_exc = false;
        eng.aot.exc_val = TsfgVal.undef();
    }
    const limits = vm.RequestLimits{
        .semantic_fuel = eng.aot.fuel,
        .call_depth = eff_depth,
    };
    const fid = mh.mod.functions[fn_idx].function_id;
    const out = if (mh.inst.depth > 0)
        mh.inst.callFunctionReentrant(fid, call_args, limits, null)
    else
        mh.inst.callFunction(fid, call_args, limits, null);
    eng.aot.fuel = out.fuel_remaining;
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
            eng.aot.setTrap(mapTrapNameToCode(out.code, TRAP_INVALID_HANDLE));
            return @intFromEnum(out.status);
        },
        .invalid_request => {
            return @intFromEnum(out.status);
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
    if (fn_idx >= mh.mod.functions.len) return -3;
    const pc = mh.mod.functions[fn_idx].param_count;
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
    const fn_idx = mh.mod.findExportByName(name_slice) orelse return -2;
    if (out_fn_idx) |dst| dst.* = fn_idx;
    return 0;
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
    const fn_idx = mh.mod.findExportByName(name_slice) orelse return -2;

    const n: usize = @intCast(argc);
    var stack_args: [64]vm.TypedVal = undefined;
    var heap_args: ?[]vm.TypedVal = null;
    defer if (heap_args) |ha| mh.engine.allocator.free(ha);
    const call_args: []vm.TypedVal = if (n <= stack_args.len)
        stack_args[0..n]
    else blk: {
        const ha = mh.engine.allocator.alloc(vm.TypedVal, n) catch {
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

