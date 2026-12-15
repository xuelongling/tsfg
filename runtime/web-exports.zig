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
//!   - Deterministic SIMD128 ECS parallel wave & fixed binary reduction tree:
//!     `tsfg_web_ecs_run_wave`, `tsfg_web_worker_invoke`.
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
const c_eng = @import("c-abi/engine.zig");

const TsfgEngine = c_eng.TsfgEngine;
const TsfgModule = c_eng.TsfgModule;
const unwrapEngine = c_eng.unwrapEngine;
const WebTableSlotAllocator = hot_reload.WebTableSlotAllocator;

comptime {
    // Ensure compiling `runtime/web-exports.zig` directly as a build-obj root exports all
    // core C-ABI engine/module symbols (`tsfg_engine_*`, `tsfg_module_*`, `tsfg_runtime_abi_version`).
    _ = @import("tsfg-runtime.zig");
}

pub const WEB_ABI_VERSION: u32 = web_host.WEB_ABI_VERSION;
pub const CAPABILITY_DENIED: i32 = web_host.CAPABILITY_DENIED;
pub const CAPABILITY_ALREADY_LOCKED: i32 = web_host.CAPABILITY_ALREADY_LOCKED;

/// Zero-heap-allocation global `__indirect_function_table` slot free-list & retired queue.
/// Avoids mixing per-engine allocators into process-global table slot state.
const GlobalSlotPool = struct {
    const CAP: usize = 4096;
    lock: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    free_buf: [CAP]u32 = [_]u32{0} ** CAP,
    free_len: usize = 0,
    retired_buf: [CAP]u32 = [_]u32{0} ** CAP,
    retired_len: usize = 0,

    fn acquire(self: *GlobalSlotPool) void {
        while (self.lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn release(self: *GlobalSlotPool) void {
        self.lock.store(0, .release);
    }

    fn allocSlot(self: *GlobalSlotPool) u32 {
        self.acquire();
        defer self.release();
        if (self.free_len == 0) return WebTableSlotAllocator.INVALID_SLOT;
        self.free_len -= 1;
        return self.free_buf[self.free_len];
    }

    fn freeSlot(self: *GlobalSlotPool, slot: u32) bool {
        if (slot == 0 or slot == WebTableSlotAllocator.INVALID_SLOT) return false;
        self.acquire();
        defer self.release();
        for (self.free_buf[0..self.free_len]) |existing| {
            if (existing == slot) return true;
        }
        if (self.free_len >= CAP) return false;
        self.free_buf[self.free_len] = slot;
        self.free_len += 1;
        return true;
    }

    fn retireSlot(self: *GlobalSlotPool, slot: u32) bool {
        if (slot == 0 or slot == WebTableSlotAllocator.INVALID_SLOT) return false;
        self.acquire();
        defer self.release();
        for (self.retired_buf[0..self.retired_len]) |existing| {
            if (existing == slot) return true;
        }
        if (self.retired_len >= CAP) return false;
        self.retired_buf[self.retired_len] = slot;
        self.retired_len += 1;
        return true;
    }

    fn reclaimRetired(self: *GlobalSlotPool) u32 {
        self.acquire();
        defer self.release();
        var reclaimed: u32 = 0;
        while (self.retired_len > 0) {
            self.retired_len -= 1;
            const slot = self.retired_buf[self.retired_len];
            var dup = false;
            for (self.free_buf[0..self.free_len]) |existing| {
                if (existing == slot) {
                    dup = true;
                    break;
                }
            }
            if (!dup and self.free_len < CAP) {
                self.free_buf[self.free_len] = slot;
                self.free_len += 1;
            }
            reclaimed += 1;
        }
        return reclaimed;
    }
};

var g_table_slot_alloc: GlobalSlotPool = .{};

/// Retired persistent VM modules replaced by `tsfg_web_patch_bytecode` waiting for epoch reclaim.
const RetiredBcPair = struct {
    allocator: std.mem.Allocator,
    inst: *vm.VmInstance,
    mod: *bytecode.VerifiedModule,
};

const RETIRED_BC_CAP: usize = 256;
var g_retired_bc_spin = std.atomic.Value(u32).init(0);
var g_retired_bc_buf: [RETIRED_BC_CAP]RetiredBcPair = undefined;
var g_retired_bc_len: usize = 0;

fn lockRetiredBc() void {
    while (g_retired_bc_spin.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn unlockRetiredBc() void {
    g_retired_bc_spin.store(0, .release);
}

fn pushRetiredBc(pair: RetiredBcPair) bool {
    lockRetiredBc();
    defer unlockRetiredBc();
    if (g_retired_bc_len >= RETIRED_BC_CAP) return false;
    g_retired_bc_buf[g_retired_bc_len] = pair;
    g_retired_bc_len += 1;
    return true;
}

fn popRetiredBc() ?RetiredBcPair {
    lockRetiredBc();
    defer unlockRetiredBc();
    if (g_retired_bc_len == 0) return null;
    g_retired_bc_len -= 1;
    return g_retired_bc_buf[g_retired_bc_len];
}

fn normalizeAlign(raw_align: u32) std.mem.Alignment {
    const clamped: usize = std.math.clamp(@as(usize, raw_align), 1, 4096);
    const pow2 = std.math.ceilPowerOfTwo(usize, clamped) catch 16;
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
    const al = normalizeAlign(align_bytes);
    const raw = web_host.wasmHostAllocator().rawAlloc(@intCast(size), al, 0) orelse return 0;
    return @intCast(@intFromPtr(raw));
}

pub export fn tsfg_web_free(ptr: u32, size: u32, align_bytes: u32) callconv(.c) void {
    if (ptr == 0 or size == 0) return;
    if (comptime !platform.IS_WASM) return;
    const al = normalizeAlign(align_bytes);
    const p: [*]u8 = @ptrFromInt(@as(usize, ptr));
    web_host.wasmHostAllocator().rawFree(p[0..@intCast(size)], al, 0);
}

// ============================================================================
// 3. `__indirect_function_table` Slot Allocator & Retired-Slot Trap Stub
// ============================================================================
pub export fn tsfg_web_trap_stub() callconv(.c) void {
    web_host.onTrap(c_eng.TRAP_INVALID_HANDLE, "retired-table-slot");
    @trap();
}

pub export fn tsfg_web_table_alloc_slot() callconv(.c) u32 {
    if (!web_host.canUseDynamicNativeCode()) {
        return WebTableSlotAllocator.INVALID_SLOT;
    }
    return g_table_slot_alloc.allocSlot();
}

pub export fn tsfg_web_table_free_slot(slot: u32) callconv(.c) i32 {
    if (!web_host.canUseDynamicNativeCode()) {
        return CAPABILITY_DENIED;
    }
    if (slot == 0 or slot == WebTableSlotAllocator.INVALID_SLOT) return -2;
    const ok = g_table_slot_alloc.freeSlot(slot);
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
        if (mh.cross_tier_mod_id == mod_id) return mh;
    }
    return null;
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

    // Strictly verify `.tbc` header, opcodes, bounds, and types BEFORE mutating any live state.
    const new_mod = eng.allocator.create(bytecode.VerifiedModule) catch return -4;
    errdefer eng.allocator.destroy(new_mod);
    new_mod.* = bytecode.verifyAndPredecode(eng.allocator, bc_slice, null) catch return -5;
    errdefer new_mod.deinit();

    // Case 1: `mod_id` matches a live loaded `TsfgModule` handle -> atomically swap its VerifiedModule + VmInstance
    // and retire the old module/instance to the epoch reclamation queue!
    if (findLoadedModuleById(eng, mod_id)) |mh| {
        if (mh.kind != .vm_bytecode) return -3;
        const new_inst = vm.VmInstance.create(eng.rt, new_mod, &eng.rt.capabilities, .{}) catch return -4;
        errdefer new_inst.destroy();
        eng.attachVmHooks(new_inst);

        const new_reg = eng.cross_tier.registerVmModule(new_mod, new_inst, null, "") catch return -4;
        const old_ct_id = mh.cross_tier_mod_id;
        const old_mod = mh.mod;
        const old_inst = mh.inst;

        mh.mod = new_mod;
        mh.inst = new_inst;
        mh.cross_tier_mod_id = new_reg.module_id;
        mh.global_block_idx = new_reg.global_block.block_idx;
        mh.init_done = false;

        if (old_ct_id != 0) {
            eng.cross_tier.unregisterModule(old_ct_id);
        }
        if (old_mod != null and old_inst != null) {
            if (!pushRetiredBc(.{
                .allocator = eng.allocator,
                .inst = old_inst.?,
                .mod = old_mod.?,
            })) {
                old_inst.?.destroy();
                old_mod.?.deinit();
                eng.allocator.destroy(old_mod.?);
            }
        } else {
            if (old_inst) |oi| oi.destroy();
            if (old_mod) |om| {
                om.deinit();
                eng.allocator.destroy(om);
            }
        }
        _ = eng.hot.global_epoch.fetchAdd(1, .acq_rel);
        eng.hot.total_patches += 1;
        return 0;
    }

    // Case 2: Numeric `mod_id` / `fn_id` cell-based hot-reload (updates `HotReloadRuntime.cells` to `.bytecode`,
    // retiring any previous descriptor and native `web_table_slot` for epoch reclamation).
    const owned_mod = eng.allocator.create(hot_reload.OwnedBcModule) catch return -4;
    owned_mod.* = .{ .mod = new_mod.* };
    eng.allocator.destroy(new_mod);

    eng.hot.publish_lock.lock();
    defer eng.hot.publish_lock.unlock();
    if (eng.hot.stopped) {
        owned_mod.release(eng.allocator);
        return -6;
    }

    const new_desc = eng.allocator.create(hot_reload.SlotDescriptor) catch {
        owned_mod.release(eng.allocator);
        return -4;
    };
    const ep = eng.hot.global_epoch.fetchAdd(1, .acq_rel) + 1;
    if (eng.hot.cells.get(mod_id)) |cell| {
        const old_desc = cell.current.load(.acquire);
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
        eng.hot.retired.append(eng.allocator, old_desc) catch {
            _ = new_desc.destroyOwned(eng.allocator, &eng.rt.gc);
            return -4;
        };
        if (old_desc.web_table_slot != 0) {
            _ = g_table_slot_alloc.retireSlot(old_desc.web_table_slot);
        }
        cell.current.store(new_desc, .release);
    } else {
        const cell = eng.allocator.create(hot_reload.FunctionCell) catch {
            owned_mod.release(eng.allocator);
            eng.allocator.destroy(new_desc);
            return -4;
        };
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
        eng.hot.cells.put(eng.allocator, mod_id, cell) catch {
            eng.allocator.destroy(cell);
            _ = new_desc.destroyOwned(eng.allocator, &eng.rt.gc);
            return -4;
        };
    }
    eng.hot.total_patches += 1;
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
/// into `FunctionCell[fn_id]`, retiring any prior slot for epoch reclamation.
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

    const ep = eng.hot.global_epoch.fetchAdd(1, .acq_rel) + 1;
    const new_desc = eng.allocator.create(hot_reload.SlotDescriptor) catch return -4;

    if (eng.hot.cells.get(fn_id)) |cell| {
        const old_desc = cell.current.load(.acquire);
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
            .web_table_slot = table_slot,
        };
        old_desc.retired_epoch = ep;
        old_desc.retired = true;
        eng.hot.retired.append(eng.allocator, old_desc) catch {
            eng.allocator.destroy(new_desc);
            return -4;
        };
        if (old_desc.web_table_slot != 0 and old_desc.web_table_slot != table_slot) {
            _ = g_table_slot_alloc.retireSlot(old_desc.web_table_slot);
        }
        cell.current.store(new_desc, .release);
    } else {
        const cell = eng.allocator.create(hot_reload.FunctionCell) catch {
            eng.allocator.destroy(new_desc);
            return -4;
        };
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
            .web_table_slot = table_slot,
        };
        cell.* = .{
            .function_id = fn_id,
            .current = std.atomic.Value(*hot_reload.SlotDescriptor).init(new_desc),
        };
        eng.hot.cells.put(eng.allocator, fn_id, cell) catch {
            eng.allocator.destroy(cell);
            eng.allocator.destroy(new_desc);
            return -4;
        };
    }
    eng.hot.total_patches += 1;
    return 0;
}

/// Reclaims quiescent hot-reload epochs: frees retired `SlotDescriptor`s, retired VM modules,
/// and returns retired `__indirect_function_table` slots to the Slot Free-List.
pub export fn tsfg_web_reclaim_epoch(eng_handle: ?*anyopaque) callconv(.c) u32 {
    const eng = unwrapEngine(eng_handle) orelse return 0;
    const rec = eng.hot.reclaimRetired();
    var total: u32 = @intCast(rec.reclaimed_descriptors);

    const eng_slots = eng.hot.web_table_slots.reclaimRetiredSlots(eng.allocator);
    total +|= eng_slots;
    const global_slots = g_table_slot_alloc.reclaimRetired();
    total +|= global_slots;

    while (popRetiredBc()) |pair| {
        pair.inst.destroy();
        pair.mod.deinit();
        pair.allocator.destroy(pair.mod);
        total +|= 1;
    }

    return total;
}

// ============================================================================
// 5. Worker Dispatch Invocation & Deterministic SIMD128 ECS Wave
// ============================================================================
pub const WebWorkerTaskFn = *const fn (task_idx: u32, ctx_ptr: u32, worker_slot: u32) callconv(.c) i32;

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
    const chunk_count: u32 = if (entity_count == 0) 0 else @intCast((@as(usize, entity_count) + WEB_ECS_CHUNK_CAP - 1) / WEB_ECS_CHUNK_CAP);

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

    // Reset in test, latch to 1 (browser) -> allow prepare, commit, slot retirement & epoch reclaim
    web_host.resetHostCapabilitiesForTest();
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_init_host_capabilities(1));
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_prepare_native_patch(eng, &minimal_wasm, minimal_wasm.len));
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_commit_native_patch(eng, 7, 100));
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_commit_native_patch(eng, 7, 101));
    const reclaimed = tsfg_web_reclaim_epoch(eng);
    try std.testing.expect(reclaimed >= 1);
    // Slot 100 must now be reusable via `tsfg_web_table_alloc_slot`
    try std.testing.expectEqual(@as(u32, 100), tsfg_web_table_alloc_slot());
    // Clean up global free-list
    while (tsfg_web_table_alloc_slot() != WebTableSlotAllocator.INVALID_SLOT) {}
}

test "web-exports deterministic SIMD128 ECS wave produces bit-identical SHA-256 across runs and binary tree reduction" {
    const eng = TsfgEngine.create(std.testing.allocator, 4 * 1024 * 1024, 65536, 1, c_eng.DEFAULT_INITIAL_SCHEMA) catch unreachable;
    defer eng.destroy();

    var hash_a: [32]u8 = [_]u8{0} ** 32;
    var hash_b: [32]u8 = [_]u8{0} ** 32;
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_ecs_run_wave(eng, 1000, 10, &hash_a));
    try std.testing.expectEqual(@as(i32, 0), tsfg_web_ecs_run_wave(eng, 1000, 10, &hash_b));
    try std.testing.expectEqualSlices(u8, &hash_a, &hash_b);

    // Fixed binary reduction tree invariance check (non-power-of-two chunk count)
    var vals_a = [_]f32{ 1.25, 2.5, -0.75, 4.125, 3.0, -1.5, 0.375 };
    var vals_b = vals_a;
    const ra = pool_mod.reduceBinaryTreeF32(&vals_a);
    const rb = pool_mod.reduceBinaryTreeF32(&vals_b);
    try std.testing.expectEqual(@as(u32, @bitCast(ra)), @as(u32, @bitCast(rb)));
}
