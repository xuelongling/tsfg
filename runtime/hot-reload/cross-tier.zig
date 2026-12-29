// SPDX-License-Identifier: MIT
//! Cross-tier hot-reload execution bridges (`VM->VM`, `VM->Native`, `Native->VM`,
//! `Native->Native`), AOT module direct invocation, GC-rooted lease execution,
//! legacy native callback trampolines, and `attached_vm` dispatch mirroring.
const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const vm = @import("../tsfg-vm.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const proto = @import("../protocols.zig");
const r04_id = @import("../identity.zig");
const ct_registry = @import("../cross-tier/registry.zig");
const types = @import("types.zig");
const manager = @import("manager.zig");

const HotReloadRuntime = manager.HotReloadRuntime;
const TsfgVal = types.TsfgVal;
const R09RtCallbacks = types.R09RtCallbacks;
const AotModuleBindings = types.AotModuleBindings;
const SlotDescriptor = types.SlotDescriptor;
const SlotLease = types.SlotLease;
const CallOutcome = types.CallOutcome;
const ValCallOutcome = types.ValCallOutcome;
const HOT_CALL_CAP_ID = types.HOT_CALL_CAP_ID;

pub const HostCallbackState = struct {
    table: *HotReloadRuntime,
    trap_code: i32 = 0,
    safepoints_hit: u32 = 0,
};

fn hrCbGcAlloc(raw: *anyopaque, type_id: u64, scalars: u64, edges: u64) callconv(.c) ?*anyopaque {
    const st: *HostCallbackState = @ptrCast(@alignCast(raw));
    const obj = st.table.rt.gc.alloc(type_id, .class_instance, @intCast(scalars), @intCast(edges)) catch {
        st.trap_code = 12;
        return null;
    };
    return obj;
}

fn hrCbObjReadScalar(_: *anyopaque, obj_raw: ?*anyopaque, field_idx: u64) callconv(.c) i64 {
    const obj: *gc_mod.GcObject = @ptrCast(@alignCast(obj_raw orelse return 0));
    return @bitCast(obj.scalars[@intCast(field_idx)]);
}

fn hrCbObjWriteScalar(_: *anyopaque, obj_raw: ?*anyopaque, field_idx: u64, val: i64) callconv(.c) void {
    const obj: *gc_mod.GcObject = @ptrCast(@alignCast(obj_raw orelse return));
    obj.scalars[@intCast(field_idx)] = @bitCast(val);
}

fn hrCbGcSafepoint(raw: *anyopaque, code_id: u64, pc_offset: u32, frame_ptr: [*]u8, frame_size: i32) callconv(.c) void {
    const st: *HostCallbackState = @ptrCast(@alignCast(raw));
    st.safepoints_hit += 1;
    const aligned_ptr: [*]align(8) u8 = @alignCast(frame_ptr);
    const frame_slice: []align(8) u8 = aligned_ptr[0..@intCast(frame_size)];
    st.table.rt.gc.collectAtAotSafepoint(code_id, pc_offset, frame_slice) catch {
        st.trap_code = 13;
        return;
    };
}

fn hrCbCallHotI32(raw: *anyopaque, cell_slot: i32, arg0: i32) callconv(.c) i32 {
    const st: *HostCallbackState = @ptrCast(@alignCast(raw));
    const fid: u32 = @intCast(cell_slot);
    const out = st.table.invokeI32(fid, arg0, 0) catch {
        st.trap_code = 7;
        return 0;
    };
    if (out.status != .ok) {
        st.trap_code = if (out.trap_code != 0) out.trap_code else 8;
        return 0;
    }
    return out.value;
}

fn hrCbSetTrap(raw: *anyopaque, code: i32) callconv(.c) void {
    const st: *HostCallbackState = @ptrCast(@alignCast(raw));
    if (st.trap_code == 0) st.trap_code = code;
}

pub const VmHotBridgeCtx = struct {
    hr: *HotReloadRuntime,
    vm_inst: ?*vm.VmInstance = null,
    pending_status: rt_mod.BoundaryStatus = .ok,
    pending_value: TsfgVal = TsfgVal.undef(),
    pending_code: []const u8 = "",
    pending_trap_code: i32 = 0,
};

fn vmHostCallHotCallback(ctx: *anyopaque, fn_id_i64: i64, arg0_i64: i64) i64 {
    const bctx: *VmHotBridgeCtx = @ptrCast(@alignCast(ctx));
    if (bctx.pending_status != .ok) {
        if (bctx.vm_inst) |v| v.failed = true;
        return 0;
    }
    if (fn_id_i64 < 0) {
        bctx.pending_status = .trap;
        bctx.pending_code = "r09-invalid-function-id";
        bctx.pending_trap_code = 7;
        if (bctx.vm_inst) |v| v.failed = true;
        return 0;
    }
    const fid: u32 = @intCast(fn_id_i64);
    const arg_val = TsfgVal.fromI32(@truncate(arg0_i64));
    const res = bctx.hr.invokeVal(fid, null, &.{arg_val}) catch |err| {
        bctx.pending_status = .trap;
        bctx.pending_code = @errorName(err);
        bctx.pending_trap_code = 7;
        if (bctx.vm_inst) |v| v.failed = true;
        return 0;
    };
    if (res.status != .ok) {
        bctx.pending_status = res.status;
        bctx.pending_value = res.value;
        bctx.pending_code = res.code;
        bctx.pending_trap_code = if (res.trap_code != 0) res.trap_code else @intFromEnum(res.status);
        if (bctx.vm_inst) |v| v.failed = true;
        return 0;
    }
    return res.value.asI32();
}

/// Pre-M2 bridge allowing `attached_vm` intra-VM bytecode callers (`call_direct`) to
/// seamlessly dispatch into a `.unified_val` (`TsfgHotNativeFn`) FunctionCell with zero split-brain.
pub const HotValVmBridge = struct {
    hr: *HotReloadRuntime,
    fn_id: u32,
    last_trap: u32 = 0,
    has_exc: bool = false,
    last_exc_tag: u16 = 0,
    last_exc_pay: u64 = 0,
};

fn hotValVmBridgeInvoke(
    ctx_raw: *anyopaque,
    out_tag: *u16,
    out_pay: *u64,
    argc: u32,
    arg_tags: [*]const u16,
    arg_pays: [*]const u64,
) callconv(.c) void {
    const br: *HotValVmBridge = @ptrCast(@alignCast(ctx_raw));
    br.last_trap = 0;
    br.has_exc = false;
    br.last_exc_tag = 0;
    br.last_exc_pay = 0;
    var vals: [64]TsfgVal = undefined;
    const n: usize = @min(@as(usize, argc), 64);
    for (0..n) |i| {
        vals[i] = .{ .tag = arg_tags[i], .payload = arg_pays[i] };
    }
    const res = br.hr.invokeVal(br.fn_id, null, vals[0..n]) catch {
        br.last_trap = 13;
        out_tag.* = 0;
        out_pay.* = 0;
        return;
    };
    if (res.status == .managed_exception) {
        br.has_exc = true;
        br.last_exc_tag = res.value.tag;
        br.last_exc_pay = res.value.payload;
        out_tag.* = 0;
        out_pay.* = 0;
        return;
    }
    if (res.status != .ok) {
        br.last_trap = if (res.trap_code > 0) @intCast(res.trap_code) else 13;
        out_tag.* = 0;
        out_pay.* = 0;
        return;
    }
    out_tag.* = res.value.tag;
    out_pay.* = res.value.payload;
}

fn hotValVmBridgeTrap(ctx_raw: *const anyopaque) callconv(.c) u32 {
    const br: *const HotValVmBridge = @ptrCast(@alignCast(ctx_raw));
    return br.last_trap;
}

fn hotValVmBridgeHasExc(ctx_raw: *const anyopaque) callconv(.c) i32 {
    const br: *const HotValVmBridge = @ptrCast(@alignCast(ctx_raw));
    return if (br.has_exc) 1 else 0;
}

fn hotValVmBridgeTakeExcTag(ctx_raw: *const anyopaque) callconv(.c) u16 {
    const br: *const HotValVmBridge = @ptrCast(@alignCast(ctx_raw));
    return br.last_exc_tag;
}

fn hotValVmBridgeTakeExcPay(ctx_raw: *anyopaque) callconv(.c) u64 {
    const br: *HotValVmBridge = @ptrCast(@alignCast(ctx_raw));
    br.has_exc = false;
    return br.last_exc_pay;
}

fn hotValVmBridgeClear(ctx_raw: *anyopaque, _: u64, _: u32) callconv(.c) void {
    const br: *HotValVmBridge = @ptrCast(@alignCast(ctx_raw));
    br.last_trap = 0;
    br.has_exc = false;
    br.last_exc_tag = 0;
    br.last_exc_pay = 0;
}

fn hotValVmBridgeStrLen(_: *anyopaque, handle: u64) callconv(.c) u32 {
    if (handle == 0) return 0;
    const obj: *gc_mod.GcObject = @ptrFromInt(@as(usize, @intCast(handle)));
    if (obj.kind != .string_obj) return 0;
    return rt_mod.stringLenU16(obj);
}

fn hotValVmBridgeStrGetU16(_: *anyopaque, handle: u64, idx: u32) callconv(.c) u16 {
    if (handle == 0) return 0;
    const obj: *gc_mod.GcObject = @ptrFromInt(@as(usize, @intCast(handle)));
    if (obj.kind != .string_obj) return 0;
    return rt_mod.stringCharCodeAt(obj, idx) catch 0;
}

fn hotValVmBridgeStrFromU16(ctx_raw: *anyopaque, units: [*]const u16, len: u32) callconv(.c) u64 {
    const br: *HotValVmBridge = @ptrCast(@alignCast(ctx_raw));
    const slice: []const u16 = if (len == 0) &.{} else units[0..len];
    const obj = br.hr.rt.allocStringU16(slice) catch return 0;
    return @intFromPtr(obj);
}

/// Zero-circular-import `VmInstance.HotDispatchHook` callback routing ALL `.unified_val`
/// native hot cells (exported functions, internal helpers, class methods/getters/setters/statics,
/// AND closures with `env_obj`!) plus out-of-range cells cleanly on ONE shared `GenGc` heap.
pub fn vmHotDispatchHook(
    ctx: *anyopaque,
    vm_inst: *vm.VmInstance,
    cell_id: u32,
    env_obj: ?*gc_mod.GcObject,
    args: []const vm.TypedVal,
    is_explicit_hot: bool,
) vm.HotDispatchResult {
    _ = is_explicit_hot;
    const self: *HotReloadRuntime = @ptrCast(@alignCast(ctx));
    const cell = self.cells.get(cell_id) orelse return .{ .handled = false };
    if (cell_id < vm_inst.hot_slots.len) {
        const desc = cell.current.load(.acquire);
        // Bytecode cells and legacy standalone `.aot_module_val` cells run via `vm_inst.hot_slots`;
        // ALL `.unified_val` native cells dispatch directly on ONE shared `GenGc` heap!
        if (desc.tier == .bytecode or desc.native_abi == .aot_module_val) {
            return .{ .handled = false };
        }
    }
    var tv_args: [64]TsfgVal = undefined;
    const argc = @min(args.len, tv_args.len);
    for (0..argc) |i| {
        tv_args[i] = TsfgVal.fromTypedVal(args[i]);
    }
    var lease = self.acquireLease(cell_id) catch return .{ .handled = false };
    defer lease.release();
    if (vm_inst.depth >= vm_inst.limits.call_depth) {
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-depth" };
    }
    var call_limits = vm_inst.limits;
    call_limits.semantic_fuel = vm_inst.fuel;
    call_limits.call_depth = vm_inst.limits.call_depth - vm_inst.depth;
    const outcome = invokeWithLeaseVal(self, lease, env_obj, tv_args[0..argc], call_limits, null);
    if (outcome.fuel_remaining < vm_inst.fuel) {
        vm_inst.fuel = outcome.fuel_remaining;
    }
    return switch (outcome.status) {
        .ok => .{ .handled = true, .value = outcome.value.toTypedVal() },
        .managed_exception => .{ .handled = true, .threw = true, .exc_val = outcome.value.toTypedVal() },
        .trap, .execution_abort => .{
            .handled = true,
            .trapped = true,
            .trap_code = if (outcome.code.len > 0) outcome.code else "r01-t-native-trap",
        },
    };
}

/// Mirror a non-owning dispatch view of `desc` into `attached_vm.hot_slots` (pre-M2 seam).
/// `attached_vm` NEVER owns patch modules, DLL handles, or rollback history — `self` owns everything.
pub fn mirrorToAttachedVmLocked(self: *HotReloadRuntime, function_id: u32, desc: *const SlotDescriptor) void {
    const vm_inst = self.attached_vm orelse return;
    if (function_id >= vm_inst.hot_slots.len) return;
    const slot = &vm_inst.hot_slots[function_id];
    if (desc.tier == .bytecode) {
        slot.current = .{
            .tier = if (desc.is_base) .base_bytecode else .patch_bytecode,
            .code_version = desc.code_version,
            .patch_mod = desc.bc_module,
            .patch_fn_idx = desc.bc_fn_idx,
        };
    } else if (desc.native_abi == .aot_module_val) {
        if (desc.aot_native) |aot| {
            slot.current = .{
                .tier = .patch_native,
                .code_version = desc.code_version,
                .native_ctx = aot.ctx,
                .native_fn = aot.entry_fn,
                .native_trap = aot.trap_fn,
                .native_has_exc = aot.has_exc_fn,
                .native_take_exc_tag = aot.take_exc_tag_fn,
                .native_take_exc_pay = aot.take_exc_pay_fn,
                .native_clear_call_state = aot.clear_call_state_fn,
                .native_global_count = aot.global_count_fn,
                .native_global_is_init = aot.global_is_init_fn,
                .native_global_get_tag = aot.global_get_tag_fn,
                .native_global_get_pay = aot.global_get_pay_fn,
                .native_global_set = aot.global_set_fn,
                .native_str_len = aot.str_len_fn,
                .native_str_get_u16 = aot.str_get_u16_fn,
                .native_str_from_u16 = aot.str_from_u16_fn,
            };
        }
    } else if (desc.native_abi == .unified_val) {
        const br = self.hot_val_bridges.get(function_id) orelse blk: {
            const created = self.allocator.create(HotValVmBridge) catch return;
            created.* = .{ .hr = self, .fn_id = function_id };
            self.hot_val_bridges.put(self.allocator, function_id, created) catch {
                self.allocator.destroy(created);
                return;
            };
            break :blk created;
        };
        br.hr = self;
        br.fn_id = function_id;
        slot.current = .{
            .tier = .patch_native,
            .code_version = desc.code_version,
            .native_ctx = br,
            .native_fn = &hotValVmBridgeInvoke,
            .native_trap = &hotValVmBridgeTrap,
            .native_has_exc = &hotValVmBridgeHasExc,
            .native_take_exc_tag = &hotValVmBridgeTakeExcTag,
            .native_take_exc_pay = &hotValVmBridgeTakeExcPay,
            .native_clear_call_state = &hotValVmBridgeClear,
            .native_str_len = &hotValVmBridgeStrLen,
            .native_str_get_u16 = &hotValVmBridgeStrGetU16,
            .native_str_from_u16 = &hotValVmBridgeStrFromU16,
        };
    }
}

fn mapAotTrapCode(code: u32) []const u8 {
    return switch (code) {
        1 => "r01-t-fuel",
        2 => "r01-t-depth",
        3 => "r01-t-divide-zero",
        4 => "r01-t-bounds",
        5 => "r01-t-borrow-conflict",
        6 => "r01-t-span-expired",
        7 => "r01-t-span-readonly",
        8 => "r01-t-span-escape",
        9 => "r01-t-undefined-numeric",
        10 => "r01-t-tdz",
        11 => "r01-t-narrow",
        13 => "r01-t-invalid-handle",
        14 => "r01-t-remainder-zero",
        15 => "r01-t-shift-count",
        16 => "r01-t-invalid-utf8",
        else => "r01-t-native-trap",
    };
}

fn marshalAotStringToVm(vm_inst: *vm.VmInstance, aot: AotModuleBindings, handle: u64) !vm.TypedVal {
    const slen = aot.str_len_fn(aot.ctx, handle);
    const buf = try vm_inst.rt.allocator.alloc(u16, slen);
    defer vm_inst.rt.allocator.free(buf);
    for (0..slen) |si| buf[si] = aot.str_get_u16_fn(aot.ctx, handle, @intCast(si));
    return try vm_inst.allocString(buf);
}

fn syncGlobalsFromAotModule(vm_inst: *vm.VmInstance, aot: AotModuleBindings) bool {
    const gcnt_fn = aot.global_count_fn orelse return true;
    const ginit_fn = aot.global_is_init_fn orelse return true;
    const gtag_fn = aot.global_get_tag_fn orelse return true;
    const gpay_fn = aot.global_get_pay_fn orelse return true;
    const ng = @min(@as(usize, gcnt_fn(aot.ctx)), vm_inst.globals.len);
    for (0..ng) |gi| {
        if (ginit_fn(aot.ctx, @intCast(gi)) == 0) continue;
        const nt = gtag_fn(aot.ctx, @intCast(gi));
        const np = gpay_fn(aot.ctx, @intCast(gi));
        if (nt == @intFromEnum(bc.ValTag.string)) {
            const sv = marshalAotStringToVm(vm_inst, aot, np) catch return false;
            vm_inst.globals[gi] = sv;
            vm_inst.global_init[gi] = true;
        } else if (std.enums.fromInt(bc.ValTag, @as(u8, @truncate(nt)))) |vt| {
            if (vt != .ref and vt != .array and vt != .span and vt != .closure) {
                vm_inst.globals[gi] = .{ .tag = vt, .payload = np };
                vm_inst.global_init[gi] = true;
            }
        }
    }
    return true;
}

/// Execute a pinned `.aot_module_val` `SlotDescriptor` directly (NEVER routing through
/// mutable `vm_inst.hot_slots`), syncing persistent `attached_vm` globals & strings.
fn invokeAotModuleDirect(
    self: *HotReloadRuntime,
    vm_inst: *vm.VmInstance,
    desc: *const SlotDescriptor,
    args: []const TsfgVal,
    limits: vm.RequestLimits,
    out_str_utf8: ?*std.ArrayList(u8),
) ValCallOutcome {
    const aot = desc.aot_native orelse return .{
        .status = .execution_abort,
        .code = "r09-missing-aot-native",
        .code_version = desc.code_version,
        .tier = .native,
        .serve_tier = "patch_native",
        .trap_code = 97,
    };
    if (args.len > 32) {
        return .{
            .status = .trap,
            .code = "r09-native-abi-unsupported",
            .code_version = desc.code_version,
            .tier = .native,
            .serve_tier = "patch_native",
            .trap_code = 13,
        };
    }

    aot.clear_call_state_fn(aot.ctx, limits.semantic_fuel, limits.call_depth);

    // Pre-sync persistent VM globals into AOT module context
    if (aot.global_count_fn) |gcnt_fn| {
        if (aot.global_set_fn) |gset_fn| {
            const ng = @min(@as(usize, gcnt_fn(aot.ctx)), vm_inst.globals.len);
            for (0..ng) |gi| {
                if (!vm_inst.global_init[gi]) continue;
                const gv = vm_inst.globals[gi];
                if (gv.tag == .string) {
                    if (vm.VmInstance.getStringObj(gv)) |sobj| {
                        if (rt_mod.stringDecodeU16Alloc(self.rt.allocator, sobj) catch null) |units| {
                            defer self.rt.allocator.free(units);
                            const nh = aot.str_from_u16_fn(aot.ctx, units.ptr, @intCast(units.len));
                            gset_fn(aot.ctx, @intCast(gi), @intFromEnum(bc.ValTag.string), nh);
                        }
                    }
                } else if (gv.tag != .ref and gv.tag != .array and gv.tag != .span and gv.tag != .closure) {
                    gset_fn(aot.ctx, @intCast(gi), @intFromEnum(gv.tag), gv.payload);
                }
            }
        }
    }

    var arg_tags: [32]u16 = @splat(0);
    var arg_pays: [32]u64 = @splat(0);
    for (0..args.len) |i| {
        if (args[i].tag == 5 or args[i].tag == 6 or args[i].tag == 7 or args[i].tag == 8) {
            return .{
                .status = .trap,
                .code = "r09-native-abi-unsupported",
                .code_version = desc.code_version,
                .tier = .native,
                .serve_tier = "patch_native",
                .trap_code = 13,
            };
        }
        arg_tags[i] = args[i].tag;
        if (args[i].tag == @intFromEnum(bc.ValTag.string)) {
            if (args[i].asObj()) |sobj| {
                if (rt_mod.stringDecodeU16Alloc(self.rt.allocator, sobj) catch null) |units| {
                    defer self.rt.allocator.free(units);
                    arg_pays[i] = aot.str_from_u16_fn(aot.ctx, units.ptr, @intCast(units.len));
                } else {
                    arg_pays[i] = 0;
                }
            } else {
                arg_pays[i] = 0;
            }
        } else {
            arg_pays[i] = args[i].payload;
        }
    }

    var out_tag: u16 = 0;
    var out_pay: u64 = 0;
    aot.entry_fn(aot.ctx, &out_tag, &out_pay, @intCast(args.len), &arg_tags, &arg_pays);

    const native_tc = aot.trap_fn(aot.ctx);
    const native_has_exc = aot.has_exc_fn(aot.ctx) != 0;
    var exc_val = TsfgVal.undef();
    var exc_oom = false;
    var exc_unsupported = false;
    if (native_tc == 0 and native_has_exc) {
        const etag = aot.take_exc_tag_fn(aot.ctx);
        const epay = aot.take_exc_pay_fn(aot.ctx);
        if (etag == @intFromEnum(bc.ValTag.string)) {
            if (marshalAotStringToVm(vm_inst, aot, epay)) |sv| {
                exc_val = TsfgVal.fromTypedVal(sv);
            } else |_| {
                exc_oom = true;
            }
        } else if (etag == 5 or etag == 6 or etag == 7 or etag == 8) {
            exc_unsupported = true;
        } else {
            exc_val = .{ .tag = etag, .payload = epay };
        }
    }

    if (native_tc != 0 or native_has_exc) {
        aot.clear_call_state_fn(aot.ctx, limits.semantic_fuel, limits.call_depth);
    }
    if (!syncGlobalsFromAotModule(vm_inst, aot) or exc_oom) {
        return .{
            .status = .execution_abort,
            .code = "r05-execution-abort-oom",
            .code_version = desc.code_version,
            .tier = .native,
            .serve_tier = "patch_native",
            .trap_code = 12,
        };
    }
    if (exc_unsupported) {
        return .{
            .status = .trap,
            .code = "r09-native-abi-unsupported",
            .code_version = desc.code_version,
            .tier = .native,
            .serve_tier = "patch_native",
            .trap_code = 13,
        };
    }
    if (native_tc == 12) {
        return .{
            .status = .execution_abort,
            .code = "r05-execution-abort-oom",
            .code_version = desc.code_version,
            .tier = .native,
            .serve_tier = "patch_native",
            .trap_code = 12,
        };
    }
    if (native_tc != 0) {
        return .{
            .status = .trap,
            .code = mapAotTrapCode(native_tc),
            .code_version = desc.code_version,
            .tier = .native,
            .serve_tier = "patch_native",
            .trap_code = @intCast(native_tc),
        };
    }
    if (native_has_exc) {
        return .{
            .status = .managed_exception,
            .value = exc_val,
            .code = "r01-e-uncaught",
            .code_version = desc.code_version,
            .tier = .native,
            .serve_tier = "patch_native",
            .trap_code = 1,
        };
    }

    if (out_tag == @intFromEnum(bc.ValTag.string)) {
        const sv = marshalAotStringToVm(vm_inst, aot, out_pay) catch {
            return .{
                .status = .execution_abort,
                .code = "r05-execution-abort-oom",
                .code_version = desc.code_version,
                .tier = .native,
                .serve_tier = "patch_native",
                .trap_code = 12,
            };
        };
        if (out_str_utf8) |dst_buf| {
            if (vm.VmInstance.getStringObj(sv)) |sobj| {
                if (rt_mod.stringDecodeU16Alloc(vm_inst.rt.allocator, sobj) catch null) |units| {
                    defer vm_inst.rt.allocator.free(units);
                    const utf8 = std.unicode.utf16LeToUtf8Alloc(vm_inst.rt.allocator, units) catch null;
                    if (utf8) |u8s| {
                        defer vm_inst.rt.allocator.free(u8s);
                        dst_buf.appendSlice(vm_inst.rt.allocator, u8s) catch {};
                    }
                }
            }
        }
        return .{
            .status = .ok,
            .value = TsfgVal.fromTypedVal(sv),
            .code_version = desc.code_version,
            .tier = .native,
            .serve_tier = "patch_native",
        };
    }
    if (out_tag == 5 or out_tag == 6 or out_tag == 7 or out_tag == 8) {
        return .{
            .status = .trap,
            .code = "r09-native-abi-unsupported",
            .code_version = desc.code_version,
            .tier = .native,
            .serve_tier = "patch_native",
            .trap_code = 13,
        };
    }
    return .{
        .status = .ok,
        .value = .{ .tag = out_tag, .payload = out_pay },
        .code_version = desc.code_version,
        .tier = .native,
        .serve_tier = "patch_native",
    };
}

/// Unified cross-tier execution supporting arbitrary `TsfgVal` arguments, `env_obj`
/// closures, GC root pinning across moving minor GC (for ALL managed tags 5,6,7,8,9,14,15),
/// direct execution of `lease.desc` (never bypassed via mutable `hot_slots`),
/// all 4 cross-tier directions (`VM->VM`, `VM->Native`, `Native->VM`, `Native->Native`),
/// trap/exception propagation, and optional VM `DebugHook`.
pub fn invokeWithLeaseVal(
    self: *HotReloadRuntime,
    lease: SlotLease,
    env_obj: ?*gc_mod.GcObject,
    args: []const TsfgVal,
    limits: vm.RequestLimits,
    out_str_utf8: ?*std.ArrayList(u8),
) ValCallOutcome {
    const desc = lease.desc;

    // Root `env_obj` and ALL managed `TsfgVal` arguments (tags 5,6,7,8,9,14,15) in `GenGc`!
    var root_slots: [65]gc_mod.RootSlot = @splat(.{});
    const arg_root_count: usize = @min(args.len, 64);
    root_slots[0] = if (env_obj) |e| .{ .kind = .live_ref, .ptr = e } else .{ .kind = .scalar, .ptr = null };
    for (0..arg_root_count) |i| {
        if (args[i].isManaged()) {
            if (args[i].asObj()) |obj| {
                root_slots[1 + i] = .{ .kind = .live_ref, .ptr = obj };
            }
        }
    }
    var root_frame = gc_mod.RootFrame{ .slots = root_slots[0 .. 1 + arg_root_count] };
    self.rt.gc.pushRootFrame(&root_frame);
    defer self.rt.gc.popRootFrame(&root_frame);

    if (desc.tier == .native) {
        switch (desc.native_abi) {
            .unified_val => {
                const hot_fn = desc.hot_native_entry orelse return .{
                    .status = .execution_abort,
                    .code = "r09-missing-hot-native",
                    .code_version = desc.code_version,
                    .tier = .native,
                    .serve_tier = "patch_native",
                    .trap_code = 99,
                };
                var local_args: [64]TsfgVal = undefined;
                const n = @min(args.len, 64);
                for (0..n) |i| {
                    local_args[i] = args[i];
                    if (args[i].isManaged() and root_slots[1 + i].ptr != null) {
                        local_args[i].payload = @intFromPtr(root_slots[1 + i].ptr.?);
                    }
                }

                // Keep `local_args` managed payloads updated IN PLACE across minor GC during the native call!
                const LocalArgsHook = struct {
                    slice: []TsfgVal,
                    fn visit(ctx: *anyopaque, updater: *const fn (*gc_mod.GenGc, *?*gc_mod.GcObject) gc_mod.GcError!void, gc: *gc_mod.GenGc) gc_mod.GcError!void {
                        const h: *@This() = @ptrCast(@alignCast(ctx));
                        for (h.slice) |*av| {
                            if (av.isManaged()) {
                                if (av.asObj()) |o| {
                                    var p: ?*gc_mod.GcObject = o;
                                    try updater(gc, &p);
                                    av.payload = if (p) |np| @intFromPtr(np) else 0;
                                }
                            }
                        }
                    }
                };
                var args_hook = LocalArgsHook{ .slice = local_args[0..n] };
                const hooked = if (n > 0) blk: {
                    self.rt.gc.registerHandleHook(.{
                        .ctx = &args_hook,
                        .visit_fn = &LocalArgsHook.visit,
                    }) catch break :blk false;
                    break :blk true;
                } else false;
                defer if (hooked) self.rt.gc.unregisterHandleHook(&args_hook);

                var out_val = TsfgVal.undef();
                const eng_ptr: ?*anyopaque = self.engine_handle orelse @as(?*anyopaque, self);
                const use_host_api = (self.host_api != null and self.engine_handle != null);
                const engine_cur_depth: u32 = if (self.aot_cur_depth_ptr) |p| p.* else 0;
                const is_outer_native = (self.unified_call_depth == 0 and engine_cur_depth == 0);
                var nested_prev_max_depth: u32 = 0;
                var entered_nested_budget = false;
                if (use_host_api) {
                    const api = self.host_api.?;
                    const eff_depth = if (limits.call_depth == 0) 64 else limits.call_depth;
                    nested_prev_max_depth = api.enter_nested_budget(eng_ptr, limits.semantic_fuel, eff_depth);
                    entered_nested_budget = true;
                    if (is_outer_native) {
                        api.reset_call(eng_ptr, limits.semantic_fuel, eff_depth);
                    }
                }
                defer if (entered_nested_budget) {
                    self.host_api.?.leave_nested_budget(eng_ptr, nested_prev_max_depth);
                };
                self.unified_call_depth += 1;
                defer self.unified_call_depth -= 1;
                const prev_np = self.active_native_patch;
                self.active_native_patch = desc.native_patch;
                defer self.active_native_patch = prev_np;

                self.rt.gc.flushAotNurseryAccounting();
                self.rt.gc.refreshAotNurseryLimit();
                defer {
                    self.rt.gc.flushAotNurseryAccounting();
                    self.rt.gc.refreshAotNurseryLimit();
                }
                const rc = hot_fn(
                    eng_ptr,
                    if (root_slots[0].ptr) |p| @as(?*anyopaque, p) else null,
                    if (n > 0) &local_args else null,
                    @intCast(n),
                    &out_val,
                );

                var out_fuel: u64 = limits.semantic_fuel;
                if (!use_host_api) {
                    if (self.attached_vm) |vm_inst| {
                        if (vm_inst.depth > 0 and vm_inst.fuel < out_fuel) {
                            out_fuel = vm_inst.fuel;
                        }
                    }
                }
                if (use_host_api) {
                    const api = self.host_api.?;
                    const remaining_fuel = api.get_fuel(eng_ptr);
                    out_fuel = remaining_fuel;
                    if (self.attached_vm) |vm_inst| {
                        if (vm_inst.depth > 0) vm_inst.fuel = remaining_fuel;
                    }
                    const tr = api.get_trap(eng_ptr);
                    const has_ex = api.has_exc(eng_ptr) != 0;
                    if (tr != 0) {
                        // ONLY reset outer AOT state when unwinding the outermost native frame!
                        // Resetting during nested re-entrant `Native -> VM -> Native` would zero
                        // `eng.aot.cur_depth` while an outer `tsfg_rt_call_hot` still holds `defer cur_depth -= 1`.
                        if (is_outer_native) {
                            api.reset_call(eng_ptr, remaining_fuel, nested_prev_max_depth);
                        }
                        if (tr == 12) {
                            return .{
                                .status = .execution_abort,
                                .code = "r05-execution-abort-oom",
                                .code_version = desc.code_version,
                                .tier = .native,
                                .serve_tier = "patch_native",
                                .trap_code = 12,
                                .fuel_remaining = remaining_fuel,
                            };
                        }
                        return .{
                            .status = .trap,
                            .value = TsfgVal.undef(),
                            .code = mapAotTrapCode(@intCast(tr)),
                            .code_version = desc.code_version,
                            .tier = .native,
                            .serve_tier = "patch_native",
                            .trap_code = tr,
                            .fuel_remaining = remaining_fuel,
                        };
                    }
                    if (has_ex) {
                        const raw_exc = api.take_exc(eng_ptr);
                        const exc_v: TsfgVal = .{
                            .tag = raw_exc.tag,
                            .flags = raw_exc.flags,
                            .aux = raw_exc.aux,
                            .payload = raw_exc.payload,
                        };
                        return .{
                            .status = .managed_exception,
                            .value = exc_v,
                            .code = "r01-e-uncaught",
                            .code_version = desc.code_version,
                            .tier = .native,
                            .serve_tier = "patch_native",
                            .trap_code = 1,
                            .fuel_remaining = remaining_fuel,
                        };
                    }
                }

                if (rc != 0) {
                    return .{
                        .status = .trap,
                        .value = out_val,
                        .code = "r09-native-trap",
                        .code_version = desc.code_version,
                        .tier = .native,
                        .serve_tier = "patch_native",
                        .trap_code = rc,
                        .fuel_remaining = out_fuel,
                    };
                }
                if (out_val.tag == @intFromEnum(bc.ValTag.string)) {
                    if (out_str_utf8) |dst_buf| {
                        if (out_val.asObj()) |sobj| {
                            if (sobj.kind == .string_obj) {
                                const utf8 = rt_mod.stringToLossyUtf8Alloc(self.rt.allocator, sobj) catch null;
                                if (utf8) |u8s| {
                                    defer self.rt.allocator.free(u8s);
                                    dst_buf.appendSlice(self.rt.allocator, u8s) catch {};
                                }
                            }
                        }
                    }
                }
                return .{
                    .status = .ok,
                    .value = out_val,
                    .code_version = desc.code_version,
                    .tier = .native,
                    .serve_tier = "patch_native",
                    .fuel_remaining = out_fuel,
                };
            },
            .legacy_i32 => {
                const a0: i32 = if (args.len > 0) args[0].asI32() else 0;
                const a1: i32 = if (args.len > 1) args[1].asI32() else if (root_slots[0].ptr) |e| @intCast(@as(i64, @bitCast(e.scalars[0]))) else 0;
                const leg = invokeLegacyNative(self, desc, a0, a1);
                return .{
                    .status = leg.status,
                    .value = TsfgVal.fromI32(leg.value),
                    .code_version = leg.code_version,
                    .tier = .native,
                    .serve_tier = "patch_native",
                    .trap_code = leg.trap_code,
                    .fuel_remaining = limits.semantic_fuel,
                };
            },
            .aot_module_val => {
                if (self.attached_vm) |vm_inst| {
                    return invokeAotModuleDirect(self, vm_inst, desc, args, limits, out_str_utf8);
                }
                return .{
                    .status = .execution_abort,
                    .code = "r09-no-attached-vm",
                    .code_version = desc.code_version,
                    .tier = .native,
                    .serve_tier = "patch_native",
                    .trap_code = 97,
                };
            },
            .none => return .{
                .status = .execution_abort,
                .code = "r09-invalid-native-abi",
                .code_version = desc.code_version,
                .tier = .native,
                .serve_tier = "patch_native",
                .trap_code = 99,
            },
        }
    }

    // Bytecode tier execution: ALWAYS resolve target from `lease.desc`!
    self.rt.gc.flushAotNurseryAccounting();
    self.rt.gc.refreshAotNurseryLimit();
    const mod = desc.bc_module orelse return .{
        .status = .execution_abort,
        .code = "r09-missing-bytecode",
        .code_version = desc.code_version,
        .tier = .bytecode,
        .serve_tier = desc.serveTierName(),
        .trap_code = 98,
    };

    const fn_idx = mod.findFunctionIndex(desc.bc_fn_id) orelse return .{
        .status = .trap,
        .code = "r05-request-function",
        .code_version = desc.code_version,
        .tier = .bytecode,
        .serve_tier = desc.serveTierName(),
        .trap_code = 2,
    };
    const expected_params = mod.functions[fn_idx].param_count;

    var typed_args: [65]vm.TypedVal = undefined;
    var argc_out: usize = 0;
    const prepend_env = (root_slots[0].ptr != null and expected_params == args.len + 1);
    if (prepend_env) {
        typed_args[0] = vm.TypedVal.fromObj(root_slots[0].ptr.?);
        argc_out = 1;
    }
    const copy_n = @min(args.len, 64);
    for (0..copy_n) |i| {
        typed_args[argc_out] = args[i].toTypedVal();
        if (args[i].isManaged() and root_slots[1 + i].ptr != null) {
            typed_args[argc_out].obj_ptr = root_slots[1 + i].ptr;
            typed_args[argc_out].payload = root_slots[1 + i].ptr.?.id;
        }
        argc_out += 1;
    }
    const pass_n = @min(argc_out, expected_params);

    // When attached to a persistent `VmInstance`, execute directly via `lease.desc`'s pinned
    // `bc_module` + `bc_fn_idx` (temporarily pinning `hot_slots[fn_id]` when executing a
    // delayed lease so it NEVER executes a newer version published after `acquireLease`!).
    if (self.attached_vm) |vm_inst| {
        var bridge_ctx = VmHotBridgeCtx{ .hr = self, .vm_inst = vm_inst };
        var local_caps = rt_mod.CapabilityTable.init(self.allocator);
        defer local_caps.deinit();
        for (vm_inst.caps.grants.items) |g| {
            local_caps.grant(g.id, g.name, g.ctx, g.callback) catch {};
        }
        for (self.caps.grants.items) |g| {
            local_caps.grant(g.id, g.name, g.ctx, g.callback) catch {};
        }
        local_caps.grant(HOT_CALL_CAP_ID, "tsfg.call_hot", &bridge_ctx, &vmHostCallHotCallback) catch {};
        const saved_caps = vm_inst.caps;
        vm_inst.caps = &local_caps;
        defer vm_inst.caps = saved_caps;

        const was_reentrant = vm_inst.depth > 0;
        const res = if (desc.function_id < vm_inst.mod.functions.len and
            vm_inst.mod.functions[desc.function_id].param_count == expected_params and
            desc.function_id < vm_inst.hot_slots.len) blk: {
            const slot = &vm_inst.hot_slots[desc.function_id];
            const saved_entry = slot.current;
            const needs_pin = (saved_entry.tier == .patch_native) or
                (saved_entry.patch_mod != desc.bc_module) or
                (saved_entry.patch_fn_idx != desc.bc_fn_idx) or
                (saved_entry.code_version != desc.code_version);
            if (needs_pin) {
                slot.current = .{
                    .tier = if (desc.is_base) .base_bytecode else .patch_bytecode,
                    .code_version = desc.code_version,
                    .patch_mod = desc.bc_module,
                    .patch_fn_idx = desc.bc_fn_idx,
                };
            }
            defer if (needs_pin) {
                slot.current = saved_entry;
            };
            break :blk vm_inst.callFunctionReentrant(
                vm_inst.mod.functions[desc.function_id].function_id,
                typed_args[0..pass_n],
                limits,
                out_str_utf8,
            );
        } else vm_inst.callFunctionInModuleReentrant(
            mod,
            fn_idx,
            typed_args[0..pass_n],
            limits,
            out_str_utf8,
        );
        if (bridge_ctx.pending_status != .ok) {
            if (!was_reentrant) vm_inst.failed = false;
            return .{
                .status = bridge_ctx.pending_status,
                .value = bridge_ctx.pending_value,
                .code = bridge_ctx.pending_code,
                .code_version = desc.code_version,
                .tier = .bytecode,
                .serve_tier = desc.serveTierName(),
                .trap_code = bridge_ctx.pending_trap_code,
                .fuel_remaining = vm_inst.fuel,
            };
        }
        return mapVmOutcome(res, desc);
    }

    // Standalone bytecode execution with stack-managed `VmInstance` + `VmHotBridgeCtx` so
    // callee traps/exceptions/aborts halt `temp_vm` IMMEDIATELY at the next opcode boundary!
    var bridge_ctx = VmHotBridgeCtx{ .hr = self };
    var local_caps = rt_mod.CapabilityTable.init(self.allocator);
    defer local_caps.deinit();
    for (self.caps.grants.items) |g| {
        local_caps.grant(g.id, g.name, g.ctx, g.callback) catch {};
    }
    local_caps.grant(HOT_CALL_CAP_ID, "tsfg.call_hot", &bridge_ctx, &vmHostCallHotCallback) catch {};

    const temp_vm = vm.VmInstance.create(self.rt, mod, &local_caps, limits) catch {
        return .{
            .status = .execution_abort,
            .code = "r05-execution-abort-oom",
            .code_version = desc.code_version,
            .tier = .bytecode,
            .serve_tier = desc.serveTierName(),
            .trap_code = 12,
        };
    };
    defer temp_vm.destroy();
    bridge_ctx.vm_inst = temp_vm;

    const exec_res = temp_vm.callFunction(
        desc.bc_fn_id,
        typed_args[0..pass_n],
        limits,
        out_str_utf8,
    );
    if (bridge_ctx.pending_status != .ok) {
        return .{
            .status = bridge_ctx.pending_status,
            .value = bridge_ctx.pending_value,
            .code = bridge_ctx.pending_code,
            .code_version = desc.code_version,
            .tier = .bytecode,
            .serve_tier = desc.serveTierName(),
            .trap_code = bridge_ctx.pending_trap_code,
            .fuel_remaining = temp_vm.fuel,
        };
    }
    return mapVmOutcome(exec_res, desc);
}

fn mapVmOutcome(res: vm.ExecutionOutcome, desc: *const SlotDescriptor) ValCallOutcome {
    const st: rt_mod.BoundaryStatus = switch (res.status) {
        .ok => .ok,
        .managed_exception => .managed_exception,
        .trap => .trap,
        .execution_abort, .invalid_request => .execution_abort,
    };
    return .{
        .status = st,
        .value = if (st == .ok or st == .managed_exception) TsfgVal.fromTypedVal(res.value) else TsfgVal.undef(),
        .code = res.code,
        .code_version = desc.code_version,
        .tier = desc.tier,
        .serve_tier = desc.serveTierName(),
        .trap_code = if (st == .ok) 0 else 1,
        .fuel_remaining = res.fuel_remaining,
    };
}

pub fn invokeLegacyNative(self: *HotReloadRuntime, desc: *const SlotDescriptor, arg0: i32, arg1: i32) CallOutcome {
    const entry = desc.native_entry orelse return .{
        .status = .execution_abort,
        .code_version = desc.code_version,
        .tier = .native,
        .trap_code = 99,
    };
    var host = HostCallbackState{ .table = self };
    const cbs = R09RtCallbacks{
        .gc_alloc = &hrCbGcAlloc,
        .obj_read_scalar = &hrCbObjReadScalar,
        .obj_write_scalar = &hrCbObjWriteScalar,
        .gc_safepoint = &hrCbGcSafepoint,
        .call_hot_i32 = &hrCbCallHotI32,
        .set_trap = &hrCbSetTrap,
    };
    const rv = entry(&host, &cbs, arg0, arg1);
    if (host.trap_code != 0) {
        return .{
            .status = .trap,
            .value = 0,
            .code_version = desc.code_version,
            .tier = .native,
            .trap_code = host.trap_code,
        };
    }
    return .{
        .status = .ok,
        .value = rv,
        .code_version = desc.code_version,
        .tier = .native,
    };
}

/// Execute a function using an already-acquired `SlotLease` (supports testing
/// delayed calls that obtained an old entry before a hot-reload published!).
pub fn invokeWithLease(self: *HotReloadRuntime, lease: SlotLease, arg0: i32, arg1: i32) CallOutcome {
    const desc = lease.desc;
    if (desc.tier == .native and desc.native_abi == .legacy_i32) {
        return invokeLegacyNative(self, desc, arg0, arg1);
    }
    const args = [_]TsfgVal{ TsfgVal.fromI32(arg0), TsfgVal.fromI32(arg1) };
    const vr = invokeWithLeaseVal(self, lease, null, &args, .{}, null);
    return .{
        .status = vr.status,
        .value = if (vr.status == .ok) vr.value.asI32() else 0,
        .code_version = vr.code_version,
        .tier = vr.tier,
        .trap_code = vr.trap_code,
    };
}

// ============================================================================
// Phase 5: Differential Hybrid AOT Binding by Normalized 64-bit `fnSemanticHash`
// ============================================================================
pub const HybridAotFnCandidate = struct {
    fn_id: u32,
    fn_name: []const u8 = "",
    semantic_hash: u64,
    hash_is_hir_domain: bool = false,
    aot_fn_ptr: ?rt_mod.TsfgHotNativeFn = null,
    unboxed_fn: ?rt_mod.TsfgUnboxedNativeFn = null,
    scalar_arg_count: u16 = 0,
    vreg_arg_count: u16 = 0,
    vreg_ret_slots: u8 = 0,
    env_param_shift: bool = false,
    param_count: u16 = 0,
    global_block_idx: u32 = 0,
    module_id: u32 = 0,
};

pub fn deriveSiblingTmetaPathAlloc(allocator: std.mem.Allocator, file_path: []const u8) ![]u8 {
    const last_sep = std.mem.lastIndexOfAny(u8, file_path, "/\\");
    const last_dot = std.mem.lastIndexOfScalar(u8, file_path, '.');
    const stem = if (last_dot) |d|
        (if (last_sep == null or d > last_sep.?) file_path[0..d] else file_path)
    else
        file_path;
    return std.fmt.allocPrint(allocator, "{s}.tmeta", .{stem});
}

pub fn loadSiblingTmetaHashesFromDirAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    bytecode_path: []const u8,
) !?[]proto.TmetaFunctionHash {
    const cand_path = try deriveSiblingTmetaPathAlloc(allocator, bytecode_path);
    defer allocator.free(cand_path);
    const tm_bytes = dir.readFileAlloc(io, cand_path, allocator, .limited(8 * 1024 * 1024)) catch return null;
    defer allocator.free(tm_bytes);
    return try parseTmetaFunctionHashesAlloc(allocator, tm_bytes);
}

/// Auto-discover sibling `<stem>.tmeta` ONLY beside the candidate `<bytecode>` file
/// (NEVER beside `--hybrid-lib`, whose `tsfg_aot_fn_meta_table` already embeds the old
/// shipped library's HIR hashes).
pub fn loadCandidateSiblingTmetaHashesAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    bytecode_path: []const u8,
) !?[]proto.TmetaFunctionHash {
    return loadSiblingTmetaHashesFromDirAlloc(allocator, io, std.Io.Dir.cwd(), bytecode_path);
}

pub const HybridBindReport = struct {
    aot_kept: u32 = 0,
    vm_routed: u32 = 0,
    unboxed_count: u32 = 0,
};

pub const HybridLibInfo = struct {
    cell_base: u32 = 0,
    global_block_idx: u32 = 0,
    global_slot_count: usize = 0,
    fn_count: u32 = 0,
};

pub const HybridCliSessionOpts = struct {
    bytecode_path: []const u8,
    hybrid_base_path: ?[]const u8 = null,
    hybrid_tmeta_path: ?[]const u8 = null,
    in_memory_tmeta: ?[]const u8 = null,
    hybrid_lib_path: ?[]const u8 = null,
};

pub const HybridCliHostCallbacks = struct {
    ctx: *anyopaque,
    load_lib_fn: *const fn (*anyopaque, [*:0]const u8) ?*anyopaque,
    unload_lib_fn: *const fn (*anyopaque, *anyopaque) void,
    get_lib_info_fn: *const fn (*anyopaque) HybridLibInfo,
    collect_candidates_fn: *const fn (std.mem.Allocator, *std.ArrayList(HybridAotFnCandidate), *anyopaque, ?*const bc.VerifiedModule) anyerror!void,
    rebind_cell_map_fn: *const fn (std.mem.Allocator, *anyopaque, *const bc.VerifiedModule, u32) anyerror!void,
};

pub const HybridCliSession = struct {
    report: HybridBindReport = .{},
    hash_matched: u32 = 0,
    hash_changed: u32 = 0,
    tmeta_hash_count: usize = 0,
    cell_base: u32 = 0,
    lib_handle: ?*anyopaque = null,
    host_ctx: ?*anyopaque = null,
    unload_lib_fn: ?*const fn (*anyopaque, *anyopaque) void = null,

    pub fn deinit(self: *HybridCliSession, inst: *vm.VmInstance) void {
        if (self.lib_handle) |lh| {
            inst.shared_globals = null;
            if (self.unload_lib_fn) |uf| uf(self.host_ctx.?, lh);
            self.lib_handle = null;
        }
    }
};

/// Return true if `f` is a `$moduleInit` function with executable body instructions.
pub fn isNonEmptyModuleInit(f: *const bc.VerifiedFunction) bool {
    const is_init = std.mem.eql(u8, f.name, "$moduleInit") or std.mem.endsWith(u8, f.name, "::$moduleInit");
    if (!is_init) return false;
    const ops = f.unfused_ops;
    if (ops.len == 0) return false;
    if (ops.len == 2 and ops[0].op == @intFromEnum(bc.Op.fuel) and ops[1].op == @intFromEnum(bc.Op.ret)) {
        return false;
    }
    if (ops.len == 3 and ops[0].op == @intFromEnum(bc.Op.fuel) and
        (ops[1].op == @intFromEnum(bc.Op.const_undef) or ops[1].op == @intFromEnum(bc.Op.mov)) and
        ops[2].op == @intFromEnum(bc.Op.ret))
    {
        return false;
    }
    return true;
}

/// Shared `--hybrid-aot` loader & binder for `tsfg-runtime` and `tsfgc run`:
///   - Propagates explicit `--hybrid-tmeta` parse errors strictly.
///   - Binds `inst.shared_globals` to the loaded library's `ModuleGlobalBlock`.
///   - Shares `mh.shared_cell_base` between AOT `gMapPtr` (name-remapped `v1_idx -> v2_idx`)
///     and `bindHybridPatchBySemanticHash` (no split-brain).
pub fn loadAndBindHybridCliSession(
    allocator: std.mem.Allocator,
    io: std.Io,
    hot_opt: ?*HotReloadRuntime,
    cross_tier: *ct_registry.CrossTierRegistry,
    inst: *vm.VmInstance,
    opts: HybridCliSessionOpts,
    host: HybridCliHostCallbacks,
) !HybridCliSession {
    var session = HybridCliSession{
        .host_ctx = host.ctx,
        .unload_lib_fn = host.unload_lib_fn,
    };
    errdefer session.deinit(inst);

    var base_mod_opt: ?bc.VerifiedModule = null;
    defer if (base_mod_opt) |*bm| bm.deinit();
    if (opts.hybrid_base_path) |bp| {
        const base_bytes = try std.Io.Dir.cwd().readFileAlloc(io, bp, allocator, .limited(8 * 1024 * 1024));
        defer allocator.free(base_bytes);
        base_mod_opt = try bc.verifyAndPredecode(allocator, base_bytes, null);
        const bm = &base_mod_opt.?;
        for (0..inst.mod.functions.len) |fi| {
            const h_new = ct_registry.computeFnSemanticHash(inst.mod, @intCast(fi));
            const f = &inst.mod.functions[fi];
            const is_match = if (bm.findFunctionByName(f.name)) |bi|
                ct_registry.computeFnSemanticHash(bm, bi) == h_new
            else if (fi < bm.functions.len)
                ct_registry.computeFnSemanticHash(bm, @intCast(fi)) == h_new
            else
                false;
            if (is_match) session.hash_matched += 1 else session.hash_changed += 1;
        }
    } else if (opts.hybrid_lib_path != null) {
        session.hash_changed = @intCast(inst.mod.functions.len);
    }

    var tmeta_hashes_opt: ?[]proto.TmetaFunctionHash = null;
    defer if (tmeta_hashes_opt) |th| freeTmetaFunctionHashes(allocator, th);
    if (opts.hybrid_tmeta_path) |tp| {
        const tm_bytes = try std.Io.Dir.cwd().readFileAlloc(io, tp, allocator, .limited(8 * 1024 * 1024));
        defer allocator.free(tm_bytes);
        tmeta_hashes_opt = parseTmetaFunctionHashesAlloc(allocator, tm_bytes) catch return error.InvalidHybridTmeta;
    } else if (opts.in_memory_tmeta) |tm_bytes| {
        if (tm_bytes.len > 0) {
            tmeta_hashes_opt = parseTmetaFunctionHashesAlloc(allocator, tm_bytes) catch return error.InvalidHybridTmeta;
        }
    } else if (opts.hybrid_lib_path != null) {
        tmeta_hashes_opt = try loadCandidateSiblingTmetaHashesAlloc(allocator, io, opts.bytecode_path);
    }
    session.tmeta_hash_count = if (tmeta_hashes_opt) |th| th.len else 0;

    var aot_candidates: std.ArrayList(HybridAotFnCandidate) = .empty;
    defer aot_candidates.deinit(allocator);

    var eff_cell_base: u32 = if (inst.has_engine_cell_base) inst.cell_base else 0;
    if (opts.hybrid_lib_path) |lp| {
        const lp_z = try allocator.alloc(u8, lp.len + 1);
        defer allocator.free(lp_z);
        @memcpy(lp_z[0..lp.len], lp);
        lp_z[lp.len] = 0;
        const lh = host.load_lib_fn(host.ctx, @ptrCast(lp_z.ptr)) orelse return error.HybridLibLoadFailed;
        session.lib_handle = lh;

        const lib_info = host.get_lib_info_fn(lh);
        if (lib_info.global_block_idx != 0) {
            const gblock = cross_tier.globals.blockByIndex(lib_info.global_block_idx) orelse return error.InvalidGlobalBlock;
            try gblock.ensureCapacitySlots(allocator, @max(lib_info.global_slot_count, inst.mod.global_count));
            inst.shared_globals = gblock;
        }
        if (lib_info.cell_base != 0) {
            eff_cell_base = lib_info.cell_base;
            inst.cell_base = eff_cell_base;
            inst.has_engine_cell_base = true;
        }
        try host.collect_candidates_fn(
            allocator,
            &aot_candidates,
            lh,
            if (base_mod_opt) |*bm| bm else null,
        );
        try host.rebind_cell_map_fn(allocator, lh, inst.mod, eff_cell_base);
    }
    session.cell_base = eff_cell_base;

    if (aot_candidates.items.len > 0 or session.lib_handle != null) {
        session.report = try bindHybridPatchBySemanticHash(
            hot_opt,
            cross_tier,
            inst.mod,
            inst,
            aot_candidates.items,
            tmeta_hashes_opt,
            eff_cell_base,
            inst.mod.code_version,
        );
    } else {
        session.report.vm_routed = @intCast(inst.mod.functions.len);
    }
    return session;
}

/// Parse optional `functionHashes` entries from a `tsfg.tmeta` 1.5.0 envelope (or bare payload JSON).
pub fn parseTmetaFunctionHashesAlloc(
    allocator: std.mem.Allocator,
    tmeta_bytes: []const u8,
) ![]proto.TmetaFunctionHash {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const payload_json: []const u8 = blk: {
        if (r04_id.verifyEnvelope(a, tmeta_bytes, "tsfg.tmeta", 1, "1", r04_id.SCHEMA_TMETA, 8388608, 64)) |env| {
            break :blk env.value.payload;
        } else |_| {
            break :blk tmeta_bytes;
        }
    };

    const FnHashesOnly = struct {
        functionHashes: ?[]const proto.TmetaFunctionHash = null,
    };
    const parsed = try std.json.parseFromSlice(FnHashesOnly, a, payload_json, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
    const src = parsed.value.functionHashes orelse return &.{};
    const out = try allocator.alloc(proto.TmetaFunctionHash, src.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |e| {
            allocator.free(e.name);
            allocator.free(e.semanticHash);
            if (e.unboxedSymbol) |sym| allocator.free(sym);
        }
        allocator.free(out);
    }
    for (src, 0..) |e, i| {
        const name_copy = try allocator.dupe(u8, e.name);
        errdefer allocator.free(name_copy);
        const hash_copy = try allocator.dupe(u8, e.semanticHash);
        errdefer allocator.free(hash_copy);
        const sym_copy: ?[]const u8 = if (e.unboxedSymbol) |s| try allocator.dupe(u8, s) else null;
        out[i] = .{
            .fnIndex = e.fnIndex,
            .name = name_copy,
            .scalarArgCount = e.scalarArgCount,
            .semanticHash = hash_copy,
            .unboxedSymbol = sym_copy,
            .vregArgCount = e.vregArgCount,
            .vregRetSlots = e.vregRetSlots,
        };
        built += 1;
    }
    return out;
}

pub fn freeTmetaFunctionHashes(allocator: std.mem.Allocator, list: []proto.TmetaFunctionHash) void {
    for (list) |e| {
        allocator.free(e.name);
        allocator.free(e.semanticHash);
        if (e.unboxedSymbol) |sym| allocator.free(sym);
    }
    if (list.len > 0) allocator.free(list);
}

fn findTmetaEntry(
    tmeta_hashes: ?[]const proto.TmetaFunctionHash,
    fn_idx: u32,
    fn_name: []const u8,
) ?proto.TmetaFunctionHash {
    const list = tmeta_hashes orelse return null;
    if (fn_name.len > 0) {
        for (list) |e| {
            if (e.fnIndex == fn_idx and std.mem.eql(u8, e.name, fn_name)) return e;
        }
        for (list) |e| {
            if (std.mem.eql(u8, e.name, fn_name)) return e;
        }
        return null;
    }
    for (list) |e| {
        if (e.fnIndex == fn_idx and e.name.len == 0) return e;
    }
    return null;
}

fn findMatchingAotCandidate(
    candidates: []const HybridAotFnCandidate,
    fn_idx: u32,
    fn_name: []const u8,
    bc_hash: u64,
    bc_is_hir_domain: bool,
    tmeta_entry: ?proto.TmetaFunctionHash,
) ?HybridAotFnCandidate {
    if (bc_hash == 0) return null;
    for (candidates) |cand| {
        if (cand.aot_fn_ptr == null and cand.unboxed_fn == null) continue;
        if (!ct_registry.isValidVregRetSlots(cand.vreg_ret_slots)) continue;
        if (cand.hash_is_hir_domain and !bc_is_hir_domain) continue;
        if (cand.semantic_hash != bc_hash) continue;
        // Require matching name when both sides provide names (prevents cross-name hash aliasing).
        if (cand.fn_name.len > 0 and fn_name.len > 0) {
            if (!std.mem.eql(u8, cand.fn_name, fn_name)) continue;
        } else if (cand.fn_id != fn_idx) {
            continue;
        }
        // Verify optional `.tmeta` 1.5.0 slot layout compatibility when provided.
        if (tmeta_entry) |tm| {
            if (tm.scalarArgCount) |sc| {
                if (cand.scalar_arg_count != sc) continue;
            }
            if (tm.vregArgCount) |vc| {
                if (cand.vreg_arg_count != vc) continue;
            }
            if (tm.vregRetSlots) |vr| {
                if (cand.vreg_ret_slots != vr) continue;
            }
        }
        return cand;
    }
    return null;
}

/// Differential hybrid AOT/VM binding driven by normalized 64-bit `fnSemanticHash`:
///   - Unchanged functions (`hash_bytecode == hash_aot` and matching signature/slot layout) keep
///     their `CrossTierFnCell` (and optional `HotReloadRuntime.FunctionCell`) bound directly to
///     native AOT (`unboxed_fn` when available, else boxed `aot_fn_ptr`).
///   - Modified or newly added functions (`hash_bytecode != hash_aot`, missing from AOT table, or
///     slot-layout mismatch) route to VM (`vm_mod` / `vm_inst`, honoring `--stencil` when enabled).
/// Works both when `.tmeta` 1.5.0 supplies `functionHashes` AND when comparing loaded bytecode
/// modules directly via `ct_registry.computeFnSemanticHash`.
pub fn bindHybridPatchBySemanticHash(
    hot_opt: ?*HotReloadRuntime,
    cross_tier: *ct_registry.CrossTierRegistry,
    vm_mod: *const bc.VerifiedModule,
    vm_inst: *vm.VmInstance,
    aot_candidates: []const HybridAotFnCandidate,
    tmeta_hashes: ?[]const proto.TmetaFunctionHash,
    cell_base_opt: ?u32,
    code_version: u64,
) !HybridBindReport {
    if (tmeta_hashes == null) {
        for (aot_candidates) |cand| {
            if (cand.hash_is_hir_domain) return error.HybridTmetaRequiredForNativeLib;
        }
    }
    var report = HybridBindReport{};
    const cell_base: u32 = cell_base_opt orelse if (vm_inst.has_engine_cell_base) vm_inst.cell_base else 0;
    const gblock_idx: u32 = if (vm_inst.shared_globals) |sg| sg.block_idx else 0;

    for (0..vm_mod.functions.len) |i| {
        const local_idx: u32 = @intCast(i);
        const f = &vm_mod.functions[local_idx];
        const cell_id = cell_base + local_idx;
        const tm_opt = findTmetaEntry(tmeta_hashes, local_idx, f.name);
        const tm_hash_opt: ?u64 = if (tm_opt) |tm| ct_registry.parseSemanticHashHex(tm.semanticHash) else null;
        const bc_hash: u64 = tm_hash_opt orelse ct_registry.computeFnSemanticHash(vm_mod, local_idx);
        const bc_is_hir_domain: bool = tm_hash_opt != null;

        if (findMatchingAotCandidate(aot_candidates, local_idx, f.name, bc_hash, bc_is_hir_domain, tm_opt)) |cand| {
            const eff_pcount: u16 = if (cand.param_count > 0) cand.param_count else f.param_count;
            const eff_gblk: u32 = if (cand.global_block_idx != 0) cand.global_block_idx else gblock_idx;
            const inferred_ret: ?vm.ValTag = if (cand.vreg_ret_slots == 4)
                .mat4f
            else
                ct_registry.inferUniformRetTag(vm_mod, local_idx);
            const eff_ret_tag: ?vm.ValTag = if (cand.vreg_ret_slots == 0)
                (if (inferred_ret) |rt| switch (rt) {
                    .vec3f, .vec4f, .quatf, .mat4f => null,
                    else => rt,
                } else null)
            else
                inferred_ret;
            try cross_tier.registerAotCellUnboxed(
                cell_id,
                cand.aot_fn_ptr,
                .{
                    .unboxed_fn = cand.unboxed_fn,
                    .semantic_hash = bc_hash,
                    .scalar_arg_count = cand.scalar_arg_count,
                    .vreg_arg_count = cand.vreg_arg_count,
                    .vreg_ret_slots = cand.vreg_ret_slots,
                    .ret_tag = eff_ret_tag,
                },
                cand.module_id,
                local_idx,
                eff_gblk,
                cand.env_param_shift or ct_registry.CrossTierRegistry.fnExpectsEnvParam(f),
                eff_pcount,
            );
            if (hot_opt) |hr| {
                if (cand.aot_fn_ptr) |boxed_fp| {
                    publishHotHybridCell(hr, cell_id, local_idx, f, vm_mod, code_version, true, boxed_fp);
                }
            }
            report.aot_kept += 1;
            if (cand.unboxed_fn != null) report.unboxed_count += 1;
        } else {
            const expects_env = ct_registry.CrossTierRegistry.fnExpectsEnvParam(f);
            try cross_tier.registerVmCell(cell_id, 0, vm_mod, vm_inst, local_idx, gblock_idx, expects_env);
            if (cross_tier.lookupPtr(cell_id)) |cptr| {
                cptr.semantic_hash = bc_hash;
            }
            if (hot_opt) |hr| {
                publishHotHybridCell(hr, cell_id, local_idx, f, vm_mod, code_version, false, null);
            }
            report.vm_routed += 1;
        }
    }
    return report;
}

fn publishHotHybridCell(
    hr: *HotReloadRuntime,
    cell_id: u32,
    local_idx: u32,
    f: *const bc.VerifiedFunction,
    vm_mod: *const bc.VerifiedModule,
    code_version: u64,
    is_aot: bool,
    aot_fn_ptr: ?rt_mod.TsfgHotNativeFn,
) void {
    hr.publish_lock.lock();
    defer hr.publish_lock.unlock();
    const cell = hr.cells.get(cell_id) orelse return;
    const old_desc = cell.current.load(.acquire);
    const next_ver = if (code_version > old_desc.code_version) code_version else old_desc.code_version + 1;
    const new_desc = hr.allocator.create(SlotDescriptor) catch return;
    const bridged_fn: ?types.TsfgHotNativeFn = if (is_aot and aot_fn_ptr != null)
        @ptrCast(@alignCast(aot_fn_ptr.?))
    else
        null;
    new_desc.* = .{
        .function_id = cell_id,
        .code_version = next_ver,
        .tier = if (is_aot) .native else .bytecode,
        .is_base = false,
        .kind = cell.kind,
        .is_exported = f.is_exported,
        .native_abi = if (is_aot) .unified_val else .none,
        .signature_hash = old_desc.signature_hash,
        .effect_hash = old_desc.effect_hash,
        .capture_layout_hash = old_desc.capture_layout_hash,
        .static_schema_hash = hr.static_state.schema_hash,
        .hot_native_entry = bridged_fn,
        .bc_module = if (is_aot) null else vm_mod,
        .bc_fn_id = f.function_id,
        .bc_fn_idx = local_idx,
    };
    const ep = hr.global_epoch.fetchAdd(1, .acq_rel) + 1;
    old_desc.retired_epoch = ep;
    old_desc.retired = true;
    hr.retired.append(hr.allocator, old_desc) catch {
        hr.allocator.destroy(new_desc);
        return;
    };
    cell.current.store(new_desc, .release);
    mirrorToAttachedVmLocked(hr, cell_id, new_desc);
    hr.total_publishes += 1;
}
