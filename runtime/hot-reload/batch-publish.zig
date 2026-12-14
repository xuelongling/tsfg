// SPDX-License-Identifier: MIT
//! Atomic `BatchReloadTx` Staging, Shared Refcounted Handle Management, and
//! Frame-End Quiescent Commit (`runtime/hot-reload/batch-publish.zig`).
//!
//! Guarantees:
//!   1. Single-verify VM batching: one `.tbc` payload is verified/predecoded ONCE into
//!      a single refcounted `OwnedBcModule` shared across all swapped `SlotDescriptor`s.
//!   2. Single-load Native batching: one `hot-dll`/`hot-so` is SHA-256 verified, opened via
//!      `openLibrary`, and bound (`tsfg_hot_bind_host_api` + `tsfg_hot_bind_cell_map`) ONCE
//!      into a single refcounted `NativePatchHandle` shared across all swapped `SlotDescriptor`s.
//!   3. All-or-Nothing Pre-Validation: EVERY target function across ALL modules in the batch
//!      is validated (existence, uniqueness, contract hashes, arity, version monotonicity,
//!      bytecode/symbol resolution) BEFORE staging. If entry N fails, entries 0..N-1 are
//!      released cleanly and live `FunctionCell`s remain 100% untouched.
//!   4. Frame-End Quiescent Commit: staged batches are NEVER visible mid-frame until
//!      `commitPendingBatch` executes at a quiescent point (rejecting with `error.ExecutionBusy`
//!      while any VM/AOT/ECS frame or target cell lease is active, leaving `pending_batch` intact).
const std = @import("std");
const r04_id = @import("../identity.zig");
const bc = @import("../tsfg-bytecode.zig");
const platform = @import("../tsfg-platform.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const vm = @import("../tsfg-vm.zig");
const types = @import("types.zig");
const cross_tier = @import("cross-tier.zig");
const publish_cell = @import("publish-cell.zig");
const reclaim = @import("reclaim.zig");
const manager = @import("manager.zig");

const HotReloadRuntime = manager.HotReloadRuntime;
const HotReloadError = types.HotReloadError;
const FunctionContract = types.FunctionContract;
const FunctionCell = types.FunctionCell;
const SlotDescriptor = types.SlotDescriptor;
const OwnedBcModule = types.OwnedBcModule;
const NativePatchHandle = types.NativePatchHandle;
const BatchTier = types.BatchTier;
const BatchFnSpec = types.BatchFnSpec;
const BytecodeModuleBatchInput = types.BytecodeModuleBatchInput;
const StagedSlotSwap = types.StagedSlotSwap;
const StagedBatch = types.StagedBatch;
const BatchCommitStats = types.BatchCommitStats;
const ZERO_DIGEST = types.ZERO_DIGEST;
const copyDigest71 = types.copyDigest71;

fn recordBatchReject(self: *HotReloadRuntime) void {
    self.publish_lock.lock();
    self.total_rejections += 1;
    self.total_batches_rejected += 1;
    self.publish_lock.unlock();
}

/// Pure read-only contract check (ZERO side-effects or counter mutations so all-or-nothing
/// validation never dirties state if a trailing entry fails).
pub fn validateCompatibleUpgradeReadOnly(
    self: *const HotReloadRuntime,
    old_desc: *const SlotDescriptor,
    new_version: u64,
    contract: FunctionContract,
) HotReloadError!void {
    if (new_version <= old_desc.code_version) return error.StaleCodeVersion;
    if (!r04_id.isValidDigest(contract.static_schema_hash) or
        !std.mem.eql(u8, &self.static_state.schema_hash, contract.static_schema_hash))
    {
        return error.DataMigrationForbidden;
    }
    if (!r04_id.isValidDigest(contract.signature_hash)) return error.SignatureMismatch;
    if (!std.mem.eql(u8, &old_desc.signature_hash, &ZERO_DIGEST) and
        !std.mem.eql(u8, &old_desc.signature_hash, contract.signature_hash))
    {
        return error.SignatureMismatch;
    }
    if (!r04_id.isValidDigest(contract.effect_hash)) return error.EffectContractMismatch;
    if (!std.mem.eql(u8, &old_desc.effect_hash, &ZERO_DIGEST) and
        !std.mem.eql(u8, &old_desc.effect_hash, contract.effect_hash))
    {
        return error.EffectContractMismatch;
    }
    if (!r04_id.isValidDigest(contract.capture_layout_hash)) return error.CaptureLayoutMismatch;
    if (!std.mem.eql(u8, &old_desc.capture_layout_hash, &ZERO_DIGEST) and
        !std.mem.eql(u8, &old_desc.capture_layout_hash, contract.capture_layout_hash))
    {
        return error.CaptureLayoutMismatch;
    }
}

fn resolveEffectiveVersion(old_version: u64, requested_version: u64, batch_default_version: u64) u64 {
    if (requested_version != 0) return requested_version;
    if (batch_default_version != 0) return batch_default_version;
    return old_version + 1;
}

fn checkNoDuplicateFunctionIds(
    allocator: std.mem.Allocator,
    modules: []const BytecodeModuleBatchInput,
) HotReloadError!usize {
    var seen = std.AutoHashMapUnmanaged(u32, void).empty;
    defer seen.deinit(allocator);
    var total: usize = 0;
    for (modules) |m| {
        if (m.specs.len == 0) return error.EmptyBatch;
        for (m.specs) |sp| {
            const gop = seen.getOrPut(allocator, sp.function_id) catch return error.OutOfMemory;
            if (gop.found_existing) return error.DuplicateBatchFunction;
            total += 1;
        }
    }
    if (total == 0) return error.EmptyBatch;
    return total;
}

fn checkNoDuplicateSpecs(
    allocator: std.mem.Allocator,
    specs: []const BatchFnSpec,
) HotReloadError!void {
    if (specs.len == 0) return error.EmptyBatch;
    var seen = std.AutoHashMapUnmanaged(u32, void).empty;
    defer seen.deinit(allocator);
    for (specs) |sp| {
        const gop = seen.getOrPut(allocator, sp.function_id) catch return error.OutOfMemory;
        if (gop.found_existing) return error.DuplicateBatchFunction;
    }
}

fn verifyEnvelopePreconditions(
    self: *const HotReloadRuntime,
    abi_hash: []const u8,
    target_triple: []const u8,
) HotReloadError!void {
    if (target_triple.len > 0 and !std.mem.eql(u8, target_triple, platform.TARGET_NAME)) {
        return error.TargetTripleMismatch;
    }
    if (self.has_attached_abi and abi_hash.len > 0) {
        if (!r04_id.isValidDigest(abi_hash) or !std.mem.eql(u8, &self.attached_abi_hash, abi_hash)) {
            return error.AbiHandshakeMismatch;
        }
    }
}

fn installPendingBatchLocked(self: *HotReloadRuntime, batch: *StagedBatch) void {
    if (self.pending_batch) |old_pb| {
        old_pb.deinit(self.allocator, &self.rt.gc);
    }
    self.pending_batch = batch;
    self.has_pending_batch.store(true, .release);
    self.total_batches_staged += 1;
}

/// Stage a single-module VM bytecode batch into `pending_batch`.
/// Verifies `.tbc` ONCE into ONE refcounted `OwnedBcModule` shared across all target slots.
pub fn stageBytecodeBatch(
    self: *HotReloadRuntime,
    bytecode_bytes: []const u8,
    specs: []const BatchFnSpec,
    abi_hash: []const u8,
    target_triple: []const u8,
    batch_code_version: u64,
    tmeta_json_opt: ?[]const u8,
) HotReloadError!u64 {
    const single = [_]BytecodeModuleBatchInput{.{
        .bytecode_bytes = bytecode_bytes,
        .specs = specs,
    }};
    return stageMultiModuleBytecodeBatch(
        self,
        &single,
        abi_hash,
        target_triple,
        batch_code_version,
        tmeta_json_opt,
        &.{},
    );
}

/// Stage an atomic multi-module VM bytecode batch into `pending_batch`.
/// Each module's `.tbc` is verified ONCE into ONE refcounted `OwnedBcModule`.
/// All functions across all modules are pre-validated before staging; any failure
/// rolls back every staged allocation and leaves live state 100% untouched.
pub fn stageMultiModuleBytecodeBatch(
    self: *HotReloadRuntime,
    modules: []const BytecodeModuleBatchInput,
    abi_hash: []const u8,
    target_triple: []const u8,
    batch_code_version: u64,
    tmeta_json_opt: ?[]const u8,
    migration_hook_fn_ids: []const u32,
) HotReloadError!u64 {
    if (self.stopped) return error.RuntimeStopped;
    if (modules.len == 0) {
        recordBatchReject(self);
        return error.EmptyBatch;
    }
    const total_swaps = checkNoDuplicateFunctionIds(self.allocator, modules) catch |err| {
        recordBatchReject(self);
        return err;
    };
    verifyEnvelopePreconditions(self, abi_hash, target_triple) catch |err| {
        recordBatchReject(self);
        return err;
    };

    // Phase 1: Contract pre-validation under lock BEFORE spending CPU on bytecode verification
    // so contract mismatches surface immediately and fail closed cleanly.
    const expected_old_versions = self.allocator.alloc(u64, total_swaps) catch return error.OutOfMemory;
    defer self.allocator.free(expected_old_versions);
    const resolved_versions = self.allocator.alloc(u64, total_swaps) catch return error.OutOfMemory;
    defer self.allocator.free(resolved_versions);
    const cell_kinds = self.allocator.alloc(types.FunctionKind, total_swaps) catch return error.OutOfMemory;
    defer self.allocator.free(cell_kinds);
    const cell_exported = self.allocator.alloc(bool, total_swaps) catch return error.OutOfMemory;
    defer self.allocator.free(cell_exported);

    {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        var flat_i: usize = 0;
        for (modules) |m| {
            for (m.specs) |sp| {
                const cell = self.cells.get(sp.function_id) orelse {
                    self.total_rejections += 1;
                    self.total_batches_rejected += 1;
                    return error.FunctionNotFound;
                };
                const old_desc = cell.current.load(.acquire);
                const eff_ver = resolveEffectiveVersion(old_desc.code_version, sp.code_version, batch_code_version);
                validateCompatibleUpgradeReadOnly(self, old_desc, eff_ver, sp.contract) catch |err| {
                    self.total_rejections += 1;
                    self.total_batches_rejected += 1;
                    return err;
                };
                expected_old_versions[flat_i] = old_desc.code_version;
                resolved_versions[flat_i] = eff_ver;
                cell_kinds[flat_i] = old_desc.kind;
                cell_exported[flat_i] = old_desc.is_exported;
                flat_i += 1;
            }
        }
    }

    // Phase 2: Verify EACH module `.tbc` ONCE outside publish_lock into ONE refcounted `OwnedBcModule`.
    const expected_abi_opt: ?[32]u8 = if (self.attached_vm) |vi| vi.mod.abi_hash else null;
    var shared_mods: std.ArrayListUnmanaged(*OwnedBcModule) = .empty;
    errdefer {
        for (shared_mods.items) |bm| bm.release(self.allocator);
        shared_mods.deinit(self.allocator);
    }

    var swaps: std.ArrayListUnmanaged(StagedSlotSwap) = .empty;
    errdefer {
        for (swaps.items) |sw| _ = sw.new_desc.destroyOwned(self.allocator, &self.rt.gc);
        swaps.deinit(self.allocator);
    }

    var flat_i: usize = 0;
    for (modules) |m| {
        const owned_mod = self.allocator.create(OwnedBcModule) catch return error.OutOfMemory;
        var mod_appended = false;
        errdefer if (!mod_appended) self.allocator.destroy(owned_mod);

        owned_mod.* = .{
            .mod = bc.verifyAndPredecode(self.allocator, m.bytecode_bytes, expected_abi_opt) catch {
                recordBatchReject(self);
                return error.BytecodeVerificationFailed;
            },
        };
        errdefer if (!mod_appended) owned_mod.mod.deinit();

        self.total_bc_verifies += 1;
        shared_mods.append(self.allocator, owned_mod) catch return error.OutOfMemory;
        mod_appended = true;

        if (self.attached_vm) |vm_inst| {
            const mod_schema = r04_id.formatDigest(owned_mod.mod.static_schema_hash);
            if (owned_mod.mod.global_count != vm_inst.mod.global_count or
                !std.mem.eql(u8, &mod_schema, &self.static_state.schema_hash))
            {
                recordBatchReject(self);
                return error.DataMigrationForbidden;
            }
        }

        for (m.specs) |sp| {
            const p_idx: u32 = if (sp.bc_fn_id) |want_id|
                (owned_mod.mod.findFunctionIndex(want_id) orelse {
                    recordBatchReject(self);
                    return error.SymbolNotFound;
                })
            else
                sp.patch_fn_idx;

            if (p_idx >= owned_mod.mod.functions.len) {
                recordBatchReject(self);
                return error.ArityMismatch;
            }
            if (self.attached_vm) |vm_inst| {
                if (sp.function_id >= vm_inst.mod.functions.len or
                    owned_mod.mod.functions[p_idx].param_count != vm_inst.mod.functions[sp.function_id].param_count)
                {
                    recordBatchReject(self);
                    return error.ArityMismatch;
                }
            }

            const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
            errdefer self.allocator.destroy(new_desc);
            owned_mod.retain();
            new_desc.* = .{
                .function_id = sp.function_id,
                .code_version = resolved_versions[flat_i],
                .tier = .bytecode,
                .is_base = false,
                .kind = cell_kinds[flat_i],
                .is_exported = cell_exported[flat_i],
                .native_abi = .none,
                .signature_hash = copyDigest71(sp.contract.signature_hash) catch |err| {
                    owned_mod.release(self.allocator);
                    recordBatchReject(self);
                    return err;
                },
                .effect_hash = copyDigest71(sp.contract.effect_hash) catch |err| {
                    owned_mod.release(self.allocator);
                    recordBatchReject(self);
                    return err;
                },
                .capture_layout_hash = copyDigest71(sp.contract.capture_layout_hash) catch |err| {
                    owned_mod.release(self.allocator);
                    recordBatchReject(self);
                    return err;
                },
                .static_schema_hash = self.static_state.schema_hash,
                .bc_module = &owned_mod.mod,
                .bc_module_owned = owned_mod,
                .bc_fn_id = owned_mod.mod.functions[p_idx].function_id,
                .bc_fn_idx = p_idx,
            };
            swaps.append(self.allocator, .{
                .function_id = sp.function_id,
                .expected_old_version = expected_old_versions[flat_i],
                .new_desc = new_desc,
            }) catch {
                _ = new_desc.destroyOwned(self.allocator, &self.rt.gc);
                return error.OutOfMemory;
            };
            flat_i += 1;
        }
    }

    const tmeta_copy: ?[]u8 = if (tmeta_json_opt) |tm|
        (if (tm.len > 0) (self.allocator.dupe(u8, tm) catch return error.OutOfMemory) else null)
    else
        null;
    errdefer if (tmeta_copy) |tc| self.allocator.free(tc);

    const hooks_copy: []u32 = if (migration_hook_fn_ids.len > 0)
        (self.allocator.dupe(u32, migration_hook_fn_ids) catch return error.OutOfMemory)
    else
        &.{};
    errdefer if (hooks_copy.len > 0) self.allocator.free(hooks_copy);

    const owned_swaps = swaps.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
    errdefer {
        for (owned_swaps) |sw| _ = sw.new_desc.destroyOwned(self.allocator, &self.rt.gc);
        self.allocator.free(owned_swaps);
    }
    const owned_mods = shared_mods.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
    errdefer {
        for (owned_mods) |bm| bm.release(self.allocator);
        self.allocator.free(owned_mods);
    }

    const batch = self.allocator.create(StagedBatch) catch return error.OutOfMemory;
    errdefer self.allocator.destroy(batch);

    // Phase 3: Re-validate under publish_lock & store atomically in `pending_batch`.
    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;

    for (owned_swaps) |sw| {
        const cell = self.cells.get(sw.function_id) orelse {
            self.total_rejections += 1;
            self.total_batches_rejected += 1;
            return error.FunctionNotFound;
        };
        const cur = cell.current.load(.acquire);
        if (cur.code_version != sw.expected_old_version) {
            self.total_rejections += 1;
            self.total_batches_rejected += 1;
            return error.StaleCodeVersion;
        }
    }

    const bid = self.next_batch_id;
    self.next_batch_id += 1;
    batch.* = .{
        .batch_id = bid,
        .tier = .bytecode,
        .module_count = @intCast(modules.len),
        .swaps = owned_swaps,
        .shared_bc_mods = owned_mods,
        .shared_native_patches = &.{},
        .tmeta_json = tmeta_copy,
        .migration_hook_fn_ids = hooks_copy,
    };
    installPendingBatchLocked(self, batch);
    return bid;
}

/// Stage an atomic shared-host native hot-DLL/hot-SO batch into `pending_batch`.
/// Reads DLL bytes ONCE, checks SHA-256 ONCE, calls `openLibrary` ONCE, calls
/// `tsfg_hot_bind_host_api` + `tsfg_hot_bind_cell_map` ONCE, and shares ONE refcounted
/// `NativePatchHandle` across all target slots.
pub fn stageNativeDllBatch(
    self: *HotReloadRuntime,
    io: std.Io,
    dll_path: []const u8,
    expected_sha256: []const u8,
    cell_map: ?[]const u32,
    specs: []const BatchFnSpec,
    abi_hash: []const u8,
    target_triple: []const u8,
    batch_code_version: u64,
    module_count: u32,
    tmeta_json_opt: ?[]const u8,
) HotReloadError!u64 {
    if (self.stopped) return error.RuntimeStopped;
    checkNoDuplicateSpecs(self.allocator, specs) catch |err| {
        recordBatchReject(self);
        return err;
    };
    verifyEnvelopePreconditions(self, abi_hash, target_triple) catch |err| {
        recordBatchReject(self);
        return err;
    };

    const expected_old_versions = self.allocator.alloc(u64, specs.len) catch return error.OutOfMemory;
    defer self.allocator.free(expected_old_versions);
    const resolved_versions = self.allocator.alloc(u64, specs.len) catch return error.OutOfMemory;
    defer self.allocator.free(resolved_versions);
    const cell_kinds = self.allocator.alloc(types.FunctionKind, specs.len) catch return error.OutOfMemory;
    defer self.allocator.free(cell_kinds);
    const cell_exported = self.allocator.alloc(bool, specs.len) catch return error.OutOfMemory;
    defer self.allocator.free(cell_exported);

    // Phase 1: Pre-validate every function contract before touching the filesystem / loader.
    {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        for (specs, 0..) |sp, i| {
            if (sp.symbol_name == null or sp.symbol_name.?.len == 0) {
                self.total_rejections += 1;
                self.total_batches_rejected += 1;
                return error.SymbolNotFound;
            }
            const cell = self.cells.get(sp.function_id) orelse {
                self.total_rejections += 1;
                self.total_batches_rejected += 1;
                return error.FunctionNotFound;
            };
            const old_desc = cell.current.load(.acquire);
            const eff_ver = resolveEffectiveVersion(old_desc.code_version, sp.code_version, batch_code_version);
            validateCompatibleUpgradeReadOnly(self, old_desc, eff_ver, sp.contract) catch |err| {
                self.total_rejections += 1;
                self.total_batches_rejected += 1;
                return err;
            };
            expected_old_versions[i] = old_desc.code_version;
            resolved_versions[i] = eff_ver;
            cell_kinds[i] = old_desc.kind;
            cell_exported[i] = old_desc.is_exported;
        }
    }

    // Phase 2: Read DLL & verify SHA-256 ONCE.
    if (!r04_id.isValidDigest(expected_sha256)) {
        recordBatchReject(self);
        return error.DllDigestMismatch;
    }
    const dll_bytes = std.Io.Dir.cwd().readFileAlloc(io, dll_path, self.allocator, .limited(64 * 1024 * 1024)) catch {
        recordBatchReject(self);
        return error.LibraryLoadFailed;
    };
    defer self.allocator.free(dll_bytes);
    const actual_sha = r04_id.sha256Parts(&.{dll_bytes});
    if (!std.mem.eql(u8, &actual_sha, expected_sha256)) {
        recordBatchReject(self);
        return error.DllDigestMismatch;
    }

    // Phase 3: openLibrary ONCE and verify ABI / schema / host API bindings ONCE.
    const handle = platform.openLibrary(self.allocator, dll_path) orelse {
        recordBatchReject(self);
        return error.LibraryLoadFailed;
    };
    self.total_native_opens += 1;
    var owned_by_np = false;
    defer if (!owned_by_np) platform.closeLibrary(handle);

    const dll_abi_raw = platform.lookupSymbol(handle, "tsfg_aot_abi_hash") orelse {
        recordBatchReject(self);
        return error.AbiHandshakeMismatch;
    };
    const dll_schema_raw = platform.lookupSymbol(handle, "tsfg_aot_static_schema_hash") orelse {
        recordBatchReject(self);
        return error.DataMigrationForbidden;
    };
    const dll_gcnt_raw = platform.lookupSymbol(handle, "tsfg_aot_module_global_count") orelse {
        recordBatchReject(self);
        return error.DataMigrationForbidden;
    };
    const dll_abi_fn: vm.NativeAotStrMetaFn = @ptrCast(@alignCast(dll_abi_raw));
    const dll_schema_fn: vm.NativeAotStrMetaFn = @ptrCast(@alignCast(dll_schema_raw));
    const dll_gcnt_fn: vm.NativeAotModGlobalCountFn = @ptrCast(@alignCast(dll_gcnt_raw));

    if (self.attached_vm) |vm_inst| {
        const expected_abi = r04_id.formatDigest(vm_inst.mod.abi_hash);
        if (!std.mem.eql(u8, std.mem.span(dll_abi_fn()), &expected_abi)) {
            recordBatchReject(self);
            return error.AbiHandshakeMismatch;
        }
        if (dll_gcnt_fn() != vm_inst.mod.global_count or
            !std.mem.eql(u8, std.mem.span(dll_schema_fn()), &self.static_state.schema_hash))
        {
            recordBatchReject(self);
            return error.DataMigrationForbidden;
        }
    } else if (!std.mem.eql(u8, std.mem.span(dll_schema_fn()), &self.static_state.schema_hash)) {
        recordBatchReject(self);
        return error.DataMigrationForbidden;
    }

    const bind_host_raw = platform.lookupSymbol(handle, "tsfg_hot_bind_host_api") orelse {
        recordBatchReject(self);
        return error.AbiHandshakeMismatch;
    };
    const api = self.host_api orelse {
        recordBatchReject(self);
        return error.AbiHandshakeMismatch;
    };
    const BindHostFn = *const fn (*const rt_mod.TsfgHostApi) callconv(.c) i32;
    const bind_host_fn: BindHostFn = @ptrCast(@alignCast(bind_host_raw));
    if (bind_host_fn(api) != 0) {
        recordBatchReject(self);
        return error.AbiHandshakeMismatch;
    }
    if (platform.lookupSymbol(handle, "tsfg_hot_bind_cell_map")) |bind_map_raw| {
        const BindMapFn = *const fn (?[*]const u32, u32) callconv(.c) void;
        const bind_map_fn: BindMapFn = @ptrCast(@alignCast(bind_map_raw));
        if (cell_map) |cm| {
            bind_map_fn(if (cm.len > 0) cm.ptr else null, @intCast(cm.len));
        } else {
            bind_map_fn(null, 0);
        }
    }

    // Resolve ALL target symbols BEFORE constructing descriptors so missing symbol N fails cleanly.
    const fn_ptrs = self.allocator.alloc(types.TsfgHotNativeFn, specs.len) catch return error.OutOfMemory;
    defer self.allocator.free(fn_ptrs);
    for (specs, 0..) |sp, i| {
        const sym_z = sp.symbol_name.?;
        const fn_raw = platform.lookupSymbol(handle, sym_z.ptr) orelse {
            recordBatchReject(self);
            return error.SymbolNotFound;
        };
        fn_ptrs[i] = @ptrCast(@alignCast(fn_raw));
    }

    // Wrap the single library handle in ONE refcounted `NativePatchHandle`.
    const np = self.allocator.create(NativePatchHandle) catch return error.OutOfMemory;
    np.* = .{
        .handle = handle,
        .code_id = blk: {
            self.publish_lock.lock();
            defer self.publish_lock.unlock();
            const cid = self.next_code_id;
            self.next_code_id += 1;
            break :blk cid;
        },
        .code_version = resolved_versions[0],
        .has_stackmap = false,
        .aot_ctx = null,
        .aot_destroy = null,
    };
    owned_by_np = true;

    return buildAndStageNativeBatch(
        self,
        np,
        specs,
        fn_ptrs,
        expected_old_versions,
        resolved_versions,
        cell_kinds,
        cell_exported,
        module_count,
        tmeta_json_opt,
    );
}

fn buildAndStageNativeBatch(
    self: *HotReloadRuntime,
    np: *NativePatchHandle,
    specs: []const BatchFnSpec,
    fn_ptrs: []const types.TsfgHotNativeFn,
    expected_old_versions: []const u64,
    resolved_versions: []const u64,
    cell_kinds: []const types.FunctionKind,
    cell_exported: []const bool,
    module_count: u32,
    tmeta_json_opt: ?[]const u8,
) HotReloadError!u64 {
    var np_in_slice = false;
    errdefer if (!np_in_slice) {
        _ = np.release(self.allocator, &self.rt.gc);
    };

    const shared_nps = self.allocator.alloc(*NativePatchHandle, 1) catch return error.OutOfMemory;
    shared_nps[0] = np;
    np_in_slice = true;
    errdefer {
        _ = shared_nps[0].release(self.allocator, &self.rt.gc);
        self.allocator.free(shared_nps);
    }

    var swaps: std.ArrayListUnmanaged(StagedSlotSwap) = .empty;
    errdefer {
        for (swaps.items) |sw| _ = sw.new_desc.destroyOwned(self.allocator, &self.rt.gc);
        swaps.deinit(self.allocator);
    }

    for (specs, 0..) |sp, i| {
        const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(new_desc);
        np.retain();
        new_desc.* = .{
            .function_id = sp.function_id,
            .code_version = resolved_versions[i],
            .tier = .native,
            .is_base = false,
            .kind = cell_kinds[i],
            .is_exported = cell_exported[i],
            .native_abi = .unified_val,
            .signature_hash = copyDigest71(sp.contract.signature_hash) catch |err| {
                _ = np.release(self.allocator, &self.rt.gc);
                recordBatchReject(self);
                return err;
            },
            .effect_hash = copyDigest71(sp.contract.effect_hash) catch |err| {
                _ = np.release(self.allocator, &self.rt.gc);
                recordBatchReject(self);
                return err;
            },
            .capture_layout_hash = copyDigest71(sp.contract.capture_layout_hash) catch |err| {
                _ = np.release(self.allocator, &self.rt.gc);
                recordBatchReject(self);
                return err;
            },
            .static_schema_hash = self.static_state.schema_hash,
            .hot_native_entry = fn_ptrs[i],
            .native_patch = np,
        };
        swaps.append(self.allocator, .{
            .function_id = sp.function_id,
            .expected_old_version = expected_old_versions[i],
            .new_desc = new_desc,
        }) catch {
            _ = new_desc.destroyOwned(self.allocator, &self.rt.gc);
            return error.OutOfMemory;
        };
    }

    const owned_swaps = swaps.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
    errdefer {
        for (owned_swaps) |sw| _ = sw.new_desc.destroyOwned(self.allocator, &self.rt.gc);
        self.allocator.free(owned_swaps);
    }

    const tmeta_copy: ?[]u8 = if (tmeta_json_opt) |tm|
        (if (tm.len > 0) (self.allocator.dupe(u8, tm) catch return error.OutOfMemory) else null)
    else
        null;
    errdefer if (tmeta_copy) |tc| self.allocator.free(tc);

    const batch = self.allocator.create(StagedBatch) catch return error.OutOfMemory;
    errdefer self.allocator.destroy(batch);

    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;

    for (owned_swaps) |sw| {
        const cell = self.cells.get(sw.function_id) orelse {
            self.total_rejections += 1;
            self.total_batches_rejected += 1;
            return error.FunctionNotFound;
        };
        if (cell.current.load(.acquire).code_version != sw.expected_old_version) {
            self.total_rejections += 1;
            self.total_batches_rejected += 1;
            return error.StaleCodeVersion;
        }
    }

    const bid = self.next_batch_id;
    self.next_batch_id += 1;
    batch.* = .{
        .batch_id = bid,
        .tier = .native,
        .module_count = if (module_count == 0) 1 else module_count,
        .swaps = owned_swaps,
        .shared_bc_mods = &.{},
        .shared_native_patches = shared_nps,
        .tmeta_json = tmeta_copy,
        .migration_hook_fn_ids = &.{},
    };
    installPendingBatchLocked(self, batch);
    return bid;
}

/// Stage an in-process native function batch (all functions share ONE refcounted `NativePatchHandle`).
pub fn stageInProcessNativeBatch(
    self: *HotReloadRuntime,
    specs: []const BatchFnSpec,
    batch_code_version: u64,
    module_count: u32,
    tmeta_json_opt: ?[]const u8,
) HotReloadError!u64 {
    if (self.stopped) return error.RuntimeStopped;
    checkNoDuplicateSpecs(self.allocator, specs) catch |err| {
        recordBatchReject(self);
        return err;
    };

    const expected_old_versions = self.allocator.alloc(u64, specs.len) catch return error.OutOfMemory;
    defer self.allocator.free(expected_old_versions);
    const resolved_versions = self.allocator.alloc(u64, specs.len) catch return error.OutOfMemory;
    defer self.allocator.free(resolved_versions);
    const cell_kinds = self.allocator.alloc(types.FunctionKind, specs.len) catch return error.OutOfMemory;
    defer self.allocator.free(cell_kinds);
    const cell_exported = self.allocator.alloc(bool, specs.len) catch return error.OutOfMemory;
    defer self.allocator.free(cell_exported);
    const fn_ptrs = self.allocator.alloc(types.TsfgHotNativeFn, specs.len) catch return error.OutOfMemory;
    defer self.allocator.free(fn_ptrs);

    {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        for (specs, 0..) |sp, i| {
            const entry = sp.native_entry orelse {
                self.total_rejections += 1;
                self.total_batches_rejected += 1;
                return error.SymbolNotFound;
            };
            const cell = self.cells.get(sp.function_id) orelse {
                self.total_rejections += 1;
                self.total_batches_rejected += 1;
                return error.FunctionNotFound;
            };
            const old_desc = cell.current.load(.acquire);
            const eff_ver = resolveEffectiveVersion(old_desc.code_version, sp.code_version, batch_code_version);
            validateCompatibleUpgradeReadOnly(self, old_desc, eff_ver, sp.contract) catch |err| {
                self.total_rejections += 1;
                self.total_batches_rejected += 1;
                return err;
            };
            expected_old_versions[i] = old_desc.code_version;
            resolved_versions[i] = eff_ver;
            cell_kinds[i] = old_desc.kind;
            cell_exported[i] = old_desc.is_exported;
            fn_ptrs[i] = entry;
        }
    }

    const np = self.allocator.create(NativePatchHandle) catch return error.OutOfMemory;
    np.* = .{
        .handle = null,
        .code_id = blk: {
            self.publish_lock.lock();
            defer self.publish_lock.unlock();
            const cid = self.next_code_id;
            self.next_code_id += 1;
            break :blk cid;
        },
        .code_version = resolved_versions[0],
        .has_stackmap = false,
    };

    return buildAndStageNativeBatch(
        self,
        np,
        specs,
        fn_ptrs,
        expected_old_versions,
        resolved_versions,
        cell_kinds,
        cell_exported,
        module_count,
        tmeta_json_opt,
    );
}

/// Discard any staged uncommitted `pending_batch` cleanly (zero leaks).
pub fn discardPendingBatch(self: *HotReloadRuntime) bool {
    if (!self.has_pending_batch.load(.monotonic)) return false;
    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    const pb = self.pending_batch orelse {
        self.has_pending_batch.store(false, .release);
        return false;
    };
    self.pending_batch = null;
    self.has_pending_batch.store(false, .release);
    pb.deinit(self.allocator, &self.rt.gc);
    return true;
}

/// Frame-End Quiescent Commit:
///   - Steady-state (`has_pending_batch == false`): 1 relaxed/monotonic load, 0 mutexes, 0 allocs.
///   - Non-quiescent (active execution or active cell leases): returns `error.ExecutionBusy`
///     while keeping `pending_batch` intact for the next quiescent frame-end commit!
///   - Quiescent: runs optional ECS schema migration hook, pre-reserves all history/retired slots
///     for infallible commit, advances `global_epoch` ONCE, flips all staged `FunctionCell.current`
///     pointers atomically under ONE `publish_lock`, invokes optional topological migration hooks,
///     releases batch refcounts, and reclaims retired descriptors/DLLs!
pub fn commitPendingBatch(self: *HotReloadRuntime, caller_quiescent: bool) HotReloadError!BatchCommitStats {
    if (!self.has_pending_batch.load(.monotonic)) {
        const ep = self.global_epoch.load(.monotonic);
        return .{ .epoch_before = ep, .epoch_after = ep };
    }
    if (!caller_quiescent) return error.ExecutionBusy;
    if (self.unified_call_depth > 0) return error.ExecutionBusy;
    if (self.aot_cur_depth_ptr) |dp| {
        if (dp.* > 0) return error.ExecutionBusy;
    }
    if (self.attached_vm) |vi| {
        if (vi.depth > 0) return error.ExecutionBusy;
    }

    var committed_batch: ?*StagedBatch = null;
    var epoch_before: u64 = 0;
    var epoch_after: u64 = 0;
    var ecs_migrated: u32 = 0;
    var fn_count: u32 = 0;
    var mod_count: u32 = 0;
    var batch_id: u64 = 0;

    {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;

        const batch = self.pending_batch orelse {
            self.has_pending_batch.store(false, .release);
            const ep = self.global_epoch.load(.acquire);
            return .{ .epoch_before = ep, .epoch_after = ep };
        };

        // Re-check all target cells: active leases must be 0, cells must exist and match expected versions.
        for (batch.swaps) |sw| {
            const cell = self.cells.get(sw.function_id) orelse return error.FunctionNotFound;
            const cur = cell.current.load(.acquire);
            if (cur.active_frames.load(.acquire) > 0) return error.ExecutionBusy;
            if (cur.code_version != sw.expected_old_version) return error.StaleCodeVersion;
        }

        // Pre-reserve ALL capacity before running migration or flipping any pointer so commit is 100% infallible!
        self.retired.ensureUnusedCapacity(self.allocator, batch.swaps.len) catch return error.OutOfMemory;
        if (self.max_rollback_depth > 0) {
            for (batch.swaps) |sw| {
                const cell = self.cells.get(sw.function_id).?;
                cell.history.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
            }
        }

        // Run optional ECS schema migration hook BEFORE flipping function pointers (fail-closed!).
        if (batch.tmeta_json) |tmeta| {
            if (self.ecs_migration_hook) |hook| {
                ecs_migrated = try hook.migrate_fn(hook.ctx, batch.batch_id, tmeta);
            }
        }

        // INFALLIBLE atomic publish across all functions in the batch!
        epoch_before = self.global_epoch.load(.acquire);
        epoch_after = self.global_epoch.fetchAdd(1, .acq_rel) + 1;
        batch_id = batch.batch_id;
        fn_count = @intCast(batch.swaps.len);
        mod_count = batch.module_count;

        self.pending_batch = null;
        self.has_pending_batch.store(false, .release);

        for (batch.swaps) |sw| {
            const cell = self.cells.get(sw.function_id).?;
            const old_desc = cell.current.load(.acquire);
            if (self.max_rollback_depth > 0) {
                cell.history.appendAssumeCapacity(old_desc);
                while (cell.history.items.len > self.max_rollback_depth) {
                    const evicted = cell.history.orderedRemove(0);
                    evicted.retired_epoch = epoch_after;
                    evicted.retired = true;
                    self.retired.appendAssumeCapacity(evicted);
                }
            } else {
                old_desc.retired_epoch = epoch_after;
                old_desc.retired = true;
                self.retired.appendAssumeCapacity(old_desc);
            }
            cell.current.store(sw.new_desc, .release);
            cross_tier.mirrorToAttachedVmLocked(self, sw.function_id, sw.new_desc);
            self.total_publishes += 1;
            self.total_patches += 1;
        }
        if (self.attached_vm) |vi| {
            vi.invalidateInlineCaches();
        }
        self.total_batches_committed += 1;
        committed_batch = batch;
    }

    const batch = committed_batch.?;
    // Run optional idempotent post-commit topological migration hooks outside publish_lock.
    for (batch.migration_hook_fn_ids) |hook_fid| {
        _ = self.invokeVal(hook_fid, null, &.{}) catch {};
    }

    // Release batch container's own refcount (live SlotDescriptors retain their shared handles!).
    batch.deinitAfterCommit(self.allocator, &self.rt.gc);
    const rec = reclaim.reclaimRetired(self);

    return .{
        .batch_id = batch_id,
        .epoch_before = epoch_before,
        .epoch_after = epoch_after,
        .functions_committed = fn_count,
        .modules_committed = mod_count,
        .ecs_components_migrated = ecs_migrated,
        .reclaimed_descriptors = rec.reclaimed_descriptors,
        .unloaded_dlls = rec.unloaded_dlls,
        .deferred_active = rec.deferred_active,
    };
}
