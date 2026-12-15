// SPDX-License-Identifier: MIT
//! Unified R09 `HotReloadRuntime` coordinator managing `FunctionCell` tables, VTables,
//! GC-rooted closures, dynamic closure cells, VM attachment, and delegating cross-tier
//! execution, publishing, DLL lifecycle, rollback/reclamation, and schema migration.
const std = @import("std");
const r04_id = @import("../identity.zig");
const proto = @import("../protocols.zig");
const bc = @import("../tsfg-bytecode.zig");
const vm = @import("../tsfg-vm.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const types = @import("types.zig");
const cross_tier = @import("cross-tier.zig");
const publish_cell = @import("publish-cell.zig");
const dll_lifecycle = @import("dll-lifecycle.zig");
const reclaim = @import("reclaim.zig");
const schema_migrate = @import("schema-migrate.zig");
const batch_publish = @import("batch-publish.zig");
const tpak_loader = @import("tpak-loader.zig");

const HotReloadError = types.HotReloadError;
const FunctionKind = types.FunctionKind;
const TsfgVal = types.TsfgVal;
const TsfgHotNativeFn = types.TsfgHotNativeFn;
const NativeI32Fn = types.NativeI32Fn;
const SpinLock = types.SpinLock;
const NativePatchHandle = types.NativePatchHandle;
const OwnedBcModule = types.OwnedBcModule;
const SlotDescriptor = types.SlotDescriptor;
const SlotLease = types.SlotLease;
const FunctionContract = types.FunctionContract;
const ZERO_DIGEST = types.ZERO_DIGEST;
const copyDigest71 = types.copyDigest71;
const HotClosure = types.HotClosure;
const HotRootState = types.HotRootState;
const StaticStateBlock = types.StaticStateBlock;
const SlotCopyMapping = types.SlotCopyMapping;
const SlotDefaultTyped = types.SlotDefaultTyped;
const ModuleReloadTx = types.ModuleReloadTx;
const BatchFnSpec = types.BatchFnSpec;
const BytecodeModuleBatchInput = types.BytecodeModuleBatchInput;
const StagedBatch = types.StagedBatch;
const EcsMigrationHook = types.EcsMigrationHook;
const BatchCommitStats = types.BatchCommitStats;
const CallOutcome = types.CallOutcome;
const ValCallOutcome = types.ValCallOutcome;
const RollbackOutcome = types.RollbackOutcome;
const ReclaimStats = types.ReclaimStats;
const FunctionCell = types.FunctionCell;
const HotValVmBridge = cross_tier.HotValVmBridge;

/// Unified R09 Hot-Reload Runtime managing FunctionCells, VTable dispatch, Live Closures,
/// Epoch Reclamation, All 4 Cross-Tier Directions, and Explicit Transactional Module Reload.
pub const HotReloadRuntime = struct {
    allocator: std.mem.Allocator,
    rt: *rt_mod.R06Runtime,
    caps: rt_mod.CapabilityTable,
    roots: *HotRootState,
    cells: std.AutoHashMapUnmanaged(u32, *FunctionCell) = .empty,
    vtables: std.AutoHashMapUnmanaged(u64, []u32) = .empty,
    retired: std.ArrayListUnmanaged(*SlotDescriptor) = .empty,
    /// Owned migrated base modules (retained while closures in attached_vm may reference them).
    owned_migrated_mods: std.ArrayListUnmanaged(*OwnedBcModule) = .empty,
    /// Pre-M2 bridge contexts allowing attached_vm intra-VM calls to enter `.unified_val` cells.
    hot_val_bridges: std.AutoHashMapUnmanaged(u32, *HotValVmBridge) = .empty,
    static_state: StaticStateBlock,
    active_tx: ?ModuleReloadTx = null,
    /// Staged atomic `BatchReloadTx` waiting for frame-end quiescent commit (`commitPendingBatch`).
    pending_batch: ?*StagedBatch = null,
    /// Relaxed fast-path flag checked on steady-state frames (0 mutexes, 0 allocations).
    has_pending_batch: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    next_batch_id: u64 = 1,
    /// Optional ECS dual-layer schema migration hook invoked at frame-end commit before pointer flip.
    ecs_migration_hook: ?EcsMigrationHook = null,
    /// Signed production `.tpak` cold-mount & dual-slot rollback state (Phase 6 S12).
    tpak: tpak_loader.TpakManager = .{},
    /// Wasm32 `__indirect_function_table` retired/free slot allocator for Web Tier-2 hot-reload.
    web_table_slots: types.WebTableSlotAllocator = .{},
    publish_lock: SpinLock = .{},
    global_epoch: @import("../tsfg-platform.zig").AtomicU64 = @import("../tsfg-platform.zig").AtomicU64.init(1),
    next_code_id: u64 = 5000,
    max_rollback_depth: u32 = 0,
    /// Optional host engine handle passed as `eng` to `TsfgHotNativeFn` (defaults to `self`).
    engine_handle: ?*anyopaque = null,
    /// Optional shared-host C-ABI runtime function table bound into shared-host hot-patch DLLs.
    host_api: ?*const rt_mod.TsfgHostApi = null,
    /// Optional pointer to host engine's active AOT call depth (`&eng.aot.cur_depth`) so
    /// direct C->AOT->hot_fn calls never mistake an active AOT call for an outer reset boundary.
    aot_cur_depth_ptr: ?*const u32 = null,
    /// Re-entrancy nesting counter for `.unified_val` native calls on `engine_handle`.
    unified_call_depth: u32 = 0,
    /// Owning `NativePatchHandle` of the currently executing `.unified_val` hot-patch DLL frame,
    /// retained by dynamically allocated post-start closures to prevent DLL-unload UAF.
    active_native_patch: ?*NativePatchHandle = null,
    next_dynamic_cell_id: u32 = 0x1000_0000,
    /// Optional attached `VmInstance` for `--serve` / `TsfgEngine` unified hot dispatch.
    /// Integration seam: pre-M2 `VmInstance.hot_slots` mirrors non-owning entry views from `cells`.
    attached_vm: ?*vm.VmInstance = null,
    attached_abi_hash: [71]u8 = ZERO_DIGEST,
    has_attached_abi: bool = false,
    stopped: bool = false,
    total_reclaimed: u64 = 0,
    total_dlls_unloaded: u64 = 0,
    total_publishes: u64 = 0,
    total_patches: u64 = 0,
    total_rejections: u64 = 0,
    total_rollbacks: u64 = 0,
    total_batches_staged: u64 = 0,
    total_batches_committed: u64 = 0,
    total_batches_rejected: u64 = 0,
    total_bc_verifies: u64 = 0,
    total_native_opens: u64 = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        rt: *rt_mod.R06Runtime,
        initial_schema_hash: []const u8,
        initial_static_values: []const i64,
    ) HotReloadError!HotReloadRuntime {
        const state = try StaticStateBlock.init(allocator, initial_schema_hash, 1, initial_static_values);
        errdefer {
            var tmp = state;
            tmp.deinit();
        }
        const roots = allocator.create(HotRootState) catch return error.OutOfMemory;
        errdefer allocator.destroy(roots);
        roots.* = .{ .allocator = allocator };
        rt.gc.registerHandleHook(.{
            .ctx = roots,
            .visit_fn = &HotRootState.visitRoots,
        }) catch return error.OutOfMemory;
        return .{
            .allocator = allocator,
            .rt = rt,
            .caps = rt_mod.CapabilityTable.init(allocator),
            .roots = roots,
            .static_state = state,
        };
    }

    pub fn stop(self: *HotReloadRuntime) void {
        self.publish_lock.lock();
        self.stopped = true;
        if (self.active_tx) |*tx| {
            tx.freeStaged(self.allocator);
            self.active_tx = null;
        }
        if (self.pending_batch) |pb| {
            pb.deinit(self.allocator, &self.rt.gc);
            self.pending_batch = null;
        }
        self.has_pending_batch.store(false, .release);
        self.publish_lock.unlock();
        _ = self.reclaimRetired();
    }

    pub fn deinit(self: *HotReloadRuntime) void {
        self.stopped = true;
        self.rt.gc.unregisterHandleHook(self.roots);

        if (self.active_tx) |*tx| {
            tx.freeStaged(self.allocator);
            self.active_tx = null;
        }
        if (self.pending_batch) |pb| {
            pb.deinit(self.allocator, &self.rt.gc);
            self.pending_batch = null;
        }
        self.has_pending_batch.store(false, .release);
        self.tpak.deinit(self);
        self.web_table_slots.deinit(self.allocator);
        // Reclaim all retired descriptors & unload their DLLs
        for (self.retired.items) |desc| {
            if (desc.destroyOwned(self.allocator, &self.rt.gc)) {
                self.total_dlls_unloaded += 1;
            }
            self.total_reclaimed += 1;
        }
        self.retired.deinit(self.allocator);

        // Destroy all active cells, their rollback history, & unload remaining DLLs on exit
        var it = self.cells.valueIterator();
        while (it.next()) |cell_ptr| {
            const cell = cell_ptr.*;
            for (cell.history.items) |hdesc| {
                _ = hdesc.destroyOwned(self.allocator, &self.rt.gc);
            }
            cell.history.deinit(self.allocator);
            const desc = cell.current.load(.acquire);
            _ = desc.destroyOwned(self.allocator, &self.rt.gc);
            self.allocator.destroy(cell);
        }
        self.cells.deinit(self.allocator);

        var vt_it = self.vtables.valueIterator();
        while (vt_it.next()) |slots_ptr| {
            self.allocator.free(slots_ptr.*);
        }
        self.vtables.deinit(self.allocator);

        for (self.owned_migrated_mods.items) |om| {
            om.release(self.allocator);
        }
        self.owned_migrated_mods.deinit(self.allocator);

        var br_it = self.hot_val_bridges.valueIterator();
        while (br_it.next()) |bp| {
            self.allocator.destroy(bp.*);
        }
        self.hot_val_bridges.deinit(self.allocator);

        self.roots.deinit();
        self.caps.deinit();
        self.static_state.deinit();
    }

    pub fn setRollbackHistoryDepth(self: *HotReloadRuntime, depth: u32) void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        self.max_rollback_depth = depth;
    }

    pub fn setEngineHandle(self: *HotReloadRuntime, handle: ?*anyopaque) void {
        self.engine_handle = handle;
    }

    pub fn setHostApi(self: *HotReloadRuntime, api: ?*const rt_mod.TsfgHostApi) void {
        self.host_api = api;
    }

    pub fn setAotCurDepthPtr(self: *HotReloadRuntime, ptr: ?*const u32) void {
        self.aot_cur_depth_ptr = ptr;
    }

    /// Register (or deduplicate by `entry` pointer) a dynamically allocated native closure
    /// helper (e.g. post-start lambda inside a hot-patch DLL), retaining the currently active
    /// `NativePatchHandle` so the owning DLL is NEVER unloaded while any live closure references it.
    pub fn registerOrReuseDynamicHotNative(self: *HotReloadRuntime, entry: TsfgHotNativeFn) HotReloadError!u32 {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;

        // Deduplicate by raw function entry pointer among existing dynamic cells
        var it = self.cells.iterator();
        while (it.next()) |kv| {
            if (kv.key_ptr.* >= 0x1000_0000) {
                const cur = kv.value_ptr.*.current.load(.acquire);
                if (cur.tier == .native and cur.native_abi == .unified_val and cur.hot_native_entry == entry) {
                    return kv.key_ptr.*;
                }
            }
        }

        const id = self.next_dynamic_cell_id;
        self.next_dynamic_cell_id +%= 1;
        if (self.next_dynamic_cell_id < 0x1000_0000 or self.next_dynamic_cell_id >= 0x7FFF_0000) {
            self.next_dynamic_cell_id = 0x1000_0000;
        }

        const owned_np = self.active_native_patch;
        if (owned_np) |np| np.retain();
        errdefer if (owned_np) |np| {
            _ = np.release(self.allocator, &self.rt.gc);
        };

        const desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(desc);
        desc.* = .{
            .function_id = id,
            .code_version = 1,
            .tier = .native,
            .kind = .closure,
            .is_exported = false,
            .native_abi = .unified_val,
            .signature_hash = ZERO_DIGEST,
            .effect_hash = ZERO_DIGEST,
            .capture_layout_hash = ZERO_DIGEST,
            .static_schema_hash = self.static_state.schema_hash,
            .hot_native_entry = entry,
            .native_patch = owned_np,
        };
        try publish_cell.insertNewCellLocked(self, id, .closure, false, "", desc);
        return id;
    }

    pub fn registerDynamicHotNative(self: *HotReloadRuntime, function_id: u32, entry: TsfgHotNativeFn) HotReloadError!void {
        _ = function_id;
        _ = try self.registerOrReuseDynamicHotNative(entry);
    }

    fn findOwnedBcModuleLocked(self: *const HotReloadRuntime, mod_ptr: *const bc.VerifiedModule) ?*OwnedBcModule {
        var it = self.cells.iterator();
        while (it.next()) |kv| {
            const cell = kv.value_ptr.*;
            if (cell.current.load(.acquire).bc_module_owned) |bm| {
                if (&bm.mod == mod_ptr) return bm;
            }
            for (cell.history.items) |hd| {
                if (hd.bc_module_owned) |bm| {
                    if (&bm.mod == mod_ptr) return bm;
                }
            }
        }
        for (self.retired.items) |rd| {
            if (rd.bc_module_owned) |bm| {
                if (&bm.mod == mod_ptr) return bm;
            }
        }
        return null;
    }

    /// Register (or deduplicate by `(mod_ptr, local_fn_idx)`) a dynamically allocated
    /// `patch_bytecode` closure helper in the non-colliding `>= 0x1000_0000` cell namespace,
    /// retaining its owning `*OwnedBcModule` so cross-tier `patch_native -> patch_bytecode`
    /// closure calls NEVER collide with base cell IDs `0..N-1` or trigger UAF.
    pub fn registerOrReuseDynamicHotBytecode(
        self: *HotReloadRuntime,
        mod_ptr: *const bc.VerifiedModule,
        local_fn_idx: u32,
    ) HotReloadError!u32 {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        if (local_fn_idx >= mod_ptr.functions.len) return error.FunctionNotFound;

        var it = self.cells.iterator();
        while (it.next()) |kv| {
            if (kv.key_ptr.* >= 0x1000_0000) {
                const cur = kv.value_ptr.*.current.load(.acquire);
                if (cur.tier == .bytecode and cur.bc_module == mod_ptr and cur.bc_fn_idx == local_fn_idx) {
                    return kv.key_ptr.*;
                }
            }
        }

        const id = self.next_dynamic_cell_id;
        self.next_dynamic_cell_id +%= 1;
        if (self.next_dynamic_cell_id < 0x1000_0000 or self.next_dynamic_cell_id >= 0x7FFF_0000) {
            self.next_dynamic_cell_id = 0x1000_0000;
        }

        const owned_bm = self.findOwnedBcModuleLocked(mod_ptr);
        if (owned_bm) |bm| bm.retain();
        errdefer if (owned_bm) |bm| bm.release(self.allocator);

        const desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(desc);
        desc.* = .{
            .function_id = id,
            .code_version = mod_ptr.code_version,
            .tier = .bytecode,
            .is_base = false,
            .kind = .closure,
            .is_exported = false,
            .native_abi = .none,
            .signature_hash = ZERO_DIGEST,
            .effect_hash = ZERO_DIGEST,
            .capture_layout_hash = ZERO_DIGEST,
            .static_schema_hash = self.static_state.schema_hash,
            .bc_module = mod_ptr,
            .bc_module_owned = owned_bm,
            .bc_fn_id = mod_ptr.functions[local_fn_idx].function_id,
            .bc_fn_idx = local_fn_idx,
        };
        try publish_cell.insertNewCellLocked(self, id, .closure, false, "", desc);
        return id;
    }

    fn vmRegisterDynamicBcClosure(
        ctx: *anyopaque,
        mod_ptr: *const bc.VerifiedModule,
        local_fn_idx: u32,
    ) ?u32 {
        const self: *HotReloadRuntime = @ptrCast(@alignCast(ctx));
        return self.registerOrReuseDynamicHotBytecode(mod_ptr, local_fn_idx) catch null;
    }

    pub fn dispatchVmHotCell(
        self: *HotReloadRuntime,
        vm_inst: *vm.VmInstance,
        cell_id: u32,
        env_obj: ?*gc_mod.GcObject,
        args: []const vm.TypedVal,
        is_explicit_hot: bool,
    ) vm.HotDispatchResult {
        return cross_tier.vmHotDispatchHook(self, vm_inst, cell_id, env_obj, args, is_explicit_hot);
    }

    pub fn detachVmInstance(self: *HotReloadRuntime) void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.attached_vm) |vm_inst| {
            vm_inst.hot_dispatch_hook = null;
            self.attached_vm = null;
        }
    }

    /// Attach a `VmInstance` to this `HotReloadRuntime` so `--serve` and `TsfgEngine`
    /// manage ALL exported functions, internal helpers, methods, and closures through `self.cells`.
    pub fn attachVmInstance(self: *HotReloadRuntime, vm_inst: *vm.VmInstance, abi_hash_opt: ?[]const u8) HotReloadError!void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        if (self.attached_vm) |prev_vm| {
            if (prev_vm != vm_inst) prev_vm.hot_dispatch_hook = null;
        }
        self.attached_vm = vm_inst;
        vm_inst.hot_dispatch_hook = .{
            .ctx = self,
            .dispatch_fn = &cross_tier.vmHotDispatchHook,
            .register_bc_closure_fn = &vmRegisterDynamicBcClosure,
        };
        if (abi_hash_opt) |ah| {
            if (ah.len == 71) {
                @memcpy(&self.attached_abi_hash, ah);
                self.has_attached_abi = true;
            }
        } else {
            self.attached_abi_hash = r04_id.formatDigest(vm_inst.mod.abi_hash);
            self.has_attached_abi = true;
        }
        // Sync static_state schema hash from module if still at default zero digest
        const mod_schema = r04_id.formatDigest(vm_inst.mod.static_schema_hash);
        if (std.mem.eql(u8, &self.static_state.schema_hash, &ZERO_DIGEST)) {
            self.static_state.schema_hash = mod_schema;
        }
        if (self.static_state.values.len != vm_inst.mod.global_count) {
            const new_vals = self.allocator.alloc(i64, vm_inst.mod.global_count) catch return error.OutOfMemory;
            @memset(new_vals, 0);
            self.allocator.free(self.static_state.values);
            self.static_state.values = new_vals;
        }
    }

    // ========================================================================
    // Static State Helpers (Shared Across VM & Native Tiers!)
    // ========================================================================
    pub fn getStaticI64(self: *const HotReloadRuntime, slot: usize) i64 {
        if (slot >= self.static_state.values.len) return 0;
        return self.static_state.values[slot];
    }

    pub fn setStaticI64(self: *HotReloadRuntime, slot: usize, val: i64) void {
        if (slot < self.static_state.values.len) {
            self.static_state.values[slot] = val;
        }
    }

    pub fn setStaticVal(self: *HotReloadRuntime, slot: usize, val: TsfgVal) HotReloadError!void {
        while (self.roots.static_typed.items.len <= slot) {
            self.roots.static_typed.append(self.allocator, TsfgVal.undef()) catch return error.OutOfMemory;
        }
        self.roots.static_typed.items[slot] = val;
    }

    pub fn getStaticVal(self: *const HotReloadRuntime, slot: usize) TsfgVal {
        if (slot >= self.roots.static_typed.items.len) return TsfgVal.undef();
        return self.roots.static_typed.items[slot];
    }

    // ========================================================================
    // Class VTable Registry (VTable slots map to FunctionId -> FunctionCell!)
    // ========================================================================
    pub fn registerClassVTable(self: *HotReloadRuntime, type_id: u64, slot_fn_ids: []const u32) HotReloadError!void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        const copy = self.allocator.dupe(u32, slot_fn_ids) catch return error.OutOfMemory;
        if (self.vtables.fetchRemove(type_id)) |old| {
            self.allocator.free(old.value);
        }
        self.vtables.put(self.allocator, type_id, copy) catch {
            self.allocator.free(copy);
            return error.OutOfMemory;
        };
    }

    pub fn resolveVTableSlot(self: *HotReloadRuntime, type_id: u64, vtable_slot: u32) HotReloadError!u32 {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        const slots = self.vtables.get(type_id) orelse return error.VTableNotFound;
        if (vtable_slot >= slots.len) return error.VTableSlotOutOfBounds;
        return slots[vtable_slot];
    }

    // ========================================================================
    // GC-Rooted Closure Allocation & Invocation (NEVER stores code pointers!)
    // ========================================================================
    pub fn createClosure(
        self: *HotReloadRuntime,
        function_id: u32,
        env_obj: ?*gc_mod.GcObject,
        capture_layout_hash: []const u8,
    ) HotReloadError!u32 {
        const cap = try copyDigest71(capture_layout_hash);
        const cl = HotClosure{
            .function_id = function_id,
            .env_obj = env_obj,
            .env_handle = null,
            .capture_layout_hash = cap,
        };
        const id: u32 = @intCast(self.roots.closures.items.len);
        self.roots.closures.append(self.allocator, cl) catch return error.OutOfMemory;
        return id;
    }

    pub fn getClosureEnv(self: *const HotReloadRuntime, closure_id: u32) HotReloadError!?*gc_mod.GcObject {
        if (closure_id >= self.roots.closures.items.len) return error.ClosureNotFound;
        return self.roots.closures.items[closure_id].env_obj;
    }

    // ========================================================================
    // Lease Acquisition & Full Cross-Tier Invocation
    // ========================================================================
    /// Acquire an atomic, immutable `SlotLease` for `function_id`.
    /// Callers may hold this lease across delayed execution; the descriptor's
    /// native DLL / bytecode / GC stackmaps remain pinned until `lease.release()`.
    pub fn acquireLease(self: *HotReloadRuntime, function_id: u32) HotReloadError!SlotLease {
        self.publish_lock.lock();
        const cell = self.cells.get(function_id) orelse {
            self.publish_lock.unlock();
            return error.FunctionNotFound;
        };
        const desc = cell.current.load(.acquire);
        _ = desc.active_frames.fetchAdd(1, .acq_rel);
        self.publish_lock.unlock();
        return .{ .desc = desc };
    }

    pub fn invokeWithLeaseVal(
        self: *HotReloadRuntime,
        lease: SlotLease,
        env_obj: ?*gc_mod.GcObject,
        args: []const TsfgVal,
        limits: vm.RequestLimits,
        out_str_utf8: ?*std.ArrayListUnmanaged(u8),
    ) ValCallOutcome {
        return cross_tier.invokeWithLeaseVal(self, lease, env_obj, args, limits, out_str_utf8);
    }

    pub fn invokeWithLease(self: *HotReloadRuntime, lease: SlotLease, arg0: i32, arg1: i32) CallOutcome {
        return cross_tier.invokeWithLease(self, lease, arg0, arg1);
    }

    /// Standard typed call through FunctionCell: atomically acquires lease, executes, releases lease.
    pub fn invokeVal(
        self: *HotReloadRuntime,
        function_id: u32,
        env_obj: ?*gc_mod.GcObject,
        args: []const TsfgVal,
    ) HotReloadError!ValCallOutcome {
        return self.invokeValWithLimits(function_id, env_obj, args, .{});
    }

    pub fn invokeValWithLimits(
        self: *HotReloadRuntime,
        function_id: u32,
        env_obj: ?*gc_mod.GcObject,
        args: []const TsfgVal,
        limits: vm.RequestLimits,
    ) HotReloadError!ValCallOutcome {
        var lease = try self.acquireLease(function_id);
        defer lease.release();
        return self.invokeWithLeaseVal(lease, env_obj, args, limits, null);
    }

    /// Full-featured VM-aware call through FunctionCell (used by `tsfg-runtime --serve` & debug hooks).
    pub fn invokeVmFunction(
        self: *HotReloadRuntime,
        function_id: u32,
        typed_args: []const vm.TypedVal,
        limits: vm.RequestLimits,
        out_str_utf8: ?*std.ArrayListUnmanaged(u8),
    ) HotReloadError!ValCallOutcome {
        var lease = try self.acquireLease(function_id);
        defer lease.release();
        var vargs: [64]TsfgVal = undefined;
        const n = @min(typed_args.len, 64);
        for (0..n) |i| {
            vargs[i] = TsfgVal.fromTypedVal(typed_args[i]);
        }
        return self.invokeWithLeaseVal(lease, null, vargs[0..n], limits, out_str_utf8);
    }

    /// Unified C-ABI hot-reload dispatch matching frozen `tsfg_rt_call_hot` semantics:
    /// acquires `SlotLease`, executes target function (Native or Bytecode), releases lease.
    /// Returns 0 on success, >0 on trap/exception/not-found.
    pub fn callHot(
        self: *HotReloadRuntime,
        fn_id: u32,
        env_obj: ?*anyopaque,
        args: []const TsfgVal,
        out_val: *TsfgVal,
    ) i32 {
        const env_gc: ?*gc_mod.GcObject = if (env_obj) |p| @ptrCast(@alignCast(p)) else null;
        const res = self.invokeVal(fn_id, env_gc, args) catch return 7;
        out_val.* = res.value;
        if (res.status != .ok) {
            return if (res.trap_code != 0) res.trap_code else @intFromEnum(res.status);
        }
        return 0;
    }

    /// C-ABI callable trampoline for `TsfgHotNativeFn` callers to invoke another `FunctionCell`.
    pub fn callHotC(
        raw_hr: ?*anyopaque,
        fn_id: u32,
        env_obj: ?*anyopaque,
        args: ?[*]const TsfgVal,
        argc: u32,
        out_val: *TsfgVal,
    ) callconv(.c) i32 {
        const hr: *HotReloadRuntime = @ptrCast(@alignCast(raw_hr orelse return 7));
        const slice: []const TsfgVal = if (args) |p| p[0..argc] else &.{};
        return hr.callHot(fn_id, env_obj, slice, out_val);
    }

    /// Standard call through FunctionCell: atomically acquires lease, executes, releases lease.
    pub fn invokeI32(self: *HotReloadRuntime, function_id: u32, arg0: i32, arg1: i32) HotReloadError!CallOutcome {
        var lease = try self.acquireLease(function_id);
        defer lease.release();
        return self.invokeWithLease(lease, arg0, arg1);
    }

    /// Dynamic virtual method / getter / setter dispatch via `receiver.type_id` -> `vtable_slot` -> `FunctionId`.
    /// NEVER caches raw code addresses: hot-reloading a method or override immediately updates live instances!
    pub fn invokeMethodVal(
        self: *HotReloadRuntime,
        receiver: *gc_mod.GcObject,
        vtable_slot: u32,
        extra_args: []const TsfgVal,
    ) HotReloadError!ValCallOutcome {
        const fn_id = try self.resolveVTableSlot(receiver.type_id, vtable_slot);
        var full_args: [64]TsfgVal = undefined;
        full_args[0] = TsfgVal.fromObj(receiver);
        const n = @min(extra_args.len, 63);
        for (0..n) |i| full_args[1 + i] = extra_args[i];
        return self.invokeVal(fn_id, null, full_args[0 .. 1 + n]);
    }

    /// Invoke a GC-rooted `HotClosure` registered in `self.roots.closures` by ID.
    /// Automatically uses the relocated `env_obj` after moving minor GC AND routes to the
    /// latest hot-reloaded body for `closure.function_id`!
    pub fn invokeClosureById(
        self: *HotReloadRuntime,
        closure_id: u32,
        args: []const TsfgVal,
    ) HotReloadError!ValCallOutcome {
        if (closure_id >= self.roots.closures.items.len) return error.ClosureNotFound;
        const cl = self.roots.closures.items[closure_id];
        return self.invokeClosureVal(cl, args);
    }

    /// Invoke a `HotClosure` with arbitrary typed `TsfgVal` arguments.
    pub fn invokeClosureVal(
        self: *HotReloadRuntime,
        closure: HotClosure,
        args: []const TsfgVal,
    ) HotReloadError!ValCallOutcome {
        var lease = try self.acquireLease(closure.function_id);
        defer lease.release();
        if (!std.mem.eql(u8, &lease.desc.capture_layout_hash, &closure.capture_layout_hash)) {
            return error.CaptureLayoutMismatch;
        }
        const resolved_obj: ?*gc_mod.GcObject = if (closure.env_handle) |h|
            self.rt.handles.resolve(h, null) catch null
        else
            closure.env_obj;
        return self.invokeWithLeaseVal(lease, resolved_obj, args, .{}, null);
    }

    /// Invoke a `HotClosure` indirectly via its stable `function_id` (NEVER a raw code address).
    /// Resolves `env_handle` through `R06Runtime.handles` when present (relocation-safe across minor GC!),
    /// falling back to `env_obj` for pinned/direct test fixtures.
    pub fn invokeClosureI32(self: *HotReloadRuntime, closure: HotClosure, arg0: i32) HotReloadError!CallOutcome {
        var lease = try self.acquireLease(closure.function_id);
        defer lease.release();
        if (!std.mem.eql(u8, &lease.desc.capture_layout_hash, &closure.capture_layout_hash)) {
            return error.CaptureLayoutMismatch;
        }
        const resolved_obj: ?*gc_mod.GcObject = if (closure.env_handle) |h|
            self.rt.handles.resolve(h, null) catch null
        else
            closure.env_obj;
        if (lease.desc.tier == .native and lease.desc.native_abi == .unified_val) {
            const vr = self.invokeWithLeaseVal(lease, resolved_obj, &.{TsfgVal.fromI32(arg0)}, .{}, null);
            return .{
                .status = vr.status,
                .value = if (vr.status == .ok) vr.value.asI32() else 0,
                .code_version = vr.code_version,
                .tier = vr.tier,
                .trap_code = vr.trap_code,
            };
        }
        const env_val: i32 = if (resolved_obj) |o| @intCast(@as(i64, @bitCast(o.scalars[0]))) else 0;
        return self.invokeWithLease(lease, arg0, env_val);
    }

    // ========================================================================
    // Registration & Publishing (Delegated to `publish-cell.zig` & `dll-lifecycle.zig`)
    // ========================================================================
    pub fn registerVmBaseFunction(
        self: *HotReloadRuntime,
        fn_idx: u32,
        kind: FunctionKind,
        is_exported: bool,
        fn_name: []const u8,
        contract: FunctionContract,
    ) HotReloadError!void {
        return publish_cell.registerVmBaseFunction(self, fn_idx, kind, is_exported, fn_name, contract);
    }

    pub fn registerHotNative(
        self: *HotReloadRuntime,
        function_id: u32,
        code_version: u64,
        kind: FunctionKind,
        is_exported: bool,
        fn_name: []const u8,
        contract: FunctionContract,
        entry: TsfgHotNativeFn,
    ) HotReloadError!void {
        return publish_cell.registerHotNative(self, function_id, code_version, kind, is_exported, fn_name, contract, entry);
    }

    pub fn publishHotNative(
        self: *HotReloadRuntime,
        function_id: u32,
        code_version: u64,
        contract: FunctionContract,
        entry: TsfgHotNativeFn,
    ) HotReloadError!void {
        return publish_cell.publishHotNativeWithStackMap(self, function_id, code_version, contract, entry, &.{});
    }

    pub fn publishHotNativeWithStackMap(
        self: *HotReloadRuntime,
        function_id: u32,
        code_version: u64,
        contract: FunctionContract,
        entry: TsfgHotNativeFn,
        stack_map: []const proto.SafepointEntry,
    ) HotReloadError!void {
        return publish_cell.publishHotNativeWithStackMap(self, function_id, code_version, contract, entry, stack_map);
    }

    pub fn registerInProcessNative(
        self: *HotReloadRuntime,
        function_id: u32,
        code_version: u64,
        contract: FunctionContract,
        entry: NativeI32Fn,
    ) HotReloadError!void {
        return publish_cell.registerInProcessNative(self, function_id, code_version, contract, entry);
    }

    pub fn publishInProcessNative(
        self: *HotReloadRuntime,
        function_id: u32,
        code_version: u64,
        contract: FunctionContract,
        entry: NativeI32Fn,
    ) HotReloadError!void {
        return publish_cell.publishInProcessNative(self, function_id, code_version, contract, entry);
    }

    pub fn publishBytecode(
        self: *HotReloadRuntime,
        function_id: u32,
        code_version: u64,
        contract: FunctionContract,
        bytecode_bytes: []const u8,
        bc_fn_id: [32]u8,
    ) HotReloadError!void {
        return publish_cell.publishBytecodeEx(self, function_id, code_version, .function, true, "", contract, bytecode_bytes, bc_fn_id);
    }

    pub fn publishBytecodeEx(
        self: *HotReloadRuntime,
        function_id: u32,
        code_version: u64,
        kind: FunctionKind,
        is_exported: bool,
        fn_name: []const u8,
        contract: FunctionContract,
        bytecode_bytes: []const u8,
        bc_fn_id: [32]u8,
    ) HotReloadError!void {
        return publish_cell.publishBytecodeEx(self, function_id, code_version, kind, is_exported, fn_name, contract, bytecode_bytes, bc_fn_id);
    }

    pub fn publishVmBytecodePatch(
        self: *HotReloadRuntime,
        function_id: u32,
        bytecode_bytes: []const u8,
        patch_fn_idx: u32,
        contract: FunctionContract,
        abi_hash: []const u8,
        target_triple: []const u8,
        code_version: u64,
    ) HotReloadError!void {
        return publish_cell.publishVmBytecodePatch(self, function_id, bytecode_bytes, patch_fn_idx, contract, abi_hash, target_triple, code_version);
    }

    pub fn publishVmAotNativePatch(
        self: *HotReloadRuntime,
        io: std.Io,
        function_id: u32,
        dll_path: []const u8,
        expected_sha256: []const u8,
        symbol_name: [:0]const u8,
        contract: FunctionContract,
        abi_hash: []const u8,
        target_triple: []const u8,
        code_version: u64,
    ) HotReloadError!void {
        return dll_lifecycle.publishVmAotNativePatchWithMap(
            self,
            io,
            function_id,
            dll_path,
            expected_sha256,
            symbol_name,
            null,
            contract,
            abi_hash,
            target_triple,
            code_version,
        );
    }

    pub fn publishVmAotNativePatchWithMap(
        self: *HotReloadRuntime,
        io: std.Io,
        function_id: u32,
        dll_path: []const u8,
        expected_sha256: []const u8,
        symbol_name: [:0]const u8,
        cell_map: ?[]const u32,
        contract: FunctionContract,
        abi_hash: []const u8,
        target_triple: []const u8,
        code_version: u64,
    ) HotReloadError!void {
        return dll_lifecycle.publishVmAotNativePatchWithMap(
            self,
            io,
            function_id,
            dll_path,
            expected_sha256,
            symbol_name,
            cell_map,
            contract,
            abi_hash,
            target_triple,
            code_version,
        );
    }

    pub fn publishNativeDll(
        self: *HotReloadRuntime,
        io: std.Io,
        function_id: u32,
        symbol_name: [:0]const u8,
        dll_path: []const u8,
        tpatch_path: []const u8,
        contract: FunctionContract,
    ) HotReloadError!u64 {
        return dll_lifecycle.publishNativeDllInternal(self, io, function_id, symbol_name, dll_path, tpatch_path, contract, .legacy_i32);
    }

    pub fn publishHotNativeDll(
        self: *HotReloadRuntime,
        io: std.Io,
        function_id: u32,
        symbol_name: [:0]const u8,
        dll_path: []const u8,
        tpatch_path: []const u8,
        contract: FunctionContract,
    ) HotReloadError!u64 {
        return dll_lifecycle.publishNativeDllInternal(self, io, function_id, symbol_name, dll_path, tpatch_path, contract, .unified_val);
    }

    // ========================================================================
    // Rollback & Epoch Reclamation (Delegated to `reclaim.zig`)
    // ========================================================================
    pub fn rollbackFunction(self: *HotReloadRuntime, function_id: u32) HotReloadError!RollbackOutcome {
        return reclaim.rollbackFunction(self, function_id);
    }

    pub fn reclaimRetired(self: *HotReloadRuntime) ReclaimStats {
        return reclaim.reclaimRetired(self);
    }

    // ========================================================================
    // Explicit Transactional Module Reload & Schema Migration (`schema-migrate.zig`)
    // ========================================================================
    pub fn beginModuleReload(self: *HotReloadRuntime, new_schema_hash: []const u8, to_epoch: u64) HotReloadError!void {
        return schema_migrate.beginModuleReload(self, new_schema_hash, to_epoch);
    }

    pub fn stageModuleMigration(
        self: *HotReloadRuntime,
        transform: *const fn ([]const i64, std.mem.Allocator) anyerror![]i64,
    ) HotReloadError!void {
        return schema_migrate.stageModuleMigration(self, transform);
    }

    pub fn stageVmModuleMigration(
        self: *HotReloadRuntime,
        bytecode_bytes: []const u8,
        preserve_slots: []const SlotCopyMapping,
        default_vals: []const SlotDefaultTyped,
        init_fn_indices: []const u32,
        fail_transform: bool,
    ) HotReloadError!usize {
        return schema_migrate.stageVmModuleMigration(self, bytecode_bytes, preserve_slots, default_vals, init_fn_indices, fail_transform);
    }

    pub fn commitModuleReload(self: *HotReloadRuntime) HotReloadError!void {
        return schema_migrate.commitModuleReload(self);
    }

    pub fn commitVmModuleMigration(self: *HotReloadRuntime) HotReloadError!ReclaimStats {
        return schema_migrate.commitVmModuleMigration(self);
    }

    pub fn rollbackModuleReload(self: *HotReloadRuntime) HotReloadError!void {
        return schema_migrate.rollbackModuleReload(self);
    }

    // ========================================================================
    // Phase 3 S5: Atomic BatchReloadTx & Frame-End Quiescent Commit (`batch-publish.zig`)
    // ========================================================================
    pub inline fn hasPendingBatch(self: *const HotReloadRuntime) bool {
        return self.has_pending_batch.load(.monotonic);
    }

    pub fn setEcsMigrationHook(self: *HotReloadRuntime, hook: ?EcsMigrationHook) void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        self.ecs_migration_hook = hook;
    }

    pub fn stageBytecodeBatch(
        self: *HotReloadRuntime,
        bytecode_bytes: []const u8,
        specs: []const BatchFnSpec,
        abi_hash: []const u8,
        target_triple: []const u8,
        batch_code_version: u64,
        tmeta_json_opt: ?[]const u8,
    ) HotReloadError!u64 {
        return batch_publish.stageBytecodeBatch(self, bytecode_bytes, specs, abi_hash, target_triple, batch_code_version, tmeta_json_opt);
    }

    pub fn stageMultiModuleBytecodeBatch(
        self: *HotReloadRuntime,
        modules: []const BytecodeModuleBatchInput,
        abi_hash: []const u8,
        target_triple: []const u8,
        batch_code_version: u64,
        tmeta_json_opt: ?[]const u8,
        migration_hook_fn_ids: []const u32,
    ) HotReloadError!u64 {
        return batch_publish.stageMultiModuleBytecodeBatch(self, modules, abi_hash, target_triple, batch_code_version, tmeta_json_opt, migration_hook_fn_ids);
    }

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
        return batch_publish.stageNativeDllBatch(self, io, dll_path, expected_sha256, cell_map, specs, abi_hash, target_triple, batch_code_version, module_count, tmeta_json_opt);
    }

    pub fn stageInProcessNativeBatch(
        self: *HotReloadRuntime,
        specs: []const BatchFnSpec,
        batch_code_version: u64,
        module_count: u32,
        tmeta_json_opt: ?[]const u8,
    ) HotReloadError!u64 {
        return batch_publish.stageInProcessNativeBatch(self, specs, batch_code_version, module_count, tmeta_json_opt);
    }

    pub fn commitPendingBatch(self: *HotReloadRuntime, caller_quiescent: bool) HotReloadError!BatchCommitStats {
        return batch_publish.commitPendingBatch(self, caller_quiescent);
    }

    pub fn discardPendingBatch(self: *HotReloadRuntime) bool {
        return batch_publish.discardPendingBatch(self);
    }
};
