// SPDX-License-Identifier: MIT
//! Explicit transactional module reload & schema migration (`begin` -> `stage` -> `commit` | `rollback`)
//! for static state blocks and VM-attached modules with live GC object preservation.
const std = @import("std");
const r04_id = @import("../identity.zig");
const bc = @import("../tsfg-bytecode.zig");
const vm = @import("../tsfg-vm.zig");
const gc_mod = @import("../gen-gc.zig");
const types = @import("types.zig");
const publish_cell = @import("publish-cell.zig");
const reclaim = @import("reclaim.zig");
const manager = @import("manager.zig");

const HotReloadRuntime = manager.HotReloadRuntime;
const HotReloadError = types.HotReloadError;
const OwnedBcModule = types.OwnedBcModule;
const SlotDescriptor = types.SlotDescriptor;
const SlotCopyMapping = types.SlotCopyMapping;
const SlotDefaultTyped = types.SlotDefaultTyped;
const ModuleReloadTx = types.ModuleReloadTx;
const ReclaimStats = types.ReclaimStats;
const ZERO_DIGEST = types.ZERO_DIGEST;
const copyDigest71 = types.copyDigest71;

pub fn beginModuleReload(self: *HotReloadRuntime, new_schema_hash: []const u8, to_epoch: u64) HotReloadError!void {
    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;
    if (self.active_tx != null) return error.ReloadTxAlreadyActive;
    if (to_epoch != self.static_state.epoch + 1) return error.InvalidMigrationEpoch;
    if (!r04_id.isValidDigest(new_schema_hash)) return error.PatchVerificationFailed;
    self.active_tx = .{
        .from_epoch = self.static_state.epoch,
        .to_epoch = to_epoch,
        .new_schema_hash = try copyDigest71(new_schema_hash),
    };
}

pub fn stageModuleMigration(
    self: *HotReloadRuntime,
    transform: *const fn ([]const i64, std.mem.Allocator) anyerror![]i64,
) HotReloadError!void {
    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;
    var tx = &(self.active_tx orelse return error.NoActiveReloadTx);
    const transformed = transform(self.static_state.values, self.allocator) catch {
        // Automatic rollback on transform failure, preserving previous state intact!
        tx.freeStaged(self.allocator);
        self.active_tx = null;
        return error.MigrationTransformFailed;
    };
    if (tx.staged_values) |sv| self.allocator.free(sv);
    tx.staged_values = transformed;
    tx.validated = true;
}

/// Stage a full `.ts` VM module schema migration (`tsfg-runtime --serve`):
/// verifies the new `TSFGR05B` bytecode against `tx.new_schema_hash`, validates all
/// `preserve_slots` and `default_vals`, and automatically rolls back on ANY error!
pub fn stageVmModuleMigration(
    self: *HotReloadRuntime,
    bytecode_bytes: []const u8,
    preserve_slots: []const SlotCopyMapping,
    default_vals: []const SlotDefaultTyped,
    init_fn_indices: []const u32,
    fail_transform: bool,
) HotReloadError!usize {
    if (self.stopped) return error.RuntimeStopped;
    const vm_inst = self.attached_vm orelse return error.NoActiveReloadTx;

    // Verify new bytecode strictly before taking publish lock
    const owned_mod = self.allocator.create(OwnedBcModule) catch return error.OutOfMemory;
    errdefer self.allocator.destroy(owned_mod);
    owned_mod.* = .{
        .mod = bc.verifyAndPredecode(self.allocator, bytecode_bytes, vm_inst.mod.abi_hash) catch {
            abortActiveTx(self);
            return error.BytecodeVerificationFailed;
        },
    };
    errdefer owned_mod.mod.deinit();

    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;
    var tx = &(self.active_tx orelse return error.NoActiveReloadTx);

    const fail_and_rollback = struct {
        fn abort(rt_hr: *HotReloadRuntime, t: *ModuleReloadTx, err: HotReloadError) HotReloadError {
            t.freeStaged(rt_hr.allocator);
            rt_hr.active_tx = null;
            rt_hr.total_rejections += 1;
            return err;
        }
    }.abort;

    if (fail_transform) {
        return fail_and_rollback(self, tx, error.MigrationTransformFailed);
    }

    const new_mod_schema = r04_id.formatDigest(owned_mod.mod.static_schema_hash);
    if (!std.mem.eql(u8, &new_mod_schema, &tx.new_schema_hash)) {
        return fail_and_rollback(self, tx, error.DataMigrationForbidden);
    }

    const old_gcount: usize = vm_inst.globals.len;
    const new_gcount: usize = owned_mod.mod.global_count;

    // Validate every preserve mapping & reject duplicates / out-of-bounds slots
    const seen_dst = self.allocator.alloc(bool, new_gcount) catch return fail_and_rollback(self, tx, error.OutOfMemory);
    defer self.allocator.free(seen_dst);
    @memset(seen_dst, false);

    for (preserve_slots) |m| {
        if (m.from_slot >= old_gcount or m.to_slot >= new_gcount) {
            return fail_and_rollback(self, tx, error.MigrationTransformFailed);
        }
        if (seen_dst[m.to_slot]) {
            return fail_and_rollback(self, tx, error.MigrationTransformFailed);
        }
        seen_dst[m.to_slot] = true;
    }
    for (default_vals) |d| {
        if (d.slot >= new_gcount) {
            return fail_and_rollback(self, tx, error.MigrationTransformFailed);
        }
    }
    for (init_fn_indices) |ii| {
        if (ii >= owned_mod.mod.functions.len) {
            return fail_and_rollback(self, tx, error.MigrationTransformFailed);
        }
    }

    const staged_i64 = self.allocator.alloc(i64, new_gcount) catch return fail_and_rollback(self, tx, error.OutOfMemory);
    @memset(staged_i64, 0);
    for (preserve_slots) |m| {
        staged_i64[m.to_slot] = vm_inst.globals[m.from_slot].asI64();
    }
    for (default_vals) |d| {
        staged_i64[d.slot] = d.value.asI64();
    }

    const copy_preserve = self.allocator.dupe(SlotCopyMapping, preserve_slots) catch {
        self.allocator.free(staged_i64);
        return fail_and_rollback(self, tx, error.OutOfMemory);
    };
    const copy_defaults = self.allocator.dupe(SlotDefaultTyped, default_vals) catch {
        self.allocator.free(copy_preserve);
        self.allocator.free(staged_i64);
        return fail_and_rollback(self, tx, error.OutOfMemory);
    };
    const copy_inits = self.allocator.dupe(u32, init_fn_indices) catch {
        self.allocator.free(copy_defaults);
        self.allocator.free(copy_preserve);
        self.allocator.free(staged_i64);
        return fail_and_rollback(self, tx, error.OutOfMemory);
    };

    tx.freeStaged(self.allocator);
    tx.staged_values = staged_i64;
    tx.staged_vm_mod = owned_mod;
    tx.staged_preserve = copy_preserve;
    tx.staged_defaults = copy_defaults;
    tx.staged_init_fns = copy_inits;
    tx.validated = true;
    return new_gcount;
}

fn abortActiveTx(self: *HotReloadRuntime) void {
    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.active_tx) |*tx| {
        tx.freeStaged(self.allocator);
        self.active_tx = null;
    }
    self.total_rejections += 1;
}

pub fn commitModuleReload(self: *HotReloadRuntime) HotReloadError!void {
    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;
    var tx = self.active_tx orelse return error.NoActiveReloadTx;
    if (!tx.validated or tx.staged_values == null) return error.ReloadTxNotStaged;

    // Swap static state block atomically; live SlotDescriptors remain 100% immutable!
    // Subsequent upgrades validate against `self.static_state.schema_hash` under `publish_lock`.
    self.allocator.free(self.static_state.values);
    self.static_state.values = tx.staged_values.?;
    tx.staged_values = null;
    self.static_state.schema_hash = tx.new_schema_hash;
    self.static_state.epoch = tx.to_epoch;
    tx.freeStaged(self.allocator);
    self.active_tx = null;
}

/// Atomically commit a staged VM module schema migration:
///   1. Snapshots preserved live VM global values (including GC-rooted `GcObject*`!).
///   2. Swaps `attached_vm.mod`, `attached_vm.globals`, `attached_vm.global_init`, `attached_vm.hot_slots`.
///   3. Runs new module initializers (`$moduleInit`) so newly added globals receive TS initializers.
///   4. Restores preserved live values and applies explicit `default_vals` overrides cleanly.
///   5. Retires old `FunctionCell` descriptors and binds new module's functions under new `staticSchemaHash`.
pub fn commitVmModuleMigration(self: *HotReloadRuntime) HotReloadError!ReclaimStats {
    if (self.stopped) return error.RuntimeStopped;
    const vm_inst = self.attached_vm orelse return error.NoActiveReloadTx;

    var ecs_migrated: u32 = 0;
    {
        var tmeta_copy: ?[]u8 = null;
        var hook_opt: ?types.EcsMigrationHook = null;
        {
            self.publish_lock.lock();
            defer self.publish_lock.unlock();
            if (self.stopped) return error.RuntimeStopped;
            const tx = self.active_tx orelse return error.NoActiveReloadTx;
            if (!tx.validated or tx.staged_vm_mod == null or tx.staged_values == null) {
                return error.ReloadTxNotStaged;
            }
            if (tx.staged_tmeta_json) |tm| {
                if (self.ecs_migration_hook) |h| {
                    tmeta_copy = self.allocator.dupe(u8, tm) catch return error.OutOfMemory;
                    hook_opt = h;
                }
            }
        }
        defer if (tmeta_copy) |tc| self.allocator.free(tc);
        if (tmeta_copy) |tc| {
            if (hook_opt) |h| {
                ecs_migrated = try h.migrate_fn(h.ctx, 0, tc);
            }
        }
    }

    var new_mod_owned: *OwnedBcModule = undefined;
    var preserve_slice: []SlotCopyMapping = &.{};
    var defaults_slice: []SlotDefaultTyped = &.{};
    var init_fns_slice: []u32 = &.{};
    var staged_tmeta: ?[]u8 = null;
    var new_schema: [71]u8 = undefined;
    var to_epoch: u64 = 0;
    var staged_i64: []i64 = &.{};

    {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        var tx = self.active_tx orelse return error.NoActiveReloadTx;
        if (!tx.validated or tx.staged_vm_mod == null or tx.staged_values == null) {
            return error.ReloadTxNotStaged;
        }
        new_mod_owned = tx.staged_vm_mod.?;
        tx.staged_vm_mod = null;
        staged_i64 = tx.staged_values.?;
        tx.staged_values = null;
        preserve_slice = tx.staged_preserve orelse &.{};
        tx.staged_preserve = null;
        defaults_slice = tx.staged_defaults orelse &.{};
        tx.staged_defaults = null;
        init_fns_slice = tx.staged_init_fns orelse &.{};
        tx.staged_init_fns = null;
        staged_tmeta = tx.staged_tmeta_json;
        tx.staged_tmeta_json = null;
        new_schema = tx.new_schema_hash;
        to_epoch = tx.to_epoch;
        self.active_tx = null;
    }
    defer if (preserve_slice.len > 0) self.allocator.free(preserve_slice);
    defer if (defaults_slice.len > 0) self.allocator.free(defaults_slice);
    defer if (init_fns_slice.len > 0) self.allocator.free(init_fns_slice);
    defer if (staged_tmeta) |tm| self.allocator.free(tm);

    // Snapshot preserved live global values & root any `.ref` pointers across `$moduleInit` GC!
    const new_gcount: usize = new_mod_owned.mod.global_count;
    const snap_vals = self.allocator.alloc(vm.TypedVal, preserve_slice.len) catch {
        new_mod_owned.release(self.allocator);
        self.allocator.free(staged_i64);
        return error.OutOfMemory;
    };
    defer self.allocator.free(snap_vals);
    const snap_init = self.allocator.alloc(bool, preserve_slice.len) catch {
        new_mod_owned.release(self.allocator);
        self.allocator.free(staged_i64);
        return error.OutOfMemory;
    };
    defer self.allocator.free(snap_init);
    const snap_roots = self.allocator.alloc(gc_mod.RootSlot, preserve_slice.len) catch {
        new_mod_owned.release(self.allocator);
        self.allocator.free(staged_i64);
        return error.OutOfMemory;
    };
    defer self.allocator.free(snap_roots);

    for (preserve_slice, 0..) |m, idx| {
        snap_vals[idx] = vm_inst.globals[m.from_slot];
        snap_init[idx] = vm_inst.global_init[m.from_slot];
        if (snap_vals[idx].tag.isManagedRef() and snap_vals[idx].obj_ptr != null) {
            snap_roots[idx] = .{ .kind = .live_ref, .ptr = snap_vals[idx].obj_ptr };
        } else {
            snap_roots[idx] = .{ .kind = .scalar, .ptr = null };
        }
    }
    var root_frame = gc_mod.RootFrame{ .slots = snap_roots };
    self.rt.gc.pushRootFrame(&root_frame);
    defer self.rt.gc.popRootFrame(&root_frame);

    // Allocate replacement slices for attached_vm using vm_inst.rt.allocator (matches VmInstance.deinitInternal!)
    const new_globals = vm_inst.rt.allocator.alloc(vm.TypedVal, new_gcount) catch {
        new_mod_owned.release(self.allocator);
        self.allocator.free(staged_i64);
        return error.OutOfMemory;
    };
    @memset(new_globals, vm.TypedVal.undef());
    const new_global_init = vm_inst.rt.allocator.alloc(bool, new_gcount) catch {
        vm_inst.rt.allocator.free(new_globals);
        new_mod_owned.release(self.allocator);
        self.allocator.free(staged_i64);
        return error.OutOfMemory;
    };
    @memset(new_global_init, false);
    const new_slots = vm_inst.rt.allocator.alloc(vm.HotPatchSlot, new_mod_owned.mod.functions.len) catch {
        vm_inst.rt.allocator.free(new_global_init);
        vm_inst.rt.allocator.free(new_globals);
        new_mod_owned.release(self.allocator);
        self.allocator.free(staged_i64);
        return error.OutOfMemory;
    };
    for (new_slots, 0..) |*sl, fi| {
        sl.* = .{
            .current = .{
                .tier = .base_bytecode,
                .code_version = 1,
                .patch_mod = &new_mod_owned.mod,
                .patch_fn_idx = @intCast(fi),
            },
        };
    }

    // Reserve capacity to retain outgoing `vm_inst.mod` before entering `publish_lock`.
    vm_inst.migrated_prev_mods.ensureUnusedCapacity(vm_inst.rt.allocator, 1) catch {
        vm_inst.rt.allocator.free(new_slots);
        vm_inst.rt.allocator.free(new_global_init);
        vm_inst.rt.allocator.free(new_globals);
        new_mod_owned.release(self.allocator);
        self.allocator.free(staged_i64);
        return error.OutOfMemory;
    };

    // Retain new_mod_owned inside owned_migrated_mods so it outlives attached_vm until destroy!
    self.owned_migrated_mods.append(self.allocator, new_mod_owned) catch {
        vm_inst.rt.allocator.free(new_slots);
        vm_inst.rt.allocator.free(new_global_init);
        vm_inst.rt.allocator.free(new_globals);
        new_mod_owned.release(self.allocator);
        self.allocator.free(staged_i64);
        return error.OutOfMemory;
    };

    // Atomically swap VM module + globals + FunctionCells under publish_lock
    {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();

        for (vm_inst.hot_slots) |*old_sl| old_sl.history.deinit(vm_inst.rt.allocator);
        if (vm_inst.hot_slots.len > 0) vm_inst.rt.allocator.free(vm_inst.hot_slots);
        vm_inst.rt.allocator.free(vm_inst.globals);
        vm_inst.rt.allocator.free(vm_inst.global_init);

        vm_inst.migrated_prev_mods.appendAssumeCapacity(vm_inst.mod);
        vm_inst.mod = &new_mod_owned.mod;
        vm_inst.globals = new_globals;
        vm_inst.global_init = new_global_init;
        vm_inst.hot_slots = new_slots;

        self.allocator.free(self.static_state.values);
        self.static_state.values = staged_i64;
        self.static_state.schema_hash = new_schema;
        self.static_state.epoch = to_epoch;

        // Retire all existing regular module cells' descriptors and history, preserving
        // dynamically registered closure cells (`>= 0x1000_0000`) until unreferenced in GC.
        const ep = self.global_epoch.fetchAdd(1, .acq_rel) + 1;
        var regular_ids: std.ArrayListUnmanaged(u32) = .empty;
        defer regular_ids.deinit(self.allocator);
        var cit = self.cells.keyIterator();
        while (cit.next()) |kp| {
            if (kp.* < 0x1000_0000) {
                regular_ids.append(self.allocator, kp.*) catch {};
            }
        }
        for (regular_ids.items) |fid| {
            if (self.cells.fetchRemove(fid)) |kv| {
                const cell = kv.value;
                for (cell.history.items) |hd| {
                    hd.retired_epoch = ep;
                    hd.retired = true;
                    self.retired.append(self.allocator, hd) catch {};
                }
                cell.history.deinit(self.allocator);
                const cur = cell.current.load(.acquire);
                cur.retired_epoch = ep;
                cur.retired = true;
                self.retired.append(self.allocator, cur) catch {};
                self.allocator.destroy(cell);
            }
        }

        for (0..new_mod_owned.mod.functions.len) |fi| {
            const fid_u32: u32 = @intCast(fi);
            const desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
            desc.* = .{
                .function_id = fid_u32,
                .code_version = 1,
                .tier = .bytecode,
                .is_base = true,
                .kind = .function,
                .is_exported = false,
                .native_abi = .none,
                .signature_hash = ZERO_DIGEST,
                .effect_hash = ZERO_DIGEST,
                .capture_layout_hash = ZERO_DIGEST,
                .static_schema_hash = new_schema,
                .bc_module = &new_mod_owned.mod,
                .bc_module_owned = null,
                .bc_fn_id = new_mod_owned.mod.functions[fi].function_id,
                .bc_fn_idx = fid_u32,
            };
            publish_cell.insertNewCellLocked(self, fid_u32, .function, false, "", desc) catch return error.OutOfMemory;
        }
    }

    // Run new module initializers so newly added globals receive their TS initializers!
    for (init_fns_slice) |ii| {
        if (ii < vm_inst.mod.functions.len) {
            _ = vm_inst.callFunction(vm_inst.mod.functions[ii].function_id, &.{}, .{}, null);
        }
    }

    // Restore snapshotted preserved live globals (with relocated GC pointers!) over initialized defaults!
    for (preserve_slice, 0..) |m, idx| {
        if (snap_init[idx]) {
            var v = snap_vals[idx];
            if (v.tag.isManagedRef() and snap_roots[idx].ptr != null) {
                v.obj_ptr = snap_roots[idx].ptr;
                v.payload = snap_roots[idx].ptr.?.id;
            }
            vm_inst.globals[m.to_slot] = v;
            vm_inst.global_init[m.to_slot] = true;
        }
    }
    // Apply explicit transform/default overrides!
    for (defaults_slice) |d| {
        vm_inst.globals[d.slot] = d.value;
        vm_inst.global_init[d.slot] = true;
    }

    var rec = reclaim.reclaimRetired(self);
    rec.ecs_components_migrated = ecs_migrated;
    return rec;
}

pub fn rollbackModuleReload(self: *HotReloadRuntime) HotReloadError!void {
    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;
    var tx = self.active_tx orelse return error.NoActiveReloadTx;
    tx.freeStaged(self.allocator);
    self.active_tx = null;
}
