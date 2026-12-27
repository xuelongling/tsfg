// SPDX-License-Identifier: MIT
//! Zero-Copy Bidirectional Cross-Tier Thunks (`AOT -> VM`, `VM -> AOT`, `VM -> VM`).
//! Executes directly on ONE shared `R06Runtime` (`GenGc` + `ValueArena`) with zero string
//! re-encoding and zero deep-copy marshaling of arrays, packed `Array<u8>`, `@value` boxes,
//! `Span<T>`, `Map`/`Set`, closures, or value-plane handles (`ScratchSpan`/`Vec*`/`Byte*`).
//!
//! Guarantees across arbitrary alternating `AOT -> VM -> AOT -> VM` recursion:
//!   - Moving young-gen GC safety via `LocalRootSliceHook` (relocates `env_slot`, `args`, `out_val`).
//!   - Exact lexical environment ABI alignment (`env_obj <-> r0` shift).
//!   - Single shared semantic fuel counter (`eng.aot.fuel <-> vm_inst.fuel`) and combined depth cap.
//!   - Lossless managed exception (`throw` / `try-catch`) and trap + mixed backtrace propagation.
const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const vm = @import("../tsfg-vm.zig");
const gc = @import("../gen-gc.zig");
const core_rt = @import("../tsfg-core-runtime.zig");
const reg_mod = @import("registry.zig");
const c_eng = @import("../c-abi/engine.zig");

pub const TsfgVal = core_rt.TsfgVal;
pub const TsfgHotNativeFn = core_rt.TsfgHotNativeFn;
pub const TsfgUnboxedNativeFn = core_rt.TsfgUnboxedNativeFn;
pub const CrossTierFnCell = reg_mod.CrossTierFnCell;
pub const TsfgEngine = c_eng.TsfgEngine;

pub fn visitTsfgValSlice(
    slice: []TsfgVal,
    updater: *const fn (*gc.GenGc, *?*gc.GcObject) gc.GcError!void,
    gc_inst: *gc.GenGc,
) gc.GcError!void {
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

/// Stack-allocated GC handle hook keeping `env_ptr`, `slice` arguments, and optional `out_slot`
/// relocated in place across moving young-generation evacuations during cross-tier calls.
pub const LocalRootSliceHook = struct {
    env_ptr: ?*?*gc.GcObject = null,
    slice: []TsfgVal = &.{},
    out_slot: ?*TsfgVal = null,

    pub fn visit(
        ctx: *anyopaque,
        updater: *const fn (*gc.GenGc, *?*gc.GcObject) gc.GcError!void,
        gc_inst: *gc.GenGc,
    ) gc.GcError!void {
        const h: *@This() = @ptrCast(@alignCast(ctx));
        if (h.env_ptr) |ep| {
            if (ep.* != null) try updater(gc_inst, ep);
        }
        try visitTsfgValSlice(h.slice, updater, gc_inst);
        if (h.out_slot) |ov| {
            if (ov.isManaged()) {
                var p = ov.asGcPtr();
                if (p != null) {
                    try updater(gc_inst, &p);
                    ov.* = ov.withGcPtr(p);
                }
            }
        }
    }
};

/// Stack-fast (<= 64 args) / heap-fallback rooted argument buffer for cross-tier calls.
pub const RootedArgs = struct {
    stack_buf: [64]TsfgVal = undefined,
    heap_buf: ?[]TsfgVal = null,
    env_slot: ?*gc.GcObject = null,
    hook: LocalRootSliceHook = .{},
    hooked: bool = false,
    ptr: ?[*]const TsfgVal = null,
    len: usize = 0,

    fn allocBuf(self: *RootedArgs, eng: *TsfgEngine, n: usize) ?[]TsfgVal {
        if (n <= self.stack_buf.len) return self.stack_buf[0..n];
        const ha = eng.allocator.alloc(TsfgVal, n) catch return null;
        self.heap_buf = ha;
        return ha;
    }

    fn attach(self: *RootedArgs, eng: *TsfgEngine, slice: []TsfgVal, out_slot: ?*TsfgVal) bool {
        self.hook = .{
            .env_ptr = if (self.env_slot != null) &self.env_slot else null,
            .slice = slice,
            .out_slot = out_slot,
        };
        eng.rt.gc.registerHandleHook(.{
            .ctx = &self.hook,
            .visit_fn = &LocalRootSliceHook.visit,
        }) catch {
            self.hooked = false;
            return false;
        };
        self.hooked = true;
        return true;
    }

    pub fn prepareRaw(self: *RootedArgs, eng: *TsfgEngine, args_ptr: ?[*]const TsfgVal, argc: u32) bool {
        return self.prepareRawWithEnvAndOut(eng, null, args_ptr, argc, null);
    }

    pub fn prepareRawWithEnvAndOut(
        self: *RootedArgs,
        eng: *TsfgEngine,
        env_obj: ?*gc.GcObject,
        args_ptr: ?[*]const TsfgVal,
        argc: u32,
        out_slot: ?*TsfgVal,
    ) bool {
        const n: usize = @intCast(argc);
        self.len = n;
        self.ptr = args_ptr;
        self.env_slot = env_obj;
        var has_managed = (env_obj != null);
        if (n > 0 and args_ptr != null) {
            for (0..n) |i| {
                if (args_ptr.?[i].isManaged()) {
                    has_managed = true;
                    break;
                }
            }
        }
        if (!has_managed and out_slot == null) return true;
        const slice = if (n > 0 and args_ptr != null) (self.allocBuf(eng, n) orelse return false) else self.stack_buf[0..0];
        if (n > 0 and args_ptr != null) {
            for (0..n) |i| slice[i] = args_ptr.?[i];
            self.ptr = slice.ptr;
        }
        return self.attach(eng, slice, out_slot);
    }

    pub fn prepareTyped(
        self: *RootedArgs,
        eng: *TsfgEngine,
        env_obj: ?*gc.GcObject,
        args: []const vm.TypedVal,
    ) bool {
        return self.prepareTypedWithOut(eng, env_obj, args, null);
    }

    pub fn prepareTypedWithOut(
        self: *RootedArgs,
        eng: *TsfgEngine,
        env_obj: ?*gc.GcObject,
        args: []const vm.TypedVal,
        out_slot: ?*TsfgVal,
    ) bool {
        const slice = self.allocBuf(eng, args.len) orelse return false;
        var has_managed = (env_obj != null);
        for (args, 0..) |a, i| {
            slice[i] = a.toTsfgVal();
            if (slice[i].isManaged()) has_managed = true;
        }
        self.len = slice.len;
        self.env_slot = env_obj;
        if (has_managed or out_slot != null) {
            if (!self.attach(eng, slice, out_slot)) return false;
        }
        self.ptr = if (slice.len > 0) slice.ptr else null;
        return true;
    }

    pub fn deinit(self: *RootedArgs, eng: *TsfgEngine) void {
        if (self.hooked) {
            eng.rt.gc.unregisterHandleHook(&self.hook);
            self.hooked = false;
        }
        if (self.heap_buf) |ha| {
            eng.allocator.free(ha);
            self.heap_buf = null;
        }
    }
};

/// Zero-copy `AOT -> VM` cross-tier thunk:
///   - Places `env_obj` into VM register `r0` whenever `env_obj != null` or `cell.env_param_shift`
///     (and `param_count >= 1`), placing user args at `r1..`, padding omitted optional params with
///     `TypedVal.undef()`, and clamping excess args to `func.param_count`.
///   - Passes all `*GcObject` pointers and value-plane handles verbatim (zero copy).
///   - Synchronizes `eng.aot.fuel <-> vm_inst.fuel`, enforces combined depth limits, bridges
///     managed exceptions, and merges VM `TSFGDBG1` frames into `eng.aot.last_trap_frames`.
/// Returns `0` on success, `1` on managed exception (`eng.aot.has_exc == true`), or a positive
/// `TRAP_*` code on trap/abort.
pub fn aotToVmThunk(
    eng: *TsfgEngine,
    cell: CrossTierFnCell,
    env_obj: ?*anyopaque,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) i32 {
    if (out_val) |dst| dst.* = TsfgVal.undef();
    if (cell.tier != .vm or !cell.active) {
        eng.aot.setTrap(c_eng.TRAP_INVALID_HANDLE);
        return c_eng.TRAP_INVALID_HANDLE;
    }
    const vm_mod = cell.vm_mod orelse {
        eng.aot.setTrap(c_eng.TRAP_INVALID_HANDLE);
        return c_eng.TRAP_INVALID_HANDLE;
    };
    const vm_inst = cell.vm_inst orelse {
        eng.aot.setTrap(c_eng.TRAP_INVALID_HANDLE);
        return c_eng.TRAP_INVALID_HANDLE;
    };
    if (cell.local_fn_idx >= vm_mod.functions.len) {
        eng.aot.setTrap(c_eng.TRAP_INVALID_HANDLE);
        return c_eng.TRAP_INVALID_HANDLE;
    }

    const max_d = if (eng.aot.max_depth == 0) @as(u32, 64) else eng.aot.max_depth;
    const vm_depth = c_eng.activeVmDepth(eng, vm_inst);
    const used_depth = eng.aot.cur_depth +| vm_depth;
    if (used_depth >= max_d) {
        eng.aot.recordTrapInfo(c_eng.TRAP_DEPTH, 0, 0, 0, vm_mod.functions[cell.local_fn_idx].name);
        eng.aot.setTrap(c_eng.TRAP_DEPTH);
        return c_eng.TRAP_DEPTH;
    }
    const rem_depth = max_d -| used_depth;

    const func = &vm_mod.functions[cell.local_fn_idx];
    const env_gc = c_eng.unwrapObj(env_obj);
    const argc_usize: usize = @intCast(argc);
    const prepend_env = (func.param_count >= 1) and (env_gc != null or cell.env_param_shift);
    const target_n: usize = func.param_count;

    var stack_typed: [65]vm.TypedVal = undefined;
    var heap_typed: ?[]vm.TypedVal = null;
    defer if (heap_typed) |ht| eng.allocator.free(ht);

    const call_args: []vm.TypedVal = if (target_n <= stack_typed.len)
        stack_typed[0..target_n]
    else blk: {
        const ht = eng.allocator.alloc(vm.TypedVal, target_n) catch {
            eng.aot.recordTrapInfo(c_eng.TRAP_OOM, 0, 0, 0, func.name);
            eng.aot.setTrap(c_eng.TRAP_OOM);
            return c_eng.TRAP_OOM;
        };
        heap_typed = ht;
        break :blk ht;
    };

    var dst_idx: usize = 0;
    if (prepend_env and dst_idx < target_n) {
        call_args[0] = if (env_gc) |e| vm.TypedVal.fromObj(e) else vm.TypedVal.nullVal();
        dst_idx = 1;
    }
    if (args_ptr) |ap| {
        const copy_n = @min(argc_usize, target_n -| dst_idx);
        for (0..copy_n) |k| {
            call_args[dst_idx] = vm.TypedVal.fromTsfgVal(ap[k]);
            dst_idx += 1;
        }
    }
    while (dst_idx < target_n) : (dst_idx += 1) {
        call_args[dst_idx] = vm.TypedVal.undef();
    }

    const limits = vm.RequestLimits{
        .semantic_fuel = eng.aot.fuel,
        .physical_instructions = @max(@as(u64, 10_000_000), eng.aot.fuel *| 64),
        .call_depth = rem_depth,
    };

    var saved_vm_max_depth: u32 = 0;
    var vm_depth_capped = false;
    if (vm_inst.depth > 0) {
        vm_inst.fuel = eng.aot.fuel;
        saved_vm_max_depth = vm_inst.limits.call_depth;
        vm_inst.limits.call_depth = @min(saved_vm_max_depth, vm_inst.depth +| rem_depth);
        vm_depth_capped = true;
    }
    defer if (vm_depth_capped) {
        vm_inst.limits.call_depth = saved_vm_max_depth;
    };

    eng.rt.gc.flushAotNurseryAccounting();
    eng.rt.gc.refreshAotNurseryLimit();
    const res = vm_inst.callFunctionInModuleReentrant(vm_mod, cell.local_fn_idx, call_args, limits, null);
    eng.rt.gc.flushAotNurseryAccounting();
    eng.rt.gc.refreshAotNurseryLimit();
    eng.aot.fuel = res.fuel_remaining;
    if (vm_inst.depth > 0) {
        vm_inst.fuel = eng.aot.fuel;
    }

    switch (res.status) {
        .ok => {
            if (out_val) |dst| dst.* = res.value.toTsfgVal();
            return 0;
        },
        .managed_exception => {
            eng.aot.has_exc = true;
            eng.aot.exc_val = res.value.toTsfgVal();
            return 1;
        },
        .trap, .execution_abort => {
            const tc = c_eng.mapTrapNameToCode(res.code, c_eng.TRAP_INVALID_HANDLE);
            c_eng.recordVmTrapOutcome(&eng.aot, vm_mod, cell.local_fn_idx, &res, tc);
            eng.aot.setTrap(tc);
            return tc;
        },
        .invalid_request => {
            eng.aot.recordTrapInfo(c_eng.TRAP_INVALID_HANDLE, 0, 0, 0, func.name);
            eng.aot.setTrap(c_eng.TRAP_INVALID_HANDLE);
            return c_eng.TRAP_INVALID_HANDLE;
        },
    }
}

/// Zero-copy `VM -> AOT` native call adapter supporting optional `r0 -> env_obj` shift,
/// `LocalRootSliceHook` moving-GC rooting, shared semantic fuel, combined depth cap,
/// managed exception pass-through, and mixed trap-frame preservation.
pub fn invokeNativeFnFromVm(
    eng: *TsfgEngine,
    vm_inst: *vm.VmInstance,
    native_fn: TsfgHotNativeFn,
    env_obj: ?*gc.GcObject,
    args: []const vm.TypedVal,
    env_param_shift: bool,
) vm.HotDispatchResult {
    if (vm_inst.depth >= vm_inst.limits.call_depth) {
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-depth" };
    }
    const rem_depth = vm_inst.limits.call_depth -| vm_inst.depth;
    if (rem_depth == 0 or eng.aot.cur_depth >= eng.aot.max_depth) {
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-depth" };
    }

    // If invoked directly from VM where `r0` carries the lexical environment (not via closure `env_obj`),
    // peel `args[0]` into `env_obj` so the native `TsfgHotNativeFn` receives `(eng, env_obj, user_args, argc, out)`.
    var eff_env = env_obj;
    var eff_args = args;
    if (eff_env == null and env_param_shift and args.len > 0) {
        eff_env = if (args[0].tag.isManagedRef()) args[0].obj_ptr else null;
        eff_args = args[1..];
    }

    var out_val = TsfgVal.undef();
    var rooted = RootedArgs{};
    defer rooted.deinit(eng);
    if (!rooted.prepareTypedWithOut(eng, eff_env, eff_args, &out_val)) {
        return .{ .handled = true, .trapped = true, .trap_code = "r05-execution-abort-oom" };
    }

    const prev_max_depth = eng.aot.max_depth;
    const prev_trap = eng.aot.trap_code;
    const prev_has_exc = eng.aot.has_exc;
    const prev_exc_val = eng.aot.exc_val;
    const was_outer = (eng.aot.cur_depth == 0);

    eng.aot.fuel = vm_inst.fuel;
    eng.aot.max_depth = @min(prev_max_depth, eng.aot.cur_depth +| rem_depth);
    eng.aot.trap_code = c_eng.TRAP_NONE;
    eng.aot.has_exc = false;
    eng.aot.exc_val = TsfgVal.undef();
    eng.aot.cur_depth += 1;
    defer {
        eng.aot.cur_depth -= 1;
        eng.aot.max_depth = prev_max_depth;
    }

    eng.rt.gc.flushAotNurseryAccounting();
    eng.rt.gc.refreshAotNurseryLimit();
    defer {
        eng.rt.gc.flushAotNurseryAccounting();
        eng.rt.gc.refreshAotNurseryLimit();
    }
    const raw_env: ?*anyopaque = if (rooted.env_slot) |ep| ep else null;
    const rc = native_fn(eng, raw_env, rooted.ptr, @intCast(eff_args.len), &out_val);
    vm_inst.fuel = eng.aot.fuel;

    const tr = eng.aot.trap_code;
    if (tr != c_eng.TRAP_NONE) {
        if (was_outer) {
            eng.aot.trap_code = c_eng.TRAP_NONE;
            eng.aot.has_exc = false;
            eng.aot.exc_val = TsfgVal.undef();
        }
        return .{ .handled = true, .trapped = true, .trap_code = c_eng.trapCodeToName(tr) };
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
        return .{ .handled = true, .trapped = true, .trap_code = c_eng.trapCodeToName(rc) };
    }
    return .{ .handled = true, .value = vm.TypedVal.fromTsfgVal(out_val) };
}

const StaticAotScopeGuard = struct {
    eng: *TsfgEngine,
    prev_gblk: u32,
    prev_cbase: u32,
    prev_fcount: u32,
    prev_mid: u32,

    fn enter(eng: *TsfgEngine, cell: CrossTierFnCell) StaticAotScopeGuard {
        const g = StaticAotScopeGuard{
            .eng = eng,
            .prev_gblk = eng.aot.active_static_global_block_idx,
            .prev_cbase = eng.aot.active_static_cell_base,
            .prev_fcount = eng.aot.active_static_fn_count,
            .prev_mid = eng.aot.active_static_mod_id,
        };
        const globals_mod = @import("module-globals.zig");
        if (cell.global_block_idx >= globals_mod.VM_BLOCK_IDX_MIN and
            cell.global_block_idx <= globals_mod.VM_BLOCK_IDX_MAX)
        {
            eng.aot.active_static_global_block_idx = cell.global_block_idx;
            eng.aot.active_static_mod_id = cell.module_id;
            if (cell.module_id != 0) {
                if (eng.cross_tier.modules.get(cell.module_id)) |mr| {
                    eng.aot.active_static_cell_base = mr.cell_base;
                    eng.aot.active_static_fn_count = mr.fn_count;
                } else {
                    eng.aot.active_static_cell_base = 0;
                    eng.aot.active_static_fn_count = 0;
                }
            } else {
                eng.aot.active_static_cell_base = 0;
                eng.aot.active_static_fn_count = 0;
            }
        } else {
            eng.aot.active_static_global_block_idx = 0;
            eng.aot.active_static_cell_base = 0;
            eng.aot.active_static_fn_count = 0;
            eng.aot.active_static_mod_id = 0;
        }
        return g;
    }

    fn leave(self: StaticAotScopeGuard) void {
        self.eng.aot.active_static_global_block_idx = self.prev_gblk;
        self.eng.aot.active_static_cell_base = self.prev_cbase;
        self.eng.aot.active_static_fn_count = self.prev_fcount;
        self.eng.aot.active_static_mod_id = self.prev_mid;
    }
};

/// Zero-copy `VM -> AOT` thunk driven from a `CrossTierFnCell`.
pub fn vmToAotThunk(
    eng: *TsfgEngine,
    vm_inst: *vm.VmInstance,
    cell: CrossTierFnCell,
    env_obj: ?*gc.GcObject,
    args: []const vm.TypedVal,
) vm.HotDispatchResult {
    const aot_fn = cell.aot_fn_ptr orelse {
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-invalid-handle" };
    };
    const scope = StaticAotScopeGuard.enter(eng, cell);
    defer scope.leave();
    return invokeNativeFnFromVm(eng, vm_inst, aot_fn, env_obj, args, cell.env_param_shift);
}

/// Zero-copy `VM Module A -> VM Module B` thunk when a VM caller invokes a closure or function
/// belonging to a DIFFERENT `VmInstance` (and its own `ModuleGlobalBlock`) within the same engine.
pub fn vmToVmThunk(
    eng: *TsfgEngine,
    caller_vm: *vm.VmInstance,
    cell: CrossTierFnCell,
    env_obj: ?*gc.GcObject,
    args: []const vm.TypedVal,
) vm.HotDispatchResult {
    const target_mod = cell.vm_mod orelse return .{ .handled = false };
    const target_vm = cell.vm_inst orelse return .{ .handled = false };
    if (cell.local_fn_idx >= target_mod.functions.len) {
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-invalid-handle" };
    }
    if (caller_vm.depth >= caller_vm.limits.call_depth) {
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-depth" };
    }
    const rem_depth = caller_vm.limits.call_depth -| caller_vm.depth;
    if (rem_depth == 0) {
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-depth" };
    }

    const func = &target_mod.functions[cell.local_fn_idx];
    const target_n: usize = func.param_count;
    const prepend_env = (target_n >= 1) and (env_obj != null or cell.env_param_shift);

    var stack_typed: [65]vm.TypedVal = undefined;
    var heap_typed: ?[]vm.TypedVal = null;
    defer if (heap_typed) |ht| eng.allocator.free(ht);

    const call_args: []vm.TypedVal = if (target_n <= stack_typed.len)
        stack_typed[0..target_n]
    else blk: {
        const ht = eng.allocator.alloc(vm.TypedVal, target_n) catch {
            return .{ .handled = true, .trapped = true, .trap_code = "r05-execution-abort-oom" };
        };
        heap_typed = ht;
        break :blk ht;
    };

    var dst_idx: usize = 0;
    if (prepend_env and dst_idx < target_n) {
        call_args[0] = if (env_obj) |e| vm.TypedVal.fromObj(e) else vm.TypedVal.nullVal();
        dst_idx = 1;
    }
    const copy_n = @min(args.len, target_n -| dst_idx);
    for (0..copy_n) |k| {
        call_args[dst_idx] = args[k];
        dst_idx += 1;
    }
    while (dst_idx < target_n) : (dst_idx += 1) {
        call_args[dst_idx] = vm.TypedVal.undef();
    }

    const limits = vm.RequestLimits{
        .semantic_fuel = caller_vm.fuel,
        .physical_instructions = @max(@as(u64, 10_000_000), caller_vm.fuel *| 64),
        .call_depth = rem_depth,
    };

    var saved_max: u32 = 0;
    var capped = false;
    if (target_vm.depth > 0) {
        target_vm.fuel = caller_vm.fuel;
        saved_max = target_vm.limits.call_depth;
        target_vm.limits.call_depth = @min(saved_max, target_vm.depth +| rem_depth);
        capped = true;
    }
    defer if (capped) {
        target_vm.limits.call_depth = saved_max;
    };

    const res = target_vm.callFunctionInModuleReentrant(target_mod, cell.local_fn_idx, call_args, limits, null);
    caller_vm.fuel = res.fuel_remaining;
    eng.aot.fuel = res.fuel_remaining;

    return switch (res.status) {
        .ok => .{ .handled = true, .value = res.value },
        .managed_exception => .{ .handled = true, .threw = true, .exc_val = res.value },
        .trap, .execution_abort => blk: {
            const tc = c_eng.mapTrapNameToCode(res.code, c_eng.TRAP_INVALID_HANDLE);
            c_eng.recordVmTrapOutcome(&eng.aot, target_mod, cell.local_fn_idx, &res, tc);
            break :blk .{ .handled = true, .trapped = true, .trap_code = res.code };
        },
        .invalid_request => .{ .handled = true, .trapped = true, .trap_code = "r01-t-invalid-handle" },
    };
}

inline fn syncNurseryIfDirty(gc_inst: *gc.GenGc) void {
    if (gc_inst.nursery.cursor != gc_inst.nursery_synced_cursor or
        gc_inst.region.cur_ptr != gc_inst.region.mark_ptr or
        gc_inst.stats.young_count != gc_inst.young.items.len)
    {
        gc_inst.flushAotNurseryAccounting();
        gc_inst.refreshAotNurseryLimit();
    }
}

noinline fn callAotUnboxedFallbackCold(
    eng: *TsfgEngine,
    vm_inst: *vm.VmInstance,
    cell: CrossTierFnCell,
    out_scalar: ?*u64,
    out_vreg: ?*align(16) [4]f32,
    env_obj: ?*gc.GcObject,
    fallback_args: ?[]const vm.TypedVal,
    fallback_out: ?*vm.TypedVal,
) vm.HotDispatchResult {
    const args_slice: []const vm.TypedVal = fallback_args orelse &.{};
    const res = vmToAotThunk(eng, vm_inst, cell, env_obj, args_slice);
    if (res.handled and !res.trapped and !res.threw) {
        if (fallback_out) |fo| fo.* = res.value;
        if (out_scalar) |os| {
            if (res.value.tag.isManagedRef()) {
                os.* = if (res.value.obj_ptr) |p| @intFromPtr(p) else 0;
            } else {
                os.* = res.value.payload;
            }
        }
        if (out_vreg) |ov| {
            if (reg_isWideVecTag(res.value.tag) and cell.vreg_ret_slots > 0) {
                const dst_many: [*]align(16) [4]f32 = @ptrCast(ov);
                switch (res.value.tag) {
                    .vec3f => if (eng.rt.vec_store.loadVec3(res.value.payload) catch null) |v| {
                        dst_many[0] = .{ v.x, v.y, v.z, 0.0 };
                    },
                    .vec4f => if (eng.rt.vec_store.loadVec4(res.value.payload) catch null) |v| {
                        dst_many[0] = .{ v.x, v.y, v.z, v.w };
                    },
                    .quatf => if (eng.rt.vec_store.loadQuat(res.value.payload) catch null) |q| {
                        dst_many[0] = .{ q.x, q.y, q.z, q.w };
                    },
                    .mat4f => if (cell.vreg_ret_slots >= 4) {
                        if (eng.rt.vec_store.loadMat4(res.value.payload) catch null) |m| {
                            dst_many[0] = .{ m.c0.x, m.c0.y, m.c0.z, m.c0.w };
                            dst_many[1] = .{ m.c1.x, m.c1.y, m.c1.z, m.c1.w };
                            dst_many[2] = .{ m.c2.x, m.c2.y, m.c2.z, m.c2.w };
                            dst_many[3] = .{ m.c3.x, m.c3.y, m.c3.z, m.c3.w };
                        }
                    },
                    else => {},
                }
            }
        }
    }
    return res;
}

noinline fn handleUnboxedAotErrorCold(
    eng: *TsfgEngine,
    rc: i32,
    was_outer: bool,
    prev_trap: i32,
    prev_has_exc: bool,
    prev_exc_val: TsfgVal,
) vm.HotDispatchResult {
    const tr = eng.aot.trap_code;
    if (tr != c_eng.TRAP_NONE) {
        if (was_outer) {
            eng.aot.trap_code = c_eng.TRAP_NONE;
            if (eng.aot.has_exc) {
                eng.aot.has_exc = false;
                eng.aot.exc_val = TsfgVal.undef();
            }
        }
        return .{ .handled = true, .trapped = true, .trap_code = c_eng.trapCodeToName(tr) };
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
    return .{ .handled = true, .trapped = true, .trap_code = c_eng.trapCodeToName(rc) };
}

/// Zero-marshaling `VM -> AOT` unboxed bridge taking `*const CrossTierFnCell` (zero 96B struct copy)
/// and invoking `__tsfg_ub_*` directly over caller `(scalars_base, vregs_base)` with `0` `TsfgVal`
/// boxings and `0` `rt.vec_store` allocations.
pub inline fn callAotUnboxedCellPtrFromVm(
    eng: *TsfgEngine,
    vm_inst: *vm.VmInstance,
    cell: *const CrossTierFnCell,
    scalars_base: ?[*]const u64,
    vregs_base: ?[*]const [4]f32,
    out_scalar: ?*u64,
    out_vreg: ?*align(16) [4]f32,
    env_obj: ?*gc.GcObject,
    fallback_args: ?[]const vm.TypedVal,
    fallback_out: ?*vm.TypedVal,
) vm.HotDispatchResult {
    if (cell.tier != .aot or !cell.active) {
        @branchHint(.cold);
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-invalid-handle" };
    }
    const ub_fn = cell.unboxed_fn orelse {
        @branchHint(.cold);
        return callAotUnboxedFallbackCold(eng, vm_inst, cell.*, out_scalar, out_vreg, env_obj, fallback_args, fallback_out);
    };

    const rem_depth = vm_inst.limits.call_depth -| vm_inst.depth;
    if (rem_depth == 0 or eng.aot.cur_depth >= eng.aot.max_depth) {
        @branchHint(.cold);
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-depth" };
    }

    const globals_mod = @import("module-globals.zig");
    const need_scope = (cell.global_block_idx >= globals_mod.VM_BLOCK_IDX_MIN and
        cell.global_block_idx <= globals_mod.VM_BLOCK_IDX_MAX) or
        (eng.aot.active_static_global_block_idx != 0);
    const scope_opt: ?StaticAotScopeGuard = if (need_scope) StaticAotScopeGuard.enter(eng, cell.*) else null;
    defer if (scope_opt) |s| s.leave();

    const prev_max_depth = eng.aot.max_depth;
    const prev_trap = eng.aot.trap_code;
    const prev_has_exc = eng.aot.has_exc;
    const was_outer = (eng.aot.cur_depth == 0);
    const prev_exc_val: TsfgVal = if (!was_outer and prev_has_exc) eng.aot.exc_val else undefined;

    eng.aot.fuel = vm_inst.fuel;
    eng.aot.max_depth = @min(prev_max_depth, eng.aot.cur_depth +| rem_depth);
    if (prev_trap != c_eng.TRAP_NONE) eng.aot.trap_code = c_eng.TRAP_NONE;
    if (prev_has_exc) {
        eng.aot.has_exc = false;
        eng.aot.exc_val = TsfgVal.undef();
    }
    eng.aot.cur_depth += 1;

    const ret_slots: u8 = cell.vreg_ret_slots;
    var tmp_vregs: [4][4]f32 align(16) = undefined;
    const write_vreg = (ret_slots > 0 and out_vreg != null);
    const out_vreg_arg: ?*align(16) [4]f32 = if (write_vreg) &tmp_vregs[0] else null;

    const rc = ub_fn(eng, scalars_base, vregs_base, out_scalar, out_vreg_arg);
    vm_inst.fuel = eng.aot.fuel;
    eng.aot.cur_depth -= 1;
    eng.aot.max_depth = prev_max_depth;

    if (rc != 0 or eng.aot.trap_code != c_eng.TRAP_NONE or eng.aot.has_exc) {
        @branchHint(.cold);
        syncNurseryIfDirty(&eng.rt.gc);
        return handleUnboxedAotErrorCold(eng, rc, was_outer, prev_trap, prev_has_exc, prev_exc_val);
    }
    if (!was_outer) {
        if (prev_trap != c_eng.TRAP_NONE) eng.aot.trap_code = prev_trap;
        if (prev_has_exc) {
            eng.aot.has_exc = true;
            eng.aot.exc_val = prev_exc_val;
        }
    }
    if (write_vreg) {
        if (ret_slots == 1) {
            out_vreg.?.* = tmp_vregs[0];
        } else {
            const dst_many: [*]align(16) [4]f32 = @ptrCast(out_vreg.?);
            var k: usize = 0;
            while (k < ret_slots) : (k += 1) dst_many[k] = tmp_vregs[k];
        }
    }
    return .{ .handled = true };
}

/// Zero-marshaling `VM -> AOT` unboxed bridge invoking `__tsfg_ub_*` directly over caller
/// `(scalars_base, vregs_base)` with `0` `TsfgVal` boxings and `0` `rt.vec_store` allocations.
/// Caller `VmRegFile` remains GC-rooted via `VmInstance.visitVmRoots` (`RefBitSet`), and wide
/// vector returns stage into a 16B-aligned stack buffer so re-entrant `AOT -> VM` `vregs` growth
/// can never dangle `out_vreg`. Falls back seamlessly to boxed `vmToAotThunk` when `unboxed_fn == null`.
pub fn callAotUnboxedFromVm(
    eng: *TsfgEngine,
    vm_inst: *vm.VmInstance,
    cell: CrossTierFnCell,
    scalars_base: ?[*]const u64,
    vregs_base: ?[*]const [4]f32,
    out_scalar: ?*u64,
    out_vreg: ?*align(16) [4]f32,
    env_obj: ?*gc.GcObject,
    fallback_args: ?[]const vm.TypedVal,
    fallback_out: ?*vm.TypedVal,
) vm.HotDispatchResult {
    return callAotUnboxedCellPtrFromVm(
        eng,
        vm_inst,
        &cell,
        scalars_base,
        vregs_base,
        out_scalar,
        out_vreg,
        env_obj,
        fallback_args,
        fallback_out,
    );
}

inline fn reg_isWideVecTag(tag: vm.ValTag) bool {
    return switch (tag) {
        .vec3f, .vec4f, .quatf, .mat4f => true,
        else => false,
    };
}

/// Zero-marshaling `AOT -> VM` unboxed entry thunk reading caller `(scalars_base, vregs_base)`
/// directly into callee `VmRegFile` and returning scalar / 16B wide-vector slots straight out
/// (`0` `TsfgVal` boxings, `0` `rt.vec_store` allocations, moving-GC safe via `RefBitSet`).
pub fn callVmUnboxedFromAot(
    eng: *TsfgEngine,
    cell: CrossTierFnCell,
    scalars_base: ?[*]const u64,
    vregs_base: ?[*]const [4]f32,
    out_scalar: ?*u64,
    out_vreg: ?*align(16) [4]f32,
) i32 {
    return callVmUnboxedFromAotEx(eng, cell, scalars_base, vregs_base, null, 0, out_scalar, out_vreg);
}

noinline fn handleUnboxedVmTrapCold(
    eng: *TsfgEngine,
    vm_mod: *const bc.VerifiedModule,
    local_fn_idx: u32,
    res: *const vm.ExecutionOutcome,
) i32 {
    switch (res.status) {
        .managed_exception => {
            eng.aot.has_exc = true;
            eng.aot.exc_val = res.value.toTsfgVal();
            return 1;
        },
        .trap, .execution_abort => {
            const tc = c_eng.mapTrapNameToCode(res.code, c_eng.TRAP_INVALID_HANDLE);
            c_eng.recordVmTrapOutcome(&eng.aot, vm_mod, local_fn_idx, res, tc);
            eng.aot.setTrap(tc);
            return tc;
        },
        .invalid_request => {
            eng.aot.recordTrapInfo(c_eng.TRAP_INVALID_HANDLE, 0, 0, 0, vm_mod.functions[local_fn_idx].name);
            eng.aot.setTrap(c_eng.TRAP_INVALID_HANDLE);
            return c_eng.TRAP_INVALID_HANDLE;
        },
        .ok => return 0,
    }
}

pub fn callVmUnboxedFromAotEx(
    eng: *TsfgEngine,
    cell: CrossTierFnCell,
    scalars_base: ?[*]const u64,
    vregs_base: ?[*]const [4]f32,
    param_tags: ?[*]const vm.ValTag,
    param_ref_mask: u64,
    out_scalar: ?*u64,
    out_vreg: ?*align(16) [4]f32,
) i32 {
    if (cell.tier != .vm or !cell.active) {
        @branchHint(.cold);
        eng.aot.setTrap(c_eng.TRAP_INVALID_HANDLE);
        return c_eng.TRAP_INVALID_HANDLE;
    }
    const vm_mod = cell.vm_mod orelse {
        @branchHint(.cold);
        eng.aot.setTrap(c_eng.TRAP_INVALID_HANDLE);
        return c_eng.TRAP_INVALID_HANDLE;
    };
    const vm_inst = cell.vm_inst orelse {
        @branchHint(.cold);
        eng.aot.setTrap(c_eng.TRAP_INVALID_HANDLE);
        return c_eng.TRAP_INVALID_HANDLE;
    };
    if (cell.local_fn_idx >= vm_mod.functions.len) {
        @branchHint(.cold);
        eng.aot.setTrap(c_eng.TRAP_INVALID_HANDLE);
        return c_eng.TRAP_INVALID_HANDLE;
    }

    const max_d = if (eng.aot.max_depth == 0) @as(u32, 64) else eng.aot.max_depth;
    const vm_depth: u32 = if (vm_inst.depth == 0 and eng.vm_instances.items.len <= 1 and eng.hot.attached_vm == null)
        0
    else
        c_eng.activeVmDepth(eng, vm_inst);
    const used_depth = eng.aot.cur_depth +| vm_depth;
    if (used_depth >= max_d) {
        @branchHint(.cold);
        eng.aot.recordTrapInfo(c_eng.TRAP_DEPTH, 0, 0, 0, vm_mod.functions[cell.local_fn_idx].name);
        eng.aot.setTrap(c_eng.TRAP_DEPTH);
        return c_eng.TRAP_DEPTH;
    }
    const rem_depth = max_d -| used_depth;

    const func = &vm_mod.functions[cell.local_fn_idx];
    const eff_scalar_count: usize = if (cell.scalar_arg_count > 0 or cell.vreg_arg_count > 0)
        cell.scalar_arg_count
    else
        func.param_count;
    const eff_vreg_count: usize = if (cell.vreg_arg_count > 0)
        cell.vreg_arg_count
    else
        func.predecoded.vreg_stride;
    const eff_vreg_ret_cap: u8 = if (cell.vreg_ret_slots > 0)
        cell.vreg_ret_slots
    else if (out_vreg != null)
        1
    else
        0;

    const limits = vm.RequestLimits{
        .semantic_fuel = eng.aot.fuel,
        .physical_instructions = @max(@as(u64, 10_000_000), eng.aot.fuel *| 64),
        .call_depth = rem_depth,
    };

    var saved_vm_max_depth: u32 = 0;
    const vm_depth_capped = vm_inst.depth > 0;
    if (vm_depth_capped) {
        vm_inst.fuel = eng.aot.fuel;
        saved_vm_max_depth = vm_inst.limits.call_depth;
        vm_inst.limits.call_depth = @min(saved_vm_max_depth, vm_inst.depth +| rem_depth);
    }

    var failed_out: vm.ExecutionOutcome = undefined;
    syncNurseryIfDirty(&eng.rt.gc);
    const res = vm_inst.callFunctionInModuleUnboxedFast(
        vm_mod,
        cell.local_fn_idx,
        scalars_base,
        eff_scalar_count,
        vregs_base,
        eff_vreg_count,
        param_tags,
        param_ref_mask,
        out_scalar,
        out_vreg,
        eff_vreg_ret_cap,
        limits,
        &failed_out,
    );
    if (vm_depth_capped) {
        vm_inst.limits.call_depth = saved_vm_max_depth;
    }
    syncNurseryIfDirty(&eng.rt.gc);
    eng.aot.fuel = res.fuel_remaining;
    if (vm_depth_capped) vm_inst.fuel = eng.aot.fuel;
    if (res.status != .ok) {
        @branchHint(.cold);
        return handleUnboxedVmTrapCold(eng, vm_mod, cell.local_fn_idx, &failed_out);
    }
    return 0;
}

/// Dispatch an engine-wide `CrossTierFnCell` invoked from AOT (`tsfg_rt_call_hot`).
pub fn invokeCrossTierCellFromAot(
    eng: *TsfgEngine,
    cell: CrossTierFnCell,
    env_obj: ?*anyopaque,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) i32 {
    switch (cell.tier) {
        .aot => {
            const native_fn = cell.aot_fn_ptr orelse {
                eng.aot.setTrap(c_eng.TRAP_INVALID_HANDLE);
                return c_eng.TRAP_INVALID_HANDLE;
            };
            const scope = StaticAotScopeGuard.enter(eng, cell);
            defer scope.leave();
            const status = native_fn(eng, env_obj, args_ptr, argc, out_val);
            if (status != 0) return status;
            if (eng.aot.trap_code != c_eng.TRAP_NONE) return eng.aot.trap_code;
            if (eng.aot.has_exc) return 1;
            return 0;
        },
        .vm => {
            return aotToVmThunk(eng, cell, env_obj, args_ptr, argc, out_val);
        },
    }
}
