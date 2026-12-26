// SPDX-License-Identifier: MIT
//! Phase 3 S5 C-ABI Hot-Reload Entrypoints:
//!   - `tsfg_engine_has_pending_hot_reload` (single relaxed/monotonic flag load; 0 locks, 0 allocs)
//!   - `tsfg_engine_stage_batch_reload` (all-or-nothing VM `.tbc` or native `hot-dll`/`hot-so` batch staging)
//!   - `tsfg_engine_commit_pending_hot_reload` (frame-end quiescent commit with reentrancy & ECS borrow guards)
//!   - `tsfg_engine_discard_pending_hot_reload` (clean zero-leak discard of staged batch)

const std = @import("std");
const core_rt = @import("../tsfg-core-runtime.zig");
const host_types = @import("../core/host-types.zig");
const hot_reload = @import("../hot-reload.zig");
const tpak_loader = hot_reload.tpak_loader;
const ecs = @import("../ecs-jobs.zig");
const ecs_migrate = @import("../ecs/schema-migrate.zig");
const platform = @import("../tsfg-platform.zig");
const cross_tier_thunks = @import("../cross-tier/thunks.zig");
const c_eng = @import("engine.zig");
const loader_abi = @import("loader-abi.zig");

const TsfgEngine = c_eng.TsfgEngine;
const unwrapEngine = c_eng.unwrapEngine;

pub const TsfgHotReloadFnEntry = host_types.TsfgHotReloadFnEntry;
pub const TsfgHotReloadBatchDesc = host_types.TsfgHotReloadBatchDesc;
pub const TsfgHotReloadCommitStats = host_types.TsfgHotReloadCommitStats;
pub const TsfgPatchRedirectEntry = host_types.TsfgPatchRedirectEntry;
pub const TsfgTpakStatus = host_types.TsfgTpakStatus;

pub const TSFG_HOT_RELOAD_TIER_BYTECODE = host_types.TSFG_HOT_RELOAD_TIER_BYTECODE;
pub const TSFG_HOT_RELOAD_TIER_NATIVE = host_types.TSFG_HOT_RELOAD_TIER_NATIVE;
pub const TSFG_HOT_RELOAD_OK = host_types.TSFG_HOT_RELOAD_OK;
pub const TSFG_HOT_RELOAD_ERR_INVALID_ENG = host_types.TSFG_HOT_RELOAD_ERR_INVALID_ENG;
pub const TSFG_HOT_RELOAD_ERR_INVALID_ARG = host_types.TSFG_HOT_RELOAD_ERR_INVALID_ARG;
pub const TSFG_HOT_RELOAD_ERR_CONTRACT = host_types.TSFG_HOT_RELOAD_ERR_CONTRACT;
pub const TSFG_HOT_RELOAD_ERR_OOM = host_types.TSFG_HOT_RELOAD_ERR_OOM;
pub const TSFG_HOT_RELOAD_ERR_VERIFY = host_types.TSFG_HOT_RELOAD_ERR_VERIFY;
pub const TSFG_HOT_RELOAD_ERR_STOPPED = host_types.TSFG_HOT_RELOAD_ERR_STOPPED;
pub const TSFG_HOT_RELOAD_ERR_BUSY = host_types.TSFG_HOT_RELOAD_ERR_BUSY;
pub const TSFG_HOT_RELOAD_ERR_MIGRATION = host_types.TSFG_HOT_RELOAD_ERR_MIGRATION;

pub const TSFG_TPAK_OK = host_types.TSFG_TPAK_OK;
pub const TSFG_TPAK_ERR_INVALID_ENG = host_types.TSFG_TPAK_ERR_INVALID_ENG;
pub const TSFG_TPAK_ERR_INVALID_ARG = host_types.TSFG_TPAK_ERR_INVALID_ARG;
pub const TSFG_TPAK_ERR_NO_PUBLIC_KEY = host_types.TSFG_TPAK_ERR_NO_PUBLIC_KEY;
pub const TSFG_TPAK_ERR_FORMAT = host_types.TSFG_TPAK_ERR_FORMAT;
pub const TSFG_TPAK_ERR_SIGNATURE = host_types.TSFG_TPAK_ERR_SIGNATURE;
pub const TSFG_TPAK_ERR_BASE_HASH_MISMATCH = host_types.TSFG_TPAK_ERR_BASE_HASH_MISMATCH;
pub const TSFG_TPAK_ERR_DOWNGRADE = host_types.TSFG_TPAK_ERR_DOWNGRADE;
pub const TSFG_TPAK_ERR_DIGEST_MISMATCH = host_types.TSFG_TPAK_ERR_DIGEST_MISMATCH;
pub const TSFG_TPAK_ERR_VERIFY = host_types.TSFG_TPAK_ERR_VERIFY;
pub const TSFG_TPAK_ERR_NOT_COLD_MOUNT = host_types.TSFG_TPAK_ERR_NOT_COLD_MOUNT;
pub const TSFG_TPAK_ERR_WX_FORBIDDEN = host_types.TSFG_TPAK_ERR_WX_FORBIDDEN;
pub const TSFG_TPAK_ERR_NO_ROLLBACK = host_types.TSFG_TPAK_ERR_NO_ROLLBACK;
pub const TSFG_TPAK_ERR_OOM = host_types.TSFG_TPAK_ERR_OOM;
pub const TSFG_TPAK_ERR_ABI_VERSION = host_types.TSFG_TPAK_ERR_ABI_VERSION;
pub const TSFG_TPAK_ERR_SLOT_MISMATCH = host_types.TSFG_TPAK_ERR_SLOT_MISMATCH;

fn mapHotReloadErrorToC(err: hot_reload.HotReloadError) i32 {
    return switch (err) {
        error.EmptyBatch,
        error.DuplicateBatchFunction,
        error.InvalidBatchDescriptor,
        error.FunctionNotFound,
        => TSFG_HOT_RELOAD_ERR_INVALID_ARG,
        error.SignatureMismatch,
        error.EffectContractMismatch,
        error.CaptureLayoutMismatch,
        error.DataMigrationForbidden,
        error.StaleCodeVersion,
        error.AbiHandshakeMismatch,
        error.TargetTripleMismatch,
        error.ArityMismatch,
        => TSFG_HOT_RELOAD_ERR_CONTRACT,
        error.OutOfMemory => TSFG_HOT_RELOAD_ERR_OOM,
        error.PatchVerificationFailed,
        error.DllDigestMismatch,
        error.LibraryLoadFailed,
        error.SymbolNotFound,
        error.BytecodeVerificationFailed,
        error.CapabilityDenied,
        => TSFG_HOT_RELOAD_ERR_VERIFY,
        error.RuntimeStopped => TSFG_HOT_RELOAD_ERR_STOPPED,
        error.ExecutionBusy => TSFG_HOT_RELOAD_ERR_BUSY,
        error.SchemaMigrationFailed,
        error.MigrationTransformFailed,
        error.InvalidMigrationEpoch,
        => TSFG_HOT_RELOAD_ERR_MIGRATION,
        else => TSFG_HOT_RELOAD_ERR_INVALID_ARG,
    };
}

fn hasAnyActiveEcsBorrows(world: *const ecs.DynamicEcsWorld) bool {
    return world.hasAnyActiveBorrows();
}

/// Default frame-end ECS dual-layer `SoA+AoS` schema migration hook bridging S5
/// `commitPendingBatch` directly to S6 `ecs_migrate.applyTmetaSchemaMigrations`.
pub fn defaultEngineEcsMigrateHook(
    ctx: ?*anyopaque,
    _: u64,
    tmeta_json: []const u8,
) hot_reload.HotReloadError!u32 {
    const eng: *TsfgEngine = @ptrCast(@alignCast(ctx orelse return error.SchemaMigrationFailed));
    if (eng.dynamic_world.schemas.items.len == 0) return 0;
    const st = ecs_migrate.applyTmetaSchemaMigrations(&eng.dynamic_world, eng.allocator, tmeta_json) catch |err| {
        return switch (err) {
            error.ActiveChunkBorrow => error.ExecutionBusy,
            error.OutOfMemory => error.OutOfMemory,
            else => error.SchemaMigrationFailed,
        };
    };
    return @intCast(st.components_migrated);
}

/// Shared quiescent commit entry point used by C-ABI and `--serve` RPC:
/// binds `defaultEngineEcsMigrateHook` lazily when no custom hook is installed, then commits.
pub fn commitEnginePendingHotReload(eng: *TsfgEngine) hot_reload.HotReloadError!hot_reload.BatchCommitStats {
    if (!eng.hot.hasPendingBatch()) {
        const ep = eng.hot.global_epoch.load(.monotonic);
        return .{ .epoch_before = ep, .epoch_after = ep };
    }
    if (eng.hot.ecs_migration_hook == null) {
        eng.hot.setEcsMigrationHook(.{
            .ctx = eng,
            .migrate_fn = &defaultEngineEcsMigrateHook,
        });
    }
    return eng.hot.commitPendingBatch(isEngineQuiescent(eng));
}

/// Returns `true` iff the engine is at a quiescent frame-end boundary:
///   - No active AOT frames (`cur_depth == 0 && call_depth == 0`)
///   - No active VM frames across any `VmInstance`
///   - No active `.unified_val` hot-call nesting
///   - No active host job-dispatcher wave
///   - No active `DynamicEcsWorld` column borrows
pub fn isEngineQuiescent(eng: *const TsfgEngine) bool {
    if (eng.aot.cur_depth != 0 or eng.aot.call_depth != 0) return false;
    if (eng.hot.unified_call_depth != 0) return false;
    if (eng.hot.tpak.activeVmDepth() != 0) return false;
    if (c_eng.activeVmDepth(@constCast(eng), null) != 0) return false;
    if (eng.pool) |p| {
        if (p.isBusy()) return false;
    }
    if (eng.host_job_dispatcher) |d| {
        if (d.isBusy()) return false;
    }
    if (hasAnyActiveEcsBorrows(&eng.dynamic_world)) return false;
    if (eng.world.hasAnyActiveBorrows()) return false;
    return true;
}

fn optCStrSlice(ptr: ?[*:0]const u8) []const u8 {
    const p = ptr orelse return "";
    return std.mem.span(p);
}

fn resolveContractField(
    raw: ?[*:0]const u8,
    fallback: []const u8,
) []const u8 {
    if (raw) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return s;
    }
    return fallback;
}

/// Steady-state O(1) pending check: single monotonic atomic flag load (0 mutexes, 0 allocations).
pub export fn tsfg_engine_has_pending_hot_reload(handle: ?*anyopaque) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    return if (eng.hot.hasPendingBatch()) 1 else 0;
}

/// Stage an all-or-nothing VM `.tbc` or Native `hot-dll`/`hot-so` (or in-process native) batch
/// into `eng.hot.pending_batch`. Does NOT flip any live dispatch pointer until the host invokes
/// `tsfg_engine_commit_pending_hot_reload` at a quiescent frame-end boundary.
pub export fn tsfg_engine_stage_batch_reload(
    handle: ?*anyopaque,
    batch_desc: ?*const TsfgHotReloadBatchDesc,
    out_batch_id: ?*u64,
) callconv(.c) i32 {
    if (out_batch_id) |ob| ob.* = 0;
    const eng = unwrapEngine(handle) orelse return TSFG_HOT_RELOAD_ERR_INVALID_ENG;
    const desc = batch_desc orelse return TSFG_HOT_RELOAD_ERR_INVALID_ARG;
    if (desc.struct_size != @sizeOf(TsfgHotReloadBatchDesc)) return TSFG_HOT_RELOAD_ERR_INVALID_ARG;
    if (desc.function_count == 0) return TSFG_HOT_RELOAD_ERR_INVALID_ARG;
    const fn_entries_ptr = desc.functions orelse return TSFG_HOT_RELOAD_ERR_INVALID_ARG;
    const fn_entries = fn_entries_ptr[0..desc.function_count];

    const specs = eng.allocator.alloc(hot_reload.BatchFnSpec, desc.function_count) catch return TSFG_HOT_RELOAD_ERR_OOM;
    defer eng.allocator.free(specs);

    const zero_digest: []const u8 = &hot_reload.ZERO_DIGEST;
    const default_schema: []const u8 = &eng.hot.static_state.schema_hash;

    var has_in_process_native = false;
    for (fn_entries, 0..) |fe, i| {
        const sym_opt: ?[:0]const u8 = if (fe.symbol_name) |sp| std.mem.span(sp) else null;
        const native_fn_opt: ?hot_reload.TsfgHotNativeFn = if (fe.native_fn) |fp| @ptrCast(fp) else null;
        if (native_fn_opt != null) has_in_process_native = true;

        specs[i] = .{
            .function_id = fe.function_id,
            .patch_fn_idx = fe.patch_fn_idx,
            .symbol_name = sym_opt,
            .native_entry = native_fn_opt,
            .code_version = fe.code_version,
            .contract = .{
                .signature_hash = resolveContractField(fe.signature_hash, zero_digest),
                .effect_hash = resolveContractField(fe.effect_hash, zero_digest),
                .capture_layout_hash = resolveContractField(fe.capture_layout_hash, zero_digest),
                .static_schema_hash = resolveContractField(fe.static_schema_hash, default_schema),
            },
        };
    }

    const abi_hash = optCStrSlice(desc.abi_hash);
    const target_triple = blk: {
        const raw = optCStrSlice(desc.target_triple);
        break :blk if (raw.len > 0) raw else platform.TARGET_NAME;
    };
    const tmeta_opt: ?[]const u8 = if (desc.tmeta_json_ptr != null and desc.tmeta_json_len > 0)
        desc.tmeta_json_ptr.?[0..desc.tmeta_json_len]
    else
        null;
    const mod_count: u32 = if (desc.module_count == 0) 1 else desc.module_count;

    const batch_id: u64 = switch (desc.tier) {
        TSFG_HOT_RELOAD_TIER_BYTECODE => blk: {
            const bc_ptr = desc.bytecode_ptr orelse return TSFG_HOT_RELOAD_ERR_INVALID_ARG;
            if (desc.bytecode_len == 0) return TSFG_HOT_RELOAD_ERR_INVALID_ARG;
            const bid = eng.hot.stageBytecodeBatch(
                bc_ptr[0..desc.bytecode_len],
                specs,
                abi_hash,
                target_triple,
                0,
                tmeta_opt,
            ) catch |err| return mapHotReloadErrorToC(err);
            if (mod_count > 1) {
                eng.hot.publish_lock.lock();
                if (eng.hot.pending_batch) |pb| {
                    if (pb.batch_id == bid) pb.module_count = mod_count;
                }
                eng.hot.publish_lock.unlock();
            }
            break :blk bid;
        },
        TSFG_HOT_RELOAD_TIER_NATIVE => blk: {
            if (desc.dll_path) |dp| {
                if (comptime !platform.DYNAMIC_NATIVE_CODE_ALLOWED) {
                    loader_abi.enforceDynamicNativeLoadAllowedFor(eng, false, "tsfg_engine_stage_batch_reload") catch {};
                    return TSFG_HOT_RELOAD_ERR_VERIFY;
                }
                const dll_path = std.mem.span(dp);
                if (dll_path.len == 0) return TSFG_HOT_RELOAD_ERR_INVALID_ARG;
                const dll_sha = optCStrSlice(desc.dll_sha256);
                const cell_map_opt: ?[]const u32 = if (desc.cell_map != null and desc.cell_map_len > 0)
                    desc.cell_map.?[0..desc.cell_map_len]
                else
                    null;
                var threaded = std.Io.Threaded.init_single_threaded;
                const bid = eng.hot.stageNativeDllBatch(
                    threaded.io(),
                    dll_path,
                    dll_sha,
                    cell_map_opt,
                    specs,
                    abi_hash,
                    target_triple,
                    0,
                    mod_count,
                    tmeta_opt,
                ) catch |err| return mapHotReloadErrorToC(err);
                break :blk bid;
            }
            if (!has_in_process_native) return TSFG_HOT_RELOAD_ERR_INVALID_ARG;
            const bid = eng.hot.stageInProcessNativeBatch(
                specs,
                0,
                mod_count,
                tmeta_opt,
            ) catch |err| return mapHotReloadErrorToC(err);
            break :blk bid;
        },
        else => return TSFG_HOT_RELOAD_ERR_INVALID_ARG,
    };

    if (out_batch_id) |ob| ob.* = batch_id;
    return TSFG_HOT_RELOAD_OK;
}

/// Frame-end quiescent commit:
///   - Steady-state (`!hasPendingBatch()`): single monotonic atomic load, 0 mutexes, 0 allocations!
///   - Non-quiescent (active VM/AOT/ECS execution or active borrows): returns `TSFG_HOT_RELOAD_ERR_BUSY` (-7)
///     leaving the staged batch intact for the next quiescent frame-end commit!
///   - Quiescent: atomically executes ECS migration hook (if registered), flips all staged dispatch
///     pointers under one lock, advances `global_epoch`, and reclaims retired handles/DLLs.
pub export fn tsfg_engine_commit_pending_hot_reload(
    handle: ?*anyopaque,
    out_stats: ?*TsfgHotReloadCommitStats,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return TSFG_HOT_RELOAD_ERR_INVALID_ENG;

    // Zero-overhead steady-state fast path: 1 relaxed/monotonic load, 0 mutexes, 0 allocs!
    if (!eng.hot.hasPendingBatch()) {
        if (out_stats) |st| {
            const ep = eng.hot.global_epoch.load(.monotonic);
            st.* = .{
                .struct_size = @sizeOf(TsfgHotReloadCommitStats),
                .committed = 0,
                .batch_id = 0,
                .epoch_before = ep,
                .epoch_after = ep,
            };
        }
        return TSFG_HOT_RELOAD_OK;
    }

    const res = commitEnginePendingHotReload(eng) catch |err| {
        return mapHotReloadErrorToC(err);
    };

    if (out_stats) |st| {
        st.* = .{
            .struct_size = @sizeOf(TsfgHotReloadCommitStats),
            .committed = if (res.batch_id != 0) 1 else 0,
            .batch_id = res.batch_id,
            .epoch_before = res.epoch_before,
            .epoch_after = res.epoch_after,
            .functions_committed = res.functions_committed,
            .modules_committed = res.modules_committed,
            .ecs_components_migrated = res.ecs_components_migrated,
            .reserved = 0,
            .reclaimed_descriptors = res.reclaimed_descriptors,
            .unloaded_dlls = res.unloaded_dlls,
            .deferred_active = res.deferred_active,
        };
    }
    return TSFG_HOT_RELOAD_OK;
}

/// Discard any staged uncommitted batch reload cleanly (zero leaks).
pub export fn tsfg_engine_discard_pending_hot_reload(handle: ?*anyopaque) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return TSFG_HOT_RELOAD_ERR_INVALID_ENG;
    _ = eng.hot.discardPendingBatch();
    return TSFG_HOT_RELOAD_OK;
}

// ============================================================================
// Phase 6 S12: Signed `.tpak` Live-Patch C-ABI & W^X PatchRedirectTable Bridge
// ============================================================================

fn mapTpakErrorToC(err: tpak_loader.TpakError) i32 {
    return switch (err) {
        error.InvalidFormat => TSFG_TPAK_ERR_FORMAT,
        error.UnsupportedVersion => TSFG_TPAK_ERR_FORMAT,
        error.UnsupportedAbiVersion => TSFG_TPAK_ERR_ABI_VERSION,
        error.NoPublicKey => TSFG_TPAK_ERR_NO_PUBLIC_KEY,
        error.InvalidPublicKey => TSFG_TPAK_ERR_INVALID_ARG,
        error.InvalidSignature => TSFG_TPAK_ERR_SIGNATURE,
        error.BaseBuildHashMismatch => TSFG_TPAK_ERR_BASE_HASH_MISMATCH,
        error.DowngradeRejected => TSFG_TPAK_ERR_DOWNGRADE,
        error.DigestMismatch => TSFG_TPAK_ERR_DIGEST_MISMATCH,
        error.NativeSectionForbidden => TSFG_TPAK_ERR_WX_FORBIDDEN,
        error.BytecodeVerifyFailed => TSFG_TPAK_ERR_VERIFY,
        error.SlotBindingMismatch => TSFG_TPAK_ERR_SLOT_MISMATCH,
        error.NotColdMount, error.ExecutionBusy => TSFG_TPAK_ERR_NOT_COLD_MOUNT,
        error.NoRollbackSlot => TSFG_TPAK_ERR_NO_ROLLBACK,
        error.OutOfMemory => TSFG_TPAK_ERR_OOM,
    };
}

/// Returns `true` iff engine is in cold-mount state (quiescent AND zero live ECS entities).
pub fn isEngineColdMount(eng: *const TsfgEngine) bool {
    if (!isEngineQuiescent(eng)) return false;
    if (eng.dynamic_world.live_count != 0 or eng.world.live_count != 0) return false;
    return true;
}

fn makeEngineSlotTrampoline(comptime slot_idx: u32) host_types.TsfgHotNativeFn {
    return struct {
        fn call(
            eng_raw: ?*anyopaque,
            env_obj: ?*anyopaque,
            args: ?[*]const core_rt.TsfgVal,
            argc: u32,
            out_val: ?*core_rt.TsfgVal,
        ) callconv(.c) i32 {
            return dispatchEngineRedirectSlot(eng_raw, slot_idx, env_obj, args, argc, out_val);
        }
    }.call;
}

pub const ENGINE_SLOT_TRAMPOLINES: [tpak_loader.MAX_REDIRECT_TRAMPOLINES]host_types.TsfgHotNativeFn = blk: {
    @setEvalBranchQuota(4096);
    var arr: [tpak_loader.MAX_REDIRECT_TRAMPOLINES]host_types.TsfgHotNativeFn = undefined;
    for (0..tpak_loader.MAX_REDIRECT_TRAMPOLINES) |i| {
        arr[i] = makeEngineSlotTrampoline(@intCast(i));
    }
    break :blk arr;
};

fn attachEngineTpakVmHooks(ctx: ?*anyopaque, vm_inst: *@import("../tsfg-vm.zig").VmInstance) void {
    const eng: *TsfgEngine = @ptrCast(@alignCast(ctx orelse return));
    eng.attachVmHooks(vm_inst);
    if (eng.hot.attached_vm) |att| {
        if (att.shared_globals) |sg| {
            vm_inst.shared_globals = sg;
            return;
        }
    }
    vm_inst.shared_globals = eng.cross_tier.globals.defaultBlock();
}

fn registerEngineTpakVm(
    ctx: ?*anyopaque,
    vm_mod: *const @import("../tsfg-bytecode.zig").VerifiedModule,
    vm_inst: *@import("../tsfg-vm.zig").VmInstance,
    target_gblk_idx: u32,
    mod_name: []const u8,
) tpak_loader.TpakError!u32 {
    const eng: *TsfgEngine = @ptrCast(@alignCast(ctx orelse return error.InvalidFormat));
    eng.attachVmHooks(vm_inst);
    eng.hot.publish_lock.lock();
    defer eng.hot.publish_lock.unlock();
    const shared_block = if (target_gblk_idx != 0)
        (eng.cross_tier.globals.blockByIndex(target_gblk_idx) orelse eng.cross_tier.globals.defaultBlock())
    else if (eng.hot.attached_vm) |att|
        (att.shared_globals orelse eng.cross_tier.globals.defaultBlock())
    else
        eng.cross_tier.globals.defaultBlock();
    const reg = eng.cross_tier.registerVmModule(vm_mod, vm_inst, shared_block, mod_name) catch {
        return error.OutOfMemory;
    };
    return reg.module_id;
}

fn rebindEngineTpakVmGlobalsLocked(ctx: ?*anyopaque, cross_tier_mod_id: u32, new_gblk_idx: u32) void {
    if (cross_tier_mod_id == 0) return;
    const eng: *TsfgEngine = @ptrCast(@alignCast(ctx orelse return));
    eng.cross_tier.rebindModuleGlobals(cross_tier_mod_id, new_gblk_idx) catch {};
}

fn unregisterEngineTpakVm(ctx: ?*anyopaque, cross_tier_mod_id: u32) void {
    if (cross_tier_mod_id == 0) return;
    const eng: *TsfgEngine = @ptrCast(@alignCast(ctx orelse return));
    eng.hot.publish_lock.lock();
    defer eng.hot.publish_lock.unlock();
    eng.cross_tier.unregisterModule(cross_tier_mod_id);
}

fn engineQuiescentHook(ctx: ?*anyopaque) bool {
    const eng: *const TsfgEngine = @ptrCast(@alignCast(ctx orelse return false));
    return isEngineQuiescent(eng);
}

fn engineColdMountHook(ctx: ?*anyopaque) bool {
    const eng: *const TsfgEngine = @ptrCast(@alignCast(ctx orelse return false));
    return isEngineColdMount(eng);
}

fn ensureEngineTpakHooks(eng: *TsfgEngine) void {
    if (eng.hot.tpak.engine_hooks == null) {
        eng.hot.tpak.setEngineHooks(.{
            .ctx = eng,
            .init_vm_fn = &attachEngineTpakVmHooks,
            .register_vm_fn = &registerEngineTpakVm,
            .rebind_vm_globals_fn = &rebindEngineTpakVmGlobalsLocked,
            .unregister_vm_fn = &unregisterEngineTpakVm,
            .is_quiescent_fn = &engineQuiescentHook,
            .is_cold_mount_fn = &engineColdMountHook,
        });
    }
}

fn dispatchEngineRedirectSlot(
    eng_raw: ?*anyopaque,
    vslot_idx: u32,
    env_obj: ?*anyopaque,
    args_ptr: ?[*]const core_rt.TsfgVal,
    argc: u32,
    out_val: ?*core_rt.TsfgVal,
) i32 {
    if (out_val) |ov| ov.* = core_rt.TsfgVal.undef();
    const eng = unwrapEngine(eng_raw) orelse return c_eng.TRAP_INVALID_HANDLE;

    eng.hot.publish_lock.lock();
    const slot_opt = eng.hot.tpak.active_tpak.load(.acquire);
    var pinned_slot: ?*tpak_loader.TpakSlot = null;
    var matched_binding: ?tpak_loader.TpakSlotBinding = null;
    var orig_fallback: ?*anyopaque = null;
    if (slot_opt) |s| {
        if (s.findRedirectVSlot(vslot_idx)) |b| {
            s.retain();
            s.enterCall();
            pinned_slot = s;
            matched_binding = b;
        }
    }
    if (pinned_slot == null) {
        orig_fallback = eng.hot.tpak.lookupOriginalFnByVSlotLocked(vslot_idx);
    }
    eng.hot.publish_lock.unlock();

    if (pinned_slot == null) {
        const orig_ptr: ?*anyopaque = orig_fallback orelse tpak_loader.lookupGlobalOriginalFn(vslot_idx);
        if (orig_ptr) |op| {
            const orig_fn: host_types.TsfgHotNativeFn = @ptrFromInt(@intFromPtr(op));
            return orig_fn(eng_raw, env_obj, args_ptr, argc, out_val);
        }
        eng.aot.setTrap(c_eng.TRAP_INVALID_HANDLE);
        return c_eng.TRAP_INVALID_HANDLE;
    }

    const slot = pinned_slot.?;
    const binding = matched_binding.?;
    defer {
        slot.leaveCall();
        slot.release(eng.allocator);
    }

    const m = slot.modules[binding.module_idx];
    const active_gblk: u32 = if (m.vm_inst.shared_globals) |sg| sg.block_idx else 0;
    const cell_fn_id: u32 = if (m.vm_inst.has_engine_cell_base)
        m.vm_inst.cell_base + binding.patch_fn_idx
    else
        binding.function_id;

    const cell = c_eng.CrossTierFnCell{
        .fn_id = cell_fn_id,
        .tier = .vm,
        .module_id = m.cross_tier_mod_id,
        .local_fn_idx = binding.patch_fn_idx,
        .vm_mod = &m.owned_mod.mod,
        .vm_inst = m.vm_inst,
        .aot_fn_ptr = null,
        .global_block_idx = active_gblk,
        .env_param_shift = false,
        .param_count = binding.param_count,
        .active = true,
    };
    const rc = cross_tier_thunks.aotToVmThunk(eng, cell, env_obj, args_ptr, argc, out_val);
    if (rc != 0) {
        eng.hot.tpak.recordCrashSentinelTrap();
    }
    return rc;
}

/// Pin (or clear when NULL) the 32-byte Ed25519 public key used to verify `.tpak` archives.
pub export fn tsfg_engine_set_tpak_public_key(
    handle: ?*anyopaque,
    ed25519_pubkey: ?*const [32]u8,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return TSFG_TPAK_ERR_INVALID_ENG;
    const key_opt: ?[32]u8 = if (ed25519_pubkey) |pk| pk.* else null;
    eng.hot.tpak.setPublicKey(&eng.hot, key_opt) catch |err| return mapTpakErrorToC(err);
    return TSFG_TPAK_OK;
}

/// Pin (or clear when NULL) the expected 32-byte `base_build_hash` required by mounted `.tpak`s.
pub export fn tsfg_engine_set_tpak_base_hash(
    handle: ?*anyopaque,
    base_build_hash: ?*const [32]u8,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return TSFG_TPAK_ERR_INVALID_ENG;
    const hash_opt: ?[32]u8 = if (base_build_hash) |bh| bh.* else null;
    eng.hot.tpak.setBaseBuildHash(&eng.hot, hash_opt);
    return TSFG_TPAK_OK;
}

/// Bind (or unbind when NULL/0) a `release-patchable` AOT module's mutable `PatchRedirectTable`.
pub export fn tsfg_engine_bind_patch_redirect_table(
    handle: ?*anyopaque,
    table_ptr: ?[*]?*anyopaque,
    descriptors: ?[*]const TsfgPatchRedirectEntry,
    slot_count: u32,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return TSFG_TPAK_ERR_INVALID_ENG;
    if ((table_ptr == null) != (descriptors == null)) return TSFG_TPAK_ERR_INVALID_ARG;
    eng.hot.tpak.bindRedirectTable(
        &eng.hot,
        table_ptr,
        descriptors,
        slot_count,
        &ENGINE_SLOT_TRAMPOLINES,
    ) catch |err| return mapTpakErrorToC(err);
    return TSFG_TPAK_OK;
}

/// Cold-mount a signed `.tpak` archive using the engine's pinned Ed25519 public key (fail-closed).
pub export fn tsfg_engine_mount_tpak(
    handle: ?*anyopaque,
    tpak_bytes: ?[*]const u8,
    tpak_len: usize,
    out_status: ?*TsfgTpakStatus,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return TSFG_TPAK_ERR_INVALID_ENG;
    if (out_status) |st| {
        if (st.struct_size != 0 and st.struct_size != @sizeOf(TsfgTpakStatus)) {
            return TSFG_TPAK_ERR_INVALID_ARG;
        }
    }
    const ptr = tpak_bytes orelse return TSFG_TPAK_ERR_INVALID_ARG;
    if (tpak_len == 0) return TSFG_TPAK_ERR_FORMAT;

    ensureEngineTpakHooks(eng);
    const cold = isEngineColdMount(eng);
    eng.hot.tpak.mountTpak(&eng.hot, ptr[0..tpak_len], null, cold) catch |err| {
        if (out_status) |st| st.* = eng.hot.tpak.getStatus(&eng.hot);
        return mapTpakErrorToC(err);
    };
    if (out_status) |st| st.* = eng.hot.tpak.getStatus(&eng.hot);
    return TSFG_TPAK_OK;
}

/// Atomically roll back the active `.tpak` to `last_known_good_tpak` (or unpatched base).
pub export fn tsfg_engine_rollback_tpak(
    handle: ?*anyopaque,
    out_status: ?*TsfgTpakStatus,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return TSFG_TPAK_ERR_INVALID_ENG;
    if (out_status) |st| {
        if (st.struct_size != 0 and st.struct_size != @sizeOf(TsfgTpakStatus)) {
            return TSFG_TPAK_ERR_INVALID_ARG;
        }
    }
    ensureEngineTpakHooks(eng);
    eng.hot.tpak.rollbackTpak(&eng.hot, isEngineQuiescent(eng)) catch |err| {
        if (out_status) |st| st.* = eng.hot.tpak.getStatus(&eng.hot);
        return mapTpakErrorToC(err);
    };
    if (out_status) |st| st.* = eng.hot.tpak.getStatus(&eng.hot);
    return TSFG_TPAK_OK;
}

/// Inspect current `.tpak` active/last-known-good epochs, counters, crash-sentinel traps, and hashes.
pub export fn tsfg_engine_get_tpak_status(
    handle: ?*anyopaque,
    out_status: ?*TsfgTpakStatus,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return TSFG_TPAK_ERR_INVALID_ENG;
    const st = out_status orelse return TSFG_TPAK_ERR_INVALID_ARG;
    if (st.struct_size != 0 and st.struct_size != @sizeOf(TsfgTpakStatus)) {
        return TSFG_TPAK_ERR_INVALID_ARG;
    }
    st.* = eng.hot.tpak.getStatus(&eng.hot);
    return TSFG_TPAK_OK;
}

/// Spec convenience cold-mount entrypoint taking an explicit 32-byte Ed25519 public key.
pub export fn tsfg_engine_mount_patch_package(
    handle: ?*anyopaque,
    tpak_bytes: ?[*]const u8,
    tpak_len: usize,
    ed25519_pubkey: ?*const [32]u8,
) callconv(.c) i32 {
    const eng = unwrapEngine(handle) orelse return TSFG_TPAK_ERR_INVALID_ENG;
    const ptr = tpak_bytes orelse return TSFG_TPAK_ERR_INVALID_ARG;
    const pk = ed25519_pubkey orelse return TSFG_TPAK_ERR_NO_PUBLIC_KEY;
    if (tpak_len == 0) return TSFG_TPAK_ERR_FORMAT;
    ensureEngineTpakHooks(eng);
    const cold = isEngineColdMount(eng);
    eng.hot.tpak.mountTpak(&eng.hot, ptr[0..tpak_len], pk.*, cold) catch |err| {
        return mapTpakErrorToC(err);
    };
    return TSFG_TPAK_OK;
}

/// Spec convenience rollback entrypoint delegating directly to `tsfg_engine_rollback_tpak`.
pub export fn tsfg_engine_rollback_patch_package(handle: ?*anyopaque) callconv(.c) i32 {
    return tsfg_engine_rollback_tpak(handle, null);
}

