// SPDX-License-Identifier: MIT
//! Additive C11 ABI (`tsfg.abi 1.4.0`, ECP 2026-0017) for Multi-Tenant UGC Compartments.
//! All `tsfg_compartment_*` entrypoints are exported cleanly from `tsfg_runtime.dll` without
//! shifting `TsfgHostApi` (102 slots / 824 B) or `FastAotHeader` (280 B).

const std = @import("std");
const c_eng = @import("engine.zig");
const comp_mod = @import("compartment.zig");

const Compartment = comp_mod.Compartment;
const CompartmentModule = comp_mod.CompartmentModule;
const TsfgVal = c_eng.TsfgVal;
const TsfgHotNativeFn = c_eng.TsfgHotNativeFn;

pub const TSFG_COMPARTMENT_ACTIVE: u32 = @intFromEnum(comp_mod.CompartmentState.active);
pub const TSFG_COMPARTMENT_FAULTED: u32 = @intFromEnum(comp_mod.CompartmentState.faulted);
pub const TSFG_COMPARTMENT_UNLOADED: u32 = @intFromEnum(comp_mod.CompartmentState.unloaded);

pub const TsfgCompartmentPolicy = extern struct {
    struct_size: u32,
    max_call_depth: u32 = 0,
    max_heap_bytes: usize = 0,
    frame_fuel_limit: u64 = 0,
    arena_bytes: usize = 0,
    allowed_host_fns: ?[*]const ?[*:0]const u8 = null,
    allowed_host_fn_count: u32 = 0,
    allowed_ecs_read_count: u32 = 0,
    allowed_ecs_read: ?[*]const u32 = null,
    allowed_ecs_write: ?[*]const u32 = null,
    allowed_ecs_write_count: u32 = 0,
    max_consecutive_faults: u32 = 0,
    callback_user_data: ?*anyopaque = null,
    discard_pending_fn: ?comp_mod.DiscardPendingFn = null,
    rollback_fn: ?comp_mod.RollbackFn = null,
    fault_callback_fn: ?comp_mod.FaultCallbackFn = null,
    mod_name: ?[*:0]const u8 = null,
    mod_pubkey_fingerprint: ?[*:0]const u8 = null,
};

pub const TsfgCompartmentStats = extern struct {
    struct_size: u32,
    state: u32 = 0,
    is_tripped: u32 = 0,
    fault_count: u32 = 0,
    last_trap_code: i32 = 0,
    last_trap_line: u32 = 0,
    last_trap_column: u32 = 0,
    loaded_modules: u32 = 0,
    fuel_remaining: u64 = 0,
    total_fuel_used: u64 = 0,
    heap_live_bytes: usize = 0,
    heap_peak_bytes: usize = 0,
    max_heap_bytes: usize = 0,
    rollback_count: u64 = 0,
    discard_count: u64 = 0,
    denied_cap_count: u64 = 0,
    last_reason: [128]u8 = [_]u8{0} ** 128,
};

comptime {
    if (@sizeOf(usize) == 8) {
        if (@sizeOf(TsfgCompartmentPolicy) != 120) @compileError("TsfgCompartmentPolicy size must be 120 bytes on 64-bit");
        if (@alignOf(TsfgCompartmentPolicy) != 8) @compileError("TsfgCompartmentPolicy align must be 8 bytes on 64-bit");
        if (@offsetOf(TsfgCompartmentPolicy, "struct_size") != 0) @compileError("TsfgCompartmentPolicy.struct_size drift");
        if (@offsetOf(TsfgCompartmentPolicy, "max_call_depth") != 4) @compileError("TsfgCompartmentPolicy.max_call_depth drift");
        if (@offsetOf(TsfgCompartmentPolicy, "max_heap_bytes") != 8) @compileError("TsfgCompartmentPolicy.max_heap_bytes drift");
        if (@offsetOf(TsfgCompartmentPolicy, "frame_fuel_limit") != 16) @compileError("TsfgCompartmentPolicy.frame_fuel_limit drift");
        if (@offsetOf(TsfgCompartmentPolicy, "allowed_host_fns") != 32) @compileError("TsfgCompartmentPolicy.allowed_host_fns drift");
        if (@offsetOf(TsfgCompartmentPolicy, "allowed_ecs_read") != 48) @compileError("TsfgCompartmentPolicy.allowed_ecs_read drift");
        if (@offsetOf(TsfgCompartmentPolicy, "allowed_ecs_write") != 56) @compileError("TsfgCompartmentPolicy.allowed_ecs_write drift");
        if (@sizeOf(TsfgCompartmentStats) != 224) @compileError("TsfgCompartmentStats size must be 224 bytes on 64-bit");
        if (@alignOf(TsfgCompartmentStats) != 8) @compileError("TsfgCompartmentStats align must be 8 bytes on 64-bit");
        if (@offsetOf(TsfgCompartmentStats, "last_reason") != 96) @compileError("TsfgCompartmentStats.last_reason drift");
    }
}

inline fn unwrapComp(handle: ?*anyopaque) ?*Compartment {
    const raw = handle orelse return null;
    return @ptrCast(@alignCast(raw));
}

inline fn unwrapCompMod(handle: ?*anyopaque) ?*CompartmentModule {
    const raw = handle orelse return null;
    if ((@intFromPtr(raw) & (@alignOf(CompartmentModule) - 1)) != 0) return null;
    return @ptrCast(@alignCast(raw));
}

pub export fn tsfg_compartment_create(
    eng_handle: ?*anyopaque,
    policy_opt: ?*const TsfgCompartmentPolicy,
) callconv(.c) ?*anyopaque {
    const eng = c_eng.unwrapEngine(eng_handle) orelse return null;
    var cfg = comp_mod.CompartmentPolicyConfig{};
    var host_stack: [32][]const u8 = undefined;
    var host_heap: ?[][]const u8 = null;
    defer if (host_heap) |hh| eng.allocator.free(hh);

    if (policy_opt) |pol| {
        if (pol.struct_size != @sizeOf(TsfgCompartmentPolicy)) return null;
        cfg.max_heap_bytes = pol.max_heap_bytes;
        cfg.arena_bytes = pol.arena_bytes;
        cfg.frame_fuel_limit = pol.frame_fuel_limit;
        cfg.max_call_depth = pol.max_call_depth;
        cfg.max_consecutive_faults = pol.max_consecutive_faults;
        cfg.callback_user_data = pol.callback_user_data;
        cfg.discard_pending_fn = pol.discard_pending_fn;
        cfg.rollback_fn = pol.rollback_fn;
        cfg.fault_callback_fn = pol.fault_callback_fn;
        if (pol.mod_name) |mn| cfg.mod_name = std.mem.span(mn);
        if (pol.mod_pubkey_fingerprint) |fp| cfg.mod_pubkey_fingerprint = std.mem.span(fp);

        if (pol.allowed_host_fn_count > 0) {
            const raw_ptrs = pol.allowed_host_fns orelse return null;
            const list: [][]const u8 = if (pol.allowed_host_fn_count <= host_stack.len)
                host_stack[0..pol.allowed_host_fn_count]
            else blk: {
                const hh = eng.allocator.alloc([]const u8, pol.allowed_host_fn_count) catch return null;
                host_heap = hh;
                break :blk hh;
            };
            for (0..pol.allowed_host_fn_count) |i| {
                const cs = raw_ptrs[i] orelse return null;
                list[i] = std.mem.span(cs);
            }
            cfg.allowed_host_fns = list;
        }
        if (pol.allowed_ecs_read_count > 0) {
            const rp = pol.allowed_ecs_read orelse return null;
            cfg.allowed_ecs_read = rp[0..pol.allowed_ecs_read_count];
        }
        if (pol.allowed_ecs_write_count > 0) {
            const wp = pol.allowed_ecs_write orelse return null;
            cfg.allowed_ecs_write = wp[0..pol.allowed_ecs_write_count];
        }
    }

    const comp = Compartment.create(eng, cfg) catch return null;
    return comp;
}

pub export fn tsfg_compartment_destroy(comp_handle: ?*anyopaque) callconv(.c) void {
    const comp = unwrapComp(comp_handle) orelse return;
    comp.destroy();
}

pub export fn tsfg_compartment_unload(comp_handle: ?*anyopaque) callconv(.c) i32 {
    const comp = unwrapComp(comp_handle) orelse return -1;
    comp.unload();
    return 0;
}

pub export fn tsfg_compartment_get_status(comp_handle: ?*anyopaque, out_state: ?*u32) callconv(.c) i32 {
    const comp = unwrapComp(comp_handle) orelse return -1;
    if (out_state) |dst| dst.* = @intFromEnum(comp.state);
    return 0;
}

pub export fn tsfg_compartment_load_module(
    comp_handle: ?*anyopaque,
    bc_ptr: ?[*]const u8,
    bc_len: usize,
) callconv(.c) ?*anyopaque {
    const comp = unwrapComp(comp_handle) orelse return null;
    const ptr = bc_ptr orelse return null;
    if (bc_len == 0) return null;
    const cm = comp.loadModule(ptr[0..bc_len]) catch return null;
    return cm;
}

pub export fn tsfg_compartment_verify_tmeta(
    comp_handle: ?*anyopaque,
    tmeta_ptr: ?[*]const u8,
    tmeta_len: usize,
) callconv(.c) i32 {
    const comp = unwrapComp(comp_handle) orelse return -1;
    if (tmeta_len > 0 and tmeta_ptr == null) return -1;
    const slice: []const u8 = if (tmeta_len > 0) tmeta_ptr.?[0..tmeta_len] else &.{};
    comp.verifyTmetaEcsPolicy(slice) catch |err| return switch (err) {
        error.CapabilityDenied => c_eng.TRAP_CAPABILITY_DENIED,
        else => -1,
    };
    return 0;
}

pub export fn tsfg_compartment_load_module_with_tmeta(
    comp_handle: ?*anyopaque,
    bc_ptr: ?[*]const u8,
    bc_len: usize,
    tmeta_ptr: ?[*]const u8,
    tmeta_len: usize,
) callconv(.c) ?*anyopaque {
    const comp = unwrapComp(comp_handle) orelse return null;
    const ptr = bc_ptr orelse return null;
    if (bc_len == 0) return null;
    if (tmeta_len > 0 and tmeta_ptr == null) return null;
    const tmeta_slice: []const u8 = if (tmeta_len > 0) tmeta_ptr.?[0..tmeta_len] else &.{};
    const cm = comp.loadModuleWithTmeta(ptr[0..bc_len], tmeta_slice) catch return null;
    return cm;
}

pub export fn tsfg_compartment_reset_frame(comp_handle: ?*anyopaque) callconv(.c) i32 {
    const comp = unwrapComp(comp_handle) orelse return -1;
    return if (comp.resetFrame()) 0 else -2;
}

pub export fn tsfg_compartment_set_rollback_token(comp_handle: ?*anyopaque, rollback_token: u64) callconv(.c) i32 {
    const comp = unwrapComp(comp_handle) orelse return -1;
    comp.setRollbackToken(rollback_token);
    return 0;
}

pub export fn tsfg_compartment_check_capability(
    comp_handle: ?*anyopaque,
    host_fn_name: ?[*:0]const u8,
) callconv(.c) i32 {
    const comp = unwrapComp(comp_handle) orelse return -1;
    if (comp.state != .active) return -1;
    const name_c = host_fn_name orelse return c_eng.TRAP_CAPABILITY_DENIED;
    const name = std.mem.span(name_c);
    if (comp.isHostFnAllowed(name)) return 0;
    comp.denied_cap_count += 1;
    var msg_buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "{s}: host function '{s}' is not permitted by compartment policy", .{
        comp_mod.CAP_DENIED_CODE,
        name,
    }) catch comp_mod.CAP_DENIED_CODE;
    comp.setLastError(msg);
    return c_eng.TRAP_CAPABILITY_DENIED;
}

pub export fn tsfg_compartment_check_ecs_access(
    comp_handle: ?*anyopaque,
    comp_id: u32,
    is_write: u32,
) callconv(.c) i32 {
    const comp = unwrapComp(comp_handle) orelse return -1;
    if (comp.state != .active) return -1;
    if (comp.checkEcsAccess(comp_id, is_write != 0)) return 0;
    comp.denied_cap_count += 1;
    var msg_buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "{s}: ecs {s} denied for component {d}", .{
        comp_mod.CAP_DENIED_CODE,
        if (is_write != 0) "write" else "read",
        comp_id,
    }) catch comp_mod.CAP_DENIED_CODE;
    comp.setLastError(msg);
    return c_eng.TRAP_CAPABILITY_DENIED;
}

pub export fn tsfg_compartment_trip(
    comp_handle: ?*anyopaque,
    trap_code: i32,
    reason_utf8: ?[*:0]const u8,
) callconv(.c) i32 {
    const comp = unwrapComp(comp_handle) orelse return -1;
    const reason: []const u8 = if (reason_utf8) |r| std.mem.span(r) else "";
    comp.trip(trap_code, reason, 0, 0);
    return 0;
}

pub export fn tsfg_compartment_is_tripped(comp_handle: ?*anyopaque) callconv(.c) i32 {
    const comp = unwrapComp(comp_handle) orelse return 0;
    return if (comp.tripped) 1 else 0;
}

pub export fn tsfg_compartment_stats(
    comp_handle: ?*anyopaque,
    out_stats: ?*TsfgCompartmentStats,
) callconv(.c) i32 {
    const comp = unwrapComp(comp_handle) orelse return -1;
    const dst = out_stats orelse return -1;
    if (dst.struct_size != @sizeOf(TsfgCompartmentStats)) return -1;
    const snap = comp.stats();
    dst.* = .{
        .struct_size = @sizeOf(TsfgCompartmentStats),
        .state = @intFromEnum(snap.state),
        .is_tripped = if (snap.is_tripped) 1 else 0,
        .fault_count = snap.fault_count,
        .last_trap_code = snap.last_trap_code,
        .last_trap_line = snap.last_trap_line,
        .last_trap_column = snap.last_trap_column,
        .loaded_modules = snap.loaded_modules,
        .fuel_remaining = snap.fuel_remaining,
        .total_fuel_used = snap.total_fuel_used,
        .heap_live_bytes = snap.heap_live_bytes,
        .heap_peak_bytes = snap.heap_peak_bytes,
        .max_heap_bytes = snap.max_heap_bytes,
        .rollback_count = snap.rollback_count,
        .discard_count = snap.discard_count,
        .denied_cap_count = snap.denied_cap_count,
        .last_reason = snap.last_reason,
    };
    return 0;
}

pub export fn tsfg_compartment_register_host_fn(
    comp_handle: ?*anyopaque,
    name: ?[*:0]const u8,
    fn_ptr: ?TsfgHotNativeFn,
) callconv(.c) i32 {
    const comp = unwrapComp(comp_handle) orelse return -1;
    const cs = name orelse return -1;
    return comp.registerLocalHostFn(std.mem.span(cs), fn_ptr);
}

pub export fn tsfg_compartment_call_i32(
    comp_handle: ?*anyopaque,
    mod_handle: ?*anyopaque,
    fn_idx: u32,
    arg0: i32,
    arg1: i32,
    out_val: ?*i32,
) callconv(.c) i32 {
    const comp = unwrapComp(comp_handle) orelse return -1;
    const cm = unwrapCompMod(mod_handle) orelse return -1;
    const res = comp.callI32(cm, fn_idx, arg0, arg1);
    if (res.status == 0) {
        if (out_val) |dst| dst.* = res.value;
    }
    return res.status;
}

pub export fn tsfg_compartment_call(
    comp_handle: ?*anyopaque,
    mod_handle: ?*anyopaque,
    export_name: ?[*:0]const u8,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32 {
    const comp = unwrapComp(comp_handle) orelse return -1;
    const cm = unwrapCompMod(mod_handle) orelse return -1;
    const name_c = export_name orelse return -1;
    return comp.callExport(cm, std.mem.span(name_c), args_ptr, argc, out_val);
}

pub export fn tsfg_compartment_get_last_error(
    comp_handle: ?*anyopaque,
    out_buf: ?[*]u8,
    out_cap: usize,
) callconv(.c) usize {
    const comp = unwrapComp(comp_handle) orelse return 0;
    const err = comp.lastError();
    const dst = out_buf orelse return err.len;
    if (out_cap == 0) return err.len;
    const copy_n = @min(err.len, out_cap - 1);
    if (copy_n > 0) @memcpy(dst[0..copy_n], err[0..copy_n]);
    dst[copy_n] = 0;
    return err.len;
}
