// SPDX-License-Identifier: MIT
//! Native Patch DLL/SO lifecycle: `.tpatch` envelope & SHA-256 verification, ABI handshake,
//! shared-host `TsfgHostApi` binding, legacy standalone AOT binding, and AOT GC stackmap registration.
const std = @import("std");
const r04_id = @import("../identity.zig");
const proto = @import("../protocols.zig");
const vm = @import("../tsfg-vm.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const platform = @import("../tsfg-platform.zig");
const types = @import("types.zig");
const publish_cell = @import("publish-cell.zig");
const manager = @import("manager.zig");

const HotReloadRuntime = manager.HotReloadRuntime;
const HotReloadError = types.HotReloadError;
const FunctionContract = types.FunctionContract;
const NativeAbiKind = types.NativeAbiKind;
const NativePatchHandle = types.NativePatchHandle;
const SlotDescriptor = types.SlotDescriptor;
const copyDigest71 = types.copyDigest71;

/// Unified `--serve` native AOT module DLL/SO hot-patch routed directly through `self.cells`.
/// Prefers zero-split-brain shared-host hot-patch DLLs (`tsfg_hot_bind_host_api` + `TsfgHotNativeFn`,
/// sharing the host's ONE `GenGc` heap and live VM globals across all functions, helpers, methods,
/// and closures!), with backward-compatible fallback for standalone `tsfg_aot_create` DLLs.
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
    if (comptime !platform.DYNAMIC_NATIVE_CODE_ALLOWED) return error.CapabilityDenied;
    if (self.stopped) return error.RuntimeStopped;
    const vm_inst = self.attached_vm orelse return error.FunctionNotFound;

    if (target_triple.len == 0 or !std.mem.eql(u8, target_triple, platform.TARGET_NAME)) {
        publish_cell.recordReject(self);
        return error.TargetTripleMismatch;
    }
    if (self.has_attached_abi and (!r04_id.isValidDigest(abi_hash) or !std.mem.eql(u8, &self.attached_abi_hash, abi_hash))) {
        publish_cell.recordReject(self);
        return error.AbiHandshakeMismatch;
    }

    // Pre-validate contract under lock before loading DLL
    {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        const cell = self.cells.get(function_id) orelse {
            self.total_rejections += 1;
            return error.FunctionNotFound;
        };
        const old_desc = cell.current.load(.acquire);
        try publish_cell.verifyCompatibleUpgrade(self, old_desc, code_version, contract);
    }

    if (!r04_id.isValidDigest(expected_sha256)) {
        publish_cell.recordReject(self);
        return error.DllDigestMismatch;
    }
    const dll_bytes = std.Io.Dir.cwd().readFileAlloc(io, dll_path, self.allocator, .limited(64 * 1024 * 1024)) catch {
        publish_cell.recordReject(self);
        return error.LibraryLoadFailed;
    };
    defer self.allocator.free(dll_bytes);
    const actual_sha = r04_id.sha256Parts(&.{dll_bytes});
    if (!std.mem.eql(u8, &actual_sha, expected_sha256)) {
        publish_cell.recordReject(self);
        return error.DllDigestMismatch;
    }

    const handle = platform.openLibrary(self.allocator, dll_path) orelse {
        publish_cell.recordReject(self);
        return error.LibraryLoadFailed;
    };
    var keep = false;
    defer if (!keep) platform.closeLibrary(handle);

    const dll_abi_raw = platform.lookupSymbol(handle, "tsfg_aot_abi_hash") orelse {
        publish_cell.recordReject(self);
        return error.AbiHandshakeMismatch;
    };
    const dll_schema_raw = platform.lookupSymbol(handle, "tsfg_aot_static_schema_hash") orelse {
        publish_cell.recordReject(self);
        return error.DataMigrationForbidden;
    };
    const dll_gcnt_raw = platform.lookupSymbol(handle, "tsfg_aot_module_global_count") orelse {
        publish_cell.recordReject(self);
        return error.DataMigrationForbidden;
    };
    const dll_abi_fn: vm.NativeAotStrMetaFn = @ptrCast(@alignCast(dll_abi_raw));
    const dll_schema_fn: vm.NativeAotStrMetaFn = @ptrCast(@alignCast(dll_schema_raw));
    const dll_gcnt_fn: vm.NativeAotModGlobalCountFn = @ptrCast(@alignCast(dll_gcnt_raw));

    const expected_abi = r04_id.formatDigest(vm_inst.mod.abi_hash);
    const actual_dll_abi = std.mem.span(dll_abi_fn());
    const actual_dll_schema = std.mem.span(dll_schema_fn());
    if (!std.mem.eql(u8, actual_dll_abi, &expected_abi)) {
        publish_cell.recordReject(self);
        return error.AbiHandshakeMismatch;
    }
    if (dll_gcnt_fn() != vm_inst.mod.global_count or !std.mem.eql(u8, actual_dll_schema, &self.static_state.schema_hash)) {
        publish_cell.recordReject(self);
        return error.DataMigrationForbidden;
    }

    // Canonical Shared-Host Hot-Patch DLL path (ZERO duplicate TsfgEngine; ONE shared GenGc heap!)
    if (platform.lookupSymbol(handle, "tsfg_hot_bind_host_api")) |bind_host_raw| {
        const api = self.host_api orelse {
            publish_cell.recordReject(self);
            return error.AbiHandshakeMismatch;
        };
        const BindHostFn = *const fn (*const rt_mod.TsfgHostApi) callconv(.c) i32;
        const bind_host_fn: BindHostFn = @ptrCast(@alignCast(bind_host_raw));
        if (bind_host_fn(api) != 0) {
            publish_cell.recordReject(self);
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
        const fn_raw = platform.lookupSymbol(handle, symbol_name.ptr) orelse {
            publish_cell.recordReject(self);
            return error.SymbolNotFound;
        };

        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;

        const cell = self.cells.get(function_id) orelse return error.FunctionNotFound;
        const old_desc = cell.current.load(.acquire);
        try publish_cell.verifyCompatibleUpgrade(self, old_desc, code_version, contract);

        const code_id = self.next_code_id;
        self.next_code_id += 1;

        const np = self.allocator.create(NativePatchHandle) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(np);
        np.* = .{
            .handle = handle,
            .code_id = code_id,
            .code_version = code_version,
            .has_stackmap = false,
            .aot_ctx = null,
            .aot_destroy = null,
        };

        const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(new_desc);
        new_desc.* = .{
            .function_id = function_id,
            .code_version = code_version,
            .tier = .native,
            .is_base = false,
            .kind = old_desc.kind,
            .is_exported = old_desc.is_exported,
            .native_abi = .unified_val,
            .signature_hash = try copyDigest71(contract.signature_hash),
            .effect_hash = try copyDigest71(contract.effect_hash),
            .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
            .static_schema_hash = self.static_state.schema_hash,
            .hot_native_entry = @ptrCast(@alignCast(fn_raw)),
            .native_patch = np,
        };
        try publish_cell.swapAndRetireLocked(self, cell, old_desc, new_desc);
        keep = true;
        return;
    }

    // Legacy standalone AOT DLL path (`mode: 'dll'` exporting `tsfg_aot_create`)
    const create_raw = platform.lookupSymbol(handle, "tsfg_aot_create") orelse {
        publish_cell.recordReject(self);
        return error.SymbolNotFound;
    };
    const destroy_raw = platform.lookupSymbol(handle, "tsfg_aot_destroy") orelse {
        publish_cell.recordReject(self);
        return error.SymbolNotFound;
    };
    const fn_raw = platform.lookupSymbol(handle, symbol_name.ptr) orelse {
        publish_cell.recordReject(self);
        return error.SymbolNotFound;
    };

    const create_fn: vm.NativeAotCreateFn = @ptrCast(@alignCast(create_raw));
    const destroy_fn: vm.NativeAotDestroyFn = @ptrCast(@alignCast(destroy_raw));
    const entry_fn: vm.NativeGenericTypedFn = @ptrCast(@alignCast(fn_raw));
    if (vm_inst.mod.global_count > 64) {
        publish_cell.recordReject(self);
        return error.DataMigrationForbidden;
    }

    const trap_raw = platform.lookupSymbol(handle, "tsfg_aot_trap") orelse {
        publish_cell.recordReject(self);
        return error.SymbolNotFound;
    };
    const has_exc_raw = platform.lookupSymbol(handle, "tsfg_aot_has_exc") orelse {
        publish_cell.recordReject(self);
        return error.SymbolNotFound;
    };
    const take_exc_tag_raw = platform.lookupSymbol(handle, "tsfg_aot_take_exc_tag") orelse {
        publish_cell.recordReject(self);
        return error.SymbolNotFound;
    };
    const take_exc_pay_raw = platform.lookupSymbol(handle, "tsfg_aot_take_exc_payload") orelse {
        publish_cell.recordReject(self);
        return error.SymbolNotFound;
    };
    const clear_call_raw = platform.lookupSymbol(handle, "tsfg_aot_clear_call_state") orelse {
        publish_cell.recordReject(self);
        return error.SymbolNotFound;
    };
    const str_len_raw = platform.lookupSymbol(handle, "tsfg_aot_str_len") orelse {
        publish_cell.recordReject(self);
        return error.SymbolNotFound;
    };
    const str_get_raw = platform.lookupSymbol(handle, "tsfg_aot_str_get_u16") orelse {
        publish_cell.recordReject(self);
        return error.SymbolNotFound;
    };
    const str_from_raw = platform.lookupSymbol(handle, "tsfg_aot_str_from_u16") orelse {
        publish_cell.recordReject(self);
        return error.SymbolNotFound;
    };

    const g_cnt_fn: ?vm.NativeAotGlobalCountFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_count")) |p| @ptrCast(@alignCast(p)) else null;
    const g_init_fn: ?vm.NativeAotGlobalIsInitFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_is_init")) |p| @ptrCast(@alignCast(p)) else null;
    const g_tag_fn: ?vm.NativeAotGlobalGetTagFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_get_tag")) |p| @ptrCast(@alignCast(p)) else null;
    const g_pay_fn: ?vm.NativeAotGlobalGetPayFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_get_payload")) |p| @ptrCast(@alignCast(p)) else null;
    const g_set_fn: ?vm.NativeAotGlobalSetFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_set")) |p| @ptrCast(@alignCast(p)) else null;
    if (vm_inst.mod.global_count > 0 and (g_cnt_fn == null or g_init_fn == null or g_tag_fn == null or g_pay_fn == null or g_set_fn == null)) {
        publish_cell.recordReject(self);
        return error.SymbolNotFound;
    }

    const ctx = create_fn() orelse {
        publish_cell.recordReject(self);
        return error.LibraryLoadFailed;
    };
    errdefer destroy_fn(ctx);

    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;

    const cell = self.cells.get(function_id) orelse return error.FunctionNotFound;
    const old_desc = cell.current.load(.acquire);
    try publish_cell.verifyCompatibleUpgrade(self, old_desc, code_version, contract);

    const code_id = self.next_code_id;
    self.next_code_id += 1;

    const np = self.allocator.create(NativePatchHandle) catch return error.OutOfMemory;
    errdefer self.allocator.destroy(np);
    np.* = .{
        .handle = handle,
        .code_id = code_id,
        .code_version = code_version,
        .has_stackmap = false,
        .aot_ctx = ctx,
        .aot_destroy = destroy_fn,
    };

    const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
    errdefer self.allocator.destroy(new_desc);
    new_desc.* = .{
        .function_id = function_id,
        .code_version = code_version,
        .tier = .native,
        .is_base = false,
        .kind = old_desc.kind,
        .is_exported = old_desc.is_exported,
        .native_abi = .aot_module_val,
        .signature_hash = try copyDigest71(contract.signature_hash),
        .effect_hash = try copyDigest71(contract.effect_hash),
        .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
        .static_schema_hash = self.static_state.schema_hash,
        .aot_native = .{
            .ctx = ctx,
            .entry_fn = entry_fn,
            .trap_fn = @ptrCast(@alignCast(trap_raw)),
            .has_exc_fn = @ptrCast(@alignCast(has_exc_raw)),
            .take_exc_tag_fn = @ptrCast(@alignCast(take_exc_tag_raw)),
            .take_exc_pay_fn = @ptrCast(@alignCast(take_exc_pay_raw)),
            .clear_call_state_fn = @ptrCast(@alignCast(clear_call_raw)),
            .global_count_fn = g_cnt_fn,
            .global_is_init_fn = g_init_fn,
            .global_get_tag_fn = g_tag_fn,
            .global_get_pay_fn = g_pay_fn,
            .global_set_fn = g_set_fn,
            .str_len_fn = @ptrCast(@alignCast(str_len_raw)),
            .str_get_u16_fn = @ptrCast(@alignCast(str_get_raw)),
            .str_from_u16_fn = @ptrCast(@alignCast(str_from_raw)),
        },
        .native_patch = np,
    };
    try publish_cell.swapAndRetireLocked(self, cell, old_desc, new_desc);
    keep = true;
}

pub fn publishNativeDllInternal(
    self: *HotReloadRuntime,
    io: std.Io,
    function_id: u32,
    symbol_name: [:0]const u8,
    dll_path: []const u8,
    tpatch_path: []const u8,
    contract: FunctionContract,
    native_abi: NativeAbiKind,
) HotReloadError!u64 {
    if (comptime !platform.DYNAMIC_NATIVE_CODE_ALLOWED) return error.CapabilityDenied;
    if (self.stopped) return error.RuntimeStopped;
    // 1. Read & verify R04 `.tpatch` envelope strictly BEFORE touching LoadLibraryW
    const tpatch_bytes = std.Io.Dir.cwd().readFileAlloc(io, tpatch_path, self.allocator, .limited(8 * 1024 * 1024)) catch {
        publish_cell.recordReject(self);
        return error.PatchVerificationFailed;
    };
    defer self.allocator.free(tpatch_bytes);

    proto.validateNativePatch(self.allocator, tpatch_bytes, null) catch {
        publish_cell.recordReject(self);
        return error.PatchVerificationFailed;
    };

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = r04_id.verifyEnvelope(a, tpatch_bytes, "tsfg.native-patch", 1, "1", r04_id.SCHEMA_NATIVE_PATCH, 8388608, 32) catch {
        publish_cell.recordReject(self);
        return error.PatchVerificationFailed;
    };
    const parsed = std.json.parseFromSlice(proto.NativePatchPayload, a, env.value.payload, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch {
        publish_cell.recordReject(self);
        return error.PatchVerificationFailed;
    };
    const patch = parsed.value;

    // 1b. Enforce `.tpatch` payload contract binding (staticSchemaHash + target symbol hashes!)
    if (!std.mem.eql(u8, patch.staticSchemaHash, contract.static_schema_hash)) {
        publish_cell.recordReject(self);
        return error.DataMigrationForbidden;
    }
    var found_fn_meta = false;
    for (patch.functions) |f| {
        if (std.mem.eql(u8, f.entrySymbol, symbol_name)) {
            found_fn_meta = true;
            if (!std.mem.eql(u8, f.signatureHash, contract.signature_hash)) {
                publish_cell.recordReject(self);
                return error.SignatureMismatch;
            }
            if (!std.mem.eql(u8, f.effectHash, contract.effect_hash)) {
                publish_cell.recordReject(self);
                return error.EffectContractMismatch;
            }
            if (!std.mem.eql(u8, f.captureLayoutHash, contract.capture_layout_hash)) {
                publish_cell.recordReject(self);
                return error.CaptureLayoutMismatch;
            }
            break;
        }
    }
    if (!found_fn_meta) {
        publish_cell.recordReject(self);
        return error.SymbolNotFound;
    }

    // 2. Verify DLL file bytes match `.tpatch` artifact SHA-256
    const dll_bytes = std.Io.Dir.cwd().readFileAlloc(io, dll_path, self.allocator, .limited(16 * 1024 * 1024)) catch {
        publish_cell.recordReject(self);
        return error.LibraryLoadFailed;
    };
    defer self.allocator.free(dll_bytes);
    const actual_dll_sha = r04_id.sha256Parts(&.{dll_bytes});
    if (!std.mem.eql(u8, &actual_dll_sha, patch.artifact.sha256)) {
        publish_cell.recordReject(self);
        return error.DllDigestMismatch;
    }

    // 3. Load dynamic library (Win32 LoadLibraryW on Windows / POSIX dlopen on Linux)
    const hmod = platform.openLibrary(self.allocator, dll_path) orelse {
        publish_cell.recordReject(self);
        return error.LibraryLoadFailed;
    };
    var keep_loaded = false;
    defer if (!keep_loaded) {
        platform.closeLibrary(hmod);
    };

    // 4. Verify exported `tsfg_patch_abi_hash` symbol matches `.tpatch` abiHash AND attached runtime ABI!
    const abi_raw = platform.lookupSymbol(hmod, "tsfg_patch_abi_hash") orelse {
        publish_cell.recordReject(self);
        return error.AbiHandshakeMismatch;
    };
    const abi_cstr: [*:0]const u8 = @ptrCast(abi_raw);
    if (!std.mem.eql(u8, std.mem.span(abi_cstr), patch.abiHash)) {
        publish_cell.recordReject(self);
        return error.AbiHandshakeMismatch;
    }
    if (self.has_attached_abi and !std.mem.eql(u8, &self.attached_abi_hash, patch.abiHash)) {
        publish_cell.recordReject(self);
        return error.AbiHandshakeMismatch;
    }

    // 5. Resolve target function symbol
    const fn_raw = platform.lookupSymbol(hmod, symbol_name.ptr) orelse {
        publish_cell.recordReject(self);
        return error.SymbolNotFound;
    };

    // 6. Lock, verify upgrade compatibility, register AOT GC StackMaps BEFORE publish, atomic swap!
    self.publish_lock.lock();
    defer self.publish_lock.unlock();
    if (self.stopped) return error.RuntimeStopped;

    const code_ver: u64 = patch.codeVersion;
    const existing_cell = self.cells.get(function_id);
    if (existing_cell) |cell| {
        const old_desc = cell.current.load(.acquire);
        try publish_cell.verifyCompatibleUpgrade(self, old_desc, code_ver, contract);
    } else {
        if (!std.mem.eql(u8, &self.static_state.schema_hash, contract.static_schema_hash)) {
            self.total_rejections += 1;
            return error.DataMigrationForbidden;
        }
    }

    const code_id = self.next_code_id;
    self.next_code_id += 1;
    var has_sm = false;
    for (patch.functions) |f| {
        if (f.stackMap.len > 0) {
            self.rt.gc.registerAotStackMap(code_id, f.stackMap) catch return error.OutOfMemory;
            has_sm = true;
        }
    }
    errdefer if (has_sm) self.rt.gc.unregisterAotStackMap(code_id);

    const np = self.allocator.create(NativePatchHandle) catch return error.OutOfMemory;
    errdefer self.allocator.destroy(np);
    np.* = .{
        .handle = hmod,
        .code_id = code_id,
        .code_version = code_ver,
        .has_stackmap = has_sm,
    };

    const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
    errdefer self.allocator.destroy(new_desc);
    new_desc.* = .{
        .function_id = function_id,
        .code_version = code_ver,
        .tier = .native,
        .native_abi = native_abi,
        .signature_hash = try copyDigest71(contract.signature_hash),
        .effect_hash = try copyDigest71(contract.effect_hash),
        .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
        .static_schema_hash = try copyDigest71(contract.static_schema_hash),
        .native_entry = if (native_abi == .legacy_i32) @ptrCast(@alignCast(fn_raw)) else null,
        .hot_native_entry = if (native_abi == .unified_val) @ptrCast(@alignCast(fn_raw)) else null,
        .native_patch = np,
    };

    if (existing_cell) |cell| {
        const old_desc = cell.current.load(.acquire);
        new_desc.kind = old_desc.kind;
        new_desc.is_exported = old_desc.is_exported;
        try publish_cell.swapAndRetireLocked(self, cell, old_desc, new_desc);
    } else {
        try publish_cell.insertNewCellLocked(self, function_id, .function, true, symbol_name, new_desc);
    }
    keep_loaded = true;
    return code_ver;
}
