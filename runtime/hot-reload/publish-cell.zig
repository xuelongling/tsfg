// SPDX-License-Identifier: MIT
//! FunctionCell registration, contract compatibility verification, atomic descriptor
//! publication/retirement, in-process native publishing, and bytecode patch publishing.
const std = @import("std");
const r04_id = @import("../identity.zig");
const proto = @import("../protocols.zig");
const bc = @import("../tsfg-bytecode.zig");
const platform = @import("../tsfg-platform.zig");
const types = @import("types.zig");
const cross_tier = @import("cross-tier.zig");
const manager = @import("manager.zig");

const HotReloadRuntime = manager.HotReloadRuntime;
const HotReloadError = types.HotReloadError;
const FunctionKind = types.FunctionKind;
const FunctionContract = types.FunctionContract;
const FunctionCell = types.FunctionCell;
const SlotDescriptor = types.SlotDescriptor;
const NativePatchHandle = types.NativePatchHandle;
const OwnedBcModule = types.OwnedBcModule;
const TsfgHotNativeFn = types.TsfgHotNativeFn;
const NativeI32Fn = types.NativeI32Fn;
const ZERO_DIGEST = types.ZERO_DIGEST;
const copyDigest71 = types.copyDigest71;

pub fn insertNewCellLocked(
    self: *HotReloadRuntime,
    function_id: u32,
    kind: FunctionKind,
    is_exported: bool,
    name_opt: []const u8,
    desc: *SlotDescriptor,
) HotReloadError!void {
    const cell = self.allocator.create(FunctionCell) catch return error.OutOfMemory;
    cell.* = .{
        .function_id = function_id,
        .kind = kind,
        .is_exported = is_exported,
        .current = std.atomic.Value(*SlotDescriptor).init(desc),
    };
    if (name_opt.len > 0) cell.setName(name_opt);
    self.cells.put(self.allocator, function_id, cell) catch {
        self.allocator.destroy(cell);
        return error.OutOfMemory;
    };
    cross_tier.mirrorToAttachedVmLocked(self, function_id, desc);
    self.total_publishes += 1;
}

pub fn recordReject(self: *HotReloadRuntime) void {
    self.publish_lock.lock();
    self.total_rejections += 1;
    self.publish_lock.unlock();
}

pub fn verifyCompatibleUpgrade(
    self: *HotReloadRuntime,
    old_desc: *const SlotDescriptor,
    new_version: u64,
    contract: FunctionContract,
) HotReloadError!void {
    if (new_version <= old_desc.code_version) {
        self.total_rejections += 1;
        return error.StaleCodeVersion;
    }
    if (!r04_id.isValidDigest(contract.static_schema_hash) or !std.mem.eql(u8, &self.static_state.schema_hash, contract.static_schema_hash)) {
        self.total_rejections += 1;
        return error.DataMigrationForbidden;
    }
    if (!r04_id.isValidDigest(contract.signature_hash)) {
        self.total_rejections += 1;
        return error.SignatureMismatch;
    }
    if (!std.mem.eql(u8, &old_desc.signature_hash, &ZERO_DIGEST) and !std.mem.eql(u8, &old_desc.signature_hash, contract.signature_hash)) {
        self.total_rejections += 1;
        return error.SignatureMismatch;
    }
    if (!r04_id.isValidDigest(contract.effect_hash)) {
        self.total_rejections += 1;
        return error.EffectContractMismatch;
    }
    if (!std.mem.eql(u8, &old_desc.effect_hash, &ZERO_DIGEST) and !std.mem.eql(u8, &old_desc.effect_hash, contract.effect_hash)) {
        self.total_rejections += 1;
        return error.EffectContractMismatch;
    }
    if (!r04_id.isValidDigest(contract.capture_layout_hash)) {
        self.total_rejections += 1;
        return error.CaptureLayoutMismatch;
    }
    if (!std.mem.eql(u8, &old_desc.capture_layout_hash, &ZERO_DIGEST) and !std.mem.eql(u8, &old_desc.capture_layout_hash, contract.capture_layout_hash)) {
        self.total_rejections += 1;
        return error.CaptureLayoutMismatch;
    }
}

pub fn swapAndRetireLocked(
    self: *HotReloadRuntime,
    cell: *FunctionCell,
    old_desc: *SlotDescriptor,
    new_desc: *SlotDescriptor,
) HotReloadError!void {
    const ep = self.global_epoch.fetchAdd(1, .acq_rel) + 1;
    if (self.max_rollback_depth > 0) {
        cell.history.append(self.allocator, old_desc) catch return error.OutOfMemory;
        while (cell.history.items.len > self.max_rollback_depth) {
            const evicted = cell.history.orderedRemove(0);
            evicted.retired_epoch = ep;
            evicted.retired = true;
            self.retired.append(self.allocator, evicted) catch return error.OutOfMemory;
        }
    } else {
        old_desc.retired_epoch = ep;
        old_desc.retired = true;
        self.retired.append(self.allocator, old_desc) catch return error.OutOfMemory;
    }
    // Single atomic pointer release store!
    cell.current.store(new_desc, .release);
    cross_tier.mirrorToAttachedVmLocked(self, cell.function_id, new_desc);
    self.total_publishes += 1;
    self.total_patches += 1;
}

/// Register a base bytecode function from `attached_vm.mod` into `self.cells`.
pub fn registerVmBaseFunction(
    self: *HotReloadRuntime,
    fn_idx: u32,
    kind: FunctionKind,
    is_exported: bool,
    fn_name: []const u8,
    contract: FunctionContract,
) HotReloadError!void {
    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;
    const vm_inst = self.attached_vm orelse return error.FunctionNotFound;
    if (fn_idx >= vm_inst.mod.functions.len) return error.FunctionNotFound;

    const sig = if (contract.signature_hash.len == 71) try copyDigest71(contract.signature_hash) else ZERO_DIGEST;
    const eff = if (contract.effect_hash.len == 71) try copyDigest71(contract.effect_hash) else ZERO_DIGEST;
    const cap = if (contract.capture_layout_hash.len == 71) try copyDigest71(contract.capture_layout_hash) else ZERO_DIGEST;
    const sch = if (contract.static_schema_hash.len == 71) try copyDigest71(contract.static_schema_hash) else self.static_state.schema_hash;

    if (self.cells.get(fn_idx)) |cell| {
        // Update metadata/contract on an already-registered base cell (e.g. from `--exports` after default fill)
        const cur = cell.current.load(.acquire);
        cell.kind = kind;
        cell.is_exported = is_exported;
        if (fn_name.len > 0) cell.setName(fn_name);
        if (cur.is_base) {
            const updated = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
            updated.* = cur.*;
            updated.kind = kind;
            updated.is_exported = is_exported;
            updated.signature_hash = sig;
            updated.effect_hash = eff;
            updated.capture_layout_hash = cap;
            updated.static_schema_hash = sch;
            updated.active_frames = std.atomic.Value(u32).init(0);
            cell.current.store(updated, .release);
            _ = cur.destroyOwned(self.allocator, &self.rt.gc);
            cross_tier.mirrorToAttachedVmLocked(self, fn_idx, updated);
        }
        return;
    }

    const desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
    errdefer self.allocator.destroy(desc);
    desc.* = .{
        .function_id = fn_idx,
        .code_version = 1,
        .tier = .bytecode,
        .is_base = true,
        .kind = kind,
        .is_exported = is_exported,
        .native_abi = .none,
        .signature_hash = sig,
        .effect_hash = eff,
        .capture_layout_hash = cap,
        .static_schema_hash = sch,
        .bc_module = vm_inst.mod,
        .bc_module_owned = null,
        .bc_fn_id = vm_inst.mod.functions[fn_idx].function_id,
        .bc_fn_idx = fn_idx,
    };
    try insertNewCellLocked(self, fn_idx, kind, is_exported, fn_name, desc);
}

/// Register an initial function cell backed by a unified `TsfgHotNativeFn` (supports ALL function kinds & signatures!).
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
    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;
    if (self.cells.contains(function_id)) return error.FunctionAlreadyRegistered;

    const desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
    errdefer self.allocator.destroy(desc);
    desc.* = .{
        .function_id = function_id,
        .code_version = code_version,
        .tier = .native,
        .kind = kind,
        .is_exported = is_exported,
        .native_abi = .unified_val,
        .signature_hash = try copyDigest71(contract.signature_hash),
        .effect_hash = try copyDigest71(contract.effect_hash),
        .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
        .static_schema_hash = try copyDigest71(contract.static_schema_hash),
        .hot_native_entry = entry,
    };
    try insertNewCellLocked(self, function_id, kind, is_exported, fn_name, desc);
}

/// Publish a unified `TsfgHotNativeFn` replacement and register AOT GC StackMaps BEFORE publish.
pub fn publishHotNativeWithStackMap(
    self: *HotReloadRuntime,
    function_id: u32,
    code_version: u64,
    contract: FunctionContract,
    entry: TsfgHotNativeFn,
    stack_map: []const proto.SafepointEntry,
) HotReloadError!void {
    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;
    const cell = self.cells.get(function_id) orelse return error.FunctionNotFound;
    const old_desc = cell.current.load(.acquire);
    try verifyCompatibleUpgrade(self, old_desc, code_version, contract);

    var np: ?*NativePatchHandle = null;
    if (stack_map.len > 0) {
        const code_id = self.next_code_id;
        self.next_code_id += 1;
        self.rt.gc.registerAotStackMap(code_id, stack_map) catch return error.OutOfMemory;
        errdefer self.rt.gc.unregisterAotStackMap(code_id);
        const handle_ptr = self.allocator.create(NativePatchHandle) catch return error.OutOfMemory;
        handle_ptr.* = .{
            .handle = null,
            .code_id = code_id,
            .code_version = code_version,
            .has_stackmap = true,
        };
        np = handle_ptr;
    }
    errdefer if (np) |p| {
        _ = p.release(self.allocator, &self.rt.gc);
    };

    const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
    new_desc.* = .{
        .function_id = function_id,
        .code_version = code_version,
        .tier = .native,
        .kind = old_desc.kind,
        .is_exported = old_desc.is_exported,
        .native_abi = .unified_val,
        .signature_hash = old_desc.signature_hash,
        .effect_hash = old_desc.effect_hash,
        .capture_layout_hash = old_desc.capture_layout_hash,
        .static_schema_hash = self.static_state.schema_hash,
        .hot_native_entry = entry,
        .native_patch = np,
    };
    try swapAndRetireLocked(self, cell, old_desc, new_desc);
}

/// Register an initial function cell backed by a legacy in-process `NativeI32Fn` (backward compatible).
pub fn registerInProcessNative(
    self: *HotReloadRuntime,
    function_id: u32,
    code_version: u64,
    contract: FunctionContract,
    entry: NativeI32Fn,
) HotReloadError!void {
    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;
    if (self.cells.contains(function_id)) return error.FunctionAlreadyRegistered;

    const desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
    errdefer self.allocator.destroy(desc);
    desc.* = .{
        .function_id = function_id,
        .code_version = code_version,
        .tier = .native,
        .native_abi = .legacy_i32,
        .signature_hash = try copyDigest71(contract.signature_hash),
        .effect_hash = try copyDigest71(contract.effect_hash),
        .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
        .static_schema_hash = try copyDigest71(contract.static_schema_hash),
        .native_entry = entry,
    };
    try insertNewCellLocked(self, function_id, .function, true, "", desc);
}

/// Publish an in-process legacy `NativeI32Fn` replacement (backward compatible).
pub fn publishInProcessNative(
    self: *HotReloadRuntime,
    function_id: u32,
    code_version: u64,
    contract: FunctionContract,
    entry: NativeI32Fn,
) HotReloadError!void {
    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;
    const cell = self.cells.get(function_id) orelse return error.FunctionNotFound;
    const old_desc = cell.current.load(.acquire);
    try verifyCompatibleUpgrade(self, old_desc, code_version, contract);

    const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
    new_desc.* = .{
        .function_id = function_id,
        .code_version = code_version,
        .tier = .native,
        .kind = old_desc.kind,
        .is_exported = old_desc.is_exported,
        .native_abi = .legacy_i32,
        .signature_hash = try copyDigest71(contract.signature_hash),
        .effect_hash = try copyDigest71(contract.effect_hash),
        .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
        .static_schema_hash = self.static_state.schema_hash,
        .native_entry = entry,
    };
    try swapAndRetireLocked(self, cell, old_desc, new_desc);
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
    if (self.stopped) return error.RuntimeStopped;
    // Pre-load strict bytecode verification BEFORE acquiring publish lock!
    const owned_mod = self.allocator.create(OwnedBcModule) catch return error.OutOfMemory;
    errdefer self.allocator.destroy(owned_mod);
    owned_mod.* = .{
        .mod = bc.verifyAndPredecode(self.allocator, bytecode_bytes, null) catch {
            recordReject(self);
            return error.BytecodeVerificationFailed;
        },
    };
    errdefer owned_mod.mod.deinit();

    const fn_idx = owned_mod.mod.findFunctionIndex(bc_fn_id) orelse {
        recordReject(self);
        return error.SymbolNotFound;
    };

    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;

    if (self.cells.get(function_id)) |cell| {
        const old_desc = cell.current.load(.acquire);
        try verifyCompatibleUpgrade(self, old_desc, code_version, contract);

        const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        new_desc.* = .{
            .function_id = function_id,
            .code_version = code_version,
            .tier = .bytecode,
            .is_base = false,
            .kind = old_desc.kind,
            .is_exported = old_desc.is_exported,
            .native_abi = .none,
            .signature_hash = try copyDigest71(contract.signature_hash),
            .effect_hash = try copyDigest71(contract.effect_hash),
            .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
            .static_schema_hash = self.static_state.schema_hash,
            .bc_module = &owned_mod.mod,
            .bc_module_owned = owned_mod,
            .bc_fn_id = bc_fn_id,
            .bc_fn_idx = fn_idx,
        };
        try swapAndRetireLocked(self, cell, old_desc, new_desc);
    } else {
        if (!std.mem.eql(u8, &self.static_state.schema_hash, contract.static_schema_hash)) {
            self.total_rejections += 1;
            return error.DataMigrationForbidden;
        }
        const desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(desc);
        desc.* = .{
            .function_id = function_id,
            .code_version = code_version,
            .tier = .bytecode,
            .is_base = false,
            .kind = kind,
            .is_exported = is_exported,
            .native_abi = .none,
            .signature_hash = try copyDigest71(contract.signature_hash),
            .effect_hash = try copyDigest71(contract.effect_hash),
            .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
            .static_schema_hash = try copyDigest71(contract.static_schema_hash),
            .bc_module = &owned_mod.mod,
            .bc_module_owned = owned_mod,
            .bc_fn_id = bc_fn_id,
            .bc_fn_idx = fn_idx,
        };
        try insertNewCellLocked(self, function_id, kind, is_exported, fn_name, desc);
    }
}

/// Unified `--serve` bytecode hot-patch routed directly through `self.cells` (no separate shadow table!).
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
    if (self.stopped) return error.RuntimeStopped;
    const vm_inst = self.attached_vm orelse return error.FunctionNotFound;

    // Fail-closed pre-checks: target triple, ABI hash, static schema, contract hashes, version
    if (target_triple.len == 0 or !std.mem.eql(u8, target_triple, platform.TARGET_NAME)) {
        recordReject(self);
        return error.TargetTripleMismatch;
    }
    if (self.has_attached_abi and (!r04_id.isValidDigest(abi_hash) or !std.mem.eql(u8, &self.attached_abi_hash, abi_hash))) {
        recordReject(self);
        return error.AbiHandshakeMismatch;
    }

    // Check contract compatibility under lock BEFORE verifying bytecode so contract errors surface directly
    {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        const cell = self.cells.get(function_id) orelse {
            self.total_rejections += 1;
            return error.FunctionNotFound;
        };
        const old_desc = cell.current.load(.acquire);
        try verifyCompatibleUpgrade(self, old_desc, code_version, contract);
    }

    // Strict R05 bytecode verification BEFORE publish lock
    const owned_mod = self.allocator.create(OwnedBcModule) catch return error.OutOfMemory;
    errdefer self.allocator.destroy(owned_mod);
    owned_mod.* = .{
        .mod = bc.verifyAndPredecode(self.allocator, bytecode_bytes, vm_inst.mod.abi_hash) catch {
            recordReject(self);
            return error.BytecodeVerificationFailed;
        },
    };
    errdefer owned_mod.mod.deinit();

    if (patch_fn_idx >= owned_mod.mod.functions.len or
        function_id >= vm_inst.mod.functions.len or
        owned_mod.mod.functions[patch_fn_idx].param_count != vm_inst.mod.functions[function_id].param_count)
    {
        recordReject(self);
        return error.ArityMismatch;
    }

    const mod_schema = r04_id.formatDigest(owned_mod.mod.static_schema_hash);
    if (owned_mod.mod.global_count != vm_inst.mod.global_count or
        !std.mem.eql(u8, &mod_schema, &self.static_state.schema_hash))
    {
        recordReject(self);
        return error.DataMigrationForbidden;
    }

    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;
    const cell = self.cells.get(function_id) orelse return error.FunctionNotFound;
    const old_desc = cell.current.load(.acquire);
    try verifyCompatibleUpgrade(self, old_desc, code_version, contract);

    const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
    new_desc.* = .{
        .function_id = function_id,
        .code_version = code_version,
        .tier = .bytecode,
        .is_base = false,
        .kind = old_desc.kind,
        .is_exported = old_desc.is_exported,
        .native_abi = .none,
        .signature_hash = try copyDigest71(contract.signature_hash),
        .effect_hash = try copyDigest71(contract.effect_hash),
        .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
        .static_schema_hash = self.static_state.schema_hash,
        .bc_module = &owned_mod.mod,
        .bc_module_owned = owned_mod,
        .bc_fn_id = owned_mod.mod.functions[patch_fn_idx].function_id,
        .bc_fn_idx = patch_fn_idx,
    };
    try swapAndRetireLocked(self, cell, old_desc, new_desc);
}
