// SPDX-License-Identifier: MIT

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const r04_id = @import("../identity.zig");
const platform = @import("../tsfg-platform.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const DIGEST_LEN = types.DIGEST_LEN;
const DigestBuf = types.DigestBuf;
const PatchTier = types.PatchTier;
const NativeAotCreateFn = types.NativeAotCreateFn;
const NativeAotDestroyFn = types.NativeAotDestroyFn;
const NativeAotTrapFn = types.NativeAotTrapFn;
const NativeAotHasExcFn = types.NativeAotHasExcFn;
const NativeAotTakeExcTagFn = types.NativeAotTakeExcTagFn;
const NativeAotTakeExcPayFn = types.NativeAotTakeExcPayFn;
const NativeAotClearCallStateFn = types.NativeAotClearCallStateFn;
const NativeAotStrMetaFn = types.NativeAotStrMetaFn;
const NativeAotModGlobalCountFn = types.NativeAotModGlobalCountFn;
const NativeAotGlobalCountFn = types.NativeAotGlobalCountFn;
const NativeAotGlobalIsInitFn = types.NativeAotGlobalIsInitFn;
const NativeAotGlobalGetTagFn = types.NativeAotGlobalGetTagFn;
const NativeAotGlobalGetPayFn = types.NativeAotGlobalGetPayFn;
const NativeAotGlobalSetFn = types.NativeAotGlobalSetFn;
const NativeAotStrLenFn = types.NativeAotStrLenFn;
const NativeAotStrGetU16Fn = types.NativeAotStrGetU16Fn;
const NativeAotStrFromU16Fn = types.NativeAotStrFromU16Fn;
const NativeGenericTypedFn = types.NativeGenericTypedFn;
const HotPatchError = types.HotPatchError;
const PatchContract = types.PatchContract;
const HotPatchEntry = types.HotPatchEntry;
const OwnedPatchMod = types.OwnedPatchMod;
const OwnedNativePatch = types.OwnedNativePatch;
const HotPatchSlot = types.HotPatchSlot;
const ValTag = types.ValTag;
const TypedVal = types.TypedVal;
const HotDispatchResult = types.HotDispatchResult;
const getStringObj = VmInstance.getStringObj;

pub fn registerFunctionContract(self: *VmInstance, fn_idx: u32, contract: PatchContract) HotPatchError!void {
    if (fn_idx >= self.hot_slots.len) return error.InvalidFunctionIndex;
    if (contract.sig_hash.len > 0 and !r04_id.isValidDigest(contract.sig_hash)) return error.SignatureMismatch;
    if (contract.effect_hash.len > 0 and !r04_id.isValidDigest(contract.effect_hash)) return error.ContractMismatch;
    if (contract.capture_layout_hash.len > 0 and !r04_id.isValidDigest(contract.capture_layout_hash)) return error.ContractMismatch;
    if (contract.static_schema_hash.len > 0 and !r04_id.isValidDigest(contract.static_schema_hash)) return error.StaticSchemaMismatch;
    const slot = &self.hot_slots[fn_idx];
    if (contract.sig_hash.len > 0) {
        @memcpy(&slot.sig_hash, contract.sig_hash);
        slot.has_sig = true;
    }
    if (contract.effect_hash.len > 0) {
        @memcpy(&slot.effect_hash, contract.effect_hash);
        slot.has_effect = true;
    }
    if (contract.capture_layout_hash.len > 0) {
        @memcpy(&slot.capture_layout_hash, contract.capture_layout_hash);
        slot.has_capture_layout = true;
    }
    if (contract.static_schema_hash.len > 0) {
        @memcpy(&slot.static_schema_hash, contract.static_schema_hash);
        slot.has_static_schema = true;
    }
}

pub fn registerFunctionSignature(self: *VmInstance, fn_idx: u32, sig_hash: []const u8) HotPatchError!void {
    return self.registerFunctionContract(fn_idx, .{ .sig_hash = sig_hash });
}

pub fn validatePatchContract(self: *VmInstance, fn_idx: u32, contract: PatchContract, code_version: u64) HotPatchError!*HotPatchSlot {
    if (fn_idx >= self.hot_slots.len) {
        self.total_hot_rejections += 1;
        return error.InvalidFunctionIndex;
    }
    const slot = &self.hot_slots[fn_idx];
    if (contract.target_triple.len == 0 or !std.mem.eql(u8, contract.target_triple, platform.TARGET_NAME)) {
        self.total_hot_rejections += 1;
        return error.TargetTripleMismatch;
    }
    const expected_abi = r04_id.formatDigest(self.mod.abi_hash);
    if (!r04_id.isValidDigest(contract.abi_hash) or !std.mem.eql(u8, &expected_abi, contract.abi_hash)) {
        self.total_hot_rejections += 1;
        return error.AbiHashMismatch;
    }
    const expected_schema = r04_id.formatDigest(self.mod.static_schema_hash);
    if (!r04_id.isValidDigest(contract.static_schema_hash) or !std.mem.eql(u8, &expected_schema, contract.static_schema_hash)) {
        self.total_hot_rejections += 1;
        return error.StaticSchemaMismatch;
    }
    if (slot.has_static_schema and !std.mem.eql(u8, &slot.static_schema_hash, contract.static_schema_hash)) {
        self.total_hot_rejections += 1;
        return error.StaticSchemaMismatch;
    }
    if (!r04_id.isValidDigest(contract.sig_hash)) {
        self.total_hot_rejections += 1;
        return error.SignatureMismatch;
    }
    if (slot.has_sig and !std.mem.eql(u8, &slot.sig_hash, contract.sig_hash)) {
        self.total_hot_rejections += 1;
        return error.SignatureMismatch;
    }
    if (!r04_id.isValidDigest(contract.effect_hash)) {
        self.total_hot_rejections += 1;
        return error.ContractMismatch;
    }
    if (slot.has_effect and !std.mem.eql(u8, &slot.effect_hash, contract.effect_hash)) {
        self.total_hot_rejections += 1;
        return error.ContractMismatch;
    }
    if (!r04_id.isValidDigest(contract.capture_layout_hash)) {
        self.total_hot_rejections += 1;
        return error.ContractMismatch;
    }
    if (slot.has_capture_layout and !std.mem.eql(u8, &slot.capture_layout_hash, contract.capture_layout_hash)) {
        self.total_hot_rejections += 1;
        return error.ContractMismatch;
    }
    if (code_version <= slot.current.code_version) {
        self.total_hot_rejections += 1;
        return error.StaleCodeVersion;
    }
    return slot;
}

pub fn bindSlotContractAndPublish(self: *VmInstance, slot: *HotPatchSlot, contract: PatchContract, next_entry: HotPatchEntry) HotPatchError!void {
    slot.history.append(self.rt.allocator, slot.current) catch return error.OutOfMemory;
    slot.current = next_entry;
    if (!slot.has_sig and contract.sig_hash.len == DIGEST_LEN) {
        @memcpy(&slot.sig_hash, contract.sig_hash);
        slot.has_sig = true;
    }
    if (!slot.has_effect and contract.effect_hash.len == DIGEST_LEN) {
        @memcpy(&slot.effect_hash, contract.effect_hash);
        slot.has_effect = true;
    }
    if (!slot.has_capture_layout and contract.capture_layout_hash.len == DIGEST_LEN) {
        @memcpy(&slot.capture_layout_hash, contract.capture_layout_hash);
        slot.has_capture_layout = true;
    }
    if (!slot.has_static_schema and contract.static_schema_hash.len == DIGEST_LEN) {
        @memcpy(&slot.static_schema_hash, contract.static_schema_hash);
        slot.has_static_schema = true;
    }
    self.total_hot_patches += 1;
    self.invalidateInlineCaches();
}

pub fn isPatchModReferenced(self: *const VmInstance, mod_ptr: *const bc.VerifiedModule) bool {
    for (self.hot_slots) |sl| {
        if (sl.current.patch_mod == mod_ptr) return true;
        for (sl.history.items) |h| {
            if (h.patch_mod == mod_ptr) return true;
        }
    }
    const raw_ptr = @intFromPtr(mod_ptr);
    for (self.rt.gc.young.items) |o| {
        if (!o.isCompact() and o.kind == .closure_obj and o.scalars.len >= 2 and o.scalars[1] == raw_ptr) return true;
    }
    for (self.rt.gc.old.items) |o| {
        if (!o.isCompact() and o.kind == .closure_obj and o.scalars.len >= 2 and o.scalars[1] == raw_ptr) return true;
    }
    return false;
}

pub fn isNativeCtxReferenced(self: *const VmInstance, ctx: ?*anyopaque) bool {
    if (ctx == null) return false;
    for (self.hot_slots) |sl| {
        if (sl.current.native_ctx == ctx) return true;
        for (sl.history.items) |h| {
            if (h.native_ctx == ctx) return true;
        }
    }
    return false;
}

pub fn anyActiveHotFrames(self: *const VmInstance) bool {
    for (self.hot_slots) |sl| {
        if (sl.active_frames > 0) return true;
    }
    return false;
}

pub fn reclaimRetiredPatches(self: *VmInstance) u64 {
    if (anyActiveHotFrames(self)) return 0;
    var reclaimed: u64 = 0;
    if (self.active_stencil_fs == null and self.call_frames.sp == 0) {
        reclaimed += self.stencil_cache.reclaimRetired(self.rt.allocator, true);
    }

    var ni: usize = 0;
    while (ni < self.owned_native_patches.items.len) {
        const np = self.owned_native_patches.items[ni];
        if (np.retired and !isNativeCtxReferenced(self, np.ctx)) {
            if (np.ctx) |c| {
                if (np.destroy_fn) |df| df(c);
            }
            platform.closeLibrary(np.handle);
            _ = self.owned_native_patches.swapRemove(ni);
            reclaimed += 1;
        } else {
            ni += 1;
        }
    }

    var mi: usize = 0;
    while (mi < self.owned_patch_mods.items.len) {
        const pm = self.owned_patch_mods.items[mi];
        if (pm.retired and !isPatchModReferenced(self, pm.mod_ptr)) {
            pm.mod_ptr.deinit();
            self.rt.allocator.destroy(pm.mod_ptr);
            _ = self.owned_patch_mods.swapRemove(mi);
            reclaimed += 1;
        } else {
            mi += 1;
        }
    }

    self.total_patches_reclaimed += reclaimed;
    return reclaimed;
}

pub fn markEntryRetired(self: *VmInstance, entry: HotPatchEntry) void {
    if (entry.tier == .patch_bytecode) {
        if (entry.patch_mod) |pm| {
            for (self.owned_patch_mods.items) |*owned| {
                if (owned.mod_ptr == pm) owned.retired = true;
            }
        }
    } else if (entry.tier == .patch_native) {
        if (entry.native_ctx) |ctx| {
            for (self.owned_native_patches.items) |*owned| {
                if (owned.ctx == ctx) owned.retired = true;
            }
        }
    }
}

pub fn patchFunctionBytecode(
    self: *VmInstance,
    fn_idx: u32,
    bc_bytes: []const u8,
    patch_fn_idx: u32,
    contract: PatchContract,
    code_version: u64,
) HotPatchError!void {
    const slot = try validatePatchContract(self, fn_idx, contract, code_version);
    const mod_ptr = self.rt.allocator.create(bc.VerifiedModule) catch return error.OutOfMemory;
    mod_ptr.* = bc.verifyAndPredecode(self.rt.allocator, bc_bytes, self.mod.abi_hash) catch {
        self.rt.allocator.destroy(mod_ptr);
        self.total_hot_rejections += 1;
        return error.BytecodeVerificationFailed;
    };
    if (patch_fn_idx >= mod_ptr.functions.len or mod_ptr.functions[patch_fn_idx].param_count != self.mod.functions[fn_idx].param_count) {
        mod_ptr.deinit();
        self.rt.allocator.destroy(mod_ptr);
        self.total_hot_rejections += 1;
        return error.ArityMismatch;
    }
    if (mod_ptr.global_count != self.mod.global_count or !std.mem.eql(u8, &mod_ptr.static_schema_hash, &self.mod.static_schema_hash)) {
        mod_ptr.deinit();
        self.rt.allocator.destroy(mod_ptr);
        self.total_hot_rejections += 1;
        return error.StaticSchemaMismatch;
    }
    self.owned_patch_mods.append(self.rt.allocator, .{ .mod_ptr = mod_ptr }) catch {
        mod_ptr.deinit();
        self.rt.allocator.destroy(mod_ptr);
        return error.OutOfMemory;
    };
    try bindSlotContractAndPublish(self, slot, contract, .{
        .tier = .patch_bytecode,
        .code_version = code_version,
        .patch_mod = mod_ptr,
        .patch_fn_idx = patch_fn_idx,
    });
}

pub const BatchBytecodeTarget = struct {
    fn_idx: u32,
    patch_fn_idx: u32,
    contract: PatchContract,
    code_version: u64 = 0, // 0 => use batch default code_version
};

/// Pure read-only contract check (ZERO mutation on rejection so batch pre-validation is 100% atomic).
pub fn validatePatchContractReadOnly(
    self: *const VmInstance,
    fn_idx: u32,
    contract: PatchContract,
    code_version: u64,
) HotPatchError!*HotPatchSlot {
    if (fn_idx >= self.hot_slots.len) return error.InvalidFunctionIndex;
    const slot = &self.hot_slots[fn_idx];
    if (contract.target_triple.len == 0 or !std.mem.eql(u8, contract.target_triple, platform.TARGET_NAME)) {
        return error.TargetTripleMismatch;
    }
    const expected_abi = r04_id.formatDigest(self.mod.abi_hash);
    if (!r04_id.isValidDigest(contract.abi_hash) or !std.mem.eql(u8, &expected_abi, contract.abi_hash)) {
        return error.AbiHashMismatch;
    }
    const expected_schema = r04_id.formatDigest(self.mod.static_schema_hash);
    if (!r04_id.isValidDigest(contract.static_schema_hash) or !std.mem.eql(u8, &expected_schema, contract.static_schema_hash)) {
        return error.StaticSchemaMismatch;
    }
    if (slot.has_static_schema and !std.mem.eql(u8, &slot.static_schema_hash, contract.static_schema_hash)) {
        return error.StaticSchemaMismatch;
    }
    if (!r04_id.isValidDigest(contract.sig_hash)) return error.SignatureMismatch;
    if (slot.has_sig and !std.mem.eql(u8, &slot.sig_hash, contract.sig_hash)) return error.SignatureMismatch;
    if (!r04_id.isValidDigest(contract.effect_hash)) return error.ContractMismatch;
    if (slot.has_effect and !std.mem.eql(u8, &slot.effect_hash, contract.effect_hash)) return error.ContractMismatch;
    if (!r04_id.isValidDigest(contract.capture_layout_hash)) return error.ContractMismatch;
    if (slot.has_capture_layout and !std.mem.eql(u8, &slot.capture_layout_hash, contract.capture_layout_hash)) {
        return error.ContractMismatch;
    }
    if (code_version <= slot.current.code_version) return error.StaleCodeVersion;
    return slot;
}

/// Atomic all-or-nothing batch bytecode swap:
/// Verifies `bc_bytes` ONCE into ONE `VerifiedModule` shared across ALL `targets` in `self.owned_patch_mods`.
/// Pre-validates every target contract, uniqueness, arity, and history capacity BEFORE flipping any slot.
/// If ANY target fails, live `hot_slots` remain 100% untouched and the verified module is freed cleanly.
pub fn patchFunctionsBytecodeBatch(
    self: *VmInstance,
    bc_bytes: []const u8,
    targets: []const BatchBytecodeTarget,
    default_code_version: u64,
) HotPatchError!void {
    if (targets.len == 0) return;

    // 1. Validate uniqueness and every target contract BEFORE verifying bytecode.
    for (targets, 0..) |t, i| {
        for (targets[0..i]) |prev| {
            if (prev.fn_idx == t.fn_idx) {
                self.total_hot_rejections += 1;
                return error.ContractMismatch;
            }
        }
        const eff_ver = if (t.code_version != 0) t.code_version else default_code_version;
        _ = validatePatchContractReadOnly(self, t.fn_idx, t.contract, eff_ver) catch |err| {
            self.total_hot_rejections += 1;
            return err;
        };
    }

    // 2. Verify & predecode `.tbc` ONCE into ONE shared module.
    const mod_ptr = self.rt.allocator.create(bc.VerifiedModule) catch return error.OutOfMemory;
    var owned = false;
    errdefer if (!owned) self.rt.allocator.destroy(mod_ptr);
    mod_ptr.* = bc.verifyAndPredecode(self.rt.allocator, bc_bytes, self.mod.abi_hash) catch {
        self.total_hot_rejections += 1;
        return error.BytecodeVerificationFailed;
    };
    errdefer if (!owned) mod_ptr.deinit();

    // 3. Validate module-wide schema and every target function index & arity all-or-nothing.
    if (mod_ptr.global_count != self.mod.global_count or !std.mem.eql(u8, &mod_ptr.static_schema_hash, &self.mod.static_schema_hash)) {
        self.total_hot_rejections += 1;
        return error.StaticSchemaMismatch;
    }
    for (targets) |t| {
        if (t.patch_fn_idx >= mod_ptr.functions.len or
            mod_ptr.functions[t.patch_fn_idx].param_count != self.mod.functions[t.fn_idx].param_count)
        {
            self.total_hot_rejections += 1;
            return error.ArityMismatch;
        }
    }

    // 4. Pre-reserve ALL allocations so the publish loop is 100% infallible (zero torn state on OOM).
    self.owned_patch_mods.ensureUnusedCapacity(self.rt.allocator, 1) catch return error.OutOfMemory;
    for (targets) |t| {
        self.hot_slots[t.fn_idx].history.ensureUnusedCapacity(self.rt.allocator, 1) catch return error.OutOfMemory;
    }

    // 5. Infallible atomic commit across all targets sharing ONE `OwnedPatchMod`.
    self.owned_patch_mods.appendAssumeCapacity(.{ .mod_ptr = mod_ptr });
    owned = true;

    for (targets) |t| {
        const slot = &self.hot_slots[t.fn_idx];
        const eff_ver = if (t.code_version != 0) t.code_version else default_code_version;
        const old_entry = slot.current;
        slot.history.appendAssumeCapacity(old_entry);
        slot.current = .{
            .tier = .patch_bytecode,
            .code_version = eff_ver,
            .patch_mod = mod_ptr,
            .patch_fn_idx = t.patch_fn_idx,
        };
        if (!slot.has_sig and t.contract.sig_hash.len == DIGEST_LEN) {
            @memcpy(&slot.sig_hash, t.contract.sig_hash);
            slot.has_sig = true;
        }
        if (!slot.has_effect and t.contract.effect_hash.len == DIGEST_LEN) {
            @memcpy(&slot.effect_hash, t.contract.effect_hash);
            slot.has_effect = true;
        }
        if (!slot.has_capture_layout and t.contract.capture_layout_hash.len == DIGEST_LEN) {
            @memcpy(&slot.capture_layout_hash, t.contract.capture_layout_hash);
            slot.has_capture_layout = true;
        }
        if (!slot.has_static_schema and t.contract.static_schema_hash.len == DIGEST_LEN) {
            @memcpy(&slot.static_schema_hash, t.contract.static_schema_hash);
            slot.has_static_schema = true;
        }
        markEntryRetired(self, old_entry);
        self.total_hot_patches += 1;
    }
    self.invalidateInlineCaches();
}

/// Atomic batch slot swap pointing at an externally refcounted `VerifiedModule`
/// (e.g. `HotReloadRuntime`'s shared `*OwnedBcModule`) without duplicating ownership.
pub fn patchFunctionsBytecodeBatchShared(
    self: *VmInstance,
    shared_mod: *const bc.VerifiedModule,
    targets: []const BatchBytecodeTarget,
    default_code_version: u64,
) HotPatchError!void {
    if (targets.len == 0) return;
    if (shared_mod.global_count != self.mod.global_count or !std.mem.eql(u8, &shared_mod.static_schema_hash, &self.mod.static_schema_hash)) {
        self.total_hot_rejections += 1;
        return error.StaticSchemaMismatch;
    }
    for (targets, 0..) |t, i| {
        for (targets[0..i]) |prev| {
            if (prev.fn_idx == t.fn_idx) {
                self.total_hot_rejections += 1;
                return error.ContractMismatch;
            }
        }
        const eff_ver = if (t.code_version != 0) t.code_version else default_code_version;
        _ = validatePatchContractReadOnly(self, t.fn_idx, t.contract, eff_ver) catch |err| {
            self.total_hot_rejections += 1;
            return err;
        };
        if (t.patch_fn_idx >= shared_mod.functions.len or
            shared_mod.functions[t.patch_fn_idx].param_count != self.mod.functions[t.fn_idx].param_count)
        {
            self.total_hot_rejections += 1;
            return error.ArityMismatch;
        }
    }
    for (targets) |t| {
        self.hot_slots[t.fn_idx].history.ensureUnusedCapacity(self.rt.allocator, 1) catch return error.OutOfMemory;
    }
    for (targets) |t| {
        const slot = &self.hot_slots[t.fn_idx];
        const eff_ver = if (t.code_version != 0) t.code_version else default_code_version;
        slot.history.appendAssumeCapacity(slot.current);
        slot.current = .{
            .tier = .patch_bytecode,
            .code_version = eff_ver,
            .patch_mod = shared_mod,
            .patch_fn_idx = t.patch_fn_idx,
        };
        self.total_hot_patches += 1;
    }
    self.invalidateInlineCaches();
}

pub fn patchFunctionNative(
    self: *VmInstance,
    fn_idx: u32,
    dll_path: []const u8,
    expected_sha256: []const u8,
    symbol_name: [:0]const u8,
    contract: PatchContract,
    code_version: u64,
    io: std.Io,
) HotPatchError!void {
    if (comptime !platform.DYNAMIC_NATIVE_CODE_ALLOWED) return error.CapabilityDenied;
    const slot = try validatePatchContract(self, fn_idx, contract, code_version);
    if (expected_sha256.len != DIGEST_LEN) {
        self.total_hot_rejections += 1;
        return error.DigestMismatch;
    }
    const dll_bytes = std.Io.Dir.cwd().readFileAlloc(io, dll_path, self.rt.allocator, .limited(64 * 1024 * 1024)) catch {
        self.total_hot_rejections += 1;
        return error.LibraryLoadFailed;
    };
    defer self.rt.allocator.free(dll_bytes);
    const actual_sha = r04_id.sha256Parts(&.{dll_bytes});
    if (!std.mem.eql(u8, &actual_sha, expected_sha256)) {
        self.total_hot_rejections += 1;
        return error.DigestMismatch;
    }

    const handle = platform.openLibrary(self.rt.allocator, dll_path) orelse {
        self.total_hot_rejections += 1;
        return error.LibraryLoadFailed;
    };
    var keep = false;
    defer if (!keep) platform.closeLibrary(handle);

    const create_raw = platform.lookupSymbol(handle, "tsfg_aot_create") orelse {
        self.total_hot_rejections += 1;
        return error.SymbolNotFound;
    };
    const destroy_raw = platform.lookupSymbol(handle, "tsfg_aot_destroy") orelse {
        self.total_hot_rejections += 1;
        return error.SymbolNotFound;
    };
    const fn_raw = platform.lookupSymbol(handle, symbol_name.ptr) orelse {
        self.total_hot_rejections += 1;
        return error.SymbolNotFound;
    };
    const create_fn: NativeAotCreateFn = @ptrCast(@alignCast(create_raw));
    const destroy_fn: NativeAotDestroyFn = @ptrCast(@alignCast(destroy_raw));
    const entry_fn: NativeGenericTypedFn = @ptrCast(@alignCast(fn_raw));

    const dll_abi_raw = platform.lookupSymbol(handle, "tsfg_aot_abi_hash") orelse {
        self.total_hot_rejections += 1;
        return error.AbiHashMismatch;
    };
    const dll_schema_raw = platform.lookupSymbol(handle, "tsfg_aot_static_schema_hash") orelse {
        self.total_hot_rejections += 1;
        return error.StaticSchemaMismatch;
    };
    const dll_gcnt_raw = platform.lookupSymbol(handle, "tsfg_aot_module_global_count") orelse {
        self.total_hot_rejections += 1;
        return error.StaticSchemaMismatch;
    };
    const dll_abi_fn: NativeAotStrMetaFn = @ptrCast(@alignCast(dll_abi_raw));
    const dll_schema_fn: NativeAotStrMetaFn = @ptrCast(@alignCast(dll_schema_raw));
    const dll_mod_gcnt_fn: NativeAotModGlobalCountFn = @ptrCast(@alignCast(dll_gcnt_raw));
    const expected_abi = r04_id.formatDigest(self.mod.abi_hash);
    const expected_schema = r04_id.formatDigest(self.mod.static_schema_hash);
    const actual_dll_abi = std.mem.span(dll_abi_fn());
    const actual_dll_schema = std.mem.span(dll_schema_fn());
    if (!std.mem.eql(u8, actual_dll_abi, &expected_abi)) {
        self.total_hot_rejections += 1;
        return error.AbiHashMismatch;
    }
    if (self.mod.global_count > 64 or dll_mod_gcnt_fn() != self.mod.global_count or !std.mem.eql(u8, actual_dll_schema, &expected_schema)) {
        self.total_hot_rejections += 1;
        return error.StaticSchemaMismatch;
    }

    const trap_raw = platform.lookupSymbol(handle, "tsfg_aot_trap") orelse {
        self.total_hot_rejections += 1;
        return error.SymbolNotFound;
    };
    const has_exc_raw = platform.lookupSymbol(handle, "tsfg_aot_has_exc") orelse {
        self.total_hot_rejections += 1;
        return error.SymbolNotFound;
    };
    const take_exc_tag_raw = platform.lookupSymbol(handle, "tsfg_aot_take_exc_tag") orelse {
        self.total_hot_rejections += 1;
        return error.SymbolNotFound;
    };
    const take_exc_pay_raw = platform.lookupSymbol(handle, "tsfg_aot_take_exc_payload") orelse {
        self.total_hot_rejections += 1;
        return error.SymbolNotFound;
    };
    const clear_call_raw = platform.lookupSymbol(handle, "tsfg_aot_clear_call_state") orelse {
        self.total_hot_rejections += 1;
        return error.SymbolNotFound;
    };
    const trap_fn: NativeAotTrapFn = @ptrCast(@alignCast(trap_raw));
    const has_exc_fn: NativeAotHasExcFn = @ptrCast(@alignCast(has_exc_raw));
    const take_exc_tag_fn: NativeAotTakeExcTagFn = @ptrCast(@alignCast(take_exc_tag_raw));
    const take_exc_pay_fn: NativeAotTakeExcPayFn = @ptrCast(@alignCast(take_exc_pay_raw));
    const clear_call_fn: NativeAotClearCallStateFn = @ptrCast(@alignCast(clear_call_raw));
    const g_cnt_fn: ?NativeAotGlobalCountFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_count")) |p| @ptrCast(@alignCast(p)) else null;
    const g_init_fn: ?NativeAotGlobalIsInitFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_is_init")) |p| @ptrCast(@alignCast(p)) else null;
    const g_tag_fn: ?NativeAotGlobalGetTagFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_get_tag")) |p| @ptrCast(@alignCast(p)) else null;
    const g_pay_fn: ?NativeAotGlobalGetPayFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_get_payload")) |p| @ptrCast(@alignCast(p)) else null;
    const g_set_fn: ?NativeAotGlobalSetFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_set")) |p| @ptrCast(@alignCast(p)) else null;
    if (self.mod.global_count > 0 and (g_cnt_fn == null or g_init_fn == null or g_tag_fn == null or g_pay_fn == null or g_set_fn == null)) {
        self.total_hot_rejections += 1;
        return error.SymbolNotFound;
    }
    const str_len_raw = platform.lookupSymbol(handle, "tsfg_aot_str_len") orelse {
        self.total_hot_rejections += 1;
        return error.SymbolNotFound;
    };
    const str_get_raw = platform.lookupSymbol(handle, "tsfg_aot_str_get_u16") orelse {
        self.total_hot_rejections += 1;
        return error.SymbolNotFound;
    };
    const str_from_raw = platform.lookupSymbol(handle, "tsfg_aot_str_from_u16") orelse {
        self.total_hot_rejections += 1;
        return error.SymbolNotFound;
    };
    const str_len_fn: NativeAotStrLenFn = @ptrCast(@alignCast(str_len_raw));
    const str_get_fn: NativeAotStrGetU16Fn = @ptrCast(@alignCast(str_get_raw));
    const str_from_fn: NativeAotStrFromU16Fn = @ptrCast(@alignCast(str_from_raw));

    const ctx = create_fn() orelse {
        self.total_hot_rejections += 1;
        return error.LibraryLoadFailed;
    };
    self.owned_native_patches.append(self.rt.allocator, .{
        .handle = handle,
        .ctx = ctx,
        .destroy_fn = destroy_fn,
    }) catch {
        destroy_fn(ctx);
        return error.OutOfMemory;
    };
    keep = true;

    try bindSlotContractAndPublish(self, slot, contract, .{
        .tier = .patch_native,
        .code_version = code_version,
        .native_ctx = ctx,
        .native_fn = entry_fn,
        .native_trap = trap_fn,
        .native_has_exc = has_exc_fn,
        .native_take_exc_tag = take_exc_tag_fn,
        .native_take_exc_pay = take_exc_pay_fn,
        .native_clear_call_state = clear_call_fn,
        .native_global_count = g_cnt_fn,
        .native_global_is_init = g_init_fn,
        .native_global_get_tag = g_tag_fn,
        .native_global_get_pay = g_pay_fn,
        .native_global_set = g_set_fn,
        .native_str_len = str_len_fn,
        .native_str_get_u16 = str_get_fn,
        .native_str_from_u16 = str_from_fn,
    });
}

pub fn rollbackFunction(self: *VmInstance, fn_idx: u32) HotPatchError!u64 {
    if (fn_idx >= self.hot_slots.len) return error.InvalidFunctionIndex;
    const slot = &self.hot_slots[fn_idx];
    if (slot.history.items.len == 0) return error.NoRollbackHistory;
    const discarded = slot.current;
    var restored = slot.history.pop().?;
    restored.code_version = discarded.code_version + 1;
    slot.current = restored;
    markEntryRetired(self, discarded);
    _ = self.reclaimRetiredPatches();
    self.total_hot_rollbacks += 1;
    self.invalidateInlineCaches();
    return restored.code_version;
}


pub fn mapNativeTrapCode(code: u32) []const u8 {
    return switch (code) {
        1 => "r01-t-fuel",
        2 => "r01-t-depth",
        3 => "r01-t-divide-zero",
        4 => "r01-t-bounds",
        5 => "r01-t-borrow-conflict",
        6 => "r01-t-span-expired",
        7 => "r01-t-span-readonly",
        8 => "r01-t-span-escape",
        9 => "r01-t-undefined-numeric",
        10 => "r01-t-tdz",
        11 => "r01-t-narrow",
        13 => "r01-t-invalid-handle",
        14 => "r01-t-remainder-zero",
        15 => "r01-t-shift-count",
        16 => "r01-t-invalid-utf8",
        else => "r01-t-native-trap",
    };
}

pub fn marshalNativeStringToVm(self: *VmInstance, entry: HotPatchEntry, ctx: *anyopaque, handle: u64) !TypedVal {
    const get_len = entry.native_str_len orelse return TypedVal.undef();
    const get_u16 = entry.native_str_get_u16 orelse return TypedVal.undef();
    const slen = get_len(ctx, handle);
    const buf = try self.rt.allocator.alloc(u16, slen);
    defer self.rt.allocator.free(buf);
    for (0..slen) |si| buf[si] = get_u16(ctx, handle, @intCast(si));
    return try self.allocString(buf);
}

pub fn syncGlobalsFromNative(self: *VmInstance, entry: HotPatchEntry, ctx: *anyopaque) bool {
    const gcnt_fn = entry.native_global_count orelse return true;
    const ginit_fn = entry.native_global_is_init orelse return true;
    const gtag_fn = entry.native_global_get_tag orelse return true;
    const gpay_fn = entry.native_global_get_pay orelse return true;
    const ng = @min(@as(usize, gcnt_fn(ctx)), self.globals.len);
    for (0..ng) |gi| {
        if (ginit_fn(ctx, @intCast(gi)) == 0) continue;
        const nt = gtag_fn(ctx, @intCast(gi));
        const np = gpay_fn(ctx, @intCast(gi));
        if (nt == @intFromEnum(ValTag.string)) {
            const sv = marshalNativeStringToVm(self, entry, ctx, np) catch {
                self.setAbort("r05-execution-abort-oom", .{ .start = 0, .end = 0 });
                return false;
            };
            self.globals[gi] = sv;
            self.global_init[gi] = true;
        } else if (std.enums.fromInt(ValTag, nt)) |vt| {
            if (!vt.isManagedRef()) {
                self.globals[gi] = .{ .tag = vt, .payload = np };
                self.global_init[gi] = true;
            }
        }
    }
    return true;
}

pub fn applyHotDispatchResult(self: *VmInstance, res: HotDispatchResult, span: bc.SourceSpan) TypedVal {
    if (res.trapped) {
        self.setTrap(if (res.trap_code.len > 0) res.trap_code else "r09-hot-trap", "r09-hot-dispatch", span);
        return TypedVal.undef();
    }
    if (res.threw) {
        self.exc_active = true;
        self.exc_val = res.exc_val;
        return TypedVal.undef();
    }
    return res.value;
}

pub fn execFunction(self: *VmInstance, fn_idx: u32, args: []const TypedVal) TypedVal {
    return execFunctionArgs(self, fn_idx, .{ .typed = args });
}

pub fn execFunctionArgs(self: *VmInstance, fn_idx: u32, call_args: @import("reg-file.zig").CallArgs) TypedVal {
    if (fn_idx < self.hot_slots.len) {
        const slot = &self.hot_slots[fn_idx];
        slot.active_frames += 1;
        defer {
            slot.active_frames -= 1;
            if (slot.active_frames == 0) _ = self.reclaimRetiredPatches();
        }
        const entry = slot.current;
        switch (entry.tier) {
            .base_bytecode => return self.execFunctionInModuleArgs(self.mod, fn_idx, call_args),
            .patch_bytecode => return self.execFunctionInModuleArgs(entry.patch_mod.?, entry.patch_fn_idx, call_args),
            .patch_native => {
                if (self.depth >= self.limits.call_depth) {
                    self.setTrap("r01-t-depth", "r01-depth", self.mod.functions[fn_idx].cold_spans[0]);
                    return TypedVal.undef();
                }
                const remaining_depth = self.limits.call_depth -| self.depth;
                self.depth += 1;
                defer self.depth -= 1;
                const ctx = entry.native_ctx.?;
                if (entry.native_clear_call_state) |clr| {
                    clr(ctx, self.fuel, remaining_depth);
                }
                if (entry.native_global_count) |gcnt_fn| {
                    if (entry.native_global_set) |gset_fn| {
                        const ng = @min(@as(usize, gcnt_fn(ctx)), self.globals.len);
                        for (0..ng) |gi| {
                            if (!self.global_init[gi]) continue;
                            const gv = self.globals[gi];
                            if (gv.tag == .string) {
                                if (entry.native_str_from_u16) |mk_str| {
                                    if (getStringObj(gv)) |sobj| {
                                        const units = rt_mod.stringDecodeU16Alloc(self.rt.allocator, sobj) catch null;
                                        if (units) |u16s| {
                                            defer self.rt.allocator.free(u16s);
                                            const nh = mk_str(ctx, u16s.ptr, @intCast(u16s.len));
                                            gset_fn(ctx, @intCast(gi), @intFromEnum(ValTag.string), nh);
                                        }
                                    }
                                }
                            } else if (!gv.tag.isManagedRef()) {
                                gset_fn(ctx, @intCast(gi), @intFromEnum(gv.tag), gv.payload);
                            }
                        }
                    }
                }

                const argc = call_args.totalCount();
                if (argc > 32) {
                    self.setTrap("r09-native-abi-unsupported", "r09-native-boundary", self.mod.functions[fn_idx].cold_spans[0]);
                    return TypedVal.undef();
                }
                var mat_buf: [32]TypedVal = undefined;
                const args: []const TypedVal = switch (call_args) {
                    .typed => |s| s,
                    .frame_slice => |fs| blk: {
                        var out_i: usize = 0;
                        if (fs.prepend_env) {
                            mat_buf[0] = if (fs.env_obj) |e| TypedVal.fromObj(e) else TypedVal.nullVal();
                            out_i = 1;
                        }
                        for (0..fs.count) |k| {
                            const tag = fs.tags[k];
                            mat_buf[out_i + k] = if (tag.isManagedRef()) blk2: {
                                const raw_ptr = fs.scalars[k];
                                const p: ?*gc_mod.GcObject = if (raw_ptr == 0) null else @ptrFromInt(@as(usize, @intCast(raw_ptr)));
                                break :blk2 .{ .tag = tag, .payload = if (p) |o| o.getExistingStableId() else 0, .obj_ptr = p };
                            } else .{ .tag = tag, .payload = fs.scalars[k], .obj_ptr = null };
                        }
                        break :blk mat_buf[0..argc];
                    },
                    .unboxed_slice => |us| blk: {
                        var s_idx: usize = 0;
                        const ref_mask = if (us.param_ref_mask != 0) us.param_ref_mask else us.fallback_ref_mask;
                        for (0..argc) |k| {
                            const is_vreg = k < us.vreg_map.len and us.vreg_map[k] != @import("reg-file.zig").NO_VREG;
                            if (is_vreg) {
                                mat_buf[k] = TypedVal.undef();
                                continue;
                            }
                            const raw: u64 = if (us.scalars != null and s_idx < us.scalar_count) us.scalars.?[s_idx] else 0;
                            s_idx += 1;
                            if (us.param_tags) |pt| {
                                const tg = pt[k];
                                mat_buf[k] = if (tg.isManagedRef()) blk2: {
                                    const p: ?*gc_mod.GcObject = if (raw == 0) null else @ptrFromInt(@as(usize, @intCast(raw)));
                                    break :blk2 .{ .tag = tg, .payload = if (p) |o| o.getExistingStableId() else 0, .obj_ptr = p };
                                } else .{ .tag = tg, .payload = raw, .obj_ptr = null };
                            } else if (k < 64 and ((ref_mask >> @intCast(k)) & 1) != 0 and raw != 0) {
                                const p: *gc_mod.GcObject = @ptrFromInt(@as(usize, @intCast(raw)));
                                mat_buf[k] = .{ .tag = .ref, .payload = p.getExistingStableId(), .obj_ptr = p };
                            } else {
                                mat_buf[k] = .{ .tag = .i64, .payload = raw, .obj_ptr = null };
                            }
                        }
                        break :blk mat_buf[0..argc];
                    },
                };
                var arg_tags: [32]u16 = @splat(0);
                var arg_pays: [32]u64 = @splat(0);
                for (0..argc) |i| {
                    if (args[i].tag.isManagedRef() and args[i].tag != .string) {
                        self.setTrap("r09-native-abi-unsupported", "r09-native-boundary", self.mod.functions[fn_idx].cold_spans[0]);
                        return TypedVal.undef();
                    }
                    arg_tags[i] = @intFromEnum(args[i].tag);
                    if (args[i].tag == .string) {
                        if (entry.native_str_from_u16) |mk_str| {
                            if (getStringObj(args[i])) |sobj| {
                                const units = rt_mod.stringDecodeU16Alloc(self.rt.allocator, sobj) catch {
                                    self.setAbort("r05-execution-abort-oom", .{ .start = 0, .end = 0 });
                                    return TypedVal.undef();
                                };
                                defer self.rt.allocator.free(units);
                                arg_pays[i] = mk_str(ctx, units.ptr, @intCast(units.len));
                            } else {
                                arg_pays[i] = 0;
                            }
                        } else {
                            arg_pays[i] = args[i].payload;
                        }
                    } else {
                        arg_pays[i] = args[i].payload;
                    }
                }
                var out_tag: u16 = 0;
                var out_pay: u64 = 0;
                entry.native_fn.?(ctx, &out_tag, &out_pay, @intCast(argc), &arg_tags, &arg_pays);

                const native_tc: u32 = if (entry.native_trap) |trap_fn| trap_fn(ctx) else 0;
                const native_has_exc: bool = if (entry.native_has_exc) |exc_fn| (exc_fn(ctx) != 0) else false;
                var exc_val: TypedVal = TypedVal.undef();
                var exc_oom = false;
                var exc_unsupported = false;
                if (native_tc == 0 and native_has_exc) {
                    const etag: u16 = if (entry.native_take_exc_tag) |f| f(ctx) else 0;
                    const epay: u64 = if (entry.native_take_exc_pay) |f| f(ctx) else 0;
                    if (etag == @intFromEnum(ValTag.string)) {
                        if (marshalNativeStringToVm(self, entry, ctx, epay)) |sv| {
                            exc_val = sv;
                        } else |_| {
                            exc_oom = true;
                        }
                    } else {
                        const parsed_etag = std.enums.fromInt(ValTag, etag) orelse .@"undefined";
                        if (parsed_etag.isManagedRef()) {
                            exc_unsupported = true;
                        } else {
                            exc_val = .{ .tag = parsed_etag, .payload = epay };
                        }
                    }
                }

                if (native_tc != 0 or native_has_exc) {
                    if (entry.native_clear_call_state) |clr| clr(ctx, self.fuel, self.limits.call_depth);
                }
                if (!syncGlobalsFromNative(self, entry, ctx)) return TypedVal.undef();
                if (exc_oom) {
                    self.setAbort("r05-execution-abort-oom", .{ .start = 0, .end = 0 });
                    return TypedVal.undef();
                }
                if (exc_unsupported) {
                    self.setTrap("r09-native-abi-unsupported", "r09-native-boundary", self.mod.functions[fn_idx].cold_spans[0]);
                    return TypedVal.undef();
                }
                if (native_tc == 12) {
                    self.setAbort("r05-execution-abort-oom", .{ .start = 0, .end = 0 });
                    return TypedVal.undef();
                }
                if (native_tc != 0) {
                    self.setTrap(mapNativeTrapCode(native_tc), "r07-native-patch", .{ .start = 0, .end = 0 });
                    return TypedVal.undef();
                }
                if (native_has_exc) {
                    self.exc_active = true;
                    self.exc_val = exc_val;
                    return TypedVal.undef();
                }

                if (out_tag == @intFromEnum(ValTag.string)) {
                    return marshalNativeStringToVm(self, entry, ctx, out_pay) catch {
                        self.setAbort("r05-execution-abort-oom", .{ .start = 0, .end = 0 });
                        return TypedVal.undef();
                    };
                }
                const parsed_out_tag = std.enums.fromInt(ValTag, out_tag) orelse .@"undefined";
                if (parsed_out_tag.isManagedRef()) {
                    self.setTrap("r09-native-abi-unsupported", "r09-native-boundary", self.mod.functions[fn_idx].cold_spans[0]);
                    return TypedVal.undef();
                }
                return .{ .tag = parsed_out_tag, .payload = out_pay };
            },
        }
    }
    return self.execFunctionInModuleArgs(self.mod, fn_idx, call_args);
}

