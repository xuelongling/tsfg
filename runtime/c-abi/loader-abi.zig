// SPDX-License-Identifier: MIT
// Module loading, bytecode/native hot-library lifecycle, and cross-tier hot-call C-ABI entrypoints.

const std = @import("std");
const bytecode = @import("../tsfg-bytecode.zig");
const vm = @import("../tsfg-vm.zig");
const gc = @import("../gen-gc.zig");
const platform = @import("../tsfg-platform.zig");
const hot_reload = @import("../hot-reload.zig");
const rt_facade = @import("../tsfg-runtime.zig");
const c_eng = @import("engine.zig");
const hot_reload_abi = @import("hot-reload-abi.zig");
const numeric_ops = @import("../core/numeric-ops.zig");
const cross_tier_globals = @import("../cross-tier/module-globals.zig");
const cross_tier_reg = @import("../cross-tier/registry.zig");
const cross_tier_thunks = @import("../cross-tier/thunks.zig");

const TsfgEngine = c_eng.TsfgEngine;
const TsfgVal = c_eng.TsfgVal;
const TsfgHotNativeFn = c_eng.TsfgHotNativeFn;
const TsfgHotModuleDesc = c_eng.TsfgHotModuleDesc;
const TsfgStaticHotModuleBind = c_eng.TsfgStaticHotModuleBind;
const TsfgHostApi = c_eng.TsfgHostApi;
const TSFG_LOAD_AUTO_INIT = c_eng.TSFG_LOAD_AUTO_INIT;
/// Internal loader flag emitted by static AOT entry harnesses to bind embedded companion VM bytecode
/// onto Block 0 + `cell_base = 0` with engine-owned cleanup (zero leak).
pub const TSFG_LOAD_BIND_STATIC_COMPANION: u32 = 1 << 30;
const TSFG_HOT_MODULE_DESC_MAGIC = c_eng.TSFG_HOT_MODULE_DESC_MAGIC;
const TSFG_HOT_MODULE_DESC_VERSION = c_eng.TSFG_HOT_MODULE_DESC_VERSION;
const TRAP_NONE = c_eng.TRAP_NONE;
const TRAP_DEPTH = c_eng.TRAP_DEPTH;
const TRAP_OOM = c_eng.TRAP_OOM;
const TRAP_INVALID_HANDLE = c_eng.TRAP_INVALID_HANDLE;
const unwrapEngine = c_eng.unwrapEngine;
const unwrapObj = c_eng.unwrapObj;

/// 13-entry pure-software deterministic transcendental math table bound into `hot-dll`/`hot-so`
/// via optional `tsfg_hot_bind_det_math` (exact index order 0..12).
pub const DET_MATH_FN_TABLE = [13]*const anyopaque{
    @ptrCast(&numeric_ops.tsfg_rt_det_sqrt_f64),
    @ptrCast(&numeric_ops.tsfg_rt_det_sin_f64),
    @ptrCast(&numeric_ops.tsfg_rt_det_cos_f64),
    @ptrCast(&numeric_ops.tsfg_rt_det_tan_f64),
    @ptrCast(&numeric_ops.tsfg_rt_det_asin_f64),
    @ptrCast(&numeric_ops.tsfg_rt_det_acos_f64),
    @ptrCast(&numeric_ops.tsfg_rt_det_atan_f64),
    @ptrCast(&numeric_ops.tsfg_rt_det_atan2_f64),
    @ptrCast(&numeric_ops.tsfg_rt_det_exp_f64),
    @ptrCast(&numeric_ops.tsfg_rt_det_log_f64),
    @ptrCast(&numeric_ops.tsfg_rt_det_pow_f64),
    @ptrCast(&numeric_ops.tsfg_rt_det_cbrt_f64),
    @ptrCast(&numeric_ops.tsfg_rt_det_hypot_f64),
};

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
    cell_base: u32 = 0,
    cell_ids: []u32 = &.{},
    global_block_idx: u32 = 0,
};

var g_native_lib_lock: NativeLibSpinLock = .{};
var g_native_lib_refs: std.AutoHashMapUnmanaged(usize, NativeLibRefEntry) = .empty;
var g_next_aot_cell_base: std.atomic.Value(u32) = std.atomic.Value(u32).init(0x2000_0000);
var g_next_aot_global_block: std.atomic.Value(u32) = std.atomic.Value(u32).init(cross_tier_globals.AOT_BLOCK_IDX_MIN);

pub const TsfgModuleKind = enum(u8) {
    vm_bytecode = 0,
    aot_hot_lib = 1,
};

pub const TsfgFastEvalI32Fn = *const fn (?*anyopaque, i32, i32, *i32) callconv(.c) i32;

pub const AotExportCacheEntry = struct {
    name: []u8,
    fn_ptr: TsfgHotNativeFn,
    fast_i32_ptr: ?TsfgFastEvalI32Fn = null,
    fast_i32_checked: bool = false,
};

pub const DescFastI32Cache = struct {
    ptr: ?TsfgFastEvalI32Fn = null,
    checked: bool = false,
};

/// Reusable loaded module handle unified across VM `.tbc`, dynamic AOT `hot-dll`/`hot-so`,
/// and statically linked AOT modules (plus mixed companion VM).
pub const TsfgModule = struct {
    kind: TsfgModuleKind = .vm_bytecode,
    is_static_module: bool = false,
    engine: *TsfgEngine,
    init_done: bool = false,
    stable_mod_id: u32 = 0,
    cross_tier_mod_id: u32 = 0,
    companion_cross_tier_mod_id: u32 = 0,
    global_block_idx: u32 = 0,
    aot_cell_base: u32 = 0,
    aot_fn_count: u32 = 0,
    mod: ?*bytecode.VerifiedModule = null,
    inst: ?*vm.VmInstance = null,
    native_lib: ?platform.DynLibHandle = null,
    hot_desc: ?*const TsfgHotModuleDesc = null,
    bound_redirect_table: ?[*]?*anyopaque = null,
    aot_cell_ids: std.ArrayList(u32) = .empty,
    aot_fallback_exports: std.ArrayList(AotExportCacheEntry) = .empty,
    aot_desc_fast_i32: std.ArrayList(DescFastI32Cache) = .empty,
};

pub fn vmEngineIsNativeCellFn(ctx: *anyopaque, cell_id: u32, _: bool) bool {
    const eng: *TsfgEngine = @ptrCast(@alignCast(ctx));
    const clean_id = cell_id & 0x7FFF_FFFF;
    if (eng.cross_tier.lookupPtr(clean_id)) |cell| {
        if (cell.tier == .aot) return true;
        if (eng.vm_instances.items.len > 1 and cell.vm_inst != null) return true;
    }
    if (eng.hot.cells.get(clean_id)) |hc| {
        return hc.current.load(.acquire).tier == .native;
    }
    return false;
}

fn loadVecStoreSlots(store: *@import("../core/vec-math.zig").VecStore, tag: vm.ValTag, handle: u64, dst: [*][4]f32) bool {
    return switch (tag) {
        .vec3f => blk: {
            const v = store.loadVec3(handle) catch break :blk false;
            dst[0] = .{ v.x, v.y, v.z, 0.0 };
            break :blk true;
        },
        .vec4f => blk: {
            const v = store.loadVec4(handle) catch break :blk false;
            dst[0] = .{ v.x, v.y, v.z, v.w };
            break :blk true;
        },
        .quatf => blk: {
            const q = store.loadQuat(handle) catch break :blk false;
            dst[0] = .{ q.x, q.y, q.z, q.w };
            break :blk true;
        },
        .mat4f => blk: {
            const m = store.loadMat4(handle) catch break :blk false;
            dst[0] = .{ m.c0.x, m.c0.y, m.c0.z, m.c0.w };
            dst[1] = .{ m.c1.x, m.c1.y, m.c1.z, m.c1.w };
            dst[2] = .{ m.c2.x, m.c2.y, m.c2.z, m.c2.w };
            dst[3] = .{ m.c3.x, m.c3.y, m.c3.z, m.c3.w };
            break :blk true;
        },
        else => false,
    };
}

fn storeVecSlotsToStore(store: *@import("../core/vec-math.zig").VecStore, tag: vm.ValTag, src: [*]const [4]f32) ?u64 {
    return switch (tag) {
        .vec3f => store.storeVec3(.{ .x = src[0][0], .y = src[0][1], .z = src[0][2], ._pad = 0.0 }) catch null,
        .vec4f => store.storeVec4(.{ .x = src[0][0], .y = src[0][1], .z = src[0][2], .w = src[0][3] }) catch null,
        .quatf => store.storeQuat(.{ .x = src[0][0], .y = src[0][1], .z = src[0][2], .w = src[0][3] }) catch null,
        .mat4f => store.storeMat4(.{
            .c0 = .{ .x = src[0][0], .y = src[0][1], .z = src[0][2], .w = src[0][3] },
            .c1 = .{ .x = src[1][0], .y = src[1][1], .z = src[1][2], .w = src[1][3] },
            .c2 = .{ .x = src[2][0], .y = src[2][1], .z = src[2][2], .w = src[2][3] },
            .c3 = .{ .x = src[3][0], .y = src[3][1], .z = src[3][2], .w = src[3][3] },
        }) catch null,
        else => null,
    };
}

fn buildScalarTypedVal(ret_tag: vm.ValTag, raw: u64) vm.TypedVal {
    if (ret_tag.isManagedRef()) {
        const obj_opt: ?*gc.GcObject = if (raw == 0) null else @ptrFromInt(@as(usize, @intCast(raw)));
        return .{
            .tag = ret_tag,
            .payload = if (obj_opt) |o| o.getExistingStableId() else 0,
            .obj_ptr = obj_opt,
        };
    }
    const bits: u64 = switch (ret_tag) {
        .i32, .u32, .f32 => @as(u32, @truncate(raw)),
        .bool => @intFromBool(raw != 0),
        .@"undefined", .@"null" => 0,
        else => raw,
    };
    return .{ .tag = ret_tag, .payload = bits, .obj_ptr = null };
}

fn callAotUnboxedFromTypedArgs(
    eng: *TsfgEngine,
    vm_inst: *vm.VmInstance,
    cell: *const cross_tier_reg.CrossTierFnCell,
    args: []const vm.TypedVal,
) vm.HotDispatchResult {
    var scalars_buf: [64]u64 = undefined;
    var vregs_buf: [64][4]f32 align(16) = undefined;
    var sc_idx: usize = 0;
    var vr_idx: usize = 0;
    for (args) |a| {
        if (vm.reg_file.isWideVecTag(a.tag)) {
            const n = vm.reg_file.vregSlotCountForTag(a.tag);
            if (vr_idx + n > vregs_buf.len) {
                return .{ .handled = true, .trapped = true, .trap_code = "r01-t-invalid-handle" };
            }
            if (vm.reg_file.isInlineVregRaw(a.payload)) {
                const src_abs = vm.reg_file.inlineVregAbsIdx(a.payload);
                if (src_abs + n > vm_inst.reg_file.vregs.len) {
                    return .{ .handled = true, .trapped = true, .trap_code = "r01-t-invalid-handle" };
                }
                for (0..n) |k| vregs_buf[vr_idx + k] = vm_inst.reg_file.vregs[src_abs + k];
            } else if (!loadVecStoreSlots(&eng.rt.vec_store, a.tag, a.payload, vregs_buf[vr_idx..].ptr)) {
                return .{ .handled = true, .trapped = true, .trap_code = "r01-t-invalid-handle" };
            }
            vr_idx += n;
        } else {
            if (sc_idx >= scalars_buf.len) {
                return .{ .handled = true, .trapped = true, .trap_code = "r01-t-invalid-handle" };
            }
            scalars_buf[sc_idx] = if (a.tag.isManagedRef())
                (if (a.obj_ptr) |p| @intFromPtr(p) else 0)
            else
                a.payload;
            sc_idx += 1;
        }
    }
    var out_scalar: u64 = 0;
    var out_vregs: [4][4]f32 align(16) = undefined;
    const out_v_ptr: ?*align(16) [4]f32 = if (cell.vreg_ret_slots > 0) &out_vregs[0] else null;
    const hr = cross_tier_thunks.callAotUnboxedCellPtrFromVm(
        eng,
        vm_inst,
        cell,
        if (sc_idx > 0) scalars_buf[0..sc_idx].ptr else null,
        if (vr_idx > 0) vregs_buf[0..vr_idx].ptr else null,
        &out_scalar,
        out_v_ptr,
        null,
        null,
        null,
    );
    if (hr.trapped or hr.threw or !hr.handled) return hr;
    if (cell.vreg_ret_slots > 0) {
        const ret_tag: vm.ValTag = if (cell.ret_tag) |t| t else if (cell.vreg_ret_slots == 4) .mat4f else .vec3f;
        const handle = storeVecSlotsToStore(&eng.rt.vec_store, ret_tag, &out_vregs) orelse {
            return .{ .handled = true, .trapped = true, .trap_code = "r01-t-oom" };
        };
        return .{ .handled = true, .value = .{ .tag = ret_tag, .payload = handle, .obj_ptr = null } };
    }
    const ret_tag: vm.ValTag = cell.ret_tag orelse .i32;
    return .{ .handled = true, .value = buildScalarTypedVal(ret_tag, out_scalar) };
}

/// Zero-marshaling `VM -> AOT` hook invoked before `frame.materializeTypedArgs`.
pub fn vmEngineUnboxedDispatchHook(
    ctx: *anyopaque,
    vm_inst: *vm.VmInstance,
    cell_id: u32,
    frame: vm.reg_file.RegFrame,
    arg_base: u16,
    arg_count: u16,
    dst: u16,
    _: bool,
) vm.UnboxedDispatchResult {
    const eng: *TsfgEngine = @ptrCast(@alignCast(ctx));
    const clean_id = cell_id & 0x7FFF_FFFF;
    const cell = eng.cross_tier.lookupPtr(clean_id) orelse return .{ .status = .not_handled };
    if (cell.tier != .aot or !cell.active or cell.unboxed_fn == null or cell.env_param_shift) {
        return .{ .status = .not_handled };
    }
    if (cell.vreg_ret_slots > 0) {
        if (dst == 0xFFFF or frame.vreg_file == null or dst >= frame.vreg_map.len or frame.vreg_map[dst] == vm.reg_file.NO_VREG) {
            return .{ .status = .not_handled };
        }
        if (cell.ret_tag == null and cell.vreg_ret_slots != 4 and cell.aot_fn_ptr != null) {
            return .{ .status = .not_handled };
        }
    } else if (dst != 0xFFFF and cell.ret_tag == null and cell.aot_fn_ptr != null) {
        return .{ .status = .not_handled };
    }

    const base_i: usize = arg_base;
    const argc_i: usize = arg_count;
    if (base_i + argc_i > frame.len) return .{ .status = .not_handled };

    var scalars_buf: [16]u64 = undefined;
    var vregs_buf: [16][4]f32 align(16) = undefined;
    var scalars_ptr: ?[*]const u64 = null;
    var vregs_ptr: ?[*]const [4]f32 = null;

    if (cell.vreg_arg_count == 0) {
        if (argc_i != cell.scalar_arg_count) return .{ .status = .not_handled };
        for (0..argc_i) |k| {
            if (vm.reg_file.isWideVecTag(frame.tags[base_i + k])) return .{ .status = .not_handled };
        }
        if (argc_i > 0) scalars_ptr = frame.scalars + base_i;
    } else {
        if (argc_i > 16) return .{ .status = .not_handled };
        var sc_idx: usize = 0;
        var vr_idx: usize = 0;
        for (0..argc_i) |k| {
            const slot = base_i + k;
            const tg = frame.tags[slot];
            const raw = frame.scalars[slot];
            if (vm.reg_file.isWideVecTag(tg)) {
                const n = vm.reg_file.vregSlotCountForTag(tg);
                if (vr_idx + n > vregs_buf.len) return .{ .status = .not_handled };
                if (vm.reg_file.isInlineVregRaw(raw)) {
                    const vf = frame.vreg_file orelse return .{ .status = .not_handled };
                    const src_abs = vm.reg_file.inlineVregAbsIdx(raw);
                    if (src_abs + n > vf.vregs.len) return .{ .status = .not_handled };
                    for (0..n) |j| vregs_buf[vr_idx + j] = vf.vregs[src_abs + j];
                } else if (!loadVecStoreSlots(&eng.rt.vec_store, tg, raw, vregs_buf[vr_idx..].ptr)) {
                    return .{ .status = .not_handled };
                }
                vr_idx += n;
            } else {
                if (sc_idx >= scalars_buf.len) return .{ .status = .not_handled };
                scalars_buf[sc_idx] = raw;
                sc_idx += 1;
            }
        }
        if (sc_idx != cell.scalar_arg_count or vr_idx != cell.vreg_arg_count) {
            return .{ .status = .not_handled };
        }
        if (sc_idx > 0) scalars_ptr = scalars_buf[0..sc_idx].ptr;
        if (vr_idx > 0) vregs_ptr = vregs_buf[0..vr_idx].ptr;
    }

    var out_scalar: u64 = 0;
    var out_vregs: [4][4]f32 align(16) = undefined;
    const ret_slots = cell.vreg_ret_slots;
    const out_v_ptr: ?*align(16) [4]f32 = if (ret_slots > 0) &out_vregs[0] else null;
    const hr = cross_tier_thunks.callAotUnboxedCellPtrFromVm(
        eng,
        vm_inst,
        cell,
        scalars_ptr,
        vregs_ptr,
        &out_scalar,
        out_v_ptr,
        null,
        null,
        null,
    );
    if (hr.trapped) return .{ .status = .trapped, .trap_code = hr.trap_code };
    if (hr.threw) return .{ .status = .threw, .exc_val = hr.exc_val };
    if (!hr.handled) return .{ .status = .not_handled };

    if (ret_slots > 0) {
        const ret_tag: vm.ValTag = if (cell.ret_tag) |t| t else if (ret_slots == 4) .mat4f else .vec3f;
        const dst_abs = frame.vreg_base + frame.vreg_map[dst];
        // Re-read `vm_inst.reg_file.vregs` in case a re-entrant `AOT -> VM` call grew the buffer.
        if (dst_abs + ret_slots > vm_inst.reg_file.vregs.len) {
            return .{ .status = .trapped, .trap_code = "r05-execution-abort-invalid-frame" };
        }
        for (0..ret_slots) |j| vm_inst.reg_file.vregs[dst_abs + j] = out_vregs[j];
        frame.scalars[dst] = vm.reg_file.packInlineVregRaw(dst_abs);
        frame.tags[dst] = ret_tag;
        return .{ .status = .handled_wrote_frame };
    }
    if (dst == 0xFFFF) return .{ .status = .handled_wrote_frame };
    const ret_tag: vm.ValTag = cell.ret_tag orelse .i32;
    return .{ .status = .handled_value, .value = buildScalarTypedVal(ret_tag, out_scalar) };
}

/// Populate `out` with AOT function candidates exported by a loaded `--hybrid-lib` handle
/// (prefers `tsfg_aot_fn_meta_table`/`tsfg_aot_fn_meta_count`, falls back to `tsfg_hot_module_desc`
/// + `__tsfg_ub_fn_<i>` / `__tsfg_ub_<safeExportName>`).
pub fn collectHybridAotCandidatesFromModule(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(c_eng.HybridAotFnCandidate),
    mod_handle: *anyopaque,
    base_mod: ?*const bytecode.VerifiedModule,
) !void {
    const mh: *TsfgModule = @ptrCast(@alignCast(mod_handle));
    const hmod = mh.native_lib orelse return;
    const meta_ptr_raw = platform.lookupSymbol(hmod, "tsfg_aot_fn_meta_table");
    const meta_cnt_raw = platform.lookupSymbol(hmod, "tsfg_aot_fn_meta_count");
    if (meta_ptr_raw != null and meta_cnt_raw != null) {
        const cnt_ptr: *const u32 = @ptrCast(@alignCast(meta_cnt_raw.?));
        const tbl_ptr: [*]const c_eng.TsfgAotFnMetaEntry = @ptrCast(@alignCast(meta_ptr_raw.?));
        const count = @min(@as(usize, cnt_ptr.*), 65536);
        for (0..count) |mi| {
            const e = tbl_ptr[mi];
            if (e.boxed_fn == null and e.unboxed_fn == null) continue;
            try out.append(allocator, .{
                .fn_id = e.fn_index,
                .fn_name = if (e.name) |np| std.mem.span(np) else "",
                .semantic_hash = e.semantic_hash,
                .hash_is_hir_domain = true,
                .aot_fn_ptr = e.boxed_fn,
                .unboxed_fn = e.unboxed_fn,
                .scalar_arg_count = e.scalar_arg_count,
                .vreg_arg_count = e.vreg_arg_count,
                .vreg_ret_slots = e.vreg_ret_slots,
                .global_block_idx = mh.global_block_idx,
                .module_id = mh.cross_tier_mod_id,
            });
        }
        return;
    }
    const desc = mh.hot_desc orelse return;
    const exps = desc.exports orelse return;
    var sym_buf: [512]u8 = undefined;
    for (0..desc.export_count) |ei| {
        const ex = exps[ei];
        const ename = if (ex.name) |np| std.mem.span(np) else "";
        const hash: u64 = if (base_mod) |bm|
            if (bm.findFunctionByName(ename)) |bi| cross_tier_reg.computeFnSemanticHash(bm, bi) else 0
        else
            0;
        var ub_ptr: ?c_eng.TsfgUnboxedNativeFn = null;
        if (std.fmt.bufPrint(sym_buf[0 .. sym_buf.len - 1], "__tsfg_ub_fn_{d}", .{ei}) catch null) |s| {
            sym_buf[s.len] = 0;
            const csym: [*:0]const u8 = @ptrCast(&sym_buf[0]);
            if (platform.lookupSymbol(hmod, csym)) |raw| ub_ptr = @ptrCast(@alignCast(raw));
        }
        if (ub_ptr == null and ename.len > 0) {
            const pfx = "__tsfg_ub_";
            if (pfx.len + ename.len + 1 <= sym_buf.len) {
                @memcpy(sym_buf[0..pfx.len], pfx);
                for (ename, 0..) |c, ci| {
                    sym_buf[pfx.len + ci] = if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_') c else '_';
                }
                sym_buf[pfx.len + ename.len] = 0;
                const csym: [*:0]const u8 = @ptrCast(&sym_buf[0]);
                if (platform.lookupSymbol(hmod, csym)) |raw| ub_ptr = @ptrCast(@alignCast(raw));
            }
        }
        try out.append(allocator, .{
            .fn_id = @intCast(ei),
            .fn_name = ename,
            .semantic_hash = hash,
            .aot_fn_ptr = ex.fn_ptr,
            .unboxed_fn = ub_ptr,
            .global_block_idx = mh.global_block_idx,
            .module_id = mh.cross_tier_mod_id,
        });
    }
}

pub fn vmEngineHotDispatchHook(
    ctx: *anyopaque,
    vm_inst: *vm.VmInstance,
    cell_id: u32,
    env_obj: ?*gc.GcObject,
    args: []const vm.TypedVal,
    is_explicit_hot: bool,
) vm.HotDispatchResult {
    const eng: *TsfgEngine = @ptrCast(@alignCast(ctx));
    const clean_id = cell_id & 0x7FFF_FFFF;
    if (eng.cross_tier.lookupPtr(clean_id)) |cell| {
        switch (cell.tier) {
            .aot => {
                if (cell.aot_fn_ptr == null and cell.unboxed_fn != null) {
                    return callAotUnboxedFromTypedArgs(eng, vm_inst, cell, args);
                }
                return cross_tier_thunks.vmToAotThunk(eng, vm_inst, cell.*, env_obj, args);
            },
            .vm => {
                if (cell.vm_inst != null and cell.vm_inst.? != vm_inst) {
                    return cross_tier_thunks.vmToVmThunk(eng, vm_inst, cell.*, env_obj, args);
                }
                // Same-VM module call: fall through to hot-reload table or fast intra-VM dispatch.
            },
        }
    }
    return eng.hot.dispatchVmHotCell(vm_inst, cell_id, env_obj, args, is_explicit_hot);
}

pub fn vmEngineRegisterBcClosure(
    ctx: *anyopaque,
    mod_ptr: *const bytecode.VerifiedModule,
    local_fn_idx: u32,
) ?u32 {
    const eng: *TsfgEngine = @ptrCast(@alignCast(ctx));
    if (eng.hot.attached_vm != null) {
        return eng.hot.registerOrReuseDynamicHotBytecode(mod_ptr, local_fn_idx) catch null;
    }
    // Locate owning VmInstance if loaded on this engine.
    var owner_inst: ?*vm.VmInstance = null;
    var gblock_idx: u32 = 0;
    for (eng.vm_instances.items) |vi| {
        if (vi.mod == mod_ptr) {
            owner_inst = vi;
            if (vi.shared_globals) |sg| gblock_idx = sg.block_idx;
            break;
        }
    }
    return eng.cross_tier.registerOrReuseVmClosure(mod_ptr, owner_inst, local_fn_idx, gblock_idx) catch null;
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
        eng.rt.gc.flushAotNurseryAccounting();
        eng.rt.gc.refreshAotNurseryLimit();
        eng.aot.call_depth += 1;
        return guard;
    }

    fn leave(self: *CallBudgetGuard) void {
        self.eng.rt.gc.flushAotNurseryAccounting();
        self.eng.rt.gc.refreshAotNurseryLimit();
        if (self.eng.aot.call_depth > 0) {
            self.eng.aot.call_depth -= 1;
        }
        if (self.nested) {
            self.eng.aot.max_depth = self.prev_max_depth;
        }
    }
};

fn invokeAotNativeFn(
    mh: *const TsfgModule,
    fn_ptr: TsfgHotNativeFn,
    export_name: []const u8,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) i32 {
    const eng = mh.engine;
    if (out_val) |dst| dst.* = TsfgVal.undef();

    const vm_depth = c_eng.activeVmDepth(eng, null);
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

    // Zero-copy slice save/restore for active function trap diagnostics
    const prev_fn_slice = eng.aot.active_fn_slice;
    eng.aot.active_fn_slice = export_name;
    defer eng.aot.active_fn_slice = prev_fn_slice;

    const prev_static_gblk = eng.aot.active_static_global_block_idx;
    const prev_static_cbase = eng.aot.active_static_cell_base;
    const prev_static_fcount = eng.aot.active_static_fn_count;
    const prev_static_mid = eng.aot.active_static_mod_id;
    if (mh.is_static_module) {
        eng.aot.active_static_global_block_idx = mh.global_block_idx;
        eng.aot.active_static_cell_base = mh.aot_cell_base;
        eng.aot.active_static_fn_count = mh.aot_fn_count;
        eng.aot.active_static_mod_id = mh.cross_tier_mod_id;
    } else {
        eng.aot.active_static_global_block_idx = 0;
        eng.aot.active_static_cell_base = 0;
        eng.aot.active_static_fn_count = 0;
        eng.aot.active_static_mod_id = 0;
    }
    defer {
        eng.aot.active_static_global_block_idx = prev_static_gblk;
        eng.aot.active_static_cell_base = prev_static_cbase;
        eng.aot.active_static_fn_count = prev_static_fcount;
        eng.aot.active_static_mod_id = prev_static_mid;
    }

    var local_out = TsfgVal.undef();
    const out_ptr: *TsfgVal = out_val orelse &local_out;

    eng.aot.cur_depth += 1;
    defer eng.aot.cur_depth -= 1;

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
    var oom_before_call = false;
    const rc = if (!any_managed)
        fn_ptr(eng, null, args_ptr, argc, out_ptr)
    else
        invokeAotManagedSlow(eng, fn_ptr, args_ptr, argc, out_ptr, &oom_before_call);
    if (oom_before_call) {
        eng.aot.recordTrapInfo(TRAP_OOM, 0, 0, 0, export_name);
        eng.aot.setTrap(TRAP_OOM);
        return @intFromEnum(vm.OutcomeStatus.execution_abort);
    }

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

noinline fn invokeAotManagedSlow(
    eng: *TsfgEngine,
    fn_ptr: TsfgHotNativeFn,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_ptr: *TsfgVal,
    oom_out: *bool,
) i32 {
    var rooted = c_eng.RootedArgs{};
    defer rooted.deinit(eng);
    if (!rooted.prepareRaw(eng, args_ptr, argc)) {
        oom_out.* = true;
        return TRAP_OOM;
    }
    return fn_ptr(eng, null, rooted.ptr, argc, out_ptr);
}

fn lookupAotFastI32Symbol(mh: *const TsfgModule, name: []const u8) ?TsfgFastEvalI32Fn {
    const hmod = mh.native_lib orelse return null;
    var sym_buf: [512]u8 = undefined;
    const pfx = "tsfg_hot_fast_i32_";
    if (pfx.len + name.len + 1 > sym_buf.len) return null;
    @memcpy(sym_buf[0..pfx.len], pfx);
    const slen = sanitizeSymBuf(name, sym_buf[pfx.len .. sym_buf.len - 1]);
    sym_buf[pfx.len + slen] = 0;
    const csym: [*:0]const u8 = @ptrCast(&sym_buf[0]);
    if (platform.lookupSymbol(hmod, csym)) |raw| {
        return @ptrCast(@alignCast(raw));
    }
    return null;
}

const ResolvedAotExport = struct {
    name: []const u8,
    fn_ptr: TsfgHotNativeFn,
    fast_i32_ptr: ?TsfgFastEvalI32Fn,
};

fn resolveAotExportByIdx(mh: *TsfgModule, fn_idx: u32) ?ResolvedAotExport {
    var base_idx: u32 = 0;
    if (mh.hot_desc) |desc| {
        base_idx = desc.export_count;
        if (fn_idx < desc.export_count) {
            const arr = desc.exports orelse return null;
            const ename_ptr = arr[fn_idx].name orelse return null;
            const fp = arr[fn_idx].fn_ptr orelse return null;
            const ename = std.mem.span(ename_ptr);
            var fast_ptr: ?TsfgFastEvalI32Fn = null;
            if (!mh.is_static_module) {
                if (mh.aot_desc_fast_i32.items.len < desc.export_count) {
                    mh.aot_desc_fast_i32.appendNTimes(
                        mh.engine.allocator,
                        .{},
                        desc.export_count - mh.aot_desc_fast_i32.items.len,
                    ) catch {};
                }
                if (fn_idx < mh.aot_desc_fast_i32.items.len) {
                    var slot = &mh.aot_desc_fast_i32.items[fn_idx];
                    if (!slot.checked) {
                        slot.ptr = lookupAotFastI32Symbol(mh, ename);
                        slot.checked = true;
                    }
                    fast_ptr = slot.ptr;
                }
            }
            return .{ .name = ename, .fn_ptr = fp, .fast_i32_ptr = fast_ptr };
        }
    }
    const fb_idx: usize = fn_idx - base_idx;
    if (fb_idx >= mh.aot_fallback_exports.items.len) return null;
    var entry = &mh.aot_fallback_exports.items[fb_idx];
    if (!entry.fast_i32_checked) {
        entry.fast_i32_ptr = lookupAotFastI32Symbol(mh, entry.name);
        entry.fast_i32_checked = true;
    }
    return .{
        .name = entry.name,
        .fn_ptr = entry.fn_ptr,
        .fast_i32_ptr = entry.fast_i32_ptr,
    };
}

fn invokeAotFastEvalI32(
    mh: *const TsfgModule,
    fast_fn: TsfgFastEvalI32Fn,
    export_name: []const u8,
    arg0: i32,
    arg1: i32,
    out_val: ?*i32,
) i32 {
    const eng = mh.engine;
    const vm_depth = c_eng.activeVmDepth(eng, null);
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

    const prev_fn_slice = eng.aot.active_fn_slice;
    eng.aot.active_fn_slice = export_name;
    defer eng.aot.active_fn_slice = prev_fn_slice;

    const prev_static_gblk = eng.aot.active_static_global_block_idx;
    const prev_static_cbase = eng.aot.active_static_cell_base;
    const prev_static_fcount = eng.aot.active_static_fn_count;
    const prev_static_mid = eng.aot.active_static_mod_id;
    if (mh.is_static_module) {
        eng.aot.active_static_global_block_idx = mh.global_block_idx;
        eng.aot.active_static_cell_base = mh.aot_cell_base;
        eng.aot.active_static_fn_count = mh.aot_fn_count;
        eng.aot.active_static_mod_id = mh.cross_tier_mod_id;
    } else {
        eng.aot.active_static_global_block_idx = 0;
        eng.aot.active_static_cell_base = 0;
        eng.aot.active_static_fn_count = 0;
        eng.aot.active_static_mod_id = 0;
    }
    defer {
        eng.aot.active_static_global_block_idx = prev_static_gblk;
        eng.aot.active_static_cell_base = prev_static_cbase;
        eng.aot.active_static_fn_count = prev_static_fcount;
        eng.aot.active_static_mod_id = prev_static_mid;
    }

    var local_i32: i32 = 0;
    const dst: *i32 = out_val orelse &local_i32;

    eng.aot.cur_depth += 1;
    defer eng.aot.cur_depth -= 1;

    const rc = fast_fn(eng, arg0, arg1, dst);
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

    const vm_depth = c_eng.activeVmDepth(eng, vm_inst);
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
    return c_eng.finishVmOutcome(eng, vm_mod, fn_idx, &out, out_val);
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

fn loadModuleExImpl(
    eng: *TsfgEngine,
    handle: ?*anyopaque,
    bc_slice: []const u8,
    flags: u32,
) !?*anyopaque {
    const mod_ptr = try eng.allocator.create(bytecode.VerifiedModule);
    errdefer eng.allocator.destroy(mod_ptr);
    mod_ptr.* = try bytecode.verifyAndPredecode(eng.allocator, bc_slice, null);
    errdefer mod_ptr.deinit();
    const inst = try vm.VmInstance.create(eng.rt, mod_ptr, &eng.rt.capabilities, .{});
    errdefer inst.destroy();
    eng.attachVmHooks(inst);

    // Embedded companion VM bytecode for a static AOT executable / shared library:
    // shares Block 0 and `cell_base = 0` with static AOT and transfers ownership to `eng`.
    if ((flags & TSFG_LOAD_BIND_STATIC_COMPANION) != 0) {
        const comp_reg = try eng.cross_tier.bindCompanionVmModule(0, eng.cross_tier.globals.defaultBlock(), mod_ptr, inst);
        errdefer eng.cross_tier.unregisterModule(comp_reg.module_id);
        try eng.vm_modules.append(eng.allocator, mod_ptr);
        errdefer _ = eng.vm_modules.pop();
        try eng.vm_instances.append(eng.allocator, inst);
        return inst;
    }

    const reg = try eng.cross_tier.registerVmModule(mod_ptr, inst, null, "");
    errdefer eng.cross_tier.unregisterModule(reg.module_id);

    const mh = try eng.allocator.create(TsfgModule);
    errdefer eng.allocator.destroy(mh);
    mh.* = .{
        .kind = .vm_bytecode,
        .engine = eng,
        .init_done = false,
        .stable_mod_id = reg.module_id,
        .cross_tier_mod_id = reg.module_id,
        .global_block_idx = reg.global_block.block_idx,
        .mod = mod_ptr,
        .inst = inst,
    };
    try eng.loaded_modules.append(eng.allocator, mh);
    eng.loaded_module_count +|= 1;
    if ((flags & TSFG_LOAD_AUTO_INIT) != 0) {
        if (moduleRunInit(handle, mh) != 0) {
            unloadModule(handle, mh);
            return null;
        }
    }
    return mh;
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
    return loadModuleExImpl(eng, handle, ptr[0..bc_len], flags) catch null;
}

pub const DYNAMIC_NATIVE_LOAD_DENIED_MESSAGE: []const u8 = platform.DYNAMIC_NATIVE_CODE_DENIED_MSG;

/// Policy gate for dynamic native library loading (`tsfg_engine_load_hot_library` / `_ex` / `tsfg_engine_stage_batch_reload`).
/// Parameterized on `allowed` and `fn_name` so host unit tests and batch reload can verify fail-closed behavior directly.
pub fn enforceDynamicNativeLoadAllowedFor(eng: *TsfgEngine, allowed: bool, fn_name: []const u8) error{CapabilityDenied}!void {
    if (!allowed) {
        eng.aot.recordDiagnosticTrap(
            c_eng.TRAP_CAPABILITY_DENIED,
            fn_name,
            DYNAMIC_NATIVE_LOAD_DENIED_MESSAGE,
        );
        return error.CapabilityDenied;
    }
}

pub fn enforceDynamicNativeLoadAllowed(eng: *TsfgEngine, allowed: bool) error{CapabilityDenied}!void {
    return enforceDynamicNativeLoadAllowedFor(eng, allowed, "tsfg_engine_load_hot_library");
}

pub fn loadHotLibraryEx(
    handle: ?*anyopaque,
    path_raw: ?[*:0]const u8,
    flags: u32,
) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (comptime !platform.DYNAMIC_NATIVE_CODE_ALLOWED) {
        enforceDynamicNativeLoadAllowed(eng, false) catch {};
        return null;
    }
    enforceDynamicNativeLoadAllowed(eng, platform.isDynamicNativeCodeAllowed()) catch return null;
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

    const BindDetMathFn = *const fn ([*]const *const anyopaque) callconv(.c) void;
    if (platform.lookupSymbol(hmod, "tsfg_hot_bind_det_math")) |dm_raw| {
        const bind_det_math: BindDetMathFn = @ptrCast(@alignCast(dm_raw));
        bind_det_math(&DET_MATH_FN_TABLE);
    }

    const mh = eng.allocator.create(TsfgModule) catch return null;
    mh.* = .{
        .kind = .aot_hot_lib,
        .engine = eng,
        .init_done = false,
        .native_lib = hmod,
    };

    // Bind local module function cell map & per-module global base offset (shared safely across multiple engines).
    const BindCellMapFn = *const fn (?[*]const u32, u32) callconv(.c) void;
    const BindGlobalBaseFn = *const fn (u32) callconv(.c) void;
    const GetFnCountFn = *const fn () callconv(.c) i32;
    const GetFnByIdxFn = *const fn (i32) callconv(.c) ?TsfgHotNativeFn;
    const GetGlobalCountFn = *const fn () callconv(.c) i32;
    const GetCompanionPtrFn = *const fn () callconv(.c) ?[*]const u8;
    const GetCompanionLenFn = *const fn () callconv(.c) u32;

    const bind_map_opt: ?BindCellMapFn = if (platform.lookupSymbol(hmod, "tsfg_hot_bind_cell_map")) |p| @ptrCast(@alignCast(p)) else null;
    const bind_gbase_opt: ?BindGlobalBaseFn = if (platform.lookupSymbol(hmod, "tsfg_hot_bind_global_base")) |p| @ptrCast(@alignCast(p)) else null;
    const get_cnt_opt: ?GetFnCountFn = if (platform.lookupSymbol(hmod, "tsfg_hot_module_fn_count")) |p| @ptrCast(@alignCast(p)) else null;
    const get_fn_opt: ?GetFnByIdxFn = if (platform.lookupSymbol(hmod, "tsfg_hot_module_get_fn")) |p| @ptrCast(@alignCast(p)) else null;
    const get_gcnt_opt: ?GetGlobalCountFn = if (platform.lookupSymbol(hmod, "tsfg_aot_module_global_count")) |p| @ptrCast(@alignCast(p)) else null;
    const comp_ptr_opt: ?GetCompanionPtrFn = if (platform.lookupSymbol(hmod, "tsfg_hot_companion_bytecode_ptr")) |p| @ptrCast(@alignCast(p)) else null;
    const comp_len_opt: ?GetCompanionLenFn = if (platform.lookupSymbol(hmod, "tsfg_hot_companion_bytecode_len")) |p| @ptrCast(@alignCast(p)) else null;

    const lib_key: usize = @intFromPtr(hmod);
    var shared_cell_base: u32 = 0;
    var shared_cell_ids: []u32 = &.{};
    var shared_global_block_idx: u32 = 0;
    {
        g_native_lib_lock.lock();
        defer g_native_lib_lock.unlock();
        const gop = g_native_lib_refs.getOrPut(c_eng.c_gpa.allocator(), lib_key) catch {
            eng.allocator.destroy(mh);
            return null;
        };
        if (!gop.found_existing) {
            var gblk_idx: u32 = 0;
            if (bind_gbase_opt) |bind_gbase| {
                const aot_min = cross_tier_globals.AOT_BLOCK_IDX_MIN;
                const aot_max = cross_tier_globals.AOT_BLOCK_IDX_MAX;
                const aot_span = aot_max - aot_min + 1;
                var candidate = g_next_aot_global_block.load(.monotonic);
                if (candidate < aot_min or candidate > aot_max) candidate = aot_min;
                var found_free = false;
                var probe: u32 = 0;
                while (probe < aot_span) : (probe += 1) {
                    var in_use = false;
                    var ref_it = g_native_lib_refs.iterator();
                    while (ref_it.next()) |kv| {
                        if (kv.key_ptr.* == lib_key) continue;
                        if (kv.value_ptr.global_block_idx == candidate) {
                            in_use = true;
                            break;
                        }
                    }
                    if (!in_use) {
                        found_free = true;
                        break;
                    }
                    candidate = if (candidate == aot_max) aot_min else candidate + 1;
                }
                if (!found_free) {
                    _ = g_native_lib_refs.remove(lib_key);
                    eng.allocator.destroy(mh);
                    return null;
                }
                g_next_aot_global_block.store(if (candidate == aot_max) aot_min else candidate + 1, .monotonic);
                gblk_idx = candidate;
                bind_gbase(gblk_idx << cross_tier_globals.GLOBAL_BLOCK_SHIFT);
            }
            gop.value_ptr.* = .{ .refcount = 1, .cell_base = 0, .cell_ids = &.{}, .global_block_idx = gblk_idx };
            if (bind_map_opt) |bind_cell_map| {
                const fn_count: i32 = if (get_cnt_opt) |gc_fn| gc_fn() else 0;
                if (get_fn_opt != null and fn_count > 0 and fn_count <= 65536) {
                    const ucount: usize = @intCast(fn_count);
                    const cell_map = c_eng.c_gpa.allocator().alloc(u32, ucount) catch {
                        _ = g_native_lib_refs.remove(lib_key);
                        eng.allocator.destroy(mh);
                        return null;
                    };
                    var base = g_next_aot_cell_base.fetchAdd(@intCast(ucount + 16), .monotonic);
                    if (base >= 0x2F00_0000) {
                        base = 0x2000_0000;
                        g_next_aot_cell_base.store(base + @as(u32, @intCast(ucount + 16)), .monotonic);
                    }
                    // Assign contiguous cell IDs for ALL functions 0..ucount-1 (both AOT and @interpreted VM slots).
                    for (0..ucount) |i| {
                        cell_map[i] = base + @as(u32, @intCast(i));
                    }
                    gop.value_ptr.cell_base = base;
                    gop.value_ptr.cell_ids = cell_map;
                    bind_cell_map(cell_map.ptr, @intCast(ucount));
                } else {
                    bind_cell_map(null, 0);
                }
            }
        } else {
            gop.value_ptr.refcount += 1;
        }
        shared_cell_base = gop.value_ptr.cell_base;
        shared_cell_ids = gop.value_ptr.cell_ids;
        shared_global_block_idx = gop.value_ptr.global_block_idx;
        keep_lib = true;
    }

    eng.loaded_module_count +|= 1;
    eng.loaded_modules.append(eng.allocator, mh) catch {
        unloadModule(handle, mh);
        return null;
    };

    const mod_gcnt: usize = if (get_gcnt_opt) |gf| blk: {
        const c = gf();
        if (c < 0 or c > cross_tier_globals.MAX_GLOBAL_SLOTS_PER_BLOCK) {
            unloadModule(handle, mh);
            return null;
        }
        break :blk @intCast(c);
    } else 0;

    const aot_reg = eng.cross_tier.registerAotModule(
        if (shared_cell_ids.len > 0) shared_cell_base else null,
        @intCast(shared_cell_ids.len),
        shared_global_block_idx,
        mod_gcnt,
        null,
        path,
    ) catch {
        unloadModule(handle, mh);
        return null;
    };
    mh.stable_mod_id = aot_reg.module_id;
    mh.cross_tier_mod_id = aot_reg.module_id;
    mh.global_block_idx = aot_reg.global_block.block_idx;

    if (get_fn_opt) |get_fn| {
        for (shared_cell_ids, 0..) |cid, i| {
            if (cid == 0xFFFF_FFFF) continue;
            if (get_fn(@intCast(i))) |fp| {
                eng.cross_tier.registerAotCell(
                    cid,
                    fp,
                    aot_reg.module_id,
                    @intCast(i),
                    aot_reg.global_block.block_idx,
                    false,
                    0,
                ) catch continue;
                mh.aot_cell_ids.append(eng.allocator, cid) catch {};
            }
        }
    }

    // Load optional embedded companion VM bytecode (`@interpreted` / `"vm"` `.tpkg` functions)
    // sharing the EXACT same `cell_base` and `ModuleGlobalBlock`!
    if (comp_ptr_opt != null and comp_len_opt != null) {
        const clen = comp_len_opt.?();
        if (clen > 0) {
            if (comp_ptr_opt.?()) |cptr| {
                const comp_mod = eng.allocator.create(bytecode.VerifiedModule) catch {
                    unloadModule(handle, mh);
                    return null;
                };
                comp_mod.* = bytecode.verifyAndPredecode(eng.allocator, cptr[0..clen], null) catch {
                    eng.allocator.destroy(comp_mod);
                    unloadModule(handle, mh);
                    return null;
                };
                const comp_inst = vm.VmInstance.create(eng.rt, comp_mod, &eng.rt.capabilities, .{}) catch {
                    comp_mod.deinit();
                    eng.allocator.destroy(comp_mod);
                    unloadModule(handle, mh);
                    return null;
                };
                eng.attachVmHooks(comp_inst);
                const comp_reg = eng.cross_tier.bindCompanionVmModule(
                    aot_reg.cell_base,
                    aot_reg.global_block,
                    comp_mod,
                    comp_inst,
                ) catch {
                    comp_inst.destroy();
                    comp_mod.deinit();
                    eng.allocator.destroy(comp_mod);
                    unloadModule(handle, mh);
                    return null;
                };
                mh.mod = comp_mod;
                mh.inst = comp_inst;
                mh.companion_cross_tier_mod_id = comp_reg.module_id;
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

/// Load a statically linked AOT module (native ELF/PE/Mach-O or `wasm32`) into `TsfgEngine`
/// without calling `dlopen` / `LoadLibrary`. Supports isolated per-module globals and closure
/// cell ranges, optional companion `.tbc` (`@interpreted`), optional `PatchRedirectTable`
/// binding for `.tpak` live-patching, and `TSFG_LOAD_AUTO_INIT`.
pub fn loadStaticHotModuleEx(
    handle: ?*anyopaque,
    bind_raw: ?*const TsfgStaticHotModuleBind,
    flags: u32,
) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    const b = bind_raw orelse return null;
    const host_types = @import("../core/host-types.zig");
    const is_v2 = (b.struct_size == @sizeOf(TsfgStaticHotModuleBind));
    if (!is_v2 and b.struct_size != host_types.TSFG_STATIC_HOT_MODULE_BIND_V1_SIZE) return null;
    if (b.reserved != 0) return null;

    var module_name_slice: []const u8 = "";
    var aot_fn_count: u32 = 0;
    var aot_get_fn: ?*const fn (u32) callconv(.c) ?*anyopaque = null;
    if (is_v2) {
        if (b.aot_fn_reserved != 0) return null;
        if (b.aot_fn_count > 0x00FF_FFFF) return null;
        if (b.aot_fn_count > 0 and b.aot_get_fn == null) return null;
        if (b.module_name) |mn| {
            module_name_slice = std.mem.span(mn);
            if (module_name_slice.len > hot_reload.tpak_loader.TPAK_MAX_NAME_LEN) return null;
        }
        aot_fn_count = b.aot_fn_count;
        aot_get_fn = b.aot_get_fn;
    }

    const desc = b.desc orelse return null;
    if (desc.magic != TSFG_HOT_MODULE_DESC_MAGIC or desc.version != TSFG_HOT_MODULE_DESC_VERSION) return null;
    if (desc.export_count > 0 and desc.exports == null) return null;
    if (desc.init_count > 0 and desc.init_fns == null) return null;

    if (b.patch_redirect_count > 0) {
        if (b.patch_redirect_table == null or b.patch_redirect_descs == null) return null;
        if (b.patch_redirect_count > hot_reload.tpak_loader.MAX_PATCH_REDIRECT_SLOTS) return null;
    } else {
        if ((b.patch_redirect_table == null) != (b.patch_redirect_descs == null)) return null;
    }

    if (b.companion_tbc_len > 0 and b.companion_tbc_ptr == null) return null;

    // Pre-verify optional companion `.tbc` bytecode before mutating engine state.
    var comp_mod_opt: ?*bytecode.VerifiedModule = null;
    var comp_inst_opt: ?*vm.VmInstance = null;
    var comp_fn_count: u32 = 0;
    var comp_global_count: usize = 0;
    if (b.companion_tbc_len > 0) {
        const cptr = b.companion_tbc_ptr.?;
        const comp_mod = eng.allocator.create(bytecode.VerifiedModule) catch return null;
        comp_mod.* = bytecode.verifyAndPredecode(eng.allocator, cptr[0..b.companion_tbc_len], null) catch {
            eng.allocator.destroy(comp_mod);
            return null;
        };
        const comp_inst = vm.VmInstance.create(eng.rt, comp_mod, &eng.rt.capabilities, .{}) catch {
            comp_mod.deinit();
            eng.allocator.destroy(comp_mod);
            return null;
        };
        eng.attachVmHooks(comp_inst);
        comp_mod_opt = comp_mod;
        comp_inst_opt = comp_inst;
        comp_fn_count = @intCast(comp_mod.functions.len);
        comp_global_count = comp_mod.global_count;
    }
    errdefer {
        if (comp_inst_opt) |ci| ci.destroy();
        if (comp_mod_opt) |cm| {
            cm.deinit();
            eng.allocator.destroy(cm);
        }
    }

    const mh = eng.allocator.create(TsfgModule) catch {
        if (comp_inst_opt) |ci| ci.destroy();
        if (comp_mod_opt) |cm| {
            cm.deinit();
            eng.allocator.destroy(cm);
        }
        return null;
    };
    mh.* = .{
        .kind = .aot_hot_lib,
        .is_static_module = true,
        .engine = eng,
        .init_done = false,
        .native_lib = null,
        .hot_desc = desc,
        .mod = comp_mod_opt,
        .inst = comp_inst_opt,
    };
    // Ownership of comp_mod_opt / comp_inst_opt is now transferred to `mh`.
    comp_mod_opt = null;
    comp_inst_opt = null;

    eng.loaded_module_count +|= 1;
    eng.loaded_modules.append(eng.allocator, mh) catch {
        unloadModule(handle, mh);
        return null;
    };

    const base_fn_span: u32 = @max(comp_fn_count, @max(desc.export_count +| desc.init_count, b.patch_redirect_count));
    const fn_span: u32 = if (aot_fn_count > 0)
        @max(aot_fn_count, base_fn_span)
    else
        @max(@as(u32, 65536), base_fn_span);
    const aot_reg = eng.cross_tier.registerAotModule(
        null,
        fn_span,
        null,
        comp_global_count,
        null,
        module_name_slice,
    ) catch {
        unloadModule(handle, mh);
        return null;
    };
    mh.stable_mod_id = aot_reg.module_id;
    mh.cross_tier_mod_id = aot_reg.module_id;
    mh.global_block_idx = aot_reg.global_block.block_idx;
    mh.aot_cell_base = aot_reg.cell_base;
    mh.aot_fn_count = fn_span;

    // Pre-register all non-null AOT functions BEFORE binding companion VM bytecode so `@interpreted` -> AOT
    // invokes native AOT (and honors `.tpak` `PatchRedirectTable` redirects) while `bindCompanionVmModule`
    // populates `env_param_shift`/`param_count`/`sig_hash` onto the `.aot` cells!
    if (aot_get_fn) |get_fn| {
        for (0..aot_fn_count) |i| {
            const local_idx: u32 = @intCast(i);
            if (get_fn(local_idx)) |raw_fp| {
                const fp: TsfgHotNativeFn = @ptrFromInt(@intFromPtr(raw_fp));
                const cid = aot_reg.cell_base + local_idx;
                eng.cross_tier.registerAotCell(
                    cid,
                    fp,
                    aot_reg.module_id,
                    local_idx,
                    aot_reg.global_block.block_idx,
                    false,
                    0,
                ) catch {
                    unloadModule(handle, mh);
                    return null;
                };
                mh.aot_cell_ids.append(eng.allocator, cid) catch {
                    unloadModule(handle, mh);
                    return null;
                };
            }
        }
    }

    if (mh.mod != null and mh.inst != null) {
        const comp_reg = eng.cross_tier.bindCompanionVmModule(
            aot_reg.cell_base,
            aot_reg.global_block,
            mh.mod.?,
            mh.inst.?,
        ) catch {
            unloadModule(handle, mh);
            return null;
        };
        mh.companion_cross_tier_mod_id = comp_reg.module_id;
    }

    if (b.patch_redirect_count > 0) {
        eng.hot.tpak.bindStaticRedirectTable(
            &eng.hot,
            b.patch_redirect_table.?,
            b.patch_redirect_descs.?,
            b.patch_redirect_count,
            &hot_reload_abi.ENGINE_SLOT_TRAMPOLINES,
            module_name_slice,
            mh.global_block_idx,
        ) catch {
            unloadModule(handle, mh);
            return null;
        };
        mh.bound_redirect_table = b.patch_redirect_table.?;
    }

    if ((flags & TSFG_LOAD_AUTO_INIT) != 0) {
        if (moduleRunInit(handle, mh) != 0) {
            unloadModule(handle, mh);
            return null;
        }
    }
    return mh;
}

pub fn unloadModule(handle: ?*anyopaque, mod_handle: ?*anyopaque) void {
    const eng = unwrapEngine(handle) orelse return;
    const raw_m = mod_handle orelse return;
    const mh: *TsfgModule = @ptrCast(@alignCast(raw_m));
    eng.loaded_module_count -|= 1;
    for (eng.loaded_modules.items, 0..) |item, idx| {
        if (item == mh) {
            _ = eng.loaded_modules.swapRemove(idx);
            break;
        }
    }

    switch (mh.kind) {
        .vm_bytecode => {
            if (mh.cross_tier_mod_id != 0) {
                eng.cross_tier.unregisterModule(mh.cross_tier_mod_id);
                mh.cross_tier_mod_id = 0;
            }
            if (mh.inst) |inst| inst.destroy();
            if (mh.mod) |m| {
                m.deinit();
                eng.allocator.destroy(m);
            }
        },
        .aot_hot_lib => {
            if (mh.bound_redirect_table) |tbl| {
                eng.hot.tpak.unbindStaticRedirectTable(&eng.hot, tbl);
                mh.bound_redirect_table = null;
            }
            if (mh.companion_cross_tier_mod_id != 0) {
                eng.cross_tier.unregisterModule(mh.companion_cross_tier_mod_id);
                mh.companion_cross_tier_mod_id = 0;
            }
            if (mh.inst) |inst| {
                inst.destroy();
                mh.inst = null;
            }
            if (mh.mod) |m| {
                m.deinit();
                eng.allocator.destroy(m);
                mh.mod = null;
            }
            if (mh.cross_tier_mod_id != 0) {
                eng.cross_tier.unregisterModule(mh.cross_tier_mod_id);
                mh.cross_tier_mod_id = 0;
            }
            mh.aot_cell_ids.deinit(eng.allocator);
            for (mh.aot_fallback_exports.items) |entry| {
                eng.allocator.free(entry.name);
            }
            mh.aot_fallback_exports.deinit(eng.allocator);
            mh.aot_desc_fast_i32.deinit(eng.allocator);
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
                        if (platform.lookupSymbol(hmod, "tsfg_hot_bind_global_base")) |p| {
                            const BindGlobalBaseFn = *const fn (u32) callconv(.c) void;
                            const bind_gbase: BindGlobalBaseFn = @ptrCast(@alignCast(p));
                            bind_gbase(0);
                        }
                        if (freed_cell_ids.len > 0) {
                            c_eng.c_gpa.allocator().free(freed_cell_ids);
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
                            const st = invokeAotNativeFn(mh, fns[i], "$moduleInit", null, 0, &dummy);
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
    switch (mh.kind) {
        .vm_bytecode => {
            const vm_mod = mh.mod orelse return -1;
            if (fn_idx >= vm_mod.functions.len) return -3;
            const pc = vm_mod.functions[fn_idx].param_count;
            const args = [_]vm.TypedVal{ vm.TypedVal.fromI32(arg0), vm.TypedVal.fromI32(arg1) };
            var tv_out = TsfgVal.undef();
            const st = invokeModuleFn(mh, fn_idx, args[0..@min(pc, 2)], &tv_out);
            if (st != 0) return st;
            if (out_val) |dst| dst.* = tv_out.asI32();
            return 0;
        },
        .aot_hot_lib => {
            const exp = resolveAotExportByIdx(mh, fn_idx) orelse return -3;
            if (exp.fast_i32_ptr) |fast_fn| {
                return invokeAotFastEvalI32(mh, fast_fn, exp.name, arg0, arg1, out_val);
            }
            const aot_args = [_]TsfgVal{ TsfgVal.fromI32(arg0), TsfgVal.fromI32(arg1) };
            var tv_out = TsfgVal.undef();
            const st = invokeAotNativeFn(mh, exp.fn_ptr, exp.name, &aot_args, 2, &tv_out);
            if (st != 0) return st;
            if (out_val) |dst| dst.* = tv_out.asI32();
            return 0;
        },
    }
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
            return invokeAotNativeFn(mh, fn_ptr, name_slice, args_ptr, argc, out_val);
        },
    }
}

pub fn moduleCallIdx(
    mod_handle: ?*anyopaque,
    fn_idx: u32,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) i32 {
    const raw_m = mod_handle orelse return -1;
    if (argc > 0 and args_ptr == null) return -1;
    const mh: *TsfgModule = @ptrCast(@alignCast(raw_m));

    switch (mh.kind) {
        .vm_bytecode => {
            const vm_mod = mh.mod orelse return -1;
            if (fn_idx >= vm_mod.functions.len) return -3;
            const n: usize = @intCast(argc);
            var stack_args: [16]vm.TypedVal = undefined;
            var heap_args: ?[]vm.TypedVal = null;
            defer if (heap_args) |ha| mh.engine.allocator.free(ha);
            const call_args: []vm.TypedVal = if (n <= stack_args.len)
                stack_args[0..n]
            else blk: {
                const ha = mh.engine.allocator.alloc(vm.TypedVal, n) catch {
                    mh.engine.aot.recordTrapInfo(TRAP_OOM, 0, 0, 0, vm_mod.functions[fn_idx].name);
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
            const exp = resolveAotExportByIdx(mh, fn_idx) orelse return -3;
            return invokeAotNativeFn(mh, exp.fn_ptr, exp.name, args_ptr, argc, out_val);
        },
    }
}

pub fn registerHotNative(handle: ?*anyopaque, fn_id: u32, fn_ptr: ?TsfgHotNativeFn) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const is_global_tagged = (fn_id & 0x8000_0000) != 0;
    const clean_id = fn_id & 0x7FFF_FFFF;
    if (!is_global_tagged and eng.aot.active_static_cell_base != 0) {
        if (clean_id >= eng.aot.active_static_fn_count) return -3;
        const eff_id = eng.aot.active_static_cell_base + clean_id;
        var env_shift = false;
        var param_count: u16 = 0;
        if (fn_ptr) |fp| {
            if (eng.cross_tier.lookup(eff_id)) |existing| {
                if (existing.tier == .aot and
                    existing.aot_fn_ptr == fp and
                    existing.module_id == eng.aot.active_static_mod_id and
                    existing.local_fn_idx == clean_id and
                    existing.global_block_idx == eng.aot.active_static_global_block_idx)
                {
                    return 0;
                }
                if (existing.local_fn_idx == clean_id) {
                    env_shift = existing.env_param_shift;
                    param_count = existing.param_count;
                }
            }
        }
        eng.cross_tier.registerAotCell(
            eff_id,
            fn_ptr,
            eng.aot.active_static_mod_id,
            clean_id,
            eng.aot.active_static_global_block_idx,
            env_shift,
            param_count,
        ) catch return -2;
        return 0;
    }
    var env_shift = false;
    var param_count: u16 = 0;
    if (fn_ptr) |fp| {
        if (eng.cross_tier.lookup(clean_id)) |existing| {
            if (existing.tier == .aot and
                existing.aot_fn_ptr == fp and
                existing.module_id == 0 and
                existing.local_fn_idx == clean_id and
                existing.global_block_idx == 0)
            {
                return 0;
            }
            if (existing.local_fn_idx == clean_id) {
                env_shift = existing.env_param_shift;
                param_count = existing.param_count;
            }
        }
    }
    eng.cross_tier.registerAotCell(clean_id, fn_ptr, 0, clean_id, 0, env_shift, param_count) catch return -2;
    return 0;
}

pub fn registerDynamicHotFn(handle: ?*anyopaque, fn_ptr: ?TsfgHotNativeFn) u32 {
    const eng = unwrapEngine(handle) orelse return 0xFFFF_FFFF;
    const fp = fn_ptr orelse return 0xFFFF_FFFF;
    if (eng.hot.attached_vm != null) {
        return eng.hot.registerOrReuseDynamicHotNative(@ptrCast(fp)) catch 0xFFFF_FFFF;
    }
    return eng.cross_tier.registerDynamicAotCell(fp, 0, false, 0) catch 0xFFFF_FFFF;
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
    eng.rt.gc.flushAotNurseryAccounting();
    eng.rt.gc.refreshAotNurseryLimit();
    defer {
        eng.rt.gc.flushAotNurseryAccounting();
        eng.rt.gc.refreshAotNurseryLimit();
    }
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
    eng.rt.gc.flushAotNurseryAccounting();
    eng.rt.gc.refreshAotNurseryLimit();
    defer {
        eng.rt.gc.flushAotNurseryAccounting();
        eng.rt.gc.refreshAotNurseryLimit();
    }
    eng.aot.cur_depth += 1;
    defer eng.aot.cur_depth -= 1;

    const is_global_tagged = (fn_id & 0x8000_0000) != 0;
    const actual_fn_id: u32 = fn_id & 0x7FFF_FFFF;

    // 0. Module-local fn_id inside a statically linked AOT module -> resolve strictly against its
    //    isolated cell_base (fail closed on miss so we NEVER fall through to Block 0 / unrelated VMs).
    if (!is_global_tagged and eng.aot.active_static_cell_base != 0) {
        if (actual_fn_id >= eng.aot.active_static_fn_count) {
            eng.aot.setTrap(TRAP_INVALID_HANDLE);
            return TRAP_INVALID_HANDLE;
        }
        const cell = eng.cross_tier.lookup(eng.aot.active_static_cell_base + actual_fn_id) orelse {
            eng.aot.setTrap(TRAP_INVALID_HANDLE);
            return TRAP_INVALID_HANDLE;
        };
        return cross_tier_thunks.invokeCrossTierCellFromAot(eng, cell, env_obj, args_ptr, argc, out_val);
    }

    // 1. Unified engine-wide CrossTierRegistry (handles BOTH AOT cells AND VM bytecode cells zero-copy!)
    if (eng.cross_tier.lookup(actual_fn_id)) |cell| {
        return cross_tier_thunks.invokeCrossTierCellFromAot(eng, cell, env_obj, args_ptr, argc, out_val);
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
                if (out_val) |dst| dst.* = .{
                    .tag = res.value.tag,
                    .flags = res.value.flags,
                    .aux = res.value.aux,
                    .payload = res.value.payload,
                };
                return 0;
            },
            .managed_exception => {
                eng.aot.has_exc = true;
                eng.aot.exc_val = .{
                    .tag = res.value.tag,
                    .flags = res.value.flags,
                    .aux = res.value.aux,
                    .payload = res.value.payload,
                };
                return 1;
            },
            .trap, .execution_abort => {
                const tc = c_eng.mapTrapNameToCode(res.code, res.trap_code);
                if (eng.hot.attached_vm) |vm_inst| {
                    if (vm_inst.fail_outcome.status == .trap or vm_inst.fail_outcome.status == .execution_abort) {
                        c_eng.recordVmTrapOutcome(&eng.aot, vm_inst.mod, actual_fn_id, &vm_inst.fail_outcome, tc);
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
            const func = &inst.mod.functions[actual_fn_id];
            const fallback_cell = cross_tier_reg.CrossTierFnCell{
                .fn_id = actual_fn_id,
                .tier = .vm,
                .local_fn_idx = actual_fn_id,
                .vm_mod = inst.mod,
                .vm_inst = inst,
                .global_block_idx = if (inst.shared_globals) |sg| sg.block_idx else 0,
                .env_param_shift = cross_tier_reg.CrossTierRegistry.fnExpectsEnvParam(func),
                .param_count = func.param_count,
                .sig_hash = func.sig_hash,
                .active = true,
            };
            return cross_tier_thunks.aotToVmThunk(eng, fallback_cell, env_obj, args_ptr, argc, out_val);
        }
    }

    eng.aot.setTrap(TRAP_INVALID_HANDLE);
    return TRAP_INVALID_HANDLE;
}
