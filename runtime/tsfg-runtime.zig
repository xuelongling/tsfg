// SPDX-License-Identifier: MIT
//! Unified Zero-Compiler-Dependency Cross-Platform `tsfg` Runtime Engine (`tsfg_runtime.lib`).
const std = @import("std");

pub const r04_identity = @import("identity.zig");
pub const r04_abi = @import("abi.zig");
pub const r04_protocols = @import("protocols.zig");
pub const bytecode = @import("tsfg-bytecode.zig");
pub const vm = @import("tsfg-vm.zig");
pub const gc = @import("gen-gc.zig");
pub const core_rt = @import("tsfg-core-runtime.zig");
pub const platform = @import("tsfg-platform.zig");
pub const web_host = @import("web-host.zig");
pub const web_exports = @import("web-exports.zig");
pub const hot_reload = @import("hot-reload.zig");
pub const ecs = @import("ecs-jobs.zig");
pub const gpu = @import("vulkan-gpu.zig");
pub const profiler = @import("tsfg-profiler.zig");
pub const module_globals = @import("cross-tier/module-globals.zig");
pub const cross_tier = @import("cross-tier/registry.zig");
pub const cross_tier_thunks = @import("cross-tier/thunks.zig");

const c_eng = @import("c-abi/engine.zig");
const loader_abi = @import("c-abi/loader-abi.zig");
const c_coll = @import("c-abi/collections.zig");
pub const c_ecs = @import("c-abi/ecs-abi.zig");
pub const c_compartment = @import("c-abi/compartment-abi.zig");
const c_vb = @import("c-abi/vec-binary-abi.zig");

comptime {
    _ = c_ecs;
    _ = c_compartment;
    _ = web_exports;
    _ = core_rt.numeric_ops.tsfg_rt_det_fmod_f64;
    _ = core_rt.numeric_ops.tsfg_rt_det_fmod_f32;
}

comptime {
    const builtin = @import("builtin");
    if (builtin.target.cpu.arch == .x86_64 and (builtin.target.os.tag == .linux or builtin.target.os.tag == .windows)) {
        if (@offsetOf(TsfgEngine, "fast_hdr") != 0) @compileError("TsfgEngine.fast_hdr must be at offset 0");
        if (@sizeOf(c_eng.FastAotHeader) != 280) @compileError("FastAotHeader size must be 280");
        if (@offsetOf(c_eng.FastAotHeader, "nursery_base_ptr") != 128) @compileError("FastAotHeader.nursery_base_ptr offset drift");
        if (@offsetOf(c_eng.FastAotHeader, "byte_cursors_ptr_ptr") != 200) @compileError("FastAotHeader.byte_cursors_ptr_ptr offset drift");
        if (@offsetOf(c_eng.FastAotHeader, "byte_cursors_len_ptr") != 208) @compileError("FastAotHeader.byte_cursors_len_ptr offset drift");
        if (@offsetOf(c_eng.FastAotHeader, "eff_nursery_limit_ptr") != 216) @compileError("FastAotHeader.eff_nursery_limit_ptr offset drift");
        if (@offsetOf(c_eng.FastAotHeader, "nursery_synced_cursor_ptr") != 224) @compileError("FastAotHeader.nursery_synced_cursor_ptr offset drift");
        if (@offsetOf(c_eng.FastAotHeader, "rsv2") != 232) @compileError("FastAotHeader.rsv2 offset drift");
        if (@offsetOf(c_eng.FastAotHeader, "rsv3") != 240) @compileError("FastAotHeader.rsv3 offset drift");
        if (@offsetOf(c_eng.FastAotHeader, "rsv4") != 248) @compileError("FastAotHeader.rsv4 offset drift");
        if (@offsetOf(c_eng.FastAotHeader, "region_cur_ptr") != 256) @compileError("FastAotHeader.region_cur_ptr offset drift");
        if (@offsetOf(c_eng.FastAotHeader, "region_end_ptr") != 264) @compileError("FastAotHeader.region_end_ptr offset drift");
        if (@offsetOf(c_eng.FastAotHeader, "region_mark_ptr") != 272) @compileError("FastAotHeader.region_mark_ptr offset drift");
        if (@sizeOf(TsfgHostApi) != 824) @compileError("TsfgHostApi size must stay 824 bytes (102 slots) on 64-bit");
        if (@sizeOf(c_compartment.TsfgCompartmentPolicy) != 120) @compileError("TsfgCompartmentPolicy size must be 120 bytes on 64-bit");
        if (@sizeOf(c_compartment.TsfgCompartmentStats) != 224) @compileError("TsfgCompartmentStats size must be 224 bytes on 64-bit");
        if (@sizeOf(gc.GcObject) != 112) @compileError("GcObject size must be 112");
        if (@sizeOf(gc.CompactObj16) != 16) @compileError("CompactObj16 size must be 16");
        if (@offsetOf(gc.CompactObj16, "id_and_flag") != 0) @compileError("CompactObj16.id_and_flag offset drift");
        if (@offsetOf(gc.CompactObj16, "type_id") != 8) @compileError("CompactObj16.type_id offset drift");
        if (@offsetOf(gc.CompactObj16, "num_scalars") != 12) @compileError("CompactObj16.num_scalars offset drift");
        if (@offsetOf(gc.CompactObj16, "num_edges") != 13) @compileError("CompactObj16.num_edges offset drift");
        if (@offsetOf(gc.CompactObj16, "flags") != 14) @compileError("CompactObj16.flags offset drift");
        if (@offsetOf(gc.CompactObj16, "is_forwarded") != 15) @compileError("CompactObj16.is_forwarded offset drift");
        if (@sizeOf(gc.CompactObj8) != 8) @compileError("CompactObj8 size must be 8");
        if (@offsetOf(gc.CompactObj8, "type_id") != 0) @compileError("CompactObj8.type_id offset drift");
        if (@offsetOf(gc.CompactObj8, "flags") != 2) @compileError("CompactObj8.flags offset drift");
        if (@offsetOf(gc.CompactObj8, "shape") != 3) @compileError("CompactObj8.shape offset drift");
        if (@offsetOf(gc.CompactObj8, "hi32") != 4) @compileError("CompactObj8.hi32 offset drift");
        if (@offsetOf(gc.GcObject, "approx_bytes") != 72) @compileError("GcObject.approx_bytes offset drift");
        if (@offsetOf(gc.GcObject, "block_bytes") != 80) @compileError("GcObject.block_bytes offset drift");
        if (@offsetOf(gc.GcObject, "forward_ptr") != 88) @compileError("GcObject.forward_ptr offset drift");
        if (@offsetOf(gc.GcObject, "age") != 106) @compileError("GcObject.age offset drift");
        if (@offsetOf(gc.GcObject, "color") != 107) @compileError("GcObject.color offset drift");
        if (@offsetOf(gc.GcObject, "alloc_mode") != 109) @compileError("GcObject.alloc_mode offset drift");
        if (@offsetOf(gc.GcObject, "detached_mask") != 110) @compileError("GcObject.detached_mask offset drift");
        if (@offsetOf(gc.GcObject, "in_heap_backed_list") != 111) @compileError("GcObject.in_heap_backed_list offset drift");
        if (@sizeOf(core_rt.binary_codec.ByteCursorSlot) != 32) @compileError("ByteCursorSlot size must be 32");
        if (@offsetOf(core_rt.binary_codec.ByteCursorSlot, "generation") != 0) @compileError("ByteCursorSlot.generation offset drift");
        if (@offsetOf(core_rt.binary_codec.ByteCursorSlot, "backing") != 4) @compileError("ByteCursorSlot.backing offset drift");
        if (@offsetOf(core_rt.binary_codec.ByteCursorSlot, "is_writer") != 5) @compileError("ByteCursorSlot.is_writer offset drift");
        if (@offsetOf(core_rt.binary_codec.ByteCursorSlot, "offset") != 8) @compileError("ByteCursorSlot.offset offset drift");
        if (@offsetOf(core_rt.binary_codec.ByteCursorSlot, "scratch_handle") != 16) @compileError("ByteCursorSlot.scratch_handle offset drift");
        if (@offsetOf(core_rt.binary_codec.ByteCursorSlot, "gc_span") != 24) @compileError("ByteCursorSlot.gc_span offset drift");
        if (@offsetOf(gc.CAotShadowFrame, "pc_offset") != 8) @compileError("CAotShadowFrame.pc_offset offset drift");
        if (@offsetOf(gc.CAotShadowFrame, "prev") != 32) @compileError("CAotShadowFrame.prev offset drift");
        if (@offsetOf(gc.GcObject, "in_remembered_set") != 108) @compileError("GcObject.in_remembered_set offset drift");
        if (@sizeOf(core_rt.values.ScratchSlotMeta) != 24) @compileError("ScratchSlotMeta size drift");
        if (@offsetOf(core_rt.values.ScratchSlotMeta, "generation") != 0) @compileError("ScratchSlotMeta.generation offset drift");
        if (@offsetOf(core_rt.values.ScratchSlotMeta, "byte_offset") != 8) @compileError("ScratchSlotMeta.byte_offset offset drift");
        if (@offsetOf(core_rt.values.ScratchSlotMeta, "byte_len") != 12) @compileError("ScratchSlotMeta.byte_len offset drift");
        if (@offsetOf(core_rt.values.ScratchSlotMeta, "len") != 16) @compileError("ScratchSlotMeta.len offset drift");
        if (@offsetOf(core_rt.values.ScratchSlotMeta, "elem_kind") != 20) @compileError("ScratchSlotMeta.elem_kind offset drift");
        if (@offsetOf(core_rt.values.ScratchSlotMeta, "is_mut") != 21) @compileError("ScratchSlotMeta.is_mut offset drift");
        if (@offsetOf(gc.GcObject, "id") != 0) @compileError("GcObject.id offset drift");
        if (@offsetOf(gc.GcObject, "type_id") != 8) @compileError("GcObject.type_id offset drift");
        if (@offsetOf(gc.GcObject, "scalars") != 16) @compileError("GcObject.scalars offset drift");
        if (@offsetOf(gc.GcObject, "edges") != 32) @compileError("GcObject.edges offset drift");
        if (@offsetOf(gc.GcObject, "bytes") != 48) @compileError("GcObject.bytes offset drift");
        if (@offsetOf(gc.GcObject, "aux_u64") != 64) @compileError("GcObject.aux_u64 offset drift");
        if (@offsetOf(gc.GcObject, "aux_u32") != 96) @compileError("GcObject.aux_u32 offset drift");
        if (@offsetOf(gc.GcObject, "aux_u32_2") != 100) @compileError("GcObject.aux_u32_2 offset drift");
        if (@offsetOf(gc.GcObject, "kind") != 104) @compileError("GcObject.kind offset drift");
        if (@offsetOf(gc.GcObject, "generation") != 105) @compileError("GcObject.generation offset drift");
    }
}

pub const ABI_VERSION = c_eng.ABI_VERSION;
pub const TsfgVal = c_eng.TsfgVal;
pub const TsfgAotShadowFrame = c_eng.TsfgAotShadowFrame;
pub const TsfgStringView = c_eng.TsfgStringView;
pub const TsfgArenaMark = c_eng.TsfgArenaMark;
pub const TsfgScratchSpan = c_eng.TsfgScratchSpan;
pub const TsfgHotNativeFn = c_eng.TsfgHotNativeFn;
pub const TsfgUnboxedNativeFn = c_eng.TsfgUnboxedNativeFn;
pub const TsfgAotFnMetaEntry = c_eng.TsfgAotFnMetaEntry;
pub const HybridAotFnCandidate = c_eng.HybridAotFnCandidate;
pub const HybridBindReport = c_eng.HybridBindReport;
pub const computeFnSemanticHash = cross_tier.computeFnSemanticHash;
pub const inferUniformRetTag = cross_tier.inferUniformRetTag;
pub const collectHybridAotCandidatesFromModule = loader_abi.collectHybridAotCandidatesFromModule;
pub const TsfgHotExportEntry = c_eng.TsfgHotExportEntry;
pub const TsfgHotModuleDesc = c_eng.TsfgHotModuleDesc;
pub const TsfgStaticHotModuleBind = c_eng.TsfgStaticHotModuleBind;
pub const TsfgStackFrame = c_eng.TsfgStackFrame;
pub const TsfgTrapInfo = c_eng.TsfgTrapInfo;
pub const TsfgLogCallback = c_eng.TsfgLogCallback;
pub const TsfgEngineStats = c_eng.TsfgEngineStats;
pub const TsfgHostApi = c_eng.TsfgHostApi;
pub const TRAP_NONE = c_eng.TRAP_NONE;
pub const TRAP_FUEL = c_eng.TRAP_FUEL;
pub const TRAP_DEPTH = c_eng.TRAP_DEPTH;
pub const TRAP_DIVIDE_ZERO = c_eng.TRAP_DIVIDE_ZERO;
pub const TRAP_BOUNDS = c_eng.TRAP_BOUNDS;
pub const TRAP_BORROW_CONFLICT = c_eng.TRAP_BORROW_CONFLICT;
pub const TRAP_SPAN_EXPIRED = c_eng.TRAP_SPAN_EXPIRED;
pub const TRAP_SPAN_READONLY = c_eng.TRAP_SPAN_READONLY;
pub const TRAP_SPAN_ESCAPE = c_eng.TRAP_SPAN_ESCAPE;
pub const TRAP_UNDEF_NUMERIC = c_eng.TRAP_UNDEF_NUMERIC;
pub const TRAP_TDZ = c_eng.TRAP_TDZ;
pub const TRAP_NARROW = c_eng.TRAP_NARROW;
pub const TRAP_OOM = c_eng.TRAP_OOM;
pub const TRAP_INVALID_HANDLE = c_eng.TRAP_INVALID_HANDLE;
pub const TRAP_REMAINDER_ZERO = c_eng.TRAP_REMAINDER_ZERO;
pub const TRAP_SHIFT_COUNT = c_eng.TRAP_SHIFT_COUNT;
pub const TRAP_INVALID_UTF8 = c_eng.TRAP_INVALID_UTF8;
pub const TRAP_CAPABILITY_DENIED = c_eng.TRAP_CAPABILITY_DENIED;
pub const AotExecState = c_eng.AotExecState;
pub const TsfgModule = c_eng.TsfgModule;
pub const TsfgEngine = c_eng.TsfgEngine;

const unwrapEngine = c_eng.unwrapEngine;
const unwrapObj = c_eng.unwrapObj;

pub export fn tsfg_runtime_abi_version() callconv(.c) u32 {
    return ABI_VERSION;
}

pub export fn tsfg_runtime_dynamic_native_code_allowed() callconv(.c) u32 {
    return if (platform.isDynamicNativeCodeAllowed()) 1 else 0;
}

pub export fn tsfg_runtime_get_host_api() callconv(.c) *const TsfgHostApi {
    return &HOST_API_TABLE;
}

pub export fn tsfg_engine_create(max_heap_bytes: usize, arena_bytes: usize, worker_threads: u32) callconv(.c) ?*anyopaque {
    const default_schema = "sha256:0000000000000000000000000000000000000000000000000000000000000000";
    const eff_workers: usize = @min(if (worker_threads == 0) @as(usize, 4) else @as(usize, @intCast(worker_threads)), 32);
    const eng = TsfgEngine.create(
        c_eng.c_gpa.allocator(),
        if (max_heap_bytes == 0) 16 * 1024 * 1024 else max_heap_bytes,
        if (arena_bytes == 0) 65536 else arena_bytes,
        eff_workers,
        default_schema,
    ) catch return null;
    return eng;
}

pub export fn tsfg_engine_destroy(handle: ?*anyopaque) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    eng.destroy();
}

pub export fn tsfg_engine_set_user_data(handle: ?*anyopaque, user_data: ?*anyopaque) callconv(.c) void {
    c_eng.setUserData(handle, user_data);
}

pub export fn tsfg_engine_get_user_data(handle: ?*anyopaque) callconv(.c) ?*anyopaque {
    return c_eng.getUserData(handle);
}

pub export fn tsfg_engine_set_call_budget(handle: ?*anyopaque, fuel: u64, max_depth: u32) callconv(.c) void {
    c_eng.setCallBudget(handle, fuel, max_depth);
}

pub export fn tsfg_engine_set_log_callback(handle: ?*anyopaque, callback: ?TsfgLogCallback, user_data: ?*anyopaque) callconv(.c) void {
    c_eng.setLogCallback(handle, callback, user_data);
}

pub export fn tsfg_engine_get_stats(handle: ?*anyopaque, out_stats: ?*TsfgEngineStats) callconv(.c) bool {
    return c_eng.getStats(handle, out_stats);
}

pub export fn tsfg_engine_get_last_trap_info(handle: ?*anyopaque, out_info: ?*TsfgTrapInfo) callconv(.c) bool {
    return c_eng.getLastTrapInfo(handle, out_info);
}

pub export fn tsfg_engine_get_last_trap_info_sized(handle: ?*anyopaque, out_info: ?*TsfgTrapInfo, out_size: usize) callconv(.c) bool {
    return c_eng.getLastTrapInfoSized(handle, out_info, out_size);
}

pub export fn tsfg_rt_clear_trap_if_idle(handle: ?*anyopaque) callconv(.c) void {
    c_eng.clearTrapIfIdle(handle);
}

pub export fn tsfg_engine_enable_profiling(handle: ?*anyopaque, enabled: u8) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    eng.enableProfiling(enabled != 0);
}

pub export fn tsfg_engine_export_profile_json(
    handle: ?*anyopaque,
    out_json_ptr: ?*?[*]u8,
    out_json_len: ?*usize,
) callconv(.c) i32 {
    return c_eng.exportProfileJson(handle, out_json_ptr, out_json_len);
}

pub export fn tsfg_engine_free_buffer(handle: ?*anyopaque, ptr: ?*anyopaque, len: usize) callconv(.c) void {
    c_eng.freeBuffer(handle, ptr, len);
}

/// Leak-free one-shot bytecode evaluation (destroys temporary VerifiedModule & VmInstance cleanly!).
pub export fn tsfg_engine_eval_i32(
    handle: ?*anyopaque,
    bc_ptr: ?[*]const u8,
    bc_len: usize,
    fn_idx: u32,
    arg0: i32,
    arg1: i32,
    out_val: ?*i32,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const ptr = bc_ptr orelse return -1;
    const dst = out_val orelse return -1;
    if (bc_len == 0) return -1;
    const res = eng.evalOneShotI32(ptr[0..bc_len], fn_idx, arg0, arg1) catch return -4;
    if (res.status == 0) dst.* = res.value;
    return res.status;
}

pub export fn tsfg_engine_load_module(handle: ?*anyopaque, bc_ptr: ?[*]const u8, bc_len: usize) callconv(.c) ?*anyopaque {
    return c_eng.loadModuleEx(handle, bc_ptr, bc_len, 0);
}

pub export fn tsfg_engine_load_module_ex(handle: ?*anyopaque, bc_ptr: ?[*]const u8, bc_len: usize, flags: u32) callconv(.c) ?*anyopaque {
    return c_eng.loadModuleEx(handle, bc_ptr, bc_len, flags);
}

pub export fn tsfg_engine_load_hot_library(handle: ?*anyopaque, path: ?[*:0]const u8) callconv(.c) ?*anyopaque {
    return c_eng.loadHotLibrary(handle, path);
}

pub export fn tsfg_engine_load_hot_library_ex(handle: ?*anyopaque, path: ?[*:0]const u8, flags: u32) callconv(.c) ?*anyopaque {
    return c_eng.loadHotLibraryEx(handle, path, flags);
}

pub export fn tsfg_engine_load_static_hot_module_ex(
    handle: ?*anyopaque,
    bind: ?*const TsfgStaticHotModuleBind,
    flags: u32,
) callconv(.c) ?*anyopaque {
    return c_eng.loadStaticHotModuleEx(handle, bind, flags);
}

pub export fn tsfg_module_run_init(handle: ?*anyopaque, mod_handle: ?*anyopaque) callconv(.c) i32 {
    return c_eng.moduleRunInit(handle, mod_handle);
}

pub export fn tsfg_engine_unload_module(handle: ?*anyopaque, mod_handle: ?*anyopaque) callconv(.c) void {
    c_eng.unloadModule(handle, mod_handle);
}

pub export fn tsfg_module_eval_i32(
    mod_handle: ?*anyopaque,
    fn_idx: u32,
    arg0: i32,
    arg1: i32,
    out_val: ?*i32,
) callconv(.c) i32 {
    return c_eng.moduleEvalI32(mod_handle, fn_idx, arg0, arg1, out_val);
}

pub export fn tsfg_module_find_export(
    mod_handle: ?*anyopaque,
    export_name: ?[*:0]const u8,
    out_fn_idx: ?*u32,
) callconv(.c) i32 {
    return c_eng.moduleFindExport(mod_handle, export_name, out_fn_idx);
}

pub export fn tsfg_module_call(
    mod_handle: ?*anyopaque,
    export_name: ?[*:0]const u8,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32 {
    return c_eng.moduleCall(mod_handle, export_name, args_ptr, argc, out_val);
}

pub export fn tsfg_module_call_idx(
    mod_handle: ?*anyopaque,
    fn_idx: u32,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32 {
    return c_eng.moduleCallIdx(mod_handle, fn_idx, args_ptr, argc, out_val);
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
    eng.aot.clearLastTrapInfo();
    eng.aot.explicit_call_budget_armed = true;
    eng.rt.gc.flushAotNurseryAccounting();
    eng.rt.gc.refreshAotNurseryLimit();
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
    eng.rt.total_fuel_consumed +|= c;
    return TRAP_NONE;
}

pub export fn tsfg_rt_set_trap(handle: ?*anyopaque, trap_code: i32) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    eng.aot.setTrap(trap_code);
}

pub export fn tsfg_rt_record_aot_frame(
    handle: ?*anyopaque,
    file: ?[*:0]const u8,
    line: u32,
    column: u32,
    function_name: ?[*:0]const u8,
) callconv(.c) void {
    c_eng.recordAotFrame(handle, file, line, column, function_name);
}

pub export fn tsfg_rt_get_trap(handle: ?*anyopaque) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return TRAP_INVALID_HANDLE;
    return eng.aot.trap_code;
}

pub export fn tsfg_trap_code_name(trap_code: i32) callconv(.c) [*:0]const u8 {
    return c_eng.trapCodeNameC(trap_code);
}

pub export fn tsfg_rt_format_exception_utf8(handle: ?*anyopaque, exc: TsfgVal, out_buf: ?[*]u8, out_cap: usize) callconv(.c) usize {
    return c_coll.format_exception_utf8(handle, exc, out_buf, out_cap);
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
    // Compiler-emitted AOT safepoints tag the active C shadow frame with `pc_offset >= 1`.
    // Gate those high-frequency polls on young-generation pressure (bytes / object count / stress mode),
    // while explicit host C-ABI calls (no shadow frame or `pc_offset == 0`) collect unconditionally.
    const is_aot_poll = if (eng.rt.gc.c_aot_shadow_top) |sf| sf.pc_offset != 0 else false;
    if (is_aot_poll and !eng.rt.gc.shouldCollectMinor()) {
        eng.rt.gc.flushAotNurseryAccounting();
        eng.rt.gc.refreshAotNurseryLimit();
        return;
    }
    eng.rt.gc.collectMinor() catch {
        eng.aot.setTrap(TRAP_OOM);
    };
}

// ----------------------------------------------------------------------------
// Managed Objects (with Write Barriers)
// ----------------------------------------------------------------------------
/// High-bit tag in `type_id` passed by AOT codegen for `@value` / `struct_lit` / `tuple`
/// allocations so `GcObject.kind == .value_box` matches VM `OP_NEW_OBJ` 100% identically.
pub const VALUE_BOX_TYPE_ID_FLAG: u64 = @as(u64, 1) << 63;
pub const COMPACT_16_TYPE_ID_FLAG: u64 = @as(u64, 1) << 62;
pub const COMPACT_8_TYPE_ID_FLAG: u64 = @as(u64, 1) << 61;

pub export fn tsfg_rt_alloc_obj(handle: ?*anyopaque, type_id: u64, scalar_fields: u32, ref_fields: u32) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const is_value_box = (type_id & VALUE_BOX_TYPE_ID_FLAG) != 0;
    const is_compact = (type_id & COMPACT_16_TYPE_ID_FLAG) != 0;
    const is_compact8 = (type_id & COMPACT_8_TYPE_ID_FLAG) != 0;
    const clean_tid = type_id & ~(VALUE_BOX_TYPE_ID_FLAG | COMPACT_16_TYPE_ID_FLAG | COMPACT_8_TYPE_ID_FLAG);
    if (is_compact8 and scalar_fields <= 15 and ref_fields <= 15 and clean_tid >= 1 and clean_tid <= std.math.maxInt(u16)) {
        const obj = eng.rt.gc.allocCompact8(@intCast(clean_tid), is_value_box, @intCast(scalar_fields), @intCast(ref_fields)) catch {
            eng.aot.setTrap(TRAP_OOM);
            return null;
        };
        return obj;
    }
    if (is_compact and scalar_fields <= 255 and ref_fields <= 255 and clean_tid <= std.math.maxInt(u32)) {
        const obj = eng.rt.gc.allocCompact(@intCast(clean_tid), is_value_box, @intCast(scalar_fields), @intCast(ref_fields)) catch {
            eng.aot.setTrap(TRAP_OOM);
            return null;
        };
        return obj;
    }
    const kind: gc.ObjectKind = if (is_value_box) .value_box else .class_instance;
    const obj = eng.rt.gc.alloc(clean_tid, kind, scalar_fields, ref_fields) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return obj;
}

pub export fn tsfg_rt_region_enter(handle: ?*anyopaque) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    return eng.rt.gc.region.enter().cur_ptr;
}

pub export fn tsfg_rt_set_gc_stress(handle: ?*anyopaque, enabled: i32) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    eng.rt.gc.gc_stress_mode = (enabled != 0);
    eng.rt.gc.syncAndRefreshAotNurseryLimit();
}

pub export fn tsfg_rt_region_rewind(handle: ?*anyopaque, saved_cur: ?*anyopaque, saved_mark: ?*anyopaque) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    const sc: ?[*]align(8) u8 = if (saved_cur) |p| @ptrCast(@alignCast(p)) else null;
    const sm: ?[*]align(8) u8 = if (saved_mark) |p| @ptrCast(@alignCast(p)) else null;
    eng.rt.gc.region.rewind(&eng.rt.gc, sc, sm) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
    };
}

pub export fn tsfg_rt_region_alloc_obj(handle: ?*anyopaque, type_id: u64, scalar_fields: u32, ref_fields: u32) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const is_value_box = (type_id & VALUE_BOX_TYPE_ID_FLAG) != 0;
    const is_compact = (type_id & COMPACT_16_TYPE_ID_FLAG) != 0;
    const is_compact8 = (type_id & COMPACT_8_TYPE_ID_FLAG) != 0;
    const clean_tid = type_id & ~(VALUE_BOX_TYPE_ID_FLAG | COMPACT_16_TYPE_ID_FLAG | COMPACT_8_TYPE_ID_FLAG);
    if (is_compact8 and scalar_fields <= 15 and ref_fields <= 15 and clean_tid >= 1 and clean_tid <= std.math.maxInt(u16)) {
        const obj = eng.rt.gc.allocRegionCompact8(@intCast(clean_tid), is_value_box, @intCast(scalar_fields), @intCast(ref_fields)) catch {
            eng.aot.setTrap(TRAP_OOM);
            return null;
        };
        return obj;
    }
    if (is_compact and scalar_fields <= 255 and ref_fields <= 255 and clean_tid <= std.math.maxInt(u32)) {
        const obj = eng.rt.gc.allocRegionCompact(@intCast(clean_tid), is_value_box, @intCast(scalar_fields), @intCast(ref_fields)) catch {
            eng.aot.setTrap(TRAP_OOM);
            return null;
        };
        return obj;
    }
    const kind: gc.ObjectKind = if (is_value_box) .value_box else .class_instance;
    const obj = eng.rt.gc.allocRegionFull(clean_tid, kind, scalar_fields, ref_fields, 0) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return obj;
}

pub export fn tsfg_rt_region_alloc_packed_array(handle: ?*anyopaque, elem_kind: u32) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    if (elem_kind == 0 or elem_kind > 12) {
        return c_coll.alloc_packed_array(handle, elem_kind, 0);
    }
    const obj = eng.rt.gc.allocRegionPackedArray(elem_kind) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return obj;
}

pub export fn tsfg_rt_region_alloc_array(handle: ?*anyopaque, initial_len: u32) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const obj = eng.rt.gc.allocRegionArray(initial_len) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return obj;
}

pub export fn tsfg_rt_reuse_compact8(handle: ?*anyopaque, dead_obj_raw: ?*anyopaque, type_id: u64, scalar_fields: u32, ref_fields: u32) callconv(.c) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const is_value_box = (type_id & VALUE_BOX_TYPE_ID_FLAG) != 0;
    const clean_tid = type_id & ~(VALUE_BOX_TYPE_ID_FLAG | COMPACT_16_TYPE_ID_FLAG | COMPACT_8_TYPE_ID_FLAG);
    if (scalar_fields <= 15 and ref_fields <= 15 and clean_tid >= 1 and clean_tid <= std.math.maxInt(u16)) {
        const dead_obj = unwrapObj(dead_obj_raw);
        const obj = eng.rt.gc.reuseCompact8InPlace(dead_obj, @intCast(clean_tid), is_value_box, @intCast(scalar_fields), @intCast(ref_fields), true) catch {
            eng.aot.setTrap(TRAP_OOM);
            return null;
        };
        return obj;
    }
    return tsfg_rt_alloc_obj(handle, type_id, scalar_fields, ref_fields);
}

pub export fn tsfg_rt_obj_type_id(obj_raw: ?*anyopaque) callconv(.c) u64 {
    const obj = unwrapObj(obj_raw) orelse return 0;
    return obj.getTypeId();
}

pub export fn tsfg_rt_obj_get_scalar(obj_raw: ?*anyopaque, idx: u32) callconv(.c) u64 {
    const obj = unwrapObj(obj_raw) orelse return 0;
    const sc = obj.getScalarsConst();
    if (idx >= sc.len) return 0;
    return sc[idx];
}

pub export fn tsfg_rt_obj_set_scalar(obj_raw: ?*anyopaque, idx: u32, val: u64) callconv(.c) void {
    const obj = unwrapObj(obj_raw) orelse return;
    const sc = obj.getScalars();
    if (idx >= sc.len) return;
    sc[idx] = val;
}

pub export fn tsfg_rt_obj_get_ref(obj_raw: ?*anyopaque, idx: u32) callconv(.c) ?*anyopaque {
    const obj = unwrapObj(obj_raw) orelse return null;
    const ed = obj.getEdgesConst();
    if (idx >= ed.len) return null;
    return ed[idx];
}

pub export fn tsfg_rt_obj_set_ref(handle: ?*anyopaque, obj_raw: ?*anyopaque, idx: u32, child_raw: ?*anyopaque) callconv(.c) void {
    const eng = unwrapEngine(handle) orelse return;
    const obj = unwrapObj(obj_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    const child = unwrapObj(child_raw);
    if (child == null and idx >= obj.getEdgesConst().len) return;
    eng.rt.gc.writeEdge(obj, idx, child) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_BOUNDS);
    };
}

// ----------------------------------------------------------------------------
// Managed Arrays under GenGc
// ----------------------------------------------------------------------------

pub export fn tsfg_rt_alloc_array(handle: ?*anyopaque, initial_len: u32) callconv(.c) ?*anyopaque { return c_coll.alloc_array(handle, initial_len); }
pub export fn tsfg_rt_alloc_byte_array(handle: ?*anyopaque, initial_len: u32) callconv(.c) ?*anyopaque { return c_coll.alloc_byte_array(handle, initial_len); }
pub export fn tsfg_rt_alloc_packed_array(handle: ?*anyopaque, elem_kind: u32, initial_len: u32) callconv(.c) ?*anyopaque { return c_coll.alloc_packed_array(handle, elem_kind, initial_len); }
pub export fn tsfg_rt_array_len(arr_raw: ?*anyopaque) callconv(.c) u32 { return c_coll.array_len(arr_raw); }
pub export fn tsfg_rt_array_get(handle: ?*anyopaque, arr_raw: ?*anyopaque, idx: u32) callconv(.c) TsfgVal { return c_coll.array_get(handle, arr_raw, idx); }
pub export fn tsfg_rt_array_set(handle: ?*anyopaque, arr_raw: ?*anyopaque, idx: u32, val: TsfgVal) callconv(.c) void { c_coll.array_set(handle, arr_raw, idx, val); }
pub export fn tsfg_rt_array_push(handle: ?*anyopaque, arr_raw: ?*anyopaque, val: TsfgVal) callconv(.c) u32 { return c_coll.array_push(handle, arr_raw, val); }
pub export fn tsfg_rt_array_pop(handle: ?*anyopaque, arr_raw: ?*anyopaque) callconv(.c) TsfgVal { return c_coll.array_pop(handle, arr_raw); }
pub export fn tsfg_rt_array_resize(handle: ?*anyopaque, arr_raw: ?*anyopaque, new_len: u32) callconv(.c) void { c_coll.array_resize(handle, arr_raw, new_len); }
pub export fn tsfg_rt_byte_array_data(arr_raw: ?*anyopaque, out_len: ?*u32) callconv(.c) ?[*]const u8 { return c_coll.byte_array_data(arr_raw, out_len); }
pub export fn tsfg_rt_array_copy_u8(arr_raw: ?*anyopaque, out_buf: ?[*]u8, out_cap: usize) callconv(.c) usize { return c_coll.array_copy_u8(arr_raw, out_buf, out_cap); }
pub export fn tsfg_rt_alloc_span(handle: ?*anyopaque, arr_raw: ?*anyopaque, start: u32, len: u32, is_mut: u32) callconv(.c) ?*anyopaque { return c_coll.alloc_span(handle, arr_raw, start, len, is_mut); }
pub export fn tsfg_rt_span_release(handle: ?*anyopaque, span_raw: ?*anyopaque) callconv(.c) void { c_coll.span_release(handle, span_raw); }
pub export fn tsfg_rt_span_len(handle: ?*anyopaque, span_raw: ?*anyopaque) callconv(.c) u32 { return c_coll.span_len(handle, span_raw); }
pub export fn tsfg_rt_span_get(handle: ?*anyopaque, span_raw: ?*anyopaque, idx: u32) callconv(.c) TsfgVal { return c_coll.span_get(handle, span_raw, idx); }
pub export fn tsfg_rt_span_set(handle: ?*anyopaque, span_raw: ?*anyopaque, idx: u32, val: TsfgVal) callconv(.c) void { c_coll.span_set(handle, span_raw, idx, val); }
pub export fn tsfg_rt_span_is_mutable(handle: ?*anyopaque, span_raw: ?*anyopaque) callconv(.c) i32 { return c_coll.span_is_mutable(handle, span_raw); }
pub export fn tsfg_rt_span_get_unchecked(handle: ?*anyopaque, span_raw: ?*anyopaque, idx: u32) callconv(.c) TsfgVal { return c_coll.span_get_unchecked(handle, span_raw, idx); }
pub export fn tsfg_rt_span_set_unchecked(handle: ?*anyopaque, span_raw: ?*anyopaque, idx: u32, val: TsfgVal) callconv(.c) void { c_coll.span_set_unchecked(handle, span_raw, idx, val); }
pub export fn tsfg_rt_alloc_string_u16(handle: ?*anyopaque, units: ?[*]const u16, len: u32) callconv(.c) ?*anyopaque { return c_coll.alloc_string_u16(handle, units, len); }
pub export fn tsfg_rt_alloc_string_utf8(handle: ?*anyopaque, utf8: ?[*]const u8, byte_len: u32) callconv(.c) ?*anyopaque { return c_coll.alloc_string_utf8(handle, utf8, byte_len); }
pub export fn tsfg_rt_string_len(str_raw: ?*anyopaque) callconv(.c) u32 { return c_coll.string_len(str_raw); }
pub export fn tsfg_rt_string_eq(a_raw: ?*anyopaque, b_raw: ?*anyopaque) callconv(.c) i32 {
    if (a_raw == b_raw) return 1;
    const ao = unwrapObj(a_raw) orelse return 0;
    const bo = unwrapObj(b_raw) orelse return 0;
    if (ao.isCompact() or bo.isCompact() or ao.kind != .string_obj or bo.kind != .string_obj) return 0;
    return if (core_rt.string_ops.stringEquals(ao, bo)) 1 else 0;
}
pub export fn tsfg_rt_string_char_code_at(handle: ?*anyopaque, str_raw: ?*anyopaque, idx: u32) callconv(.c) u32 { return c_coll.string_char_code_at(handle, str_raw, idx); }
pub export fn tsfg_rt_string_concat(handle: ?*anyopaque, a_raw: ?*anyopaque, b_raw: ?*anyopaque) callconv(.c) ?*anyopaque { return c_coll.string_concat(handle, a_raw, b_raw); }
pub export fn tsfg_rt_string_slice(handle: ?*anyopaque, s_raw: ?*anyopaque, start: i32, end: i32) callconv(.c) ?*anyopaque { return c_coll.string_slice(handle, s_raw, start, end); }
pub export fn tsfg_rt_string_to_case(handle: ?*anyopaque, s_raw: ?*anyopaque, to_upper: i32) callconv(.c) ?*anyopaque { return c_coll.string_to_case(handle, s_raw, to_upper); }
pub export fn tsfg_rt_console_write(handle: ?*anyopaque, str_raw: ?*anyopaque, level: i32) callconv(.c) void { c_coll.console_write(handle, str_raw, level); }
pub export fn tsfg_rt_string_to_strict_view(handle: ?*anyopaque, str_raw: ?*anyopaque, out_view: ?*TsfgStringView) callconv(.c) i32 { return c_coll.string_to_strict_view(handle, str_raw, out_view); }
pub export fn tsfg_rt_string_to_lossy_view(handle: ?*anyopaque, str_raw: ?*anyopaque) callconv(.c) ?*anyopaque { return c_coll.string_to_lossy_view(handle, str_raw); }
pub export fn tsfg_rt_string_copy_utf8_lossy(str_raw: ?*anyopaque, out_buf: ?[*]u8, out_cap: usize) callconv(.c) usize { return c_coll.string_copy_utf8_lossy(str_raw, out_buf, out_cap); }
pub export fn tsfg_rt_string_view_byte_len(handle: ?*anyopaque, str_raw: ?*anyopaque) callconv(.c) u32 { return c_coll.string_view_byte_len(handle, str_raw); }
pub export fn tsfg_rt_string_view_byte_at(handle: ?*anyopaque, str_raw: ?*anyopaque, idx: i32) callconv(.c) u32 { return c_coll.string_view_byte_at(handle, str_raw, idx); }
pub export fn tsfg_rt_map_entries(handle: ?*anyopaque, map_raw: ?*anyopaque) callconv(.c) ?*anyopaque { return c_coll.map_entries(handle, map_raw); }
pub export fn tsfg_rt_set_values(handle: ?*anyopaque, set_raw: ?*anyopaque) callconv(.c) ?*anyopaque { return c_coll.set_values(handle, set_raw); }
pub export fn tsfg_rt_round_f16(val: f64) callconv(.c) f32 { return c_coll.round_f16(val); }
pub export fn tsfg_rt_f16_to_u16_bits(val: f32) callconv(.c) u32 { return c_coll.f16_to_u16_bits(val); }
pub export fn tsfg_rt_u16_bits_to_f16(bits: u32) callconv(.c) f32 { return c_coll.u16_bits_to_f16(bits); }
pub export fn tsfg_rt_val_to_string_parts(handle: ?*anyopaque, tag: u16, payload: u64) callconv(.c) ?*anyopaque { return c_coll.val_to_string_parts(handle, tag, payload); }
pub export fn tsfg_rt_val_to_string(handle: ?*anyopaque, val: TsfgVal) callconv(.c) ?*anyopaque { return c_coll.val_to_string(handle, val); }
pub export fn tsfg_rt_alloc_env(handle: ?*anyopaque, slot_count: u32, parent_raw: ?*anyopaque) callconv(.c) ?*anyopaque { return c_coll.alloc_env(handle, slot_count, parent_raw); }
pub export fn tsfg_rt_alloc_closure(handle: ?*anyopaque, fn_id: u32, env_raw: ?*anyopaque) callconv(.c) ?*anyopaque { return c_coll.alloc_closure(handle, fn_id, env_raw); }
pub export fn tsfg_rt_alloc_map(handle: ?*anyopaque) callconv(.c) ?*anyopaque { return c_coll.alloc_map(handle); }
pub export fn tsfg_rt_map_get(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal) callconv(.c) TsfgVal { return c_coll.map_get(handle, map_raw, key); }
pub export fn tsfg_rt_map_get_i32(handle: ?*anyopaque, map_raw: ?*anyopaque, key_i32: i32) callconv(.c) TsfgVal { return c_coll.map_get_i32(handle, map_raw, key_i32); }
pub export fn tsfg_rt_map_set(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal, val: TsfgVal) callconv(.c) void { c_coll.map_set(handle, map_raw, key, val); }
pub export fn tsfg_rt_map_set_i32(handle: ?*anyopaque, map_raw: ?*anyopaque, key_i32: i32, val: TsfgVal) callconv(.c) void { c_coll.map_set_i32(handle, map_raw, key_i32, val); }
pub export fn tsfg_rt_map_has(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal) callconv(.c) i32 { return c_coll.map_has(handle, map_raw, key); }
pub export fn tsfg_rt_map_has_i32(handle: ?*anyopaque, map_raw: ?*anyopaque, key_i32: i32) callconv(.c) i32 { return c_coll.map_has_i32(handle, map_raw, key_i32); }
pub export fn tsfg_rt_map_delete(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal) callconv(.c) i32 { return c_coll.map_delete(handle, map_raw, key); }
pub export fn tsfg_rt_map_size(map_raw: ?*anyopaque) callconv(.c) u32 { return c_coll.map_size(map_raw); }
pub export fn tsfg_rt_map_clear(handle: ?*anyopaque, map_raw: ?*anyopaque) callconv(.c) void { c_coll.map_clear(handle, map_raw); }
pub export fn tsfg_rt_alloc_set(handle: ?*anyopaque) callconv(.c) ?*anyopaque { return c_coll.alloc_set(handle); }
pub export fn tsfg_rt_set_add(handle: ?*anyopaque, set_raw: ?*anyopaque, val: TsfgVal) callconv(.c) void { c_coll.set_add(handle, set_raw, val); }
pub export fn tsfg_rt_set_add_i32(handle: ?*anyopaque, set_raw: ?*anyopaque, val_i32: i32) callconv(.c) void { c_coll.set_add_i32(handle, set_raw, val_i32); }
pub export fn tsfg_rt_set_has(handle: ?*anyopaque, set_raw: ?*anyopaque, val: TsfgVal) callconv(.c) i32 { return c_coll.set_has(handle, set_raw, val); }
pub export fn tsfg_rt_set_has_i32(handle: ?*anyopaque, set_raw: ?*anyopaque, val_i32: i32) callconv(.c) i32 { return c_coll.set_has_i32(handle, set_raw, val_i32); }
pub export fn tsfg_rt_map_get_ref(handle: ?*anyopaque, map_raw: ?*anyopaque, key_tag: u32, key_raw: ?*anyopaque) callconv(.c) TsfgVal { return c_coll.map_get_ref(handle, map_raw, key_tag, key_raw); }
pub export fn tsfg_rt_map_set_ref(handle: ?*anyopaque, map_raw: ?*anyopaque, key_tag: u32, key_raw: ?*anyopaque, val: TsfgVal) callconv(.c) void { c_coll.map_set_ref(handle, map_raw, key_tag, key_raw, val); }
pub export fn tsfg_rt_map_has_ref(handle: ?*anyopaque, map_raw: ?*anyopaque, key_tag: u32, key_raw: ?*anyopaque) callconv(.c) i32 { return c_coll.map_has_ref(handle, map_raw, key_tag, key_raw); }
pub export fn tsfg_rt_set_add_ref(handle: ?*anyopaque, set_raw: ?*anyopaque, val_tag: u32, val_raw: ?*anyopaque) callconv(.c) void { c_coll.set_add_ref(handle, set_raw, val_tag, val_raw); }
pub export fn tsfg_rt_set_has_ref(handle: ?*anyopaque, set_raw: ?*anyopaque, val_tag: u32, val_raw: ?*anyopaque) callconv(.c) i32 { return c_coll.set_has_ref(handle, set_raw, val_tag, val_raw); }
pub export fn tsfg_rt_vec4_pack(handle: ?*anyopaque, x: f32, y: f32, z: f32, w: f32) callconv(.c) u64 { return c_vb.vec4Pack(handle, x, y, z, w); }
pub export fn tsfg_rt_vec4_unpack(handle: ?*anyopaque, expected_tag: u32, actual_tag: u32, payload: u64, out_xyzw: ?[*]f32) callconv(.c) i32 { return c_vb.vec4Unpack(handle, expected_tag, actual_tag, payload, out_xyzw); }
pub export fn tsfg_rt_mat4_pack(handle: ?*anyopaque, cols_f32x16: ?[*]const f32) callconv(.c) u64 { return c_vb.mat4Pack(handle, cols_f32x16); }
pub export fn tsfg_rt_mat4_unpack(handle: ?*anyopaque, actual_tag: u32, payload: u64, out_f32x16: ?[*]f32) callconv(.c) i32 { return c_vb.mat4Unpack(handle, actual_tag, payload, out_f32x16); }
pub export fn tsfg_rt_set_delete(handle: ?*anyopaque, set_raw: ?*anyopaque, val: TsfgVal) callconv(.c) i32 { return c_coll.set_delete(handle, set_raw, val); }
pub export fn tsfg_rt_set_size(set_raw: ?*anyopaque) callconv(.c) u32 { return c_coll.set_size(set_raw); }
pub export fn tsfg_rt_set_clear(handle: ?*anyopaque, set_raw: ?*anyopaque) callconv(.c) void { c_coll.set_clear(handle, set_raw); }
pub export fn tsfg_rt_global_get(handle: ?*anyopaque, slot: u32) callconv(.c) TsfgVal { return c_coll.global_get(handle, slot); }
pub export fn tsfg_rt_global_set(handle: ?*anyopaque, slot: u32, val: TsfgVal) callconv(.c) void { c_coll.global_set(handle, slot, val); }
pub export fn tsfg_rt_div_i32(handle: ?*anyopaque, a: i32, b: i32) callconv(.c) i32 { return c_coll.div_i32(handle, a, b); }
pub export fn tsfg_rt_rem_i32(handle: ?*anyopaque, a: i32, b: i32) callconv(.c) i32 { return c_coll.rem_i32(handle, a, b); }
pub export fn tsfg_rt_div_i64(handle: ?*anyopaque, a: i64, b: i64) callconv(.c) i64 { return c_coll.div_i64(handle, a, b); }
pub export fn tsfg_rt_rem_i64(handle: ?*anyopaque, a: i64, b: i64) callconv(.c) i64 { return c_coll.rem_i64(handle, a, b); }
pub export fn tsfg_rt_shift_check(handle: ?*anyopaque, count: i64, bit_width: u32) callconv(.c) i32 { return c_coll.shift_check(handle, count, bit_width); }
pub export fn tsfg_rt_register_hot_native(handle: ?*anyopaque, fn_id: u32, fn_ptr: ?TsfgHotNativeFn) callconv(.c) i32 { return c_eng.registerHotNative(handle, fn_id, fn_ptr); }
pub export fn tsfg_rt_register_dynamic_hot_fn(handle: ?*anyopaque, fn_ptr: ?TsfgHotNativeFn) callconv(.c) u32 { return c_eng.registerDynamicHotFn(handle, fn_ptr); }
pub export fn tsfg_rt_call_hot_local(handle: ?*anyopaque, fn_ptr: ?TsfgHotNativeFn, env_obj: ?*anyopaque, args_ptr: ?[*]const TsfgVal, argc: u32, out_val: ?*TsfgVal) callconv(.c) i32 { return c_eng.callHotLocal(handle, fn_ptr, env_obj, args_ptr, argc, out_val); }
pub export fn tsfg_rt_call_hot(handle: ?*anyopaque, fn_id: u32, env_obj: ?*anyopaque, args_ptr: ?[*]const TsfgVal, argc: u32, out_val: ?*TsfgVal) callconv(.c) i32 { return c_eng.callHot(handle, fn_id, env_obj, args_ptr, argc, out_val); }
pub export fn tsfg_rt_register_host_fn(handle: ?*anyopaque, name: ?[*:0]const u8, fn_ptr: ?TsfgHotNativeFn) callconv(.c) i32 { return c_eng.registerHostFn(handle, name, fn_ptr); }
pub export fn tsfg_rt_call_host_fn(handle: ?*anyopaque, name_ptr: ?[*]const u8, name_len: usize, args_ptr: ?[*]const TsfgVal, argc: u32, out_val: ?*TsfgVal) callconv(.c) i32 { return c_eng.callHostFn(handle, name_ptr, name_len, args_ptr, argc, out_val); }
pub export fn tsfg_rt_arena_mark(handle: ?*anyopaque) callconv(.c) TsfgArenaMark { return c_eng.arenaMark(handle); }
pub export fn tsfg_rt_arena_rewind(handle: ?*anyopaque, mark: TsfgArenaMark) callconv(.c) i32 { return c_eng.arenaRewind(handle, mark); }
pub export fn tsfg_rt_arena_reset(handle: ?*anyopaque) callconv(.c) void { c_eng.arenaReset(handle); }
pub export fn tsfg_rt_arena_used_bytes(handle: ?*anyopaque) callconv(.c) usize { return c_eng.arenaUsedBytes(handle); }
pub export fn tsfg_rt_arena_peak_bytes(handle: ?*anyopaque) callconv(.c) usize { return c_eng.arenaPeakBytes(handle); }
pub export fn tsfg_rt_arena_alloc_span(handle: ?*anyopaque, elem_tag: u16, len: u32, is_mut: u32) callconv(.c) TsfgScratchSpan { return c_eng.arenaAllocSpan(handle, elem_tag, len, is_mut); }
pub export fn tsfg_rt_arena_span_get(handle: ?*anyopaque, span: TsfgScratchSpan, idx: u32) callconv(.c) TsfgVal { return c_eng.arenaSpanGet(handle, span, idx); }
pub export fn tsfg_rt_arena_span_set(handle: ?*anyopaque, span: TsfgScratchSpan, idx: u32, val: TsfgVal) callconv(.c) void { c_eng.arenaSpanSet(handle, span, idx, val); }
pub export fn tsfg_rt_gc_alloc_count(handle: ?*anyopaque) callconv(.c) u64 { return c_vb.gcAllocCount(handle); }
pub export fn tsfg_rt_scratch_mark_gen(handle: ?*anyopaque) callconv(.c) u64 { return c_vb.scratchMarkGen(handle); }
pub export fn tsfg_rt_scratch_rewind_gen(handle: ?*anyopaque, mark_gen: u64) callconv(.c) i32 { return c_vb.scratchRewindGen(handle, mark_gen); }
pub export fn tsfg_rt_scratch_alloc_span_h(handle: ?*anyopaque, elem_kind: u32, len: u32, is_mut: u32) callconv(.c) u64 { return c_vb.scratchAllocSpanH(handle, elem_kind, len, is_mut); }
pub export fn tsfg_rt_scratch_alloc_read_span_h(handle: ?*anyopaque, elem_kind: u32, src: ?*const TsfgVal) callconv(.c) u64 { return c_vb.scratchAllocReadSpanH(handle, elem_kind, src); }
pub export fn tsfg_rt_scratch_span_len_h(handle: ?*anyopaque, span_h: u64) callconv(.c) u32 { return c_vb.scratchSpanLenH(handle, span_h); }
pub export fn tsfg_rt_scratch_span_get_h(handle: ?*anyopaque, span_h: u64, idx: u32, out_val: ?*TsfgVal) callconv(.c) void { c_vb.scratchSpanGetH(handle, span_h, idx, out_val); }
pub export fn tsfg_rt_scratch_span_set_h(handle: ?*anyopaque, span_h: u64, idx: u32, val: ?*const TsfgVal) callconv(.c) void { c_vb.scratchSpanSetH(handle, span_h, idx, val); }
pub export fn tsfg_rt_scratch_span_bytes(handle: ?*anyopaque, span_h: u64, out_len: ?*u32) callconv(.c) ?[*]const u8 { return c_vb.scratchSpanBytes(handle, span_h, out_len); }
pub export fn tsfg_rt_scratch_write_op(handle: ?*anyopaque, op_code: u32, span_h: u64, offset: u32, val: ?*const TsfgVal) callconv(.c) u32 { return c_vb.scratchWriteOp(handle, op_code, span_h, offset, val); }
pub export fn tsfg_rt_vec_op(handle: ?*anyopaque, op_code: u32, args: ?[*]const TsfgVal, argc: u32, out_val: ?*TsfgVal) callconv(.c) void { c_vb.vecOp(handle, op_code, args, argc, out_val); }
pub export fn tsfg_rt_vec_field_get(handle: ?*anyopaque, vec_kind: u32, field_idx: u32, vec_val: ?*const TsfgVal, out_val: ?*TsfgVal) callconv(.c) void { c_vb.vecFieldGet(handle, vec_kind, field_idx, vec_val, out_val); }
pub export fn tsfg_rt_byte_view_new(handle: ?*anyopaque, view: ?*const TsfgVal, is_writer: u32, out_val: ?*TsfgVal) callconv(.c) void { c_vb.byteViewNew(handle, view, is_writer, out_val); }
pub export fn tsfg_rt_byte_view_release(handle: ?*anyopaque, cursor: ?*const TsfgVal) callconv(.c) void { c_vb.byteViewRelease(handle, cursor); }
pub export fn tsfg_rt_byte_op(handle: ?*anyopaque, op_code: u32, cursor: ?*const TsfgVal, arg: ?*const TsfgVal, out_val: ?*TsfgVal) callconv(.c) void { c_vb.byteOp(handle, op_code, cursor, arg, out_val); }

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
    .arena_mark = &tsfg_rt_arena_mark,
    .arena_rewind = &tsfg_rt_arena_rewind,
    .arena_reset = &tsfg_rt_arena_reset,
    .arena_used_bytes = &tsfg_rt_arena_used_bytes,
    .arena_peak_bytes = &tsfg_rt_arena_peak_bytes,
    .arena_alloc_span = &tsfg_rt_arena_alloc_span,
    .arena_span_get = &tsfg_rt_arena_span_get,
    .arena_span_set = &tsfg_rt_arena_span_set,
    .span_is_mutable = &tsfg_rt_span_is_mutable,
    .span_get_unchecked = &tsfg_rt_span_get_unchecked,
    .span_set_unchecked = &tsfg_rt_span_set_unchecked,
    .scratch_mark_gen = &tsfg_rt_scratch_mark_gen,
    .scratch_rewind_gen = &tsfg_rt_scratch_rewind_gen,
    .scratch_alloc_span_h = &tsfg_rt_scratch_alloc_span_h,
    .scratch_alloc_read_span_h = &tsfg_rt_scratch_alloc_read_span_h,
    .scratch_span_len_h = &tsfg_rt_scratch_span_len_h,
    .scratch_span_get_h = &tsfg_rt_scratch_span_get_h,
    .scratch_span_set_h = &tsfg_rt_scratch_span_set_h,
    .vec_op = &tsfg_rt_vec_op,
    .vec_field_get = &tsfg_rt_vec_field_get,
    .byte_view_new = &tsfg_rt_byte_view_new,
    .byte_view_release = &tsfg_rt_byte_view_release,
    .byte_op = &tsfg_rt_byte_op,
    .call_host_fn = &tsfg_rt_call_host_fn,
    .scratch_write_op = &tsfg_rt_scratch_write_op,
    .record_aot_frame = &tsfg_rt_record_aot_frame,
    .alloc_byte_array = &tsfg_rt_alloc_byte_array,
    .alloc_packed_array = &tsfg_rt_alloc_packed_array,
};

// ============================================================================

test "tsfg_rt_gc_safepoint gates AOT polls on young pressure while preserving explicit host triggers" {
    const h = tsfg_engine_create(4 * 1024 * 1024, 65536, 1) orelse return error.OutOfMemory;
    defer tsfg_engine_destroy(h);
    const eng = unwrapEngine(h).?;
    eng.rt.gc.young_gc_threshold = 4096;
    eng.rt.gc.young_gc_object_threshold = 32;

    var shadow_slots: [2]TsfgVal align(8) = @splat(TsfgVal.undef());
    var sf = TsfgAotShadowFrame{
        .code_id = 0,
        .pc_offset = 1, // compiler-emitted AOT safepoint poll
        .reserved = 0,
        .frame_mem = std.mem.sliceAsBytes(&shadow_slots).ptr,
        .frame_len = @sizeOf(@TypeOf(shadow_slots)),
        .prev = null,
    };
    tsfg_rt_push_shadow_frame(h, &sf);
    defer tsfg_rt_pop_shadow_frame(h, &sf);

    const obj0 = tsfg_rt_alloc_obj(h, 7, 2, 0).?;
    shadow_slots[0] = TsfgVal.fromManaged(core_rt.TAG_REF, @ptrCast(@alignCast(obj0)));
    const before0 = shadow_slots[0].payload;

    // 1. Below threshold: AOT poll MUST NOT trigger minor GC!
    tsfg_rt_gc_safepoint(h);
    try std.testing.expectEqual(@as(u64, 0), eng.rt.gc.stats.minor_collections);
    try std.testing.expectEqual(before0, shadow_slots[0].payload);

    // 2. Exceed young threshold: AOT poll triggers minor GC and relocates rooted object!
    for (0..40) |_| {
        _ = tsfg_rt_alloc_obj(h, 8, 2, 0).?;
    }
    tsfg_rt_gc_safepoint(h);
    try std.testing.expectEqual(@as(u64, 1), eng.rt.gc.stats.minor_collections);
    try std.testing.expect(shadow_slots[0].payload != before0);

    // 3. Explicit host safepoint (`pc_offset == 0`) ALWAYS collects even below threshold!
    sf.pc_offset = 0;
    const before1 = shadow_slots[0].payload;
    tsfg_rt_gc_safepoint(h);
    try std.testing.expectEqual(@as(u64, 2), eng.rt.gc.stats.minor_collections);
    try std.testing.expect(shadow_slots[0].payload != before1);
}

test "Track A C-ABI Region Arena (+256/+264/+272), Perceus reuse, and TRAP_OOM=12" {
    const h = tsfg_engine_create(16 * 1024, 4096, 1) orelse return error.OutOfMemory;
    defer tsfg_engine_destroy(h);
    const eng = unwrapEngine(h).?;

    // Verify FastAotHeader +256/+264/+272 point directly at RegionArena.{cur,end,mark}_ptr.
    const hdr_bytes: [*]const u8 = @ptrCast(&eng.fast_hdr);
    const cur_slot = @as(*const ?*const anyopaque, @ptrCast(@alignCast(hdr_bytes + 256))).*;
    const end_slot = @as(*const ?*const anyopaque, @ptrCast(@alignCast(hdr_bytes + 264))).*;
    const mark_slot = @as(*const ?*const anyopaque, @ptrCast(@alignCast(hdr_bytes + 272))).*;
    try std.testing.expectEqual(@as(?*const anyopaque, @ptrCast(&eng.rt.gc.region.cur_ptr)), cur_slot);
    try std.testing.expectEqual(@as(?*const anyopaque, @ptrCast(&eng.rt.gc.region.end_ptr)), end_slot);
    try std.testing.expectEqual(@as(?*const anyopaque, @ptrCast(&eng.rt.gc.region.mark_ptr)), mark_slot);

    const m0 = tsfg_rt_region_enter(h);
    const c8 = tsfg_rt_region_alloc_obj(h, COMPACT_8_TYPE_ID_FLAG | 7, 1, 1).?;
    const c16 = tsfg_rt_region_alloc_obj(h, COMPACT_16_TYPE_ID_FLAG | 8, 1, 1).?;
    const full = tsfg_rt_region_alloc_obj(h, 9, 2, 1).?;
    try std.testing.expect(unwrapObj(c8).?.isCompact8());
    try std.testing.expect(unwrapObj(c16).?.isCompact16());
    try std.testing.expect(!unwrapObj(full).?.isCompact());
    try std.testing.expectEqual(c8, tsfg_rt_reuse_compact8(h, c8, COMPACT_8_TYPE_ID_FLAG | 10, 1, 1).?);
    try std.testing.expectEqual(@as(u64, 10), tsfg_rt_obj_type_id(c8));
    try std.testing.expect(eng.rt.gc.stats.live_bytes > 0);

    // Verify GcObject offsets 104..111 match inline region packed-array 8B header store.
    comptime {
        if (@offsetOf(gc.GcObject, "kind") != 104) @compileError("GcObject.kind != 104");
        if (@offsetOf(gc.GcObject, "generation") != 105) @compileError("GcObject.generation != 105");
        if (@offsetOf(gc.GcObject, "age") != 106) @compileError("GcObject.age != 106");
        if (@offsetOf(gc.GcObject, "color") != 107) @compileError("GcObject.color != 107");
        if (@offsetOf(gc.GcObject, "in_remembered_set") != 108) @compileError("GcObject.in_remembered_set != 108");
        if (@offsetOf(gc.GcObject, "alloc_mode") != 109) @compileError("GcObject.alloc_mode != 109");
        if (@offsetOf(gc.GcObject, "detached_mask") != 110) @compileError("GcObject.detached_mask != 110");
        if (@offsetOf(gc.GcObject, "in_heap_backed_list") != 111) @compileError("GcObject.in_heap_backed_list != 111");
    }

    const rpa = tsfg_rt_region_alloc_packed_array(h, 12).?;
    const rpa_obj = unwrapObj(rpa).?;
    try std.testing.expectEqual(gc.ObjectKind.array_backing, rpa_obj.kind);
    try std.testing.expectEqual(gc.Generation.old, rpa_obj.generation);
    try std.testing.expectEqual(gc.MarkColor.black, rpa_obj.color);
    try std.testing.expect(rpa_obj.in_remembered_set);
    try std.testing.expectEqual(gc.AllocMode.single_block, rpa_obj.alloc_mode);
    try std.testing.expectEqual(@as(usize, 10), rpa_obj.edges.len);
    try std.testing.expectEqual(@as(usize, 192), rpa_obj.block_bytes);
    // Attach a young object, grow past cap=10 to detach edges, relocate via minor GC, then rewind cleanly.
    const young_elem = tsfg_rt_alloc_obj(h, 12, 1, 0).?;
    const young_addr_before = @intFromPtr(young_elem);
    try std.testing.expectEqual(@as(u32, 1), tsfg_rt_array_push(h, rpa, TsfgVal.fromManaged(core_rt.TAG_REF, unwrapObj(young_elem).?)));
    var rpa_slot: ?*gc.GcObject = rpa_obj;
    _ = try eng.rt.gc.resizePayload(&rpa_slot, 0, 20, 0);
    try std.testing.expectEqual(@as(usize, 20), rpa_obj.edges.len);
    try std.testing.expect(rpa_obj.detached_mask != 0);
    try eng.rt.gc.collectMinor();
    try std.testing.expect(@intFromPtr(rpa_obj.edges[0].?) != young_addr_before);

    const ra = tsfg_rt_region_alloc_array(h, 0).?;
    const ra_obj = unwrapObj(ra).?;
    try std.testing.expectEqual(gc.ObjectKind.array_backing, ra_obj.kind);
    try std.testing.expectEqual(gc.Generation.old, ra_obj.generation);
    try std.testing.expectEqual(gc.MarkColor.black, ra_obj.color);
    try std.testing.expect(ra_obj.in_remembered_set);
    try std.testing.expectEqual(gc.AllocMode.single_block, ra_obj.alloc_mode);
    try std.testing.expectEqual(@as(usize, 20), ra_obj.scalars.len);
    try std.testing.expectEqual(@as(usize, 10), ra_obj.edges.len);
    try std.testing.expectEqual(@as(usize, 352), ra_obj.block_bytes);
    try std.testing.expectEqual(@as(u64, 0), ra_obj.aux_u64);

    // Growing `rpa` above already armed the odd `region.end_ptr` sentinel (`% 8 in {1,7}`);
    // rewinding `m0` clears it back to 8-byte-aligned before testing nested scopes + refreshLimit.
    try std.testing.expect((@intFromPtr(eng.rt.gc.region.end_ptr) & 7) != 0);
    tsfg_rt_region_rewind(h, m0, null);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(eng.rt.gc.region.end_ptr) & 7);

    // Nested-scope detach + mid-scope refreshLimit + max_heap_bytes boundary:
    // Verify `nowEnd != savedEnd` in every case so `rewindSlowFn` -> `freeDetachedInRange` runs.
    const m_s1 = tsfg_rt_region_enter(h);
    const saved_end_s1 = eng.rt.gc.region.end_ptr;
    const ra_s1 = tsfg_rt_region_alloc_array(h, 0).?;
    var i_det: i32 = 0;
    while (i_det < 25) : (i_det += 1) {
        _ = tsfg_rt_array_push(h, ra_s1, TsfgVal.fromI32(i_det));
    }
    try std.testing.expect(eng.rt.gc.region.end_ptr != saved_end_s1);
    try std.testing.expectEqual(@as(usize, 7), @intFromPtr(eng.rt.gc.region.end_ptr) & 7);
    // Mid-scope minor GC while S1 has detached item preserves `% 8 == 7` sentinel != saved_end_s1.
    try eng.rt.gc.collectMinor();
    try std.testing.expect(eng.rt.gc.region.end_ptr != saved_end_s1);
    try std.testing.expectEqual(@as(usize, 7), @intFromPtr(eng.rt.gc.region.end_ptr) & 7);

    // Case 2: nested S2 detaches another array, then mid-scope minor GC must NOT snap back to saved_end_s2.
    const m_s2 = tsfg_rt_region_enter(h);
    const saved_end_s2 = eng.rt.gc.region.end_ptr;
    const ra_s2 = tsfg_rt_region_alloc_array(h, 0).?;
    i_det = 0;
    while (i_det < 25) : (i_det += 1) {
        _ = tsfg_rt_array_push(h, ra_s2, TsfgVal.fromI32(i_det));
    }
    try std.testing.expect(eng.rt.gc.region.end_ptr != saved_end_s2);
    try eng.rt.gc.collectMinor();
    try std.testing.expect(eng.rt.gc.region.end_ptr != saved_end_s2);
    // Case 1: stress/live_bytes >= max_heap_bytes refreshLimit keeps odd sentinel (`% 8 == 1`).
    const saved_max = eng.rt.gc.max_heap_bytes;
    eng.rt.gc.max_heap_bytes = eng.rt.gc.stats.live_bytes;
    eng.rt.gc.region.refreshLimit(&eng.rt.gc);
    try std.testing.expectEqual(@as(usize, 1), @intFromPtr(eng.rt.gc.region.end_ptr) & 7);
    try std.testing.expect(eng.rt.gc.region.end_ptr != saved_end_s1);
    try std.testing.expect(eng.rt.gc.region.end_ptr != saved_end_s2);
    eng.rt.gc.max_heap_bytes = saved_max;
    tsfg_rt_region_rewind(h, m_s2, null);
    try std.testing.expect(eng.rt.gc.region.end_ptr != saved_end_s1);
    try std.testing.expectEqual(@as(usize, 7), @intFromPtr(eng.rt.gc.region.end_ptr) & 7);
    tsfg_rt_region_rewind(h, m_s1, null);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(eng.rt.gc.region.end_ptr) & 7);

    // Case 3: tight budget leaving exact 352B room (`saved_end_s3 = P1 + 352`), detach at `cur_addr == P1 + 352`,
    // then `refreshLimit` (both with `live_bytes >= max_heap_bytes` and restored budget) must stay
    // `% 8 == 1` (`P1 + 353 != saved_end_s3`).
    const m_s3 = tsfg_rt_region_enter(h);
    eng.rt.gc.max_heap_bytes = eng.rt.gc.stats.live_bytes + 352;
    eng.rt.gc.region.refreshLimit(&eng.rt.gc);
    const saved_end_s3 = eng.rt.gc.region.end_ptr;
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(saved_end_s3) & 7);
    const ra_s3 = tsfg_rt_region_alloc_array(h, 0).?;
    eng.rt.gc.region.markDetachedIfContains(unwrapObj(ra_s3).?);
    try std.testing.expect(eng.rt.gc.region.end_ptr != saved_end_s3);
    try std.testing.expectEqual(@as(usize, 1), @intFromPtr(eng.rt.gc.region.end_ptr) & 7);
    eng.rt.gc.region.refreshLimit(&eng.rt.gc);
    try std.testing.expect(eng.rt.gc.region.end_ptr != saved_end_s3);
    try std.testing.expectEqual(@as(usize, 1), @intFromPtr(eng.rt.gc.region.end_ptr) & 7);
    eng.rt.gc.max_heap_bytes = saved_max;
    eng.rt.gc.region.refreshLimit(&eng.rt.gc);
    try std.testing.expect(eng.rt.gc.region.end_ptr != saved_end_s3);
    try std.testing.expectEqual(@as(usize, 1), @intFromPtr(eng.rt.gc.region.end_ptr) & 7);
    tsfg_rt_region_rewind(h, m_s3, null);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(eng.rt.gc.region.end_ptr) & 7);

    // Case 4: `cand - 1` (`% 8 == 7`) keeps inline bump strictly below reserved 8B slot.
    const m_s4 = tsfg_rt_region_enter(h);
    const ra_s4 = tsfg_rt_region_alloc_array(h, 0).?;
    i_det = 0;
    while (i_det < 25) : (i_det += 1) {
        _ = tsfg_rt_array_push(h, ra_s4, TsfgVal.fromI32(i_det));
    }
    try std.testing.expectEqual(@as(usize, 7), @intFromPtr(eng.rt.gc.region.end_ptr) & 7);
    const m_s5 = tsfg_rt_region_enter(h);
    const saved_end_s5 = eng.rt.gc.region.end_ptr;
    const ra_s5 = tsfg_rt_region_alloc_array(h, 0).?;
    eng.rt.gc.region.markDetachedIfContains(unwrapObj(ra_s5).?);
    try std.testing.expect(eng.rt.gc.region.end_ptr != saved_end_s5);
    try std.testing.expectEqual(@as(u32, 0), unwrapObj(ra_s5).?.aux_u32);
    tsfg_rt_region_rewind(h, m_s5, null);
    tsfg_rt_region_rewind(h, m_s4, null);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(eng.rt.gc.region.end_ptr) & 7);

    const ra_after = tsfg_rt_region_alloc_array(h, 0).?;
    try std.testing.expectEqual(@as(u32, 0), unwrapObj(ra_after).?.aux_u32);

    // Oversized allocation exceeding max_heap_bytes triggers exact TRAP_OOM (12).
    try std.testing.expect(tsfg_rt_region_alloc_obj(h, 11, 8192, 0) == null);
    try std.testing.expectEqual(TRAP_OOM, tsfg_rt_get_trap(h));
    tsfg_rt_clear_trap_if_idle(h);

    tsfg_rt_region_rewind(h, m0, null);
    try eng.rt.gc.collectMinor();
    try std.testing.expectEqual(@as(usize, 0), eng.rt.gc.stats.live_bytes);
}

test {
    _ = @import("c-abi/tests.zig");
    _ = @import("tsfg-platform.zig");
    _ = @import("aot-loader.zig");
    _ = @import("web-host.zig");
    _ = @import("web-exports.zig");
    _ = @import("gen-gc.zig");
    _ = @import("core/numeric-ops.zig");
    _ = @import("abi.zig");
    _ = @import("protocols.zig");
}
