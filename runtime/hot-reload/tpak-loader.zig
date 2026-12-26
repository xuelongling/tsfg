// SPDX-License-Identifier: MIT
//! Phase 6 S12: Fail-Closed `.tpak` Cold-Mount Loader, Dual-Slot Refcounted Rollback
//! (`active_tpak` / `last_known_good_tpak`), and Multi-Engine Refcounted `PatchRedirectTable`.
const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const vm = @import("../tsfg-vm.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const host_types = @import("../core/host-types.zig");
const types = @import("types.zig");
const cross_tier = @import("cross-tier.zig");
const reclaim = @import("reclaim.zig");
const manager = @import("manager.zig");
pub const wire = @import("tpak-wire.zig");

pub const Ed25519 = wire.Ed25519;
pub const Sha256 = wire.Sha256;
pub const TPAK_MAGIC = wire.TPAK_MAGIC;
pub const TPAK_MAGIC_U32 = wire.TPAK_MAGIC_U32;
pub const TPAK_FORMAT_VERSION = wire.TPAK_FORMAT_VERSION;
pub const TPAK_RUNTIME_ABI_VERSION = wire.TPAK_RUNTIME_ABI_VERSION;
pub const TPAK_HEADER_SIZE = wire.TPAK_HEADER_SIZE;
pub const TPAK_SIG_SIZE = wire.TPAK_SIG_SIZE;
pub const TPAK_MANIFEST_HEADER_SIZE = wire.TPAK_MANIFEST_HEADER_SIZE;
pub const TPAK_MIN_SIZE = wire.TPAK_MIN_SIZE;
pub const TPAK_MAX_SIZE = wire.TPAK_MAX_SIZE;
pub const TPAK_MAX_ENTRIES = wire.TPAK_MAX_ENTRIES;
pub const TPAK_MAX_MODULES = wire.TPAK_MAX_MODULES;
pub const TPAK_MAX_NAME_LEN = wire.TPAK_MAX_NAME_LEN;
pub const TPAK_NO_SLOT = wire.TPAK_NO_SLOT;
pub const TPAK_DOMAIN_SEP = wire.TPAK_DOMAIN_SEP;
pub const MAX_PATCH_REDIRECT_SLOTS = wire.MAX_PATCH_REDIRECT_SLOTS;
pub const TPAK_ENTRY_FLAG_HAS_REDIRECT_SLOT = wire.TPAK_ENTRY_FLAG_HAS_REDIRECT_SLOT;
pub const TPAK_ENTRY_FLAG_ECS_SYSTEM = wire.TPAK_ENTRY_FLAG_ECS_SYSTEM;
pub const TPAK_ENTRY_FLAG_EXPORT = wire.TPAK_ENTRY_FLAG_EXPORT;
pub const TPAK_ENTRY_FLAG_NATIVE_SYMBOL = wire.TPAK_ENTRY_FLAG_NATIVE_SYMBOL;
pub const TPAK_PLATFORM_PC = wire.TPAK_PLATFORM_PC;
pub const TPAK_PLATFORM_ANDROID = wire.TPAK_PLATFORM_ANDROID;
pub const TPAK_PLATFORM_IOS = wire.TPAK_PLATFORM_IOS;
pub const TPAK_PLATFORM_CONSOLE = wire.TPAK_PLATFORM_CONSOLE;
pub const TPAK_KNOWN_HEADER_FLAGS = wire.TPAK_KNOWN_HEADER_FLAGS;
pub const TpakError = wire.TpakError;
pub const TpakHeader = wire.TpakHeader;
pub const TpakManifestEntry = wire.TpakManifestEntry;
pub const TpakParsedView = wire.TpakParsedView;
pub const TpakBuildEntry = wire.TpakBuildEntry;
pub const TpakBuildInput = wire.TpakBuildInput;
pub const computeSha256 = wire.computeSha256;
pub const sigHash64FromDigest = wire.sigHash64FromDigest;
pub const validatePublicKeyBytes = wire.validatePublicKeyBytes;
pub const checkWxPolicy = wire.checkWxPolicy;
pub const encodeTpakAlloc = wire.encodeTpakAlloc;
pub const verifyAndParseTpak = wire.verifyAndParseTpak;

const HotReloadRuntime = manager.HotReloadRuntime;
const OwnedBcModule = types.OwnedBcModule;
const SlotDescriptor = types.SlotDescriptor;

// ============================================================================
// Dual-Slot Mounted State & Multi-Engine Refcounted `PatchRedirectTable`
// ============================================================================
pub const MAX_BOUND_REDIRECT_TABLES: usize = 64;
pub const MAX_REDIRECT_TRAMPOLINES: usize = 512;
pub const TrampolineTable = *const [MAX_REDIRECT_TRAMPOLINES]host_types.TsfgHotNativeFn;

pub const PatchRedirectBinding = struct {
    table_ptr: [*]?*anyopaque,
    descriptors: [*]const host_types.TsfgPatchRedirectEntry,
    slot_count: u32,
    trampolines: TrampolineTable,

    pub fn eql(a: PatchRedirectBinding, b: PatchRedirectBinding) bool {
        return a.table_ptr == b.table_ptr and
            a.descriptors == b.descriptors and
            a.slot_count == b.slot_count and
            a.trampolines == b.trampolines;
    }
};

pub const BoundRedirectTable = struct {
    binding: PatchRedirectBinding,
    vbase: u32 = 0,
    patched_slots_mask: u256 = 0,
    static_ref_count: u32 = 0,
    is_primary: bool = false,
    module_name_buf: [TPAK_MAX_NAME_LEN]u8 = [_]u8{0} ** TPAK_MAX_NAME_LEN,
    module_name_len: u16 = 0,
    global_block_idx: u32 = 0,

    pub fn moduleName(self: *const BoundRedirectTable) []const u8 {
        return self.module_name_buf[0..self.module_name_len];
    }

    pub fn setModuleName(self: *BoundRedirectTable, name: []const u8) void {
        const n: usize = @min(name.len, self.module_name_buf.len);
        if (n > 0) @memcpy(self.module_name_buf[0..n], name[0..n]);
        self.module_name_len = @intCast(n);
    }
};

pub const TpakEngineHooks = struct {
    ctx: ?*anyopaque = null,
    init_vm_fn: *const fn (ctx: ?*anyopaque, vm_inst: *vm.VmInstance) void,
    register_vm_fn: ?*const fn (ctx: ?*anyopaque, vm_mod: *const bc.VerifiedModule, vm_inst: *vm.VmInstance, target_gblk_idx: u32, mod_name: []const u8) TpakError!u32 = null,
    rebind_vm_globals_fn: ?*const fn (ctx: ?*anyopaque, cross_tier_mod_id: u32, new_gblk_idx: u32) void = null,
    unregister_vm_fn: ?*const fn (ctx: ?*anyopaque, cross_tier_mod_id: u32) void = null,
    is_quiescent_fn: *const fn (ctx: ?*anyopaque) bool,
    is_cold_mount_fn: *const fn (ctx: ?*anyopaque) bool,
};

pub const CoroValidateHook = struct {
    ctx: ?*anyopaque = null,
    validate_fn: *const fn (ctx: ?*anyopaque, old_tmeta_json: ?[]const u8, new_tmeta_json: []const u8) TpakError!void,
};

const GlobalRedirectTableEntry = struct {
    table_ptr: [*]?*anyopaque,
    descriptors: [*]const host_types.TsfgPatchRedirectEntry,
    slot_count: u32,
    vbase: u32,
    engine_bind_count: u32 = 0,
    slot_patch_counts: [MAX_PATCH_REDIRECT_SLOTS]u32 = [_]u32{0} ** MAX_PATCH_REDIRECT_SLOTS,
};

const MAX_GLOBAL_REDIRECT_TABLES: usize = 64;
var global_redirect_lock: types.SpinLock = .{};
var global_redirect_tables: [MAX_GLOBAL_REDIRECT_TABLES]?GlobalRedirectTableEntry = [_]?GlobalRedirectTableEntry{null} ** MAX_GLOBAL_REDIRECT_TABLES;

fn vrangeOverlapsLocked(cand_base: u32, cand_len: u32) bool {
    const cand_end = cand_base +| cand_len;
    for (&global_redirect_tables) |*slot| {
        if (slot.*) |*ent| {
            const ent_end = ent.vbase +| ent.slot_count;
            if (cand_base < ent_end and ent.vbase < cand_end) return true;
        }
    }
    return false;
}

fn findFreeVBaseLocked(slot_count: u32) ?u32 {
    if (slot_count == 0 or slot_count > MAX_REDIRECT_TRAMPOLINES) return null;
    var cand: u32 = 0;
    const limit: u32 = @intCast(MAX_REDIRECT_TRAMPOLINES);
    while (cand + slot_count <= limit) {
        var blocked_end: u32 = 0;
        for (&global_redirect_tables) |*slot| {
            if (slot.*) |*ent| {
                const ent_end = ent.vbase +| ent.slot_count;
                if (cand < ent_end and ent.vbase < cand + slot_count) {
                    if (ent_end > blocked_end) blocked_end = ent_end;
                }
            }
        }
        if (blocked_end == 0) return cand;
        cand = blocked_end;
    }
    return null;
}

fn registerGlobalRedirectTable(rb: PatchRedirectBinding) TpakError!u32 {
    global_redirect_lock.lock();
    defer global_redirect_lock.unlock();
    var free_idx: ?usize = null;
    for (&global_redirect_tables, 0..) |*slot, i| {
        if (slot.*) |*ent| {
            if (ent.table_ptr == rb.table_ptr) {
                if (rb.slot_count > ent.slot_count) {
                    const extra = rb.slot_count - ent.slot_count;
                    if (ent.vbase + rb.slot_count > MAX_REDIRECT_TRAMPOLINES or
                        vrangeOverlapsLocked(ent.vbase + ent.slot_count, extra))
                    {
                        return error.SlotBindingMismatch;
                    }
                    ent.slot_count = rb.slot_count;
                    ent.descriptors = rb.descriptors;
                }
                ent.engine_bind_count += 1;
                return ent.vbase;
            }
        } else if (free_idx == null) {
            free_idx = i;
        }
    }
    const fi = free_idx orelse return error.SlotBindingMismatch;
    const vbase = findFreeVBaseLocked(rb.slot_count) orelse return error.SlotBindingMismatch;
    global_redirect_tables[fi] = .{
        .table_ptr = rb.table_ptr,
        .descriptors = rb.descriptors,
        .slot_count = rb.slot_count,
        .vbase = vbase,
        .engine_bind_count = 1,
    };
    return vbase;
}

fn unregisterGlobalRedirectTable(rb: PatchRedirectBinding) void {
    global_redirect_lock.lock();
    defer global_redirect_lock.unlock();
    for (&global_redirect_tables) |*slot| {
        if (slot.*) |*ent| {
            if (ent.table_ptr == rb.table_ptr) {
                if (ent.engine_bind_count > 1) {
                    ent.engine_bind_count -= 1;
                } else {
                    slot.* = null;
                }
                return;
            }
        }
    }
}

/// Refcounted multi-engine transition from `old_mask` -> `new_mask` on `rb.table_ptr`.
/// Only restores a table slot to `original_fn_ptr` when the last engine patching that slot unpatches it.
fn syncGlobalRedirectSlots(rb: PatchRedirectBinding, vbase: u32, engine_mask: *u256, new_mask: u256) void {
    const old_mask = engine_mask.*;
    engine_mask.* = new_mask;

    global_redirect_lock.lock();
    defer global_redirect_lock.unlock();

    var found_ent: ?*GlobalRedirectTableEntry = null;
    for (&global_redirect_tables) |*slot| {
        if (slot.*) |*ent| {
            if (ent.table_ptr == rb.table_ptr) {
                found_ent = ent;
                break;
            }
        }
    }

    const n: usize = @min(@as(usize, rb.slot_count), MAX_PATCH_REDIRECT_SLOTS);
    for (0..n) |i| {
        const bit: u256 = @as(u256, 1) << @intCast(i);
        const was_patched = (old_mask & bit) != 0;
        const now_patched = (new_mask & bit) != 0;
        if (!was_patched and now_patched) {
            const vslot: usize = @as(usize, vbase) + i;
            if (vslot >= MAX_REDIRECT_TRAMPOLINES) continue;
            if (found_ent) |ent| ent.slot_patch_counts[i] += 1;
            const tramp_ptr: ?*anyopaque = @ptrFromInt(@intFromPtr(rb.trampolines[vslot]));
            @atomicStore(?*anyopaque, &rb.table_ptr[i], tramp_ptr, .release);
        } else if (was_patched and !now_patched) {
            var remaining: u32 = 0;
            if (found_ent) |ent| {
                if (ent.slot_patch_counts[i] > 0) ent.slot_patch_counts[i] -= 1;
                remaining = ent.slot_patch_counts[i];
            }
            if (remaining == 0) {
                @atomicStore(?*anyopaque, &rb.table_ptr[i], rb.descriptors[i].original_fn_ptr, .release);
            }
        }
    }
}

/// Fallback lookup for an unpatched engine entering a process-global trampoline slot
/// when that engine did not explicitly bind the redirect table itself.
pub fn lookupGlobalOriginalFn(vslot: u32) ?*anyopaque {
    if (vslot >= MAX_REDIRECT_TRAMPOLINES) return null;
    global_redirect_lock.lock();
    defer global_redirect_lock.unlock();
    var matched: ?*anyopaque = null;
    for (&global_redirect_tables) |*slot| {
        if (slot.*) |*ent| {
            if (vslot >= ent.vbase and vslot < ent.vbase + ent.slot_count) {
                const local_idx = vslot - ent.vbase;
                if (local_idx < MAX_PATCH_REDIRECT_SLOTS and ent.slot_patch_counts[local_idx] > 0) {
                    const orig = ent.descriptors[local_idx].original_fn_ptr;
                    if (matched == null) {
                        matched = orig;
                    } else if (matched != orig) {
                        return null;
                    }
                }
            }
        }
    }
    return matched;
}

fn slotMaskForTable(bt: *const BoundRedirectTable, slot: *const TpakSlot) u256 {
    var mask: u256 = 0;
    const limit: u32 = @min(bt.binding.slot_count, @as(u32, MAX_PATCH_REDIRECT_SLOTS));
    for (slot.bindings) |b| {
        if (b.slot_id != TPAK_NO_SLOT and b.slot_id < limit and b.resolved_table_ptr == bt.binding.table_ptr) {
            mask |= (@as(u256, 1) << @intCast(b.slot_id));
        }
    }
    return mask;
}

pub const TpakMountedModule = struct {
    bc_offset: u32,
    bc_len: u32,
    owned_mod: *OwnedBcModule,
    vm_inst: *vm.VmInstance,
    cross_tier_mod_id: u32 = 0,
    bound_global_block_idx: u32 = 0,
    target_module_name: []u8 = &.{},
};

pub const TpakSlotBinding = struct {
    slot_id: u32,
    resolved_vslot: u32 = TPAK_NO_SLOT,
    resolved_table_ptr: ?[*]?*anyopaque = null,
    function_id: u32,
    module_idx: u32,
    patch_fn_idx: u32,
    param_count: u16,
    sig_hash: u64,
    bc_fn_id: [32]u8,
    module_name: []u8 = &.{},
    fn_name: []u8 = &.{},
};

pub const TpakSlot = struct {
    patch_epoch: u64,
    content_sha256: [32]u8,
    base_build_hash: [32]u8,
    modules: []TpakMountedModule,
    bindings: []TpakSlotBinding,
    tmeta_json: ?[]u8 = null,
    hook_ctx: ?*anyopaque = null,
    unregister_vm_fn: ?*const fn (ctx: ?*anyopaque, cross_tier_mod_id: u32) void = null,
    ref_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    active_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn retain(self: *TpakSlot) void {
        _ = self.ref_count.fetchAdd(1, .acq_rel);
    }

    pub fn release(self: *TpakSlot, allocator: std.mem.Allocator) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.deinit(allocator);
        }
    }

    pub fn enterCall(self: *TpakSlot) void {
        _ = self.active_calls.fetchAdd(1, .acq_rel);
    }

    pub fn leaveCall(self: *TpakSlot) void {
        _ = self.active_calls.fetchSub(1, .acq_rel);
    }

    pub fn activeDepth(self: *const TpakSlot) u32 {
        var total: u32 = self.active_calls.load(.acquire);
        for (self.modules) |m| total +|= m.vm_inst.depth;
        return total;
    }

    pub fn findRedirectSlot(self: *const TpakSlot, slot_id: u32) ?TpakSlotBinding {
        for (self.bindings) |b| if (b.slot_id == slot_id) return b;
        return null;
    }

    pub fn findRedirectVSlot(self: *const TpakSlot, vslot: u32) ?TpakSlotBinding {
        if (vslot == TPAK_NO_SLOT) return null;
        for (self.bindings) |b| if (b.resolved_vslot == vslot) return b;
        return null;
    }

    pub fn hasFunctionId(self: *const TpakSlot, fid: u32) bool {
        for (self.bindings) |b| if (b.function_id == fid) return true;
        return false;
    }

    pub fn redirectSlotCount(self: *const TpakSlot) u32 {
        var count: u32 = 0;
        for (self.bindings) |b| if (b.slot_id != TPAK_NO_SLOT) {
            count += 1;
        };
        return count;
    }

    pub fn deinit(self: *TpakSlot, allocator: std.mem.Allocator) void {
        for (self.modules) |m| {
            if (self.unregister_vm_fn) |unreg| {
                if (m.cross_tier_mod_id != 0) unreg(self.hook_ctx, m.cross_tier_mod_id);
            }
            m.vm_inst.destroy();
            m.owned_mod.release(allocator);
            if (m.target_module_name.len > 0) allocator.free(m.target_module_name);
        }
        for (self.bindings) |b| {
            if (b.module_name.len > 0) allocator.free(b.module_name);
            if (b.fn_name.len > 0) allocator.free(b.fn_name);
        }
        if (self.modules.len > 0) allocator.free(self.modules);
        if (self.bindings.len > 0) allocator.free(self.bindings);
        if (self.tmeta_json) |tm| allocator.free(tm);
        allocator.destroy(self);
    }
};

fn makeHrSlotTrampoline(comptime vslot_idx: u32) host_types.TsfgHotNativeFn {
    return struct {
        fn call(eng_raw: ?*anyopaque, env_obj: ?*anyopaque, args: ?[*]const rt_mod.TsfgVal, argc: u32, out_val: ?*rt_mod.TsfgVal) callconv(.c) i32 {
            return dispatchStandaloneHrSlot(eng_raw, vslot_idx, env_obj, args, argc, out_val);
        }
    }.call;
}

pub const HR_SLOT_TRAMPOLINES: [MAX_REDIRECT_TRAMPOLINES]host_types.TsfgHotNativeFn = blk: {
    @setEvalBranchQuota(4096);
    var arr: [MAX_REDIRECT_TRAMPOLINES]host_types.TsfgHotNativeFn = undefined;
    for (0..MAX_REDIRECT_TRAMPOLINES) |i| arr[i] = makeHrSlotTrampoline(@intCast(i));
    break :blk arr;
};

fn dispatchStandaloneHrSlot(
    eng_raw: ?*anyopaque,
    vslot_idx: u32,
    env_obj: ?*anyopaque,
    args_ptr: ?[*]const rt_mod.TsfgVal,
    argc: u32,
    out_val: ?*rt_mod.TsfgVal,
) i32 {
    if (out_val) |ov| ov.* = rt_mod.TsfgVal.undef();
    const hr: *HotReloadRuntime = @ptrCast(@alignCast(eng_raw orelse return 13));
    hr.publish_lock.lock();
    const slot_opt = hr.tpak.active_tpak.load(.acquire);
    var pinned_slot: ?*TpakSlot = null;
    var matched_binding: ?TpakSlotBinding = null;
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
        orig_fallback = hr.tpak.lookupOriginalFnByVSlotLocked(vslot_idx);
    }
    hr.publish_lock.unlock();

    if (pinned_slot == null) {
        const orig_ptr: ?*anyopaque = orig_fallback orelse lookupGlobalOriginalFn(vslot_idx);
        if (orig_ptr) |op| {
            const orig_fn: host_types.TsfgHotNativeFn = @ptrFromInt(@intFromPtr(op));
            return orig_fn(eng_raw, env_obj, args_ptr, argc, out_val);
        }
        return 13;
    }

    const slot = pinned_slot.?;
    const binding = matched_binding.?;
    defer {
        slot.leaveCall();
        slot.release(hr.allocator);
    }

    const m = slot.modules[binding.module_idx];
    var stack_args: [64]vm.TypedVal = undefined;
    const n: usize = @min(@as(usize, argc), stack_args.len);
    if (args_ptr) |ap| for (0..n) |i| {
        stack_args[i] = vm.TypedVal.fromTsfgVal(ap[i]);
    };
    const res = m.vm_inst.callFunctionInModuleReentrant(&m.owned_mod.mod, binding.patch_fn_idx, stack_args[0..n], .{}, null);
    if (res.status == .ok) {
        if (out_val) |ov| ov.* = res.value.toTsfgVal();
        return 0;
    }
    hr.tpak.recordCrashSentinelTrap();
    return if (res.status == .managed_exception) 1 else 13;
}

pub const TpakManager = struct {
    pinned_pubkey: ?[32]u8 = null,
    pinned_base_hash: ?[32]u8 = null,
    redirect_binding: ?PatchRedirectBinding = null,
    bound_tables: [MAX_BOUND_REDIRECT_TABLES]?BoundRedirectTable = [_]?BoundRedirectTable{null} ** MAX_BOUND_REDIRECT_TABLES,
    bound_table_count: u32 = 0,
    bound_tables_gen: u64 = 0,
    active_tpak: std.atomic.Value(?*TpakSlot) = std.atomic.Value(?*TpakSlot).init(null),
    last_known_good_tpak: std.atomic.Value(?*TpakSlot) = std.atomic.Value(?*TpakSlot).init(null),
    base_cell_descs: std.AutoHashMapUnmanaged(u32, *SlotDescriptor) = .empty,
    engine_hooks: ?TpakEngineHooks = null,
    coro_validate_hook: ?CoroValidateHook = null,
    mount_count: u32 = 0,
    rollback_count: u32 = 0,
    reject_count: u32 = 0,
    crash_sentinel_traps: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// Sum of active `.tpak` call frames across `active_tpak` and `last_known_good_tpak`.
    /// Used by `TsfgEngine.activeVmDepth`, `clearTrapIfIdle`, and `isEngineQuiescent`.
    pub fn activeVmDepth(self: *const TpakManager) u32 {
        var total: u32 = 0;
        if (self.active_tpak.load(.acquire)) |act| total +|= act.activeDepth();
        if (self.last_known_good_tpak.load(.acquire)) |lkg| total +|= lkg.activeDepth();
        return total;
    }

    /// Returns `true` iff any `.tpak` archive, key, base hash, or redirect table is active/pinned.
    /// Used by `canSwitchAllocator` to prevent silently wiping live `.tpak` state.
    pub fn hasActiveState(self: *const TpakManager) bool {
        return self.active_tpak.load(.acquire) != null or
            self.last_known_good_tpak.load(.acquire) != null or
            self.pinned_pubkey != null or
            self.pinned_base_hash != null or
            self.redirect_binding != null or
            self.bound_table_count > 0;
    }

    pub fn setEngineHooks(self: *TpakManager, hooks: ?TpakEngineHooks) void {
        self.engine_hooks = hooks;
    }

    pub fn setCoroValidateHook(self: *TpakManager, hook: ?CoroValidateHook) void {
        self.coro_validate_hook = hook;
    }

    pub fn lookupOriginalFnByVSlotLocked(self: *const TpakManager, vslot: u32) ?*anyopaque {
        for (&self.bound_tables) |*slot| {
            if (slot.*) |*bt| {
                if (vslot >= bt.vbase and vslot < bt.vbase + bt.binding.slot_count) {
                    const local_idx = vslot - bt.vbase;
                    return bt.binding.descriptors[local_idx].original_fn_ptr;
                }
            }
        }
        return null;
    }

    fn syncAllBoundTablesLocked(self: *TpakManager, active_slot: ?*TpakSlot) void {
        if (active_slot) |s| {
            resolveSlotBindingsForTables(&self.bound_tables, s, self.engine_hooks);
        }
        if (self.last_known_good_tpak.load(.acquire)) |lkg| {
            resolveSlotBindingsForTables(&self.bound_tables, lkg, self.engine_hooks);
        }
        for (&self.bound_tables) |*slot| {
            if (slot.*) |*bt| {
                const new_mask: u256 = if (active_slot) |s| slotMaskForTable(bt, s) else 0;
                syncGlobalRedirectSlots(bt.binding, bt.vbase, &bt.patched_slots_mask, new_mask);
            }
        }
    }

    pub fn deinit(self: *TpakManager, hr: *HotReloadRuntime) void {
        for (&self.bound_tables) |*slot| {
            if (slot.*) |*bt| {
                syncGlobalRedirectSlots(bt.binding, bt.vbase, &bt.patched_slots_mask, 0);
                unregisterGlobalRedirectTable(bt.binding);
                slot.* = null;
            }
        }
        self.bound_table_count = 0;
        self.redirect_binding = null;
        if (self.active_tpak.swap(null, .acq_rel)) |slot| {
            slot.release(hr.allocator);
        }
        if (self.last_known_good_tpak.swap(null, .acq_rel)) |lkg| {
            lkg.release(hr.allocator);
        }
        var it = self.base_cell_descs.valueIterator();
        while (it.next()) |dp| _ = dp.*.destroyOwned(hr.allocator, &hr.rt.gc);
        self.base_cell_descs.deinit(hr.allocator);
        self.base_cell_descs = .empty;
    }

    pub fn setPublicKey(self: *TpakManager, hr: *HotReloadRuntime, pubkey: ?[32]u8) TpakError!void {
        if (pubkey) |pk| _ = try validatePublicKeyBytes(pk);
        hr.publish_lock.lock();
        defer hr.publish_lock.unlock();
        self.pinned_pubkey = pubkey;
    }

    pub fn setBaseBuildHash(self: *TpakManager, hr: *HotReloadRuntime, base_hash: ?[32]u8) void {
        hr.publish_lock.lock();
        defer hr.publish_lock.unlock();
        self.pinned_base_hash = base_hash;
    }

    pub fn bindRedirectTable(
        self: *TpakManager,
        hr: *HotReloadRuntime,
        table_ptr: ?[*]?*anyopaque,
        descriptors: ?[*]const host_types.TsfgPatchRedirectEntry,
        slot_count: u32,
        trampolines_opt: ?TrampolineTable,
    ) TpakError!void {
        hr.publish_lock.lock();
        defer hr.publish_lock.unlock();

        var primary_idx: ?usize = null;
        for (&self.bound_tables, 0..) |*slot, i| {
            if (slot.*) |bt| {
                if (bt.is_primary) primary_idx = i;
            }
        }

        if (table_ptr == null or descriptors == null or slot_count == 0) {
            if (primary_idx) |pi| {
                var prev = &self.bound_tables[pi].?;
                prev.is_primary = false;
                if (prev.static_ref_count == 0) {
                    syncGlobalRedirectSlots(prev.binding, prev.vbase, &prev.patched_slots_mask, 0);
                    unregisterGlobalRedirectTable(prev.binding);
                    self.bound_tables[pi] = null;
                    self.bound_table_count -|= 1;
                }
                self.bound_tables_gen +%= 1;
                self.syncAllBoundTablesLocked(self.active_tpak.load(.acquire));
            }
            self.redirect_binding = null;
            return;
        }
        if (slot_count > MAX_PATCH_REDIRECT_SLOTS) return error.SlotBindingMismatch;
        const binding = PatchRedirectBinding{
            .table_ptr = table_ptr.?,
            .descriptors = descriptors.?,
            .slot_count = slot_count,
            .trampolines = trampolines_opt orelse &HR_SLOT_TRAMPOLINES,
        };

        var existing_idx: ?usize = null;
        for (&self.bound_tables, 0..) |*slot, i| {
            if (slot.*) |bt| {
                if (bt.binding.table_ptr == binding.table_ptr) {
                    existing_idx = i;
                    break;
                }
            }
        }

        if (existing_idx) |ei| {
            const existing = &self.bound_tables[ei].?;
            if (existing.static_ref_count > 0) {
                if (existing.binding.descriptors != binding.descriptors or existing.binding.slot_count != binding.slot_count) {
                    return error.SlotBindingMismatch;
                }
                if (primary_idx) |pi| {
                    if (pi != ei) {
                        var prev = &self.bound_tables[pi].?;
                        prev.is_primary = false;
                        if (prev.static_ref_count == 0) {
                            syncGlobalRedirectSlots(prev.binding, prev.vbase, &prev.patched_slots_mask, 0);
                            unregisterGlobalRedirectTable(prev.binding);
                            self.bound_tables[pi] = null;
                            self.bound_table_count -|= 1;
                        }
                    }
                }
                existing.is_primary = true;
                self.bound_tables_gen +%= 1;
                self.redirect_binding = binding;
                self.syncAllBoundTablesLocked(self.active_tpak.load(.acquire));
                return;
            }
            if (!existing.binding.eql(binding)) {
                syncGlobalRedirectSlots(existing.binding, existing.vbase, &existing.patched_slots_mask, 0);
                unregisterGlobalRedirectTable(existing.binding);
                const vbase = registerGlobalRedirectTable(binding) catch |err| {
                    self.bound_tables[ei] = null;
                    self.bound_table_count -|= 1;
                    self.redirect_binding = null;
                    self.bound_tables_gen +%= 1;
                    self.syncAllBoundTablesLocked(self.active_tpak.load(.acquire));
                    return err;
                };
                existing.* = .{
                    .binding = binding,
                    .vbase = vbase,
                    .patched_slots_mask = 0,
                    .static_ref_count = 0,
                    .is_primary = true,
                };
                self.bound_tables_gen +%= 1;
            }
            self.redirect_binding = binding;
            self.syncAllBoundTablesLocked(self.active_tpak.load(.acquire));
            return;
        }

        if (primary_idx) |pi| {
            var prev = &self.bound_tables[pi].?;
            if (prev.static_ref_count == 0) {
                syncGlobalRedirectSlots(prev.binding, prev.vbase, &prev.patched_slots_mask, 0);
                unregisterGlobalRedirectTable(prev.binding);
                const vbase = registerGlobalRedirectTable(binding) catch |err| {
                    self.bound_tables[pi] = null;
                    self.bound_table_count -|= 1;
                    self.redirect_binding = null;
                    self.bound_tables_gen +%= 1;
                    self.syncAllBoundTablesLocked(self.active_tpak.load(.acquire));
                    return err;
                };
                prev.* = .{
                    .binding = binding,
                    .vbase = vbase,
                    .patched_slots_mask = 0,
                    .static_ref_count = 0,
                    .is_primary = true,
                };
                self.bound_tables_gen +%= 1;
                self.redirect_binding = binding;
                self.syncAllBoundTablesLocked(self.active_tpak.load(.acquire));
                return;
            }
        }

        var free_idx: ?usize = null;
        for (&self.bound_tables, 0..) |*slot, i| {
            if (slot.* == null) {
                free_idx = i;
                break;
            }
        }
        const fi = free_idx orelse return error.SlotBindingMismatch;
        const vbase = try registerGlobalRedirectTable(binding);
        if (primary_idx) |pi| {
            self.bound_tables[pi].?.is_primary = false;
        }
        self.bound_tables[fi] = .{
            .binding = binding,
            .vbase = vbase,
            .patched_slots_mask = 0,
            .static_ref_count = 0,
            .is_primary = true,
        };
        self.bound_table_count += 1;
        self.bound_tables_gen +%= 1;
        self.redirect_binding = binding;
        self.syncAllBoundTablesLocked(self.active_tpak.load(.acquire));
    }

    /// Bind an additional per-module static AOT `PatchRedirectTable` (deduplicated & refcounted by `table_ptr`
    /// across ALL bound tables including `is_primary`).
    pub fn bindStaticRedirectTable(
        self: *TpakManager,
        hr: *HotReloadRuntime,
        table_ptr: [*]?*anyopaque,
        descriptors: [*]const host_types.TsfgPatchRedirectEntry,
        slot_count: u32,
        trampolines_opt: ?TrampolineTable,
        module_name: []const u8,
        global_block_idx: u32,
    ) TpakError!void {
        if (slot_count == 0 or slot_count > MAX_PATCH_REDIRECT_SLOTS) return error.SlotBindingMismatch;
        if (module_name.len > TPAK_MAX_NAME_LEN) return error.SlotBindingMismatch;
        hr.publish_lock.lock();
        defer hr.publish_lock.unlock();

        const binding = PatchRedirectBinding{
            .table_ptr = table_ptr,
            .descriptors = descriptors,
            .slot_count = slot_count,
            .trampolines = trampolines_opt orelse &HR_SLOT_TRAMPOLINES,
        };

        var free_idx: ?usize = null;
        for (&self.bound_tables, 0..) |*slot, i| {
            if (slot.*) |*bt| {
                if (bt.binding.table_ptr == table_ptr) {
                    if (bt.binding.descriptors != descriptors or bt.binding.slot_count != slot_count) {
                        return error.SlotBindingMismatch;
                    }
                    const cur_name = bt.moduleName();
                    if (cur_name.len > 0 and module_name.len > 0 and !std.mem.eql(u8, cur_name, module_name)) {
                        return error.SlotBindingMismatch;
                    }
                    var metadata_updated = false;
                    if (cur_name.len == 0 and module_name.len > 0) {
                        bt.setModuleName(module_name);
                        metadata_updated = true;
                    }
                    if (bt.global_block_idx == 0 and global_block_idx != 0) {
                        bt.global_block_idx = global_block_idx;
                        metadata_updated = true;
                    }
                    bt.static_ref_count += 1;
                    if (metadata_updated) {
                        self.bound_tables_gen +%= 1;
                        self.syncAllBoundTablesLocked(self.active_tpak.load(.acquire));
                    }
                    return;
                }
            } else if (free_idx == null) {
                free_idx = i;
            }
        }
        const fi = free_idx orelse return error.SlotBindingMismatch;
        const vbase = try registerGlobalRedirectTable(binding);
        var entry = BoundRedirectTable{
            .binding = binding,
            .vbase = vbase,
            .patched_slots_mask = 0,
            .static_ref_count = 1,
            .is_primary = false,
            .global_block_idx = global_block_idx,
        };
        entry.setModuleName(module_name);
        self.bound_tables[fi] = entry;
        self.bound_table_count += 1;
        self.bound_tables_gen +%= 1;
        self.syncAllBoundTablesLocked(self.active_tpak.load(.acquire));
    }

    /// Unbind a previously bound per-module static AOT `PatchRedirectTable` on module unload.
    pub fn unbindStaticRedirectTable(
        self: *TpakManager,
        hr: *HotReloadRuntime,
        table_ptr: [*]?*anyopaque,
    ) void {
        hr.publish_lock.lock();
        defer hr.publish_lock.unlock();
        for (&self.bound_tables) |*slot| {
            if (slot.*) |*bt| {
                if (bt.binding.table_ptr == table_ptr and bt.static_ref_count > 0) {
                    bt.static_ref_count -= 1;
                    if (bt.static_ref_count == 0) {
                        if (!bt.is_primary) {
                            syncGlobalRedirectSlots(bt.binding, bt.vbase, &bt.patched_slots_mask, 0);
                            unregisterGlobalRedirectTable(bt.binding);
                            slot.* = null;
                            self.bound_table_count -|= 1;
                        } else {
                            bt.global_block_idx = 0;
                            bt.module_name_len = 0;
                        }
                        self.bound_tables_gen +%= 1;
                        self.syncAllBoundTablesLocked(self.active_tpak.load(.acquire));
                    }
                    return;
                }
            }
        }
    }

    pub fn recordCrashSentinelTrap(self: *TpakManager) void {
        _ = self.crash_sentinel_traps.fetchAdd(1, .acq_rel);
    }

    pub fn getStatus(self: *const TpakManager, hr: *HotReloadRuntime) host_types.TsfgTpakStatus {
        hr.publish_lock.lock();
        defer hr.publish_lock.unlock();
        const act_opt = self.active_tpak.load(.acquire);
        const lkg_opt = self.last_known_good_tpak.load(.acquire);
        var st = host_types.TsfgTpakStatus{
            .struct_size = @sizeOf(host_types.TsfgTpakStatus),
            .has_public_key = if (self.pinned_pubkey != null) 1 else 0,
            .has_active_tpak = if (act_opt != null) 1 else 0,
            .has_last_known_good = if (lkg_opt != null) 1 else 0,
            .mount_count = self.mount_count,
            .rollback_count = self.rollback_count,
            .reject_count = self.reject_count,
            .crash_sentinel_traps = self.crash_sentinel_traps.load(.acquire),
        };
        if (act_opt) |act| {
            st.active_epoch = act.patch_epoch;
            st.active_entry_count = @intCast(act.bindings.len);
            st.active_redirect_slots = act.redirectSlotCount();
            st.active_content_sha256 = act.content_sha256;
        }
        if (lkg_opt) |lkg| st.last_known_good_epoch = lkg.patch_epoch;
        if (self.pinned_base_hash) |bh| st.pinned_base_build_hash = bh;
        return st;
    }

    /// Cold-mount a signed `.tpak` archive fail-closed (zero live mutation on any failure).
    pub fn mountTpak(
        self: *TpakManager,
        hr: *HotReloadRuntime,
        tpak_bytes: []const u8,
        explicit_pubkey: ?[32]u8,
        is_cold_mount: bool,
    ) TpakError!void {
        if (!is_cold_mount) {
            self.recordReject(hr);
            return error.NotColdMount;
        }
        if (explicit_pubkey) |epk| {
            _ = validatePublicKeyBytes(epk) catch {
                self.recordReject(hr);
                return error.InvalidPublicKey;
            };
        }

        var pubkey: [32]u8 = undefined;
        var expected_base_hash: ?[32]u8 = null;
        var active_epoch: u64 = 0;
        var tables_snapshot: [MAX_BOUND_REDIRECT_TABLES]?BoundRedirectTable = [_]?BoundRedirectTable{null} ** MAX_BOUND_REDIRECT_TABLES;
        var tables_gen_snapshot: u64 = 0;
        var hooks_snapshot: ?TpakEngineHooks = null;
        {
            hr.publish_lock.lock();
            defer hr.publish_lock.unlock();
            if (hr.stopped or self.activeVmDepth() != 0) {
                self.reject_count += 1;
                return error.ExecutionBusy;
            }
            if (explicit_pubkey) |epk| {
                if (self.pinned_pubkey) |ppk| {
                    if (!std.mem.eql(u8, &ppk, &epk)) {
                        self.reject_count += 1;
                        return error.InvalidPublicKey;
                    }
                }
                pubkey = epk;
            } else if (self.pinned_pubkey) |ppk| {
                pubkey = ppk;
            } else {
                self.reject_count += 1;
                return error.NoPublicKey;
            }
            expected_base_hash = self.pinned_base_hash;
            if (self.active_tpak.load(.acquire)) |act| active_epoch = act.patch_epoch;
            tables_snapshot = self.bound_tables;
            tables_gen_snapshot = self.bound_tables_gen;
            hooks_snapshot = self.engine_hooks;
        }

        var parsed = verifyAndParseTpak(hr.allocator, tpak_bytes, pubkey, expected_base_hash, active_epoch) catch |err| {
            self.recordReject(hr);
            return err;
        };
        defer parsed.deinit(hr.allocator);

        var coro_checked_epoch: u64 = 0;
        var coro_hook_checked = false;
        hr.publish_lock.lock();
        const chook_snap = self.coro_validate_hook;
        var coro_act_pin: ?*TpakSlot = null;
        if (chook_snap != null) {
            coro_act_pin = self.active_tpak.load(.acquire);
            if (coro_act_pin) |ap| {
                ap.retain();
                coro_checked_epoch = ap.patch_epoch;
            }
            coro_hook_checked = true;
        }
        hr.publish_lock.unlock();
        if (chook_snap) |chook| {
            defer if (coro_act_pin) |ap| ap.release(hr.allocator);
            const old_tmeta: ?[]const u8 = if (coro_act_pin) |ap| ap.tmeta_json else null;
            chook.validate_fn(chook.ctx, old_tmeta, parsed.metadata_section) catch |err| {
                self.recordReject(hr);
                return err;
            };
        }

        validateRedirectContractsMulti(&tables_snapshot, parsed.entries) catch |err| {
            self.recordReject(hr);
            return err;
        };

        const new_slot = buildMountedSlot(hr, &parsed, &tables_snapshot, hooks_snapshot) catch |err| {
            self.recordReject(hr);
            return err;
        };
        var committed = false;
        errdefer if (!committed) new_slot.release(hr.allocator);

        const cell_descs = buildCellDescriptorsForSlot(hr, new_slot) catch |err| {
            self.recordReject(hr);
            return err;
        };
        errdefer {
            for (cell_descs) |cd| if (cd) |d| {
                _ = d.destroyOwned(hr.allocator, &hr.rt.gc);
            };
            hr.allocator.free(cell_descs);
        }

        var evicted_lkg: ?*TpakSlot = null;
        {
            hr.publish_lock.lock();
            defer hr.publish_lock.unlock();

            // Re-verify ALL security, epoch, binding, quiescence, and active-frame invariants under lock!
            if (hr.stopped or self.activeVmDepth() != 0) {
                self.reject_count += 1;
                return error.ExecutionBusy;
            }
            if (self.engine_hooks) |eh| {
                if (!eh.is_cold_mount_fn(eh.ctx)) {
                    self.reject_count += 1;
                    return error.NotColdMount;
                }
            }
            if (explicit_pubkey != null) {
                if (self.pinned_pubkey) |ppk| {
                    if (!std.mem.eql(u8, &ppk, &pubkey)) {
                        self.reject_count += 1;
                        return error.InvalidPublicKey;
                    }
                }
            } else {
                const ppk = self.pinned_pubkey orelse {
                    self.reject_count += 1;
                    return error.NoPublicKey;
                };
                if (!std.mem.eql(u8, &ppk, &pubkey)) {
                    self.reject_count += 1;
                    return error.InvalidPublicKey;
                }
            }
            if (self.pinned_base_hash) |bh| {
                if (!std.mem.eql(u8, &new_slot.base_build_hash, &bh)) {
                    self.reject_count += 1;
                    return error.BaseBuildHashMismatch;
                }
            }
            const cur_act = self.active_tpak.load(.acquire);
            const cur_epoch: u64 = if (cur_act) |act| act.patch_epoch else 0;
            if (coro_hook_checked and cur_epoch != coro_checked_epoch) {
                self.reject_count += 1;
                return error.ExecutionBusy;
            }
            if (new_slot.patch_epoch <= cur_epoch) {
                self.reject_count += 1;
                return error.DowngradeRejected;
            }
            if (self.bound_tables_gen != tables_gen_snapshot) {
                validateRedirectContractsMulti(&self.bound_tables, parsed.entries) catch |err| {
                    self.reject_count += 1;
                    return err;
                };
            }

            // Verify zero active frames on every target cell and every previously patched base cell
            for (new_slot.bindings) |b| {
                if (hr.cells.get(b.function_id)) |cell| {
                    if (cell.current.load(.acquire).active_frames.load(.acquire) != 0) {
                        self.reject_count += 1;
                        return error.ExecutionBusy;
                    }
                }
            }
            var base_it_chk = self.base_cell_descs.keyIterator();
            while (base_it_chk.next()) |fid_ptr| {
                if (hr.cells.get(fid_ptr.*)) |cell| {
                    if (cell.current.load(.acquire).active_frames.load(.acquire) != 0) {
                        self.reject_count += 1;
                        return error.ExecutionBusy;
                    }
                }
            }

            // Count exact new_base_count and stale cells BEFORE any mutation
            var new_base_count: u32 = 0;
            for (new_slot.bindings, 0..) |b, i| {
                const new_desc = cell_descs[i] orelse continue;
                if (hr.cells.get(b.function_id) == null) {
                    _ = new_desc.destroyOwned(hr.allocator, &hr.rt.gc);
                    cell_descs[i] = null;
                    continue;
                }
                if (!self.base_cell_descs.contains(b.function_id)) {
                    new_base_count += 1;
                }
            }
            if (new_base_count > 0) {
                self.base_cell_descs.ensureUnusedCapacity(hr.allocator, new_base_count) catch {
                    self.reject_count += 1;
                    return error.OutOfMemory;
                };
            }

            var stale_fids: std.ArrayListUnmanaged(u32) = .empty;
            defer stale_fids.deinit(hr.allocator);
            var base_it = self.base_cell_descs.keyIterator();
            while (base_it.next()) |fid_ptr| {
                if (!new_slot.hasFunctionId(fid_ptr.*)) {
                    stale_fids.append(hr.allocator, fid_ptr.*) catch {
                        self.reject_count += 1;
                        return error.OutOfMemory;
                    };
                }
            }
            const retire_need = new_slot.bindings.len + stale_fids.items.len;
            if (retire_need > 0) {
                hr.retired.ensureUnusedCapacity(hr.allocator, retire_need) catch {
                    self.reject_count += 1;
                    return error.OutOfMemory;
                };
            }

            // Infallible atomic commit: restore stale cells, install new cells, flip active/LKG slots!
            const ep = hr.global_epoch.fetchAdd(1, .acq_rel) + 1;
            for (stale_fids.items) |sfid| {
                if (self.base_cell_descs.fetchRemove(sfid)) |kv| {
                    restoreBaseCellLocked(hr, sfid, kv.value, ep);
                }
            }
            for (new_slot.bindings, 0..) |b, i| {
                const new_desc = cell_descs[i] orelse continue;
                const cell = hr.cells.get(b.function_id) orelse continue;
                const old_desc = cell.current.load(.acquire);
                new_desc.code_version = old_desc.code_version + 1;
                if (!self.base_cell_descs.contains(b.function_id)) {
                    self.base_cell_descs.putAssumeCapacity(b.function_id, old_desc);
                } else {
                    retireCellDescLocked(hr, old_desc, ep);
                }
                cell.current.store(new_desc, .release);
                cross_tier.mirrorToAttachedVmLocked(hr, b.function_id, new_desc);
                cell_descs[i] = null;
            }
            if (hr.attached_vm) |vi| vi.invalidateInlineCaches();

            resolveSlotBindingsForTables(&self.bound_tables, new_slot, self.engine_hooks);
            evicted_lkg = self.last_known_good_tpak.load(.acquire);
            self.last_known_good_tpak.store(self.active_tpak.load(.acquire), .release);
            self.active_tpak.store(new_slot, .release);
            committed = true;
            self.crash_sentinel_traps.store(0, .release);
            self.mount_count += 1;
            self.syncAllBoundTablesLocked(new_slot);
        }
        hr.allocator.free(cell_descs);
        if (evicted_lkg) |old| old.release(hr.allocator);
        _ = reclaim.reclaimRetired(hr);
    }

    /// Atomically roll back `active_tpak` to `last_known_good_tpak` (or unpatched base).
    pub fn rollbackTpak(self: *TpakManager, hr: *HotReloadRuntime, is_quiescent: bool) TpakError!void {
        if (!is_quiescent) return error.ExecutionBusy;

        var expected_active: *TpakSlot = undefined;
        var target_prev: ?*TpakSlot = null;
        {
            hr.publish_lock.lock();
            defer hr.publish_lock.unlock();
            if (hr.stopped or self.activeVmDepth() != 0) return error.ExecutionBusy;
            if (self.engine_hooks) |eh| {
                if (!eh.is_quiescent_fn(eh.ctx)) return error.ExecutionBusy;
            }
            expected_active = self.active_tpak.load(.acquire) orelse return error.NoRollbackSlot;
            expected_active.retain();
            target_prev = self.last_known_good_tpak.load(.acquire);
            if (target_prev) |prev| prev.retain();
        }
        defer expected_active.release(hr.allocator);
        defer if (target_prev) |prev| prev.release(hr.allocator);

        const restored_descs: []?*SlotDescriptor = if (target_prev) |prev|
            try buildCellDescriptorsForSlot(hr, prev)
        else
            &.{};
        defer if (restored_descs.len > 0) {
            for (restored_descs) |cd| if (cd) |d| {
                _ = d.destroyOwned(hr.allocator, &hr.rt.gc);
            };
            hr.allocator.free(restored_descs);
        };

        var old_active: ?*TpakSlot = null;
        {
            hr.publish_lock.lock();
            defer hr.publish_lock.unlock();
            if (hr.stopped or self.activeVmDepth() != 0) return error.ExecutionBusy;
            if (self.engine_hooks) |eh| {
                if (!eh.is_quiescent_fn(eh.ctx)) return error.ExecutionBusy;
            }
            const cur_active = self.active_tpak.load(.acquire) orelse return error.NoRollbackSlot;
            const cur_prev = self.last_known_good_tpak.load(.acquire);
            if (cur_active != expected_active or cur_prev != target_prev) return error.ExecutionBusy;

            // Verify zero active frames on all affected cells before committing rollback
            for (cur_active.bindings) |ob| {
                if (hr.cells.get(ob.function_id)) |cell| {
                    if (cell.current.load(.acquire).active_frames.load(.acquire) != 0) return error.ExecutionBusy;
                }
            }
            if (cur_prev) |p_slot| {
                for (p_slot.bindings) |pb| {
                    if (hr.cells.get(pb.function_id)) |cell| {
                        if (cell.current.load(.acquire).active_frames.load(.acquire) != 0) return error.ExecutionBusy;
                    }
                }
            }
            var base_chk = self.base_cell_descs.keyIterator();
            while (base_chk.next()) |fid_ptr| {
                if (hr.cells.get(fid_ptr.*)) |cell| {
                    if (cell.current.load(.acquire).active_frames.load(.acquire) != 0) return error.ExecutionBusy;
                }
            }

            const retire_need = cur_active.bindings.len + self.base_cell_descs.count() +
                (if (cur_prev) |p| p.bindings.len else 0);
            if (retire_need > 0) {
                hr.retired.ensureUnusedCapacity(hr.allocator, retire_need) catch return error.OutOfMemory;
            }

            old_active = cur_active;
            self.active_tpak.store(cur_prev, .release);
            self.last_known_good_tpak.store(null, .release);
            self.crash_sentinel_traps.store(0, .release);
            self.rollback_count += 1;

            const ep = hr.global_epoch.fetchAdd(1, .acq_rel) + 1;
            if (cur_prev) |p_slot| {
                for (cur_active.bindings) |ob| {
                    if (!p_slot.hasFunctionId(ob.function_id)) {
                        if (self.base_cell_descs.fetchRemove(ob.function_id)) |kv| {
                            restoreBaseCellLocked(hr, ob.function_id, kv.value, ep);
                        }
                    }
                }
                for (p_slot.bindings, 0..) |pb, i| {
                    if (i >= restored_descs.len) break;
                    const rdesc = restored_descs[i] orelse continue;
                    if (hr.cells.get(pb.function_id)) |cell| {
                        const old_desc = cell.current.load(.acquire);
                        rdesc.code_version = old_desc.code_version + 1;
                        retireCellDescLocked(hr, old_desc, ep);
                        cell.current.store(rdesc, .release);
                        cross_tier.mirrorToAttachedVmLocked(hr, pb.function_id, rdesc);
                        restored_descs[i] = null;
                    }
                }
                self.syncAllBoundTablesLocked(p_slot);
            } else {
                var it = self.base_cell_descs.iterator();
                while (it.next()) |kv| restoreBaseCellLocked(hr, kv.key_ptr.*, kv.value_ptr.*, ep);
                self.base_cell_descs.clearRetainingCapacity();
                self.syncAllBoundTablesLocked(null);
            }
            if (hr.attached_vm) |vi| vi.invalidateInlineCaches();
        }
        _ = reclaim.reclaimRetired(hr);
        if (old_active) |oa| oa.release(hr.allocator);
    }

    fn recordReject(self: *TpakManager, hr: *HotReloadRuntime) void {
        hr.publish_lock.lock();
        self.reject_count += 1;
        hr.total_rejections += 1;
        hr.publish_lock.unlock();
    }
};

fn entryMatchesTable(
    bt: *const BoundRedirectTable,
    module_name: []const u8,
    slot_id: u32,
    param_count: u16,
    sig_hash: u64,
    fn_name: []const u8,
) bool {
    const rb = bt.binding;
    if (slot_id >= rb.slot_count or slot_id >= MAX_PATCH_REDIRECT_SLOTS) return false;
    const tbl_mod = bt.moduleName();
    if (tbl_mod.len > 0 and module_name.len > 0 and !std.mem.eql(u8, tbl_mod, module_name)) {
        return false;
    }
    const desc = rb.descriptors[slot_id];
    if (desc.param_count != param_count) return false;
    // Fail closed when host descriptor requires a non-zero signature hash (even if sig_hash == 0)
    if (desc.sig_hash != 0 and desc.sig_hash != sig_hash) return false;
    if (desc.fn_name) |dn| {
        const expected_name = std.mem.span(dn);
        if (expected_name.len > 0 and !std.mem.eql(u8, expected_name, fn_name)) return false;
    }
    return true;
}

fn findUniqueMatchingTable(
    tables: *const [MAX_BOUND_REDIRECT_TABLES]?BoundRedirectTable,
    module_name: []const u8,
    slot_id: u32,
    param_count: u16,
    sig_hash: u64,
    fn_name: []const u8,
) ?BoundRedirectTable {
    var named_matched: ?BoundRedirectTable = null;
    var named_count: u32 = 0;
    var named_exact_matched: ?BoundRedirectTable = null;
    var named_exact_count: u32 = 0;

    var matched: ?BoundRedirectTable = null;
    var match_count: u32 = 0;
    var exact_matched: ?BoundRedirectTable = null;
    var exact_count: u32 = 0;

    for (tables) |*slot| {
        const bt = if (slot.*) |*b| b else continue;
        if (!entryMatchesTable(bt, module_name, slot_id, param_count, sig_hash, fn_name)) continue;
        const desc = bt.binding.descriptors[slot_id];
        const has_exact_name = if (desc.fn_name) |dn|
            (std.mem.span(dn).len > 0 and std.mem.eql(u8, std.mem.span(dn), fn_name))
        else
            false;
        const is_exact_sig = has_exact_name and desc.sig_hash != 0 and desc.sig_hash == sig_hash;

        const tbl_mod = bt.moduleName();
        if (tbl_mod.len > 0 and module_name.len > 0 and std.mem.eql(u8, tbl_mod, module_name)) {
            named_matched = bt.*;
            named_count += 1;
            if (is_exact_sig) {
                named_exact_matched = bt.*;
                named_exact_count += 1;
            }
        } else {
            matched = bt.*;
            match_count += 1;
            if (is_exact_sig) {
                exact_matched = bt.*;
                exact_count += 1;
            }
        }
    }
    if (named_count == 1) return named_matched;
    if (named_count > 1) return if (named_exact_count == 1) named_exact_matched else null;
    if (match_count == 1) return matched;
    if (exact_count == 1) return exact_matched;
    return null;
}

fn validateRedirectContractsMulti(
    tables: *const [MAX_BOUND_REDIRECT_TABLES]?BoundRedirectTable,
    entries: []const TpakManifestEntry,
) TpakError!void {
    var has_any_table = false;
    for (tables) |*slot| {
        if (slot.* != null) {
            has_any_table = true;
            break;
        }
    }
    if (!has_any_table) return;
    for (entries) |ent| {
        if (ent.slot_id == TPAK_NO_SLOT) continue;
        if (ent.sig_hash != sigHash64FromDigest(ent.sig_sha256)) return error.SlotBindingMismatch;
        if (findUniqueMatchingTable(tables, ent.module_name, ent.slot_id, ent.param_count, ent.sig_hash, ent.fn_name) == null) {
            return error.SlotBindingMismatch;
        }
    }
}

fn resolveSlotBindingsForTables(
    tables: *const [MAX_BOUND_REDIRECT_TABLES]?BoundRedirectTable,
    slot: *TpakSlot,
    hooks: ?TpakEngineHooks,
) void {
    for (slot.bindings) |*b| {
        b.resolved_table_ptr = null;
        b.resolved_vslot = TPAK_NO_SLOT;
        if (b.slot_id == TPAK_NO_SLOT) continue;
        if (findUniqueMatchingTable(tables, b.module_name, b.slot_id, b.param_count, b.sig_hash, b.fn_name)) |bt| {
            b.resolved_table_ptr = bt.binding.table_ptr;
            b.resolved_vslot = bt.vbase + b.slot_id;
            const mod_ptr = &slot.modules[b.module_idx];
            if (bt.global_block_idx != 0 and mod_ptr.bound_global_block_idx != bt.global_block_idx) {
                if (hooks) |eh| {
                    if (eh.rebind_vm_globals_fn) |rebind_fn| {
                        rebind_fn(eh.ctx, mod_ptr.cross_tier_mod_id, bt.global_block_idx);
                        mod_ptr.bound_global_block_idx = bt.global_block_idx;
                    }
                }
            }
        }
    }
}

fn buildMountedSlot(
    hr: *HotReloadRuntime,
    parsed: *const TpakParsedView,
    tables: *const [MAX_BOUND_REDIRECT_TABLES]?BoundRedirectTable,
    hooks: ?TpakEngineHooks,
) TpakError!*TpakSlot {
    if (parsed.native_section.len > 0 or (parsed.header.flags & host_types.TSFG_TPAK_FLAG_HAS_NATIVE) != 0) {
        return error.NativeSectionForbidden;
    }

    var mounted_mods: std.ArrayListUnmanaged(TpakMountedModule) = .empty;
    errdefer {
        for (mounted_mods.items) |m| {
            if (hooks) |eh| {
                if (eh.unregister_vm_fn) |unreg| {
                    if (m.cross_tier_mod_id != 0) unreg(eh.ctx, m.cross_tier_mod_id);
                }
            }
            m.vm_inst.destroy();
            m.owned_mod.release(hr.allocator);
            if (m.target_module_name.len > 0) hr.allocator.free(m.target_module_name);
        }
        mounted_mods.deinit(hr.allocator);
    }

    const bindings = hr.allocator.alloc(TpakSlotBinding, parsed.entries.len) catch return error.OutOfMemory;
    var initialized_bindings: usize = 0;
    errdefer {
        for (bindings[0..initialized_bindings]) |b| {
            if (b.module_name.len > 0) hr.allocator.free(b.module_name);
            if (b.fn_name.len > 0) hr.allocator.free(b.fn_name);
        }
        hr.allocator.free(bindings);
    }

    for (parsed.entries, 0..) |ent, idx| {
        var mod_idx: ?u32 = null;
        for (mounted_mods.items, 0..) |m, mi| {
            if (m.bc_offset == ent.bytecode_offset and
                m.bc_len == ent.bytecode_len and
                std.mem.eql(u8, m.target_module_name, ent.module_name))
            {
                mod_idx = @intCast(mi);
                break;
            }
        }
        const resolved_idx: u32 = if (mod_idx) |mi| mi else blk: {
            const bc_slice = parsed.bytecode_section[ent.bytecode_offset .. ent.bytecode_offset + ent.bytecode_len];
            const owned_mod = hr.allocator.create(OwnedBcModule) catch return error.OutOfMemory;
            owned_mod.* = .{
                .mod = bc.verifyAndPredecode(hr.allocator, bc_slice, null) catch {
                    hr.allocator.destroy(owned_mod);
                    return error.BytecodeVerifyFailed;
                },
            };
            const vm_inst = vm.VmInstance.create(hr.rt, &owned_mod.mod, &hr.caps, .{}) catch {
                owned_mod.release(hr.allocator);
                return error.OutOfMemory;
            };
            const owned_target_mod: []u8 = if (ent.module_name.len > 0)
                (hr.allocator.dupe(u8, ent.module_name) catch {
                    vm_inst.destroy();
                    owned_mod.release(hr.allocator);
                    return error.OutOfMemory;
                })
            else
                &.{};

            const target_gblk_idx: u32 = if (ent.slot_id != TPAK_NO_SLOT)
                (if (findUniqueMatchingTable(tables, ent.module_name, ent.slot_id, ent.param_count, ent.sig_hash, ent.fn_name)) |bt|
                    bt.global_block_idx
                else
                    0)
            else
                0;

            var ct_mod_id: u32 = 0;
            if (hooks) |eh| {
                if (eh.register_vm_fn) |reg_fn| {
                    ct_mod_id = reg_fn(eh.ctx, &owned_mod.mod, vm_inst, target_gblk_idx, ent.module_name) catch |err| {
                        if (owned_target_mod.len > 0) hr.allocator.free(owned_target_mod);
                        vm_inst.destroy();
                        owned_mod.release(hr.allocator);
                        return err;
                    };
                } else {
                    eh.init_vm_fn(eh.ctx, vm_inst);
                }
            } else if (hr.attached_vm) |att| {
                vm_inst.hot_dispatch_hook = att.hot_dispatch_hook;
                vm_inst.host_fn_hook = att.host_fn_hook;
                vm_inst.shared_globals = att.shared_globals;
            }
            const mi: u32 = @intCast(mounted_mods.items.len);
            mounted_mods.append(hr.allocator, .{
                .bc_offset = ent.bytecode_offset,
                .bc_len = ent.bytecode_len,
                .owned_mod = owned_mod,
                .vm_inst = vm_inst,
                .cross_tier_mod_id = ct_mod_id,
                .bound_global_block_idx = if (vm_inst.shared_globals) |sg| sg.block_idx else 0,
                .target_module_name = owned_target_mod,
            }) catch {
                if (hooks) |eh| {
                    if (eh.unregister_vm_fn) |unreg| {
                        if (ct_mod_id != 0) unreg(eh.ctx, ct_mod_id);
                    }
                }
                if (owned_target_mod.len > 0) hr.allocator.free(owned_target_mod);
                vm_inst.destroy();
                owned_mod.release(hr.allocator);
                return error.OutOfMemory;
            };
            break :blk mi;
        };

        const m = mounted_mods.items[resolved_idx];
        if (ent.patch_fn_idx >= m.owned_mod.mod.functions.len) return error.BytecodeVerifyFailed;
        const vfn = &m.owned_mod.mod.functions[ent.patch_fn_idx];
        if (vfn.param_count != ent.param_count) return error.SlotBindingMismatch;
        if (!wire.isZero32(ent.sig_sha256) or !wire.isZero32(vfn.sig_hash)) {
            if (!std.mem.eql(u8, &vfn.sig_hash, &ent.sig_sha256)) return error.SlotBindingMismatch;
        }
        if (ent.sig_hash != sigHash64FromDigest(ent.sig_sha256)) return error.SlotBindingMismatch;

        const owned_mod_name: []u8 = if (ent.module_name.len > 0)
            (hr.allocator.dupe(u8, ent.module_name) catch return error.OutOfMemory)
        else
            &.{};
        errdefer if (owned_mod_name.len > 0) hr.allocator.free(owned_mod_name);
        const owned_fn_name: []u8 = if (ent.fn_name.len > 0)
            (hr.allocator.dupe(u8, ent.fn_name) catch return error.OutOfMemory)
        else
            &.{};
        bindings[idx] = .{
            .slot_id = ent.slot_id,
            .function_id = ent.function_id,
            .module_idx = resolved_idx,
            .patch_fn_idx = ent.patch_fn_idx,
            .param_count = ent.param_count,
            .sig_hash = ent.sig_hash,
            .bc_fn_id = vfn.function_id,
            .module_name = owned_mod_name,
            .fn_name = owned_fn_name,
        };
        initialized_bindings = idx + 1;
    }

    const tmeta_copy: ?[]u8 = if (parsed.metadata_section.len > 0)
        (hr.allocator.dupe(u8, parsed.metadata_section) catch return error.OutOfMemory)
    else
        null;
    errdefer if (tmeta_copy) |tm| hr.allocator.free(tm);

    const new_slot = hr.allocator.create(TpakSlot) catch return error.OutOfMemory;
    errdefer hr.allocator.destroy(new_slot);

    const mods_owned = mounted_mods.toOwnedSlice(hr.allocator) catch return error.OutOfMemory;
    new_slot.* = .{
        .patch_epoch = parsed.header.patch_epoch,
        .content_sha256 = parsed.content_sha256,
        .base_build_hash = parsed.base_build_hash,
        .modules = mods_owned,
        .bindings = bindings,
        .tmeta_json = tmeta_copy,
        .hook_ctx = if (hooks) |eh| eh.ctx else null,
        .unregister_vm_fn = if (hooks) |eh| eh.unregister_vm_fn else null,
    };
    return new_slot;
}

fn retireCellDescLocked(hr: *HotReloadRuntime, desc: *SlotDescriptor, epoch: u64) void {
    desc.retired_epoch = epoch;
    desc.retired = true;
    hr.retired.appendAssumeCapacity(desc);
}

fn restoreBaseCellLocked(hr: *HotReloadRuntime, fid: u32, base_desc: *SlotDescriptor, epoch: u64) void {
    if (hr.cells.get(fid)) |cell| {
        const cur_desc = cell.current.load(.acquire);
        base_desc.code_version = cur_desc.code_version + 1;
        retireCellDescLocked(hr, cur_desc, epoch);
        cell.current.store(base_desc, .release);
        cross_tier.mirrorToAttachedVmLocked(hr, fid, base_desc);
    } else {
        _ = base_desc.destroyOwned(hr.allocator, &hr.rt.gc);
    }
}

fn buildCellDescriptorsForSlot(hr: *HotReloadRuntime, slot: *const TpakSlot) TpakError![]?*SlotDescriptor {
    const out = hr.allocator.alloc(?*SlotDescriptor, slot.bindings.len) catch return error.OutOfMemory;
    @memset(out, null);
    errdefer {
        for (out) |cd| if (cd) |d| {
            _ = d.destroyOwned(hr.allocator, &hr.rt.gc);
        };
        hr.allocator.free(out);
    }

    hr.publish_lock.lock();
    defer hr.publish_lock.unlock();

    for (slot.bindings, 0..) |b, i| {
        const cell = hr.cells.get(b.function_id) orelse continue;
        const old_desc = cell.current.load(.acquire);
        const m = slot.modules[b.module_idx];
        m.owned_mod.retain();
        const desc = hr.allocator.create(SlotDescriptor) catch {
            m.owned_mod.release(hr.allocator);
            return error.OutOfMemory;
        };
        desc.* = .{
            .function_id = b.function_id,
            .code_version = old_desc.code_version + 1,
            .tier = .bytecode,
            .is_base = false,
            .kind = old_desc.kind,
            .is_exported = old_desc.is_exported,
            .native_abi = .none,
            .signature_hash = old_desc.signature_hash,
            .effect_hash = old_desc.effect_hash,
            .capture_layout_hash = old_desc.capture_layout_hash,
            .static_schema_hash = hr.static_state.schema_hash,
            .bc_module = &m.owned_mod.mod,
            .bc_module_owned = m.owned_mod,
            .bc_fn_id = b.bc_fn_id,
            .bc_fn_idx = b.patch_fn_idx,
        };
        out[i] = desc;
    }
    return out;
}
