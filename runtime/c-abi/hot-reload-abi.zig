// SPDX-License-Identifier: MIT
//! Phase 3 S5 C-ABI Hot-Reload Entrypoints:
//!   - `tsfg_engine_has_pending_hot_reload` (single relaxed/monotonic flag load; 0 locks, 0 allocs)
//!   - `tsfg_engine_stage_batch_reload` (all-or-nothing VM `.tbc` or native `hot-dll`/`hot-so` batch staging)
//!   - `tsfg_engine_commit_pending_hot_reload` (frame-end quiescent commit with reentrancy & ECS borrow guards)
//!   - `tsfg_engine_discard_pending_hot_reload` (clean zero-leak discard of staged batch)

const std = @import("std");
const host_types = @import("../core/host-types.zig");
const hot_reload = @import("../hot-reload.zig");
const ecs = @import("../ecs-jobs.zig");
const ecs_migrate = @import("../ecs/schema-migrate.zig");
const platform = @import("../tsfg-platform.zig");
const c_eng = @import("engine.zig");

const TsfgEngine = c_eng.TsfgEngine;
const unwrapEngine = c_eng.unwrapEngine;

pub const TsfgHotReloadFnEntry = host_types.TsfgHotReloadFnEntry;
pub const TsfgHotReloadBatchDesc = host_types.TsfgHotReloadBatchDesc;
pub const TsfgHotReloadCommitStats = host_types.TsfgHotReloadCommitStats;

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
    if (c_eng.activeVmDepth(@constCast(eng), null) != 0) return false;
    if (eng.host_job_dispatcher) |d| {
        if (d.isBusy()) return false;
    }
    if (hasAnyActiveEcsBorrows(&eng.dynamic_world)) return false;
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
