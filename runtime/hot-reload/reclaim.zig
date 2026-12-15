// SPDX-License-Identifier: MIT
//! Monotonic function rollback and epoch-based reclamation of retired descriptors,
//! loaded DLLs, AOT GC stackmaps, verified bytecode modules, and dead dynamic closures.
const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const web_host = @import("../web-host.zig");
const types = @import("types.zig");
const cross_tier = @import("cross-tier.zig");
const manager = @import("manager.zig");

const HotReloadRuntime = manager.HotReloadRuntime;
const HotReloadError = types.HotReloadError;
const Tier = types.Tier;
const SlotDescriptor = types.SlotDescriptor;
const NativePatchHandle = types.NativePatchHandle;
const OwnedBcModule = types.OwnedBcModule;
const RollbackOutcome = types.RollbackOutcome;
const ReclaimStats = types.ReclaimStats;

/// Roll back `function_id` to its previous healthy `SlotDescriptor` with strictly monotonic
/// `code_version = current.code_version + 1`. Retires the discarded descriptor and immediately
/// reclaims/unloads its DLL + AOT StackMap if `active_frames == 0`.
pub fn rollbackFunction(self: *HotReloadRuntime, function_id: u32) HotReloadError!RollbackOutcome {
    var result_ver: u64 = 0;
    var result_tier: Tier = .bytecode;
    var result_serve_tier: []const u8 = "base_bytecode";
    {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;

        const cell = self.cells.get(function_id) orelse return error.FunctionNotFound;
        if (cell.history.items.len == 0) return error.NoRollbackHistory;

        // Reserve retired list capacity BEFORE mutating history, epoch, or descriptors.
        self.retired.ensureUnusedCapacity(self.allocator, 2) catch return error.OutOfMemory;
        const restored = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;

        const discarded = cell.current.load(.acquire);
        const prev_desc = cell.history.pop().?;

        // Create a fresh IMMUTABLE SlotDescriptor cloning prev_desc's target with strictly monotonic code_version!
        const restored_web_slot = prev_desc.web_table_slot;
        restored.* = .{
            .function_id = prev_desc.function_id,
            .code_version = discarded.code_version + 1,
            .tier = prev_desc.tier,
            .is_base = prev_desc.is_base,
            .kind = prev_desc.kind,
            .is_exported = prev_desc.is_exported,
            .native_abi = prev_desc.native_abi,
            .signature_hash = prev_desc.signature_hash,
            .effect_hash = prev_desc.effect_hash,
            .capture_layout_hash = prev_desc.capture_layout_hash,
            .static_schema_hash = self.static_state.schema_hash,
            .native_entry = prev_desc.native_entry,
            .hot_native_entry = prev_desc.hot_native_entry,
            .aot_native = prev_desc.aot_native,
            .native_patch = prev_desc.native_patch,
            .bc_module = prev_desc.bc_module,
            .bc_module_owned = prev_desc.bc_module_owned,
            .bc_fn_id = prev_desc.bc_fn_id,
            .bc_fn_idx = prev_desc.bc_fn_idx,
            .web_table_slot = restored_web_slot,
        };
        if (restored.native_patch) |np| np.retain();
        if (restored.bc_module_owned) |bm| bm.retain();

        // Transfer web_table_slot ownership cleanly so reclaiming prev_desc/discarded never frees a live slot.
        if (restored_web_slot != 0) {
            prev_desc.web_table_slot = 0;
            if (discarded.web_table_slot == restored_web_slot) {
                discarded.web_table_slot = 0;
            }
        }

        const ep = self.global_epoch.fetchAdd(1, .acq_rel) + 1;
        discarded.retired_epoch = ep;
        discarded.retired = true;
        prev_desc.retired_epoch = ep;
        prev_desc.retired = true;

        self.retired.appendAssumeCapacity(discarded);
        self.retired.appendAssumeCapacity(prev_desc);

        cell.current.store(restored, .release);
        cross_tier.mirrorToAttachedVmLocked(self, function_id, restored);
        self.total_rollbacks += 1;
        result_ver = restored.code_version;
        result_tier = restored.tier;
        result_serve_tier = restored.serveTierName();
    }

    const rec = reclaimRetired(self);
    return .{
        .function_id = function_id,
        .code_version = result_ver,
        .tier = result_tier,
        .serve_tier = result_serve_tier,
        .reclaim = rec,
    };
}

fn isBcModHeldByVmClosuresLocked(self: *const HotReloadRuntime, mod_ptr: *const bc.VerifiedModule) bool {
    if (self.attached_vm == null) return false;
    const raw_ptr = @intFromPtr(mod_ptr);
    for (self.rt.gc.young.items) |o| {
        if (o.kind == .closure_obj and o.scalars.len >= 2 and o.scalars[1] == raw_ptr) return true;
    }
    for (self.rt.gc.old.items) |o| {
        if (o.kind == .closure_obj and o.scalars.len >= 2 and o.scalars[1] == raw_ptr) return true;
    }
    return false;
}

fn isClosureReferencingDynCell(o: *const gc_mod.GcObject, fn_id: u32) bool {
    if (o.kind != .closure_obj) return false;
    if (o.aux_u32 == fn_id) return true;
    if (o.scalars.len > 0 and (o.scalars[0] & 0x8000_0000) != 0 and (o.scalars[0] & 0x7FFF_FFFF) == fn_id) {
        return true;
    }
    return false;
}

fn isDynamicCellHeldByGcClosuresLocked(self: *const HotReloadRuntime, fn_id: u32) bool {
    for (self.rt.gc.young.items) |o| {
        if (isClosureReferencingDynCell(o, fn_id)) return true;
    }
    for (self.rt.gc.old.items) |o| {
        if (isClosureReferencingDynCell(o, fn_id)) return true;
    }
    for (self.roots.closures.items) |cl| {
        if (cl.function_id == fn_id) return true;
    }
    return false;
}

fn isNativePatchHeldByRegularOrRetiredLocked(self: *const HotReloadRuntime, target_np: *const NativePatchHandle) bool {
    var it = self.cells.iterator();
    while (it.next()) |kv| {
        if (kv.key_ptr.* >= 0x1000_0000) continue;
        const cell = kv.value_ptr.*;
        if (cell.current.load(.acquire).native_patch == target_np) return true;
        for (cell.history.items) |hd| {
            if (hd.native_patch == target_np) return true;
        }
    }
    for (self.retired.items) |rd| {
        if (rd.native_patch == target_np) return true;
    }
    return false;
}

fn isBcModHeldByRegularOrRetiredLocked(self: *const HotReloadRuntime, target_bm: *const OwnedBcModule) bool {
    var it = self.cells.iterator();
    while (it.next()) |kv| {
        if (kv.key_ptr.* >= 0x1000_0000) continue;
        const cell = kv.value_ptr.*;
        if (cell.current.load(.acquire).bc_module_owned == target_bm) return true;
        for (cell.history.items) |hd| {
            if (hd.bc_module_owned == target_bm) return true;
        }
    }
    for (self.retired.items) |rd| {
        if (rd.bc_module_owned == target_bm) return true;
    }
    return false;
}

fn hasQuiescentOldClosureCandidateLocked(self: *const HotReloadRuntime) bool {
    if (self.rt.gc.old.items.len == 0 and self.rt.gc.young.items.len == 0) return false;
    if (self.rt.gc.root_frame_top != null or
        self.rt.gc.aot_shadow_top != null or
        self.rt.gc.c_aot_shadow_top != null or
        self.rt.gc.gc_shadow_top != 0 or
        gc_mod.getGlobalLinearShadowTop() != 0)
    {
        return false;
    }
    if (self.attached_vm) |vm_inst| {
        if (vm_inst.depth > 0) return false;
    }
    var cit = self.cells.iterator();
    while (cit.next()) |kv| {
        const fid = kv.key_ptr.*;
        if (fid < 0x1000_0000) continue;
        const desc = kv.value_ptr.*.current.load(.acquire);
        if (desc.active_frames.load(.acquire) > 0) continue;
        if (desc.native_patch) |np| {
            if (isNativePatchHeldByRegularOrRetiredLocked(self, np)) continue;
        } else if (desc.bc_module_owned) |bm| {
            if (isBcModHeldByRegularOrRetiredLocked(self, bm)) continue;
        } else if (desc.tier != .bytecode) {
            continue;
        }
        for (self.rt.gc.old.items) |o| {
            if (isClosureReferencingDynCell(o, fid)) return true;
        }
        for (self.rt.gc.young.items) |o| {
            if (isClosureReferencingDynCell(o, fid)) return true;
        }
    }
    return false;
}

/// Epoch reclamation: destroys retired descriptors & unloads old DLLs + AOT GC stackmaps
/// ONLY for retired descriptors whose `active_frames == 0` (and not pinned by live VM closures).
/// Also reclaims dead dynamically registered post-start native closure cells (including multi-closure
/// DLLs and closures promoted to old-gen!) in a single call once zero regular/retired descriptors
/// pin their owning `NativePatchHandle` and no live `GenGc` `.closure_obj` references them.
pub fn reclaimRetired(self: *HotReloadRuntime) ReclaimStats {
    var stats = ReclaimStats{};
    var needs_major_gc = false;

    // 1. Reclaim unpinned regular retired descriptors FIRST so newly unpinned multi-closure
    //    NativePatchHandles become eligible for quiescent old-gen closure sweeping in the same call!
    {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        var i: usize = 0;
        while (i < self.retired.items.len) {
            const desc = self.retired.items[i];
            const pinned_by_frame = desc.active_frames.load(.acquire) > 0;
            const pinned_by_closure = if (desc.bc_module_owned) |bm|
                (bm.refcount.load(.acquire) == 1 and isBcModHeldByVmClosuresLocked(self, &bm.mod))
            else
                false;

            if (!pinned_by_frame and !pinned_by_closure) {
                const retired_web_slot = desc.web_table_slot;
                if (retired_web_slot != 0) {
                    // Release slot into the SINGLE unified slot pool ONLY once unpinned.
                    // If free-list expansion hits OOM, defer reclamation instead of dropping the slot.
                    if (!types.globalWebTableSlots().freeSlot(web_host.wasmHostAllocator(), retired_web_slot)) {
                        stats.deferred_active += 1;
                        i += 1;
                        continue;
                    }
                    desc.web_table_slot = 0;
                }
                const unloaded_dll = desc.destroyOwned(self.allocator, &self.rt.gc);
                _ = self.retired.swapRemove(i);
                stats.reclaimed_descriptors += 1;
                self.total_reclaimed += 1;
                if (unloaded_dll) {
                    stats.unloaded_dlls += 1;
                    self.total_dlls_unloaded += 1;
                }
            } else {
                stats.deferred_active += 1;
                i += 1;
            }
        }
        needs_major_gc = hasQuiescentOldClosureCandidateLocked(self);
    }

    // 2. If quiescent and unpinned dynamic closures sit in old-gen, run major GC outside `publish_lock`.
    if (needs_major_gc) {
        self.rt.gc.collectMajorFull() catch {};
    }

    // 3. Reclaim dead dynamic closure cells whose owning DLL is no longer pinned by any regular
    //    cell or retired descriptor, and no live `GenGc` `.closure_obj` references them!
    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    var dead_dyn: std.ArrayListUnmanaged(u32) = .empty;
    defer dead_dyn.deinit(self.allocator);
    var cit = self.cells.iterator();
    while (cit.next()) |kv| {
        const fid = kv.key_ptr.*;
        if (fid < 0x1000_0000) continue;
        const cell = kv.value_ptr.*;
        const desc = cell.current.load(.acquire);
        if (desc.active_frames.load(.acquire) > 0) continue;
        if (desc.native_patch) |np| {
            if (isNativePatchHeldByRegularOrRetiredLocked(self, np)) continue;
        } else if (desc.bc_module_owned) |bm| {
            if (isBcModHeldByRegularOrRetiredLocked(self, bm)) continue;
        } else if (desc.tier != .bytecode) {
            continue;
        }
        if (isDynamicCellHeldByGcClosuresLocked(self, fid)) continue;
        dead_dyn.append(self.allocator, fid) catch continue;
    }
    for (dead_dyn.items) |fid| {
        if (self.cells.fetchRemove(fid)) |kv| {
            const cell = kv.value;
            for (cell.history.items) |hd| {
                if (hd.web_table_slot != 0) {
                    _ = types.globalWebTableSlots().freeSlot(web_host.wasmHostAllocator(), hd.web_table_slot);
                }
                if (hd.destroyOwned(self.allocator, &self.rt.gc)) {
                    stats.unloaded_dlls += 1;
                    self.total_dlls_unloaded += 1;
                }
                stats.reclaimed_descriptors += 1;
                self.total_reclaimed += 1;
            }
            cell.history.deinit(self.allocator);
            const cur = cell.current.load(.acquire);
            if (cur.web_table_slot != 0) {
                _ = types.globalWebTableSlots().freeSlot(web_host.wasmHostAllocator(), cur.web_table_slot);
            }
            if (cur.destroyOwned(self.allocator, &self.rt.gc)) {
                stats.unloaded_dlls += 1;
                self.total_dlls_unloaded += 1;
            }
            stats.reclaimed_descriptors += 1;
            self.total_reclaimed += 1;
            self.allocator.destroy(cell);
        }
    }
    return stats;
}
