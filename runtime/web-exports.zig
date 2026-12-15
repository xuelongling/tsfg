// SPDX-License-Identifier: MIT
//! WebAssembly (`wasm32-web`) Runtime Exports (`tsfg_web_*`).
//!
//! Exposes the frozen Web runtime contract (`contracts/abi.schema.json` `webRuntimeEntrypoints`):
//!   - ABI & capability bootstrap: `tsfg_web_abi_version`, `tsfg_web_threading_mode`,
//!     `tsfg_web_init_host_capabilities` (write-once unforgeable latch).
//!   - Linear-memory allocator bridge: `tsfg_web_alloc`, `tsfg_web_free` (with `on_memory_grow` hook).
//!   - Two-tier Web hot-reload & `__indirect_function_table` slot management:
//!     `tsfg_web_patch_bytecode`, `tsfg_web_prepare_native_patch`, `tsfg_web_commit_native_patch`,
//!     `tsfg_web_reclaim_epoch`, `tsfg_web_table_alloc_slot`, `tsfg_web_table_free_slot`,
//!     `tsfg_web_trap_stub`.
//!   - Deterministic SIMD128 ECS parallel wave & worker TLS initialization:
//!     `tsfg_web_worker_init`, `tsfg_web_worker_invoke`, `tsfg_web_ecs_run_wave`.
//!   - `LinearShadowStack` GC interface:
//!     `tsfg_web_gc_shadow_push`, `tsfg_web_gc_shadow_pop`, `tsfg_web_gc_collect`.
const std = @import("std");
const platform = @import("tsfg-platform.zig");
const web_host = @import("web-host.zig");
const bytecode = @import("tsfg-bytecode.zig");
const vm = @import("tsfg-vm.zig");
const gc = @import("gen-gc.zig");
const hot_reload = @import("hot-reload.zig");
const pool_mod = @import("ecs/work-stealing-pool.zig");
const values = @import("core/values.zig");
const numeric_ops = @import("core/numeric-ops.zig");
const c_eng = @import("c-abi/engine.zig");

const TsfgEngine = c_eng.TsfgEngine;
const TsfgModule = c_eng.TsfgModule;
const unwrapEngine = c_eng.unwrapEngine;
const WebTableSlotAllocator = hot_reload.WebTableSlotAllocator;

comptime {
    // Ensure compiling `runtime/web-exports.zig` directly as a build-obj root exports all
    // core C-ABI engine/module symbols (`tsfg_engine_*`, `tsfg_module_*`, `tsfg_runtime_abi_version`)
    // and deterministic software math symbols (`tsfg_rt_det_fmod_*`).
    const rt_mod = @import("tsfg-runtime.zig");
    _ = rt_mod.tsfg_engine_load_static_hot_module_ex;
    _ = numeric_ops.tsfg_rt_det_fmod_f64;
    _ = numeric_ops.tsfg_rt_det_fmod_f32;
}

pub const WEB_ABI_VERSION: u32 = web_host.WEB_ABI_VERSION;
pub const CAPABILITY_DENIED: i32 = web_host.CAPABILITY_DENIED;
pub const CAPABILITY_ALREADY_LOCKED: i32 = web_host.CAPABILITY_ALREADY_LOCKED;

const SharedTlsInit = if (platform.IS_SHARED_WASM) struct {
    extern fn __wasm_init_tls(tls_base: [*]u8) callconv(.c) void;
} else struct {};

fn parseWebAlign(raw_align: u32) ?std.mem.Alignment {
    if (raw_align > web_host.SharedWasmSlabAllocator.page_size) return null;
    const eff: usize = if (raw_align == 0) 1 else @as(usize, raw_align);
    const pow2 = std.math.ceilPowerOfTwo(usize, eff) catch return null;
    if (pow2 > web_host.SharedWasmSlabAllocator.page_size) return null;
    return std.mem.Alignment.fromByteUnits(pow2);
}

// ============================================================================
// 1. ABI Version, Threading Mode & Unforgeable Write-Once Capability Latch
// ============================================================================
pub export fn tsfg_web_abi_version() callconv(.c) u32 {
    return WEB_ABI_VERSION;
}

pub export fn tsfg_web_threading_mode() callconv(.c) u32 {
    return web_host.THREADING_MODE;
}

pub export fn tsfg_web_init_host_capabilities(dynamic_native_code: u32) callconv(.c) i32 {
    return web_host.initHostCapabilities(dynamic_native_code);
}

// ============================================================================
// 2. Linear-Memory Allocator Exports (with `tsfg_host.on_memory_grow` Hook)
// ============================================================================
pub export fn tsfg_web_alloc(size: u32, align_bytes: u32) callconv(.c) u32 {
    if (size == 0) return 0;
    if (comptime !platform.IS_WASM) return 0;
    const al = parseWebAlign(align_bytes) orelse return 0;
    const raw = web_host.wasmHostAllocator().rawAlloc(@intCast(size), al, 0) orelse return 0;
    return @intCast(@intFromPtr(raw));
}

pub export fn tsfg_web_free(ptr: u32, size: u32, align_bytes: u32) callconv(.c) void {
    if (ptr == 0 or size == 0) return;
    if (comptime !platform.IS_WASM) return;
    const al = parseWebAlign(align_bytes) orelse return;
    const p: [*]u8 = @ptrFromInt(@as(usize, ptr));
    web_host.wasmHostAllocator().rawFree(p[0..@intCast(size)], al, 0);
}

// ============================================================================
// 3. `__indirect_function_table` Unified Slot Allocator & Retired-Slot Trap Stub
// ============================================================================
pub export fn tsfg_web_trap_stub() callconv(.c) void {
    web_host.onTrap(c_eng.TRAP_INVALID_HANDLE, "retired-table-slot");
    @trap();
}

pub export fn tsfg_web_table_alloc_slot() callconv(.c) u32 {
    if (!web_host.canUseDynamicNativeCode()) {
        return WebTableSlotAllocator.INVALID_SLOT;
    }
    return hot_reload.globalWebTableSlots().allocSlot();
}

pub export fn tsfg_web_table_free_slot(slot: u32) callconv(.c) i32 {
    if (!web_host.canUseDynamicNativeCode()) {
        return CAPABILITY_DENIED;
    }
    if (slot == 0 or slot == WebTableSlotAllocator.INVALID_SLOT) return -2;
    const ok = hot_reload.globalWebTableSlots().freeSlot(web_host.wasmHostAllocator(), slot);
    return if (ok) 0 else -4;
}

// ============================================================================
// 4. Two-Tier Web Hot-Reload: Bytecode Patch, Native Patch Gate & Epoch Reclaim
// ============================================================================
fn findLoadedModuleById(eng: *TsfgEngine, mod_id: u32) ?*TsfgModule {
    for (eng.loaded_modules.items) |mh| {
        if (comptime platform.IS_WASM) {
            if (@as(u32, @intCast(@intFromPtr(mh))) == mod_id) return mh;
        }
        if (mh.stable_mod_id != 0 and mh.stable_mod_id == mod_id) return mh;
        if (mh.cross_tier_mod_id == mod_id) return mh;
    }
    return null;
}

const PatchBytecodeError = error{
    WrongModuleKind,
    OutOfMemory,
    VerifyFailed,
    RuntimeStopped,
};

fn patchBytecodeImpl(eng: *TsfgEngine, mod_id: u32, bc_slice: []const u8) PatchBytecodeError!void {
    // Strictly verify `.tbc` header, opcodes, bounds, and types BEFORE acquiring publish_lock or mutating live state.
    const new_mod = eng.allocator.create(bytecode.VerifiedModule) catch return error.OutOfMemory;
    var owns_new_mod_ptr = true;
    errdefer if (owns_new_mod_ptr) eng.allocator.destroy(new_mod);

    new_mod.* = bytecode.verifyAndPredecode(eng.allocator, bc_slice, null) catch return error.VerifyFailed;
    var owns_new_mod_val = true;
    errdefer if (owns_new_mod_val) new_mod.deinit();

    eng.hot.publish_lock.lock();
    defer eng.hot.publish_lock.unlock();
    if (eng.hot.stopped) return error.RuntimeStopped;

    // Case 1: `mod_id` matches a live loaded `TsfgModule` handle -> atomically swap its VerifiedModule + VmInstance
    // under `publish_lock`, keeping `mh.stable_mod_id` stable across repeated patches and retiring the old
    // module/instance into this engine's per-engine `retired_bc_modules` queue.
    if (findLoadedModuleById(eng, mod_id)) |mh| {
        if (mh.kind != .vm_bytecode) return error.WrongModuleKind;
        const new_inst = vm.VmInstance.create(eng.rt, new_mod, &eng.rt.capabilities, .{}) catch return error.OutOfMemory;
        errdefer new_inst.destroy();
        eng.attachVmHooks(new_inst);

        eng.retired_bc_modules.ensureUnusedCapacity(eng.allocator, 1) catch return error.OutOfMemory;
        const new_reg = eng.cross_tier.registerVmModule(new_mod, new_inst, null, "") catch return error.OutOfMemory;

        // No fallible operations remain — commit atomically.
        owns_new_mod_val = false;
        owns_new_mod_ptr = false;

        const old_ct_id = mh.cross_tier_mod_id;
        const old_mod = mh.mod;
        const old_inst = mh.inst;

        if (mh.stable_mod_id == 0) {
            mh.stable_mod_id = if (old_ct_id != 0) old_ct_id else mod_id;
        }
        mh.mod = new_mod;
        mh.inst = new_inst;
        mh.cross_tier_mod_id = new_reg.module_id;
        mh.global_block_idx = new_reg.global_block.block_idx;
        mh.init_done = false;

        if (old_ct_id != 0) {
            eng.cross_tier.unregisterModule(old_ct_id);
        }
        if (old_mod != null and old_inst != null) {
            eng.retired_bc_modules.appendAssumeCapacity(.{
                .inst = old_inst.?,
                .mod = old_mod.?,
            });
        } else {
            if (old_inst) |oi| oi.destroy();
            if (old_mod) |om| {
                om.deinit();
                eng.allocator.destroy(om);
            }
        }
        _ = eng.hot.global_epoch.fetchAdd(1, .acq_rel);
        eng.hot.total_patches += 1;
        return;
    }

    // Case 2: Numeric `mod_id` / `fn_id` cell-based hot-reload (updates `HotReloadRuntime.cells` to `.bytecode`,
    // deferring any prior descriptor & `web_table_slot` release to quiescent `reclaimRetired()`).
    const owned_mod = eng.allocator.create(hot_reload.OwnedBcModule) catch return error.OutOfMemory;
    owned_mod.* = .{ .mod = new_mod.* };
    owns_new_mod_val = false;
    eng.allocator.destroy(new_mod);
    owns_new_mod_ptr = false;
    errdefer owned_mod.release(eng.allocator);

    const new_desc = eng.allocator.create(hot_reload.SlotDescriptor) catch return error.OutOfMemory;
    errdefer eng.allocator.destroy(new_desc);

    if (eng.hot.cells.get(mod_id)) |cell| {
        eng.hot.retired.ensureUnusedCapacity(eng.allocator, 1) catch return error.OutOfMemory;
        const old_desc = cell.current.load(.acquire);
        const ep = eng.hot.global_epoch.fetchAdd(1, .acq_rel) + 1;
        new_desc.* = .{
            .function_id = mod_id,
            .code_version = old_desc.code_version + 1,
            .tier = .bytecode,
            .is_base = false,
            .kind = old_desc.kind,
            .is_exported = old_desc.is_exported,
            .signature_hash = old_desc.signature_hash,
            .effect_hash = old_desc.effect_hash,
            .capture_layout_hash = old_desc.capture_layout_hash,
            .static_schema_hash = eng.hot.static_state.schema_hash,
            .bc_module = &owned_mod.mod,
            .bc_module_owned = owned_mod,
            .bc_fn_idx = 0,
            .web_table_slot = 0,
        };
        old_desc.retired_epoch = ep;
        old_desc.retired = true;
        eng.hot.retired.appendAssumeCapacity(old_desc);
        cell.current.store(new_desc, .release);
        hot_reload.cross_tier.mirrorToAttachedVmLocked(&eng.hot, mod_id, new_desc);
    } else {
        const cell = eng.allocator.create(hot_reload.FunctionCell) catch return error.OutOfMemory;
        errdefer eng.allocator.destroy(cell);
        eng.hot.cells.ensureUnusedCapacity(eng.allocator, 1) catch return error.OutOfMemory;

        _ = eng.hot.global_epoch.fetchAdd(1, .acq_rel);
        new_desc.* = .{
            .function_id = mod_id,
            .code_version = 1,
            .tier = .bytecode,
            .is_base = false,
            .signature_hash = hot_reload.ZERO_DIGEST,
            .effect_hash = hot_reload.ZERO_DIGEST,
            .capture_layout_hash = hot_reload.ZERO_DIGEST,
            .static_schema_hash = eng.hot.static_state.schema_hash,
            .bc_module = &owned_mod.mod,
            .bc_module_owned = owned_mod,
            .bc_fn_idx = 0,
            .web_table_slot = 0,
        };
        cell.* = .{
            .function_id = mod_id,
            .current = std.atomic.Value(*hot_reload.SlotDescriptor).init(new_desc),
        };
        eng.hot.cells.putAssumeCapacity(mod_id, cell);
        hot_reload.cross_tier.mirrorToAttachedVmLocked(&eng.hot, mod_id, new_desc);
    }
    eng.hot.total_patches += 1;
}

/// Tier-1 `native -> bytecode` (and `bytecode -> bytecode`) hot-reload.
/// Pure data bytes verified in-process; succeeds even when `dynamic_native_code == 0` (minigame).
pub export fn tsfg_web_patch_bytecode(
    eng_handle: ?*anyopaque,
    mod_id: u32,
    bc_ptr: ?[*]const u8,
    bc_len: u32,
) callconv(.c) i32 {
    const eng = unwrapEngine(eng_handle) orelse return -1;
    const ptr = bc_ptr orelse return -2;
    if (bc_len == 0) return -2;
    const bc_slice = ptr[0..@intCast(bc_len)];

    patchBytecodeImpl(eng, mod_id, bc_slice) catch |err| return switch (err) {
        error.WrongModuleKind => -3,
        error.OutOfMemory => -4,
        error.VerifyFailed => -5,
        error.RuntimeStopped => -6,
    };
    return 0;
}

/// Validates host `dynamic_native_code` capability AND `.wasm` magic header before JS instantiates
/// a `dylink.0` side module. Fails closed with `CAPABILITY_DENIED` (`-100`) when capability is 0.
pub export fn tsfg_web_prepare_native_patch(
    eng_handle: ?*anyopaque,
    patch_ptr: ?[*]const u8,
    patch_len: u32,
) callconv(.c) i32 {
    if (!web_host.canUseDynamicNativeCode()) {
        web_host.onTrap(c_eng.TRAP_INVALID_HANDLE, "CapabilityDenied");
        return CAPABILITY_DENIED;
    }
    _ = unwrapEngine(eng_handle) orelse return -1;
    const ptr = patch_ptr orelse return -2;
    if (patch_len < 8) return -5;
    // Verify standard WebAssembly binary magic & version (`\0asm\x01\x00\x00\x00`).
    if (ptr[0] != 0x00 or ptr[1] != 0x61 or ptr[2] != 0x73 or ptr[3] != 0x6d or
        ptr[4] != 0x01 or ptr[5] != 0x00 or ptr[6] != 0x00 or ptr[7] != 0x00)
    {
        return -5;
    }
    return 0;
}

/// Atomically commits a new `dylink.0` side-module `__indirect_function_table` slot (`u32`)
/// into `FunctionCell[fn_id]`, wiring `hot_native_entry` on wasm32, mirroring to attached VM,
/// and deferring prior slot release to quiescent epoch reclamation (`reclaimRetired`).
/// Fails closed with `CAPABILITY_DENIED` (`-100`) when `dynamic_native_code == 0`.
pub export fn tsfg_web_commit_native_patch(
    eng_handle: ?*anyopaque,
    fn_id: u32,
    table_slot: u32,
) callconv(.c) i32 {
    if (!web_host.canUseDynamicNativeCode()) {
        web_host.onTrap(c_eng.TRAP_INVALID_HANDLE, "CapabilityDenied");
        return CAPABILITY_DENIED;
    }
    const eng = unwrapEngine(eng_handle) orelse return -1;
    if (table_slot == 0 or table_slot == WebTableSlotAllocator.INVALID_SLOT) return -2;

    eng.hot.publish_lock.lock();
    defer eng.hot.publish_lock.unlock();
    if (eng.hot.stopped) return -6;

    const native_entry: ?hot_reload.TsfgHotNativeFn = if (comptime platform.IS_WASM)
        @ptrFromInt(@as(usize, table_slot))
    else
        null;

    const new_desc = eng.allocator.create(hot_reload.SlotDescriptor) catch return -4;

    if (eng.hot.cells.get(fn_id)) |cell| {
        // Reserve capacity BEFORE mutating old_desc or advancing global_epoch.
        eng.hot.retired.ensureUnusedCapacity(eng.allocator, 1) catch {
            eng.allocator.destroy(new_desc);
            return -4;
        };
        const old_desc = cell.current.load(.acquire);
        const ep = eng.hot.global_epoch.fetchAdd(1, .acq_rel) + 1;
        new_desc.* = .{
            .function_id = fn_id,
            .code_version = old_desc.code_version + 1,
            .tier = .native,
            .is_base = false,
            .kind = old_desc.kind,
            .is_exported = old_desc.is_exported,
            .native_abi = .unified_val,
            .signature_hash = old_desc.signature_hash,
            .effect_hash = old_desc.effect_hash,
            .capture_layout_hash = old_desc.capture_layout_hash,
            .static_schema_hash = eng.hot.static_state.schema_hash,
            .hot_native_entry = native_entry,
            .web_table_slot = table_slot,
        };
        if (old_desc.web_table_slot == table_slot) {
            // Same slot transferred to live `new_desc`: clear on `old_desc` so it is never freed while live.
            old_desc.web_table_slot = 0;
        }
        old_desc.retired_epoch = ep;
        old_desc.retired = true;
        eng.hot.retired.appendAssumeCapacity(old_desc);
        cell.current.store(new_desc, .release);
        hot_reload.cross_tier.mirrorToAttachedVmLocked(&eng.hot, fn_id, new_desc);
    } else {
        const cell = eng.allocator.create(hot_reload.FunctionCell) catch {
            eng.allocator.destroy(new_desc);
            return -4;
        };
        eng.hot.cells.ensureUnusedCapacity(eng.allocator, 1) catch {
            eng.allocator.destroy(cell);
            eng.allocator.destroy(new_desc);
            return -4;
        };
        _ = eng.hot.global_epoch.fetchAdd(1, .acq_rel);
        new_desc.* = .{
            .function_id = fn_id,
            .code_version = 1,
            .tier = .native,
            .is_base = false,
            .native_abi = .unified_val,
            .signature_hash = hot_reload.ZERO_DIGEST,
            .effect_hash = hot_reload.ZERO_DIGEST,
            .capture_layout_hash = hot_reload.ZERO_DIGEST,
            .static_schema_hash = eng.hot.static_state.schema_hash,
            .hot_native_entry = native_entry,
            .web_table_slot = table_slot,
        };
        cell.* = .{
            .function_id = fn_id,
            .current = std.atomic.Value(*hot_reload.SlotDescriptor).init(new_desc),
        };
        eng.hot.cells.putAssumeCapacity(fn_id, cell);
        hot_reload.cross_tier.mirrorToAttachedVmLocked(&eng.hot, fn_id, new_desc);
    }
    eng.hot.total_patches += 1;
    return 0;
}

/// Reclaims quiescent hot-reload epochs for `eng_handle`: frees unpinned retired `SlotDescriptor`s
/// (returning their `web_table_slot`s to the unified free-list ONLY when `active_frames == 0`),
/// and destroys this engine's retired VM modules once `inst.depth == 0`.
pub export fn tsfg_web_reclaim_epoch(eng_handle: ?*anyopaque) callconv(.c) u32 {
    const eng = unwrapEngine(eng_handle) orelse return 0;
    const rec = eng.hot.reclaimRetired();
    var total: u32 = @intCast(rec.reclaimed_descriptors);

    const pool_slots = hot_reload.globalWebTableSlots().reclaimRetiredSlots(web_host.wasmHostAllocator());
    total +|= pool_slots;

    // Drain this engine's retired VM bytecode pairs ONLY when no active frames remain (`inst.depth == 0`).
    var to_destroy: std.ArrayListUnmanaged(c_eng.RetiredBytecodePair) = .empty;
    defer to_destroy.deinit(eng.allocator);
    {
        eng.hot.publish_lock.lock();
        defer eng.hot.publish_lock.unlock();
        var i: usize = 0;
        while (i < eng.retired_bc_modules.items.len) {
            const pair = eng.retired_bc_modules.items[i];
            if (pair.inst.depth == 0) {
                to_destroy.append(eng.allocator, pair) catch {
                    // Fallback: destroy in-place on OOM of temporary list
                    _ = eng.retired_bc_modules.swapRemove(i);
                    pair.inst.destroy();
                    pair.mod.deinit();
                    eng.allocator.destroy(pair.mod);
                    total +|= 1;
                    continue;
                };
                _ = eng.retired_bc_modules.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }
    for (to_destroy.items) |pair| {
        pair.inst.destroy();
        pair.mod.deinit();
        eng.allocator.destroy(pair.mod);
        total +|= 1;
    }

    return total;
}

// ============================================================================
// 5. Worker TLS Bootstrap, Dispatch Invocation & Deterministic SIMD128 ECS Wave
// ============================================================================
pub const WebWorkerTaskFn = *const fn (task_idx: u32, ctx_ptr: u32, worker_slot: u32) callconv(.c) i32;

/// Initializes per-worker WebAssembly Thread-Local Storage (`__wasm_init_tls`) on shared
/// (`+atomics`) builds. Safe no-op on single-threaded or non-Wasm builds or when `tls_base == 0`.
pub export fn tsfg_web_worker_init(tls_base: u32) callconv(.c) void {
    if (comptime platform.IS_SHARED_WASM) {
        if (tls_base != 0) {
            SharedTlsInit.__wasm_init_tls(@ptrFromInt(@as(usize, tls_base)));
        }
    }
}

/// Direct Wasm-side trampoline invoked by `job-worker.mjs` (`exports.tsfg_web_worker_invoke`)
/// to dispatch a parallel wave task by `__indirect_function_table` index without JS call_indirect glue.
pub export fn tsfg_web_worker_invoke(
    cb_table_idx: u32,
    task_idx: u32,
    ctx_ptr: u32,
    worker_slot: u32,
) callconv(.c) i32 {
    if (comptime !platform.IS_WASM) return -1;
    if (cb_table_idx == 0) return -1;
    const fn_ptr: WebWorkerTaskFn = @ptrFromInt(@as(usize, cb_table_idx));
    return fn_ptr(task_idx, ctx_ptr, worker_slot);
}

const WEB_ECS_CHUNK_CAP: usize = 64;

const WebEcsChunk = struct {
    row_count: u32 = 0,
    pos_x: [WEB_ECS_CHUNK_CAP]f32 align(16) = [_]f32{0.0} ** WEB_ECS_CHUNK_CAP,
    pos_y: [WEB_ECS_CHUNK_CAP]f32 align(16) = [_]f32{0.0} ** WEB_ECS_CHUNK_CAP,
    vel_x: [WEB_ECS_CHUNK_CAP]f32 align(16) = [_]f32{0.0} ** WEB_ECS_CHUNK_CAP,
    vel_y: [WEB_ECS_CHUNK_CAP]f32 align(16) = [_]f32{0.0} ** WEB_ECS_CHUNK_CAP,
};

const WebEcsWaveCtx = struct {
    chunks: [*]WebEcsChunk,
    chunk_count: u32,
    dt: f32,
    damp: f32,
    chunk_sums_x: [*]f32,
    chunk_sums_y: [*]f32,
};

inline fn canonF32(v: f32) f32 {
    @setFloatMode(.strict);
    return if (std.math.isNan(v)) @bitCast(values.CANON_NAN_F32_BITS) else v;
}

inline fn canonVec4F32(v: @Vector(4, f32)) @Vector(4, f32) {
    @setFloatMode(.strict);
    const is_nan = v != v;
    if (@reduce(.Or, is_nan)) {
        @branchHint(.cold);
        const qnan: @Vector(4, f32) = @splat(@as(f32, @bitCast(values.CANON_NAN_F32_BITS)));
        return @select(f32, is_nan, qnan, v);
    }
    return v;
}

fn runWebEcsChunkSimd(ctx: *WebEcsWaveCtx, chunk_idx: u32) i32 {
    @setFloatMode(.strict);
    if (chunk_idx >= ctx.chunk_count) return -2;
    const chunk = &ctx.chunks[chunk_idx];
    const n: usize = @intCast(chunk.row_count);

    const Vec4 = @Vector(4, f32);
    const dt_v: Vec4 = @splat(ctx.dt);
    const damp_v: Vec4 = @splat(ctx.damp);
    var acc_x: Vec4 = @splat(0.0);
    var acc_y: Vec4 = @splat(0.0);

    var i: usize = 0;
    while (i + 4 <= n) : (i += 4) {
        const px: Vec4 = chunk.pos_x[i..][0..4].*;
        const py: Vec4 = chunk.pos_y[i..][0..4].*;
        const vx: Vec4 = chunk.vel_x[i..][0..4].*;
        const vy: Vec4 = chunk.vel_y[i..][0..4].*;

        // Strict zero-FMA two-step IEEE-754 multiply rounding THEN add rounding.
        const dx: Vec4 = vx * dt_v;
        const dy: Vec4 = vy * dt_v;
        const npx: Vec4 = canonVec4F32(px + dx);
        const npy: Vec4 = canonVec4F32(py + dy);
        const nvx: Vec4 = canonVec4F32(vx * damp_v);
        const nvy: Vec4 = canonVec4F32(vy * damp_v);

        chunk.pos_x[i..][0..4].* = npx;
        chunk.pos_y[i..][0..4].* = npy;
        chunk.vel_x[i..][0..4].* = nvx;
        chunk.vel_y[i..][0..4].* = nvy;

        acc_x = canonVec4F32(acc_x + npx);
        acc_y = canonVec4F32(acc_y + npy);
    }

    // Fixed pairwise 4-lane tree reduction: (lane0 + lane1) + (lane2 + lane3)
    const sx01 = canonF32(acc_x[0] + acc_x[1]);
    const sx23 = canonF32(acc_x[2] + acc_x[3]);
    var sum_x = canonF32(sx01 + sx23);
    const sy01 = canonF32(acc_y[0] + acc_y[1]);
    const sy23 = canonF32(acc_y[2] + acc_y[3]);
    var sum_y = canonF32(sy01 + sy23);

    while (i < n) : (i += 1) {
        const dx = chunk.vel_x[i] * ctx.dt;
        const dy = chunk.vel_y[i] * ctx.dt;
        const npx = canonF32(chunk.pos_x[i] + dx);
        const npy = canonF32(chunk.pos_y[i] + dy);
        const nvx = canonF32(chunk.vel_x[i] * ctx.damp);
        const nvy = canonF32(chunk.vel_y[i] * ctx.damp);
        chunk.pos_x[i] = npx;
        chunk.pos_y[i] = npy;
        chunk.vel_x[i] = nvx;
        chunk.vel_y[i] = nvy;
        sum_x = canonF32(sum_x + npx);
        sum_y = canonF32(sum_y + npy);
    }

    ctx.chunk_sums_x[chunk_idx] = sum_x;
    ctx.chunk_sums_y[chunk_idx] = sum_y;
    return 0;
}

fn webEcsWaveTaskCb(task_idx: u32, ctx_ptr: u32, _: u32) callconv(.c) i32 {
    if (ctx_ptr == 0) return -1;
    const ctx: *WebEcsWaveCtx = @ptrFromInt(@as(usize, ctx_ptr));
    return runWebEcsChunkSimd(ctx, task_idx);
}

/// Runs a deterministic 16B-aligned SoA SIMD128 ECS wave for `entity_count` entities across
/// `iterations` steps, executing via `tsfg_host.worker_dispatch_and_wait` in `shared` mode
/// and ascending deterministic chunk order in `single` mode, then reducing per-chunk sums
/// through a fixed binary reduction tree and writing the exact 32-byte SHA-256 digest to `out_hash_ptr`.
pub export fn tsfg_web_ecs_run_wave(
    eng_handle: ?*anyopaque,
    entity_count: u32,
    iterations: u32,
    out_hash_ptr: ?[*]u8,
) callconv(.c) i32 {
    const eng = unwrapEngine(eng_handle) orelse return -1;
    const out_ptr = out_hash_ptr orelse return -2;

    const alloc = eng.allocator;
    const chunk_count: u32 = if (entity_count == 0)
        0
    else
        1 + (entity_count - 1) / @as(u32, @intCast(WEB_ECS_CHUNK_CAP));

    const chunks: []WebEcsChunk = if (chunk_count > 0)
        (alloc.alloc(WebEcsChunk, @intCast(chunk_count)) catch return -4)
    else
        &.{};
    defer if (chunk_count > 0) alloc.free(chunks);

    const sums_x: []f32 = if (chunk_count > 0)
        (alloc.alloc(f32, @intCast(chunk_count)) catch return -4)
    else
        &.{};
    defer if (chunk_count > 0) alloc.free(sums_x);

    const sums_y: []f32 = if (chunk_count > 0)
        (alloc.alloc(f32, @intCast(chunk_count)) catch return -4)
    else
        &.{};
    defer if (chunk_count > 0) alloc.free(sums_y);

    // Deterministic initial entity state in 16B-aligned SoA chunks
    var global_idx: u32 = 0;
    for (chunks) |*ch| {
        const remaining = entity_count - global_idx;
        const rows: u32 = @min(remaining, @as(u32, @intCast(WEB_ECS_CHUNK_CAP)));
        ch.* = .{ .row_count = rows };
        for (0..@as(usize, @intCast(rows))) |r| {
            const g: u32 = global_idx + @as(u32, @intCast(r));
            const px_i: i32 = @intCast((g *% 17 +% 3) % 1024);
            const py_i: i32 = @intCast((g *% 31 +% 7) % 1024);
            const vx_i: i32 = @as(i32, @intCast((g *% 13 +% 5) % 64)) - 32;
            const vy_i: i32 = @as(i32, @intCast((g *% 29 +% 11) % 64)) - 32;
            ch.pos_x[r] = @as(f32, @floatFromInt(px_i)) * 0.25;
            ch.pos_y[r] = @as(f32, @floatFromInt(py_i)) * 0.25;
            ch.vel_x[r] = @as(f32, @floatFromInt(vx_i)) * 0.125;
            ch.vel_y[r] = @as(f32, @floatFromInt(vy_i)) * 0.125;
        }
        global_idx += rows;
    }

    var wave_ctx = WebEcsWaveCtx{
        .chunks = chunks.ptr,
        .chunk_count = chunk_count,
        .dt = 0.016,
        .damp = 0.99609375, // exact dyadic rational (255/256)
        .chunk_sums_x = sums_x.ptr,
        .chunk_sums_y = sums_y.ptr,
    };

    if (chunk_count > 0) {
        @memset(sums_x, 0.0);
        @memset(sums_y, 0.0);
        for (0..@as(usize, @intCast(iterations))) |_| {
            if (comptime web_host.IS_SHARED_WASM) {
                const cb_idx: u32 = @intCast(@intFromPtr(&webEcsWaveTaskCb));
                const ctx_addr: u32 = @intCast(@intFromPtr(&wave_ctx));
                const rc = web_host.workerDispatchAndWait(chunk_count, cb_idx, ctx_addr);
                if (rc != 0) return rc;
            } else {
                for (0..@as(usize, @intCast(chunk_count))) |ci| {
                    const rc = runWebEcsChunkSimd(&wave_ctx, @intCast(ci));
                    if (rc != 0) return rc;
                }
            }
        }
    }

    // Fixed binary reduction tree over ascending chunk indices (100% order-invariant)
    const total_x = pool_mod.reduceBinaryTreeF32(sums_x);
    const total_y = pool_mod.reduceBinaryTreeF32(sums_y);

    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("tsfg.web.ecs.wave.v1\x00");
    var buf4: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf4, entity_count, .little);
    h.update(&buf4);
    std.mem.writeInt(u32, &buf4, iterations, .little);
    h.update(&buf4);
    std.mem.writeInt(u32, &buf4, @bitCast(total_x), .little);
    h.update(&buf4);
    std.mem.writeInt(u32, &buf4, @bitCast(total_y), .little);
    h.update(&buf4);
    for (chunks) |*ch| {
        const rows: usize = @intCast(ch.row_count);
        for (0..rows) |r| {
            std.mem.writeInt(u32, &buf4, @bitCast(ch.pos_x[r]), .little);
            h.update(&buf4);
            std.mem.writeInt(u32, &buf4, @bitCast(ch.pos_y[r]), .little);
            h.update(&buf4);
        }
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    @memcpy(out_ptr[0..32], &digest);
    return 0;
}

// ============================================================================
// 6. LinearShadowStack GC Exports
// ============================================================================
pub export fn tsfg_web_gc_shadow_push(frame_ptr: u32) callconv(.c) void {
    gc.pushGlobalLinearShadowFrame(frame_ptr);
}

pub export fn tsfg_web_gc_shadow_pop() callconv(.c) void {
    gc.popGlobalLinearShadowFrame();
}

/// Runs a full generational GC cycle (minor relocation across `LinearShadowStack` + VM roots,
/// followed by major mark/sweep of unreachable old-gen objects) and returns swept object count.
pub export fn tsfg_web_gc_collect(eng_handle: ?*anyopaque) callconv(.c) u32 {
    const eng = unwrapEngine(eng_handle) orelse return 0;
    const before = eng.rt.gc.stats.objects_swept;
    eng.rt.gc.collectMajorFull() catch {};
    return @intCast(eng.rt.gc.stats.objects_swept - before);
}

// ============================================================================
// Unit Tests (Host & Cross-Platform Determinism Verification)
// ============================================================================
test "web-exports capability gate denies native patch when latched 0 and allows when latched 1" {
    web_host.resetHostCapabilitiesForTest();
    defer web_host.resetHostCapabilitiesForTest();
    while (hot_reload.globalWebTableSlots().allocSlot() != WebTableSlotAllocator.INVALID_SLOT) {}

    const eng = TsfgEngine.create(std.testing.allocator, 4 * 1024 * 1024, 65536, 1, c_eng.DEFAULT_INITIAL_SCHEMA) catch unreachable;
    defer eng.destroy();

    // Uninitialized -> fail closed (-100)
    const minimal_wasm = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 };
    try std.testing.expectEqual(CAPABILITY_DENIED, tsfg_web_prepare_native_patch(eng, &minimal_wasm, minimal_wasm.len));
    try std.testing.expectEqual(CAPABILITY_DENIED, tsfg_web_commit_native_patch(eng, 1, 42));
    try std.testing.expectEqual(WebTableSlotAllocator.INVALID_SLOT, tsfg_web_table_alloc_slot());

    // Latch to 0 (minigame) -> deny native patch, second latch call fails closed
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_init_host_capabilities(0));
    try std.testing.expectEqual(CAPABILITY_ALREADY_LOCKED, tsfg_web_init_host_capabilities(1));
    try std.testing.expectEqual(CAPABILITY_DENIED, tsfg_web_prepare_native_patch(eng, &minimal_wasm, minimal_wasm.len));
    try std.testing.expectEqual(CAPABILITY_DENIED, tsfg_web_commit_native_patch(eng, 1, 42));

    // Reset in test, latch to 1 (browser) -> allow prepare, commit, deferred slot release & epoch reclaim
    web_host.resetHostCapabilitiesForTest();
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_init_host_capabilities(1));
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_prepare_native_patch(eng, &minimal_wasm, minimal_wasm.len));
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_commit_native_patch(eng, 7, 100));

    // Pin slot 100 with an active lease BEFORE patching to slot 101 -> reclaim MUST NOT free slot 100!
    var lease = try eng.hot.acquireLease(7);
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_commit_native_patch(eng, 7, 101));
    try std.testing.expectEqual(@as(u32, 0), tsfg_web_reclaim_epoch(eng));
    try std.testing.expectEqual(WebTableSlotAllocator.INVALID_SLOT, tsfg_web_table_alloc_slot());

    // Release lease -> reclaim now frees slot 100 into the unified free-list!
    lease.release();
    const reclaimed = tsfg_web_reclaim_epoch(eng);
    try std.testing.expect(reclaimed >= 1);
    try std.testing.expectEqual(@as(u32, 100), tsfg_web_table_alloc_slot());

    // Re-committing same active slot 101 must NOT free slot 101 while live!
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_commit_native_patch(eng, 7, 101));
    _ = tsfg_web_reclaim_epoch(eng);
    try std.testing.expectEqual(WebTableSlotAllocator.INVALID_SLOT, tsfg_web_table_alloc_slot());
    while (tsfg_web_table_alloc_slot() != WebTableSlotAllocator.INVALID_SLOT) {}
}

test "web-exports parseWebAlign supports power-of-two alignments up to 64KiB and rejects >64KiB" {
    try std.testing.expectEqual(@as(usize, 1), parseWebAlign(0).?.toByteUnits());
    try std.testing.expectEqual(@as(usize, 16), parseWebAlign(16).?.toByteUnits());
    try std.testing.expectEqual(@as(usize, 8192), parseWebAlign(8192).?.toByteUnits());
    try std.testing.expectEqual(@as(usize, 65536), parseWebAlign(65536).?.toByteUnits());
    try std.testing.expectEqual(@as(?std.mem.Alignment, null), parseWebAlign(65537));
    try std.testing.expectEqual(@as(?std.mem.Alignment, null), parseWebAlign(131072));
}

test "web-exports deterministic SIMD128 ECS wave produces bit-identical SHA-256 across runs and binary tree reduction" {
    const eng = TsfgEngine.create(std.testing.allocator, 4 * 1024 * 1024, 65536, 1, c_eng.DEFAULT_INITIAL_SCHEMA) catch unreachable;
    defer eng.destroy();

    var hash_a: [32]u8 = [_]u8{0} ** 32;
    var hash_b: [32]u8 = [_]u8{0} ** 32;
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_ecs_run_wave(eng, 1000, 10, &hash_a));
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_ecs_run_wave(eng, 1000, 10, &hash_b));
    try std.testing.expectEqualSlices(u8, &hash_a, &hash_b);

    // Single-element non-canonical NaN in binary tree reduction MUST be canonicalized
    const bad_nan32: f32 = @bitCast(@as(u32, 0xffc0_1234));
    var s1_f32 = [_]f32{bad_nan32};
    const r1_f32 = pool_mod.reduceBinaryTreeF32(&s1_f32);
    try std.testing.expectEqual(values.CANON_NAN_F32_BITS, @as(u32, @bitCast(r1_f32)));
    try std.testing.expectEqual(values.CANON_NAN_F32_BITS, @as(u32, @bitCast(s1_f32[0])));

    const bad_nan64: f64 = @bitCast(@as(u64, 0xfff8_abcd_1234_5678));
    var s1_f64 = [_]f64{bad_nan64};
    const r1_f64 = pool_mod.reduceBinaryTreeF64(&s1_f64);
    try std.testing.expectEqual(values.CANON_NAN_F64_BITS, @as(u64, @bitCast(r1_f64)));
    try std.testing.expectEqual(values.CANON_NAN_F64_BITS, @as(u64, @bitCast(s1_f64[0])));

    // Fixed binary reduction tree invariance check (non-power-of-two chunk count)
    var vals_a = [_]f32{ 1.25, 2.5, -0.75, 4.125, 3.0, -1.5, 0.375 };
    var vals_b = vals_a;
    const ra = pool_mod.reduceBinaryTreeF32(&vals_a);
    const rb = pool_mod.reduceBinaryTreeF32(&vals_b);
    try std.testing.expectEqual(@as(u32, @bitCast(ra)), @as(u32, @bitCast(rb)));
}

test "web-exports patch_bytecode keeps stable ID across repeated patches, isolates engines, defers active depth, and frees remaining modules on destroy" {
    const alloc = std.testing.allocator;
    const eng_a = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, c_eng.DEFAULT_INITIAL_SCHEMA);
    defer eng_a.destroy();
    const eng_b = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, c_eng.DEFAULT_INITIAL_SCHEMA);
    defer eng_b.destroy();

    const makeMod = struct {
        fn build(a: std.mem.Allocator, ret_val: i32) ![]u8 {
            var fid: [32]u8 = [_]u8{0} ** 32;
            fid[0] = 1;
            return bytecode.encodeModule(a, .{
                .module_id = [_]u8{1} ** 32,
                .abi_hash = [_]u8{2} ** 32,
                .static_schema_hash = [_]u8{3} ** 32,
                .functions = &.{.{
                    .function_id = fid,
                    .param_count = 0,
                    .reg_count = 2,
                    .ops = &.{
                        .{ .op = .fuel, .a = 1 },
                        .{ .op = .const_i32, .dst = 0, .imm32 = ret_val },
                        .{ .op = .ret, .a = 0 },
                    },
                }},
            });
        }
    }.build;

    const bc1 = try makeMod(alloc, 10);
    defer alloc.free(bc1);
    const bc2 = try makeMod(alloc, 20);
    defer alloc.free(bc2);
    const bc3 = try makeMod(alloc, 30);
    defer alloc.free(bc3);

    // Load module on eng_a (intentionally left loaded across eng_a.destroy() to verify zero-leak teardown!)
    const raw_mh = c_eng.loadModuleEx(eng_a, bc1.ptr, bc1.len, 0) orelse return error.TestUnexpectedResult;
    const mh: *TsfgModule = @ptrCast(@alignCast(raw_mh));
    const stable_id = mh.stable_mod_id;
    try std.testing.expect(stable_id != 0);

    var out: i32 = 0;
    try std.testing.expectEqual(@as(i32, 0), c_eng.moduleEvalI32(raw_mh, 0, 0, 0, &out));
    try std.testing.expectEqual(@as(i32, 10), out);

    // Invalid bytecode must fail -5 with ZERO memory leaks (verified by std.testing.allocator)
    const bogus = [_]u8{ 1, 2, 3, 4 };
    try std.testing.expectEqual(@as(i32, -5), tsfg_web_patch_bytecode(eng_a, stable_id, &bogus, bogus.len));

    // Patch #1 with stable_id -> returns 20; old module sits in eng_a.retired_bc_modules
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_patch_bytecode(eng_a, stable_id, bc2.ptr, @intCast(bc2.len)));
    try std.testing.expectEqual(@as(i32, 0), c_eng.moduleEvalI32(raw_mh, 0, 0, 0, &out));
    try std.testing.expectEqual(@as(i32, 20), out);
    try std.testing.expectEqual(@as(usize, 1), eng_a.retired_bc_modules.items.len);

    // Cross-engine isolation: reclaiming eng_b MUST NOT touch eng_a's retired bytecode!
    try std.testing.expectEqual(@as(u32, 0), tsfg_web_reclaim_epoch(eng_b));
    try std.testing.expectEqual(@as(usize, 1), eng_a.retired_bc_modules.items.len);

    // Active-frame deferral: while retired inst.depth > 0, reclaim MUST defer destruction!
    eng_a.retired_bc_modules.items[0].inst.depth = 1;
    try std.testing.expectEqual(@as(u32, 0), tsfg_web_reclaim_epoch(eng_a));
    try std.testing.expectEqual(@as(usize, 1), eng_a.retired_bc_modules.items.len);
    eng_a.retired_bc_modules.items[0].inst.depth = 0;

    // Repeated patch #2 with the EXACT SAME stable_id (no ID drift!) -> returns 30
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_patch_bytecode(eng_a, stable_id, bc3.ptr, @intCast(bc3.len)));
    try std.testing.expectEqual(@as(i32, 0), c_eng.moduleEvalI32(raw_mh, 0, 0, 0, &out));
    try std.testing.expectEqual(@as(i32, 30), out);
    try std.testing.expectEqual(@as(usize, 2), eng_a.retired_bc_modules.items.len);

    // Reclaim eng_a now destroys both quiescent retired modules
    try std.testing.expectEqual(@as(u32, 2), tsfg_web_reclaim_epoch(eng_a));
    try std.testing.expectEqual(@as(usize, 0), eng_a.retired_bc_modules.items.len);
}
