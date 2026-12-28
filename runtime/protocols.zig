// SPDX-License-Identifier: MIT
//! Zig Runtime strict validators for R04 artifact & protocol families:
//!   - tsfg.tmeta (v1)
//!   - tsfg.core-ir-exchange (v1)
//!   - tsfg.native-patch (v1, .tpatch — cross-tier call + AOT GC safepoint root map)
//!   - tsfg.module-reload (v1 — explicit transactional schema migration)
//!   - tsfg.compiler-service (v1 — versioned RPC request/response)
const std = @import("std");
const id = @import("identity.zig");
const abi = @import("abi.zig");

pub const ProtocolError = id.EnvelopeError || error{
    InvalidDigest,
    WrongTarget,
    ReflectionDigestMismatch,
    IrDigestMismatch,
    UnsupportedDialect,
    DataMigrationForbidden,
    StaleCodeVersion,
    AbiHashMismatch,
    StaticSchemaMismatch,
    SignatureMismatch,
    EffectMismatch,
    CaptureLayoutMismatch,
    InvalidTierAdapter,
    InvalidArtifactFormat,
    UnsupportedCallingConvention,
    InvalidRootKind,
    InvalidRootSlot,
    DuplicateRootSlot,
    InvalidReloadPhase,
    InvalidMigrationMode,
    InvalidEpochSequence,
    MissingMigrationHook,
    InvalidRollbackPolicy,
    InvalidServiceDirection,
    InvalidServiceOperation,
    InvalidServiceStatus,
    InvalidDiagnosticState,
    StaleEpoch,
    ContractSetMismatch,
    OutOfMemory,
};

pub const TargetInfo = struct {
    llvmDataLayout: []const u8,
    pointerBits: u32,
    target: []const u8,
    triple: []const u8,
};

fn validateTarget(t: TargetInfo) ProtocolError!void {
    const prof = abi.resolveTargetAbiProfile(t.target) orelse return error.WrongTarget;
    if (!std.mem.eql(u8, t.target, prof.target) or
        !std.mem.eql(u8, t.triple, prof.triple) or
        !std.mem.eql(u8, t.llvmDataLayout, prof.datalayout) or
        t.pointerBits != prof.pointer_bits)
    {
        return error.WrongTarget;
    }
}

// ============================================================================
// 1. tsfg.tmeta (v1)
// ============================================================================
pub const TmetaFunction = struct {
    captureLayoutHash: []const u8,
    effectHash: []const u8,
    functionId: []const u8,
    name: []const u8,
    signatureHash: []const u8,
    staticSchemaHash: []const u8,
};

pub const TmetaCoroLiveSlot = struct {
    name: []const u8,
    slotOffset: u64,
    type: []const u8,
};

pub const TmetaSuspendPoint = struct {
    anchorKey: []const u8,
    liveSlots: []const TmetaCoroLiveSlot,
    stateId: u16,
};

pub const TmetaCoroutine = struct {
    coroLayoutHash: []const u8,
    isValueCoroutine: bool,
    stateCount: u32,
    stepFnId: []const u8,
    suspendPoints: []const TmetaSuspendPoint,
};

pub const TmetaFunctionHash = struct {
    fnIndex: u32,
    name: []const u8,
    scalarArgCount: ?u32 = null,
    semanticHash: []const u8,
    unboxedSymbol: ?[]const u8 = null,
    vregArgCount: ?u32 = null,
    vregRetSlots: ?u8 = null,
};

pub fn isValidSemanticHash16(text: []const u8) bool {
    if (text.len != 16) return false;
    for (text) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

pub inline fn isValidVregRetSlots(slots: u8) bool {
    return slots == 0 or slots == 1 or slots == 4;
}

pub const MAX_GPU_PUSH_CONSTANT_BYTES: u32 = 128;
pub const MAX_TMETA_P4_ENTRIES: usize = 4096;

pub const TmetaGpuBinding = struct {
    access: []const u8,
    binding: u32,
    isBindless: bool,
    kind: []const u8,
    name: []const u8,
    nonUniformIndex: bool,
};

pub const TmetaGpuKernel = struct {
    bindings: []const TmetaGpuBinding,
    indirectDispatch: bool,
    name: []const u8,
    pushConstantBytes: u32,
    usesSubgroups: bool,
    webgpuMegaBuffer: bool,
    workgroupSize: []const u32,
};

pub const TmetaAccumulateQuery = struct {
    compName: []const u8,
    fieldName: []const u8,
    opKind: []const u8,
    systemName: []const u8,
};

pub const TmetaDodLayout = struct {
    alignment: u64,
    byteSize: u64,
    kind: []const u8,
    paddingBytes: u64,
    soaCols: u32,
    typeName: []const u8,
};

pub fn isValidGpuBindingKind(s: []const u8) bool {
    return std.mem.eql(u8, s, "storage_buffer") or
        std.mem.eql(u8, s, "uniform_buffer") or
        std.mem.eql(u8, s, "sampled_texture_2d") or
        std.mem.eql(u8, s, "storage_texture_2d") or
        std.mem.eql(u8, s, "sampler") or
        std.mem.eql(u8, s, "bindless_buffer_array") or
        std.mem.eql(u8, s, "bindless_texture_2d_array");
}

pub fn isValidGpuBindingAccess(s: []const u8) bool {
    return std.mem.eql(u8, s, "readonly") or
        std.mem.eql(u8, s, "writeonly") or
        std.mem.eql(u8, s, "readwrite");
}

pub fn isValidAccumulateOpKind(s: []const u8) bool {
    return std.mem.eql(u8, s, "add") or
        std.mem.eql(u8, s, "and") or
        std.mem.eql(u8, s, "max") or
        std.mem.eql(u8, s, "min") or
        std.mem.eql(u8, s, "mul") or
        std.mem.eql(u8, s, "or") or
        std.mem.eql(u8, s, "sub") or
        std.mem.eql(u8, s, "xor");
}

pub fn isValidDodLayoutKind(s: []const u8) bool {
    return std.mem.eql(u8, s, "abi_struct") or
        std.mem.eql(u8, s, "component") or
        std.mem.eql(u8, s, "coroutine") or
        std.mem.eql(u8, s, "struct") or
        std.mem.eql(u8, s, "value");
}

pub const TmetaPayload = struct {
    abiHash: []const u8,
    accumulateQueries: ?[]const TmetaAccumulateQuery = null,
    components: []const []const u8,
    contractSetId: []const u8,
    coroutines: ?[]const TmetaCoroutine = null,
    dodLayouts: ?[]const TmetaDodLayout = null,
    functionHashes: ?[]const TmetaFunctionHash = null,
    functions: []const TmetaFunction,
    gpuKernels: ?[]const TmetaGpuKernel = null,
    inputIdentity: []const u8,
    reflectionDigest: []const u8,
    target: TargetInfo,
};

pub fn validateTmetaEnvelope(allocator: std.mem.Allocator, bytes: []const u8, expected_abi_hash: ?[]const u8) ProtocolError!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const env = try id.verifyEnvelope(a, bytes, "tsfg.tmeta", 1, "1", id.SCHEMA_TMETA, 8388608, 64);
    const parsed = std.json.parseFromSlice(TmetaPayload, a, env.value.payload, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedJson;

    const p = parsed.value;
    try validateTarget(p.target);
    if (!id.isValidDigest(p.abiHash) or !id.isValidDigest(p.contractSetId) or
        !id.isValidDigest(p.inputIdentity) or !id.isValidDigest(p.reflectionDigest))
    {
        return error.InvalidDigest;
    }
    if (expected_abi_hash) |exp| {
        if (!std.mem.eql(u8, p.abiHash, exp)) return error.AbiHashMismatch;
    }
    for (p.functions) |f| {
        if (!id.isValidDigest(f.functionId) or !id.isValidDigest(f.signatureHash) or
            !id.isValidDigest(f.effectHash) or !id.isValidDigest(f.captureLayoutHash) or
            !id.isValidDigest(f.staticSchemaHash))
        {
            return error.InvalidDigest;
        }
    }
    if (p.coroutines) |coros| {
        for (coros, 0..) |c, ci| {
            if (c.stepFnId.len == 0 or c.coroLayoutHash.len == 0 or c.stateCount > 65531 or c.stateCount < c.suspendPoints.len) {
                return error.MalformedJson;
            }
            for (coros[0..ci]) |prev| {
                if (std.mem.eql(u8, prev.stepFnId, c.stepFnId)) return error.MalformedJson;
            }
            for (c.suspendPoints, 0..) |sp, si| {
                if (sp.stateId < 1 or sp.stateId > 65531 or sp.anchorKey.len == 0) return error.MalformedJson;
                for (c.suspendPoints[0..si]) |prev| {
                    if (prev.stateId == sp.stateId or std.mem.eql(u8, prev.anchorKey, sp.anchorKey)) return error.MalformedJson;
                }
                for (sp.liveSlots, 0..) |ls, li| {
                    if (ls.name.len == 0 or ls.type.len == 0) return error.MalformedJson;
                    for (sp.liveSlots[0..li]) |prev| {
                        if (std.mem.eql(u8, prev.name, ls.name)) return error.MalformedJson;
                    }
                }
            }
        }
    }
    if (p.functionHashes) |fn_hashes| {
        for (fn_hashes, 0..) |fh, fi| {
            if (fh.name.len == 0 or !isValidSemanticHash16(fh.semanticHash)) return error.MalformedJson;
            if (fh.unboxedSymbol) |sym| if (sym.len == 0) return error.MalformedJson;
            if (fh.vregRetSlots) |slots| if (!isValidVregRetSlots(slots)) return error.MalformedJson;
            for (fn_hashes[0..fi]) |prev| {
                if (prev.fnIndex == fh.fnIndex) return error.MalformedJson;
            }
        }
    }
    if (p.gpuKernels) |kernels| {
        if (kernels.len > MAX_TMETA_P4_ENTRIES) return error.MalformedJson;
        for (kernels, 0..) |k, ki| {
            if (k.name.len == 0 or k.workgroupSize.len != 3 or k.pushConstantBytes > MAX_GPU_PUSH_CONSTANT_BYTES) {
                return error.MalformedJson;
            }
            for (k.workgroupSize) |dim| if (dim == 0) return error.MalformedJson;
            for (kernels[0..ki]) |prev| if (std.mem.eql(u8, prev.name, k.name)) return error.MalformedJson;
            for (k.bindings, 0..) |b, bi| {
                if (b.name.len == 0 or !isValidGpuBindingKind(b.kind) or !isValidGpuBindingAccess(b.access)) {
                    return error.MalformedJson;
                }
                for (k.bindings[0..bi]) |prev| if (prev.binding == b.binding) return error.MalformedJson;
            }
        }
    }
    if (p.accumulateQueries) |acc_list| {
        if (acc_list.len > MAX_TMETA_P4_ENTRIES) return error.MalformedJson;
        for (acc_list, 0..) |q, qi| {
            if (q.systemName.len == 0 or q.compName.len == 0 or q.fieldName.len == 0 or !isValidAccumulateOpKind(q.opKind)) {
                return error.MalformedJson;
            }
            for (acc_list[0..qi]) |prev| {
                if (std.mem.eql(u8, prev.systemName, q.systemName) and
                    std.mem.eql(u8, prev.compName, q.compName) and
                    std.mem.eql(u8, prev.fieldName, q.fieldName) and
                    std.mem.eql(u8, prev.opKind, q.opKind))
                {
                    return error.MalformedJson;
                }
            }
        }
    }
    if (p.dodLayouts) |layouts| {
        if (layouts.len > MAX_TMETA_P4_ENTRIES) return error.MalformedJson;
        for (layouts, 0..) |d, di| {
            if (d.typeName.len == 0 or !isValidDodLayoutKind(d.kind) or d.alignment == 0 or (d.alignment & (d.alignment - 1)) != 0 or d.paddingBytes > d.byteSize) {
                return error.MalformedJson;
            }
            for (layouts[0..di]) |prev| if (std.mem.eql(u8, prev.typeName, d.typeName)) return error.MalformedJson;
        }
    }
}

// ============================================================================
// 2. tsfg.core-ir-exchange (v1)
// ============================================================================
pub const CoreIrExchangePayload = struct {
    abiHash: []const u8,
    canonicalIr: []const u8,
    contractSetId: []const u8,
    inputIdentity: []const u8,
    irDialect: []const u8,
    irDigest: []const u8,
    sourceDigest: []const u8,
    target: TargetInfo,
};

pub fn validateCoreIrExchange(allocator: std.mem.Allocator, bytes: []const u8) ProtocolError!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const env = try id.verifyEnvelope(a, bytes, "tsfg.core-ir-exchange", 1, "1", id.SCHEMA_CORE_IR_EXCHANGE, 8388608, 32);
    const parsed = std.json.parseFromSlice(CoreIrExchangePayload, a, env.value.payload, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedJson;

    const p = parsed.value;
    try validateTarget(p.target);
    if (!std.mem.eql(u8, p.irDialect, "tsfg_core") and
        !std.mem.eql(u8, p.irDialect, "tsfg_program") and
        !std.mem.eql(u8, p.irDialect, "tsfg_query"))
    {
        return error.UnsupportedDialect;
    }
    if (p.canonicalIr.len == 0 or !id.isValidDigest(p.abiHash) or !id.isValidDigest(p.irDigest)) {
        return error.InvalidDigest;
    }
    const actual_ir = id.sha256Parts(&.{p.canonicalIr});
    if (!std.mem.eql(u8, p.irDigest, &actual_ir)) return error.IrDigestMismatch;
}

// ============================================================================
// 3. tsfg.native-patch (v1, .tpatch)
// ============================================================================
pub const RootEntry = struct {
    kind: []const u8,
    slotOffset: i32,
    tagOffset: i32 = -1,
};

pub const SafepointEntry = struct {
    frameSize: i32,
    pcOffset: u32,
    roots: []const RootEntry,
};

pub const PatchFunction = struct {
    abiCallConv: []const u8,
    captureLayoutHash: []const u8,
    effectHash: []const u8,
    entrySymbol: []const u8,
    functionId: []const u8,
    signatureHash: []const u8,
    stackMap: []const SafepointEntry,
    tierAdapter: []const u8,
};

pub const PatchArtifact = struct {
    byteSize: u64,
    format: []const u8,
    sha256: []const u8,
};

pub const NativePatchPayload = struct {
    abiHash: []const u8,
    artifact: PatchArtifact,
    codeVersion: u64,
    epoch: u64,
    forbidDataMigration: bool,
    functions: []const PatchFunction,
    moduleId: []const u8,
    patchId: []const u8,
    staticSchemaHash: []const u8,
    target: TargetInfo,
};

pub const LiveFunctionCell = struct {
    functionId: []const u8,
    signatureHash: []const u8,
    effectHash: []const u8,
    captureLayoutHash: []const u8,
};

pub const LiveModuleState = struct {
    codeVersion: u64,
    abiHash: []const u8,
    staticSchemaHash: []const u8,
    cells: []const LiveFunctionCell = &.{},
};

fn isValidRootKind(k: []const u8) bool {
    return std.mem.eql(u8, k, "live_ref") or
        std.mem.eql(u8, k, "nullable_ref") or
        std.mem.eql(u8, k, "union_active_ref") or
        std.mem.eql(u8, k, "derived_span");
}

pub const VALID_ARTIFACT_FORMATS = [_][]const u8{
    "coff-dll",
    "coff-obj",
    "elf-so",
    "elf-static-obj",
    "macho-dylib",
    "macho-static-obj",
    "wasm-dylink",
    "wasm-module",
};

pub const VALID_TIER_ADAPTERS = [_][]const u8{
    "aot_to_vm_thunk",
    "direct_c_abi",
    "vm_trampoline",
    "wasm_table_slot",
};

pub const VALID_SERVICE_OPERATIONS = [_][]const u8{
    "commit_pending_hot_reload",
    "compile_module_reload",
    "compile_patch",
    "discard_pending_hot_reload",
    "health",
    "inspect_abi",
    "migrate_begin",
    "migrate_commit",
    "migrate_rollback",
    "migrate_stage",
    "patch_batch_native",
    "patch_batch_stage",
};

fn inAllowList(list: []const []const u8, val: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, val)) return true;
    }
    return false;
}

fn isValidFormatForTarget(target_name: []const u8, fmt: []const u8) bool {
    if (std.mem.eql(u8, target_name, id.WASM32_WEB_TARGET)) {
        return std.mem.eql(u8, fmt, "wasm-dylink") or std.mem.eql(u8, fmt, "wasm-module");
    }
    if (std.mem.eql(u8, target_name, id.WINDOWS_X64_TARGET)) {
        return std.mem.eql(u8, fmt, "coff-dll") or std.mem.eql(u8, fmt, "coff-obj");
    }
    if (std.mem.eql(u8, target_name, id.LINUX_X64_TARGET)) {
        return std.mem.eql(u8, fmt, "elf-so") or std.mem.eql(u8, fmt, "elf-static-obj");
    }
    if (std.mem.eql(u8, target_name, id.IOS_ARM64_TARGET) or
        std.mem.eql(u8, target_name, id.IOS_ARM64_SIM_TARGET))
    {
        return std.mem.eql(u8, fmt, "macho-static-obj");
    }
    if (std.mem.eql(u8, target_name, id.MACOS_ARM64_TARGET)) {
        return std.mem.eql(u8, fmt, "macho-dylib") or std.mem.eql(u8, fmt, "macho-static-obj");
    }
    if (std.mem.eql(u8, target_name, id.LINUX_ARM64_TARGET) or
        std.mem.eql(u8, target_name, id.LINUX_ARM64_MUSL_TARGET) or
        std.mem.eql(u8, target_name, id.ANDROID_ARM64_TARGET))
    {
        return std.mem.eql(u8, fmt, "elf-so") or std.mem.eql(u8, fmt, "elf-static-obj");
    }
    return false;
}

fn isValidCallConvForTarget(target_name: []const u8, cc: []const u8) bool {
    if (std.mem.eql(u8, target_name, id.WASM32_WEB_TARGET)) {
        return std.mem.eql(u8, cc, "wasm32_c");
    }
    if (std.mem.eql(u8, target_name, id.WINDOWS_X64_TARGET)) {
        return std.mem.eql(u8, cc, "win64_c");
    }
    if (std.mem.eql(u8, target_name, id.LINUX_X64_TARGET)) {
        return std.mem.eql(u8, cc, "sysv_c");
    }
    if (std.mem.eql(u8, target_name, id.LINUX_ARM64_TARGET) or
        std.mem.eql(u8, target_name, id.LINUX_ARM64_MUSL_TARGET) or
        std.mem.eql(u8, target_name, id.ANDROID_ARM64_TARGET))
    {
        return std.mem.eql(u8, cc, "aapcs64_c");
    }
    if (std.mem.eql(u8, target_name, id.MACOS_ARM64_TARGET) or
        std.mem.eql(u8, target_name, id.IOS_ARM64_TARGET) or
        std.mem.eql(u8, target_name, id.IOS_ARM64_SIM_TARGET))
    {
        return std.mem.eql(u8, cc, "darwin_arm64_c");
    }
    return false;
}

fn isValidTierAdapterForTarget(target_name: []const u8, adapter: []const u8) bool {
    if (std.mem.eql(u8, target_name, id.WASM32_WEB_TARGET)) {
        return std.mem.eql(u8, adapter, "wasm_table_slot") or
            std.mem.eql(u8, adapter, "vm_trampoline") or
            std.mem.eql(u8, adapter, "aot_to_vm_thunk");
    }
    return !std.mem.eql(u8, adapter, "wasm_table_slot");
}

pub fn validateNativePatch(allocator: std.mem.Allocator, bytes: []const u8, live: ?LiveModuleState) ProtocolError!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const env = try id.verifyEnvelope(a, bytes, "tsfg.native-patch", 1, "1", id.SCHEMA_NATIVE_PATCH, 8388608, 32);
    const parsed = std.json.parseFromSlice(NativePatchPayload, a, env.value.payload, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedJson;

    const p = parsed.value;
    try validateTarget(p.target);
    if (!p.forbidDataMigration) return error.DataMigrationForbidden;
    if (p.codeVersion == 0) return error.StaleCodeVersion;
    if (!inAllowList(&VALID_ARTIFACT_FORMATS, p.artifact.format)) {
        return error.InvalidArtifactFormat;
    }
    if (!isValidFormatForTarget(p.target.target, p.artifact.format)) {
        return error.InvalidArtifactFormat;
    }
    if (!id.isValidDigest(p.abiHash) or !id.isValidDigest(p.staticSchemaHash) or !id.isValidDigest(p.artifact.sha256)) {
        return error.InvalidDigest;
    }

    const ptr_bytes: i64 = @intCast(p.target.pointerBits / 8);
    for (p.functions) |f| {
        if (!inAllowList(&VALID_TIER_ADAPTERS, f.tierAdapter) or
            !isValidTierAdapterForTarget(p.target.target, f.tierAdapter))
        {
            return error.InvalidTierAdapter;
        }
        if (!isValidCallConvForTarget(p.target.target, f.abiCallConv)) {
            return error.UnsupportedCallingConvention;
        }
        if (!id.isValidDigest(f.functionId) or !id.isValidDigest(f.signatureHash) or
            !id.isValidDigest(f.effectHash) or !id.isValidDigest(f.captureLayoutHash))
        {
            return error.InvalidDigest;
        }
        for (f.stackMap) |sp| {
            if (sp.frameSize < 0) return error.InvalidRootSlot;
            for (sp.roots, 0..) |r, ri| {
                if (!isValidRootKind(r.kind)) return error.InvalidRootKind;
                if (r.slotOffset < 0 or (@as(i64, r.slotOffset) + ptr_bytes) > @as(i64, sp.frameSize)) {
                    return error.InvalidRootSlot;
                }
                for (sp.roots[0..ri]) |prev| {
                    if (prev.slotOffset == r.slotOffset) return error.DuplicateRootSlot;
                }
            }
        }
    }

    if (live) |st| {
        if (p.codeVersion <= st.codeVersion) return error.StaleCodeVersion;
        if (!std.mem.eql(u8, p.abiHash, st.abiHash)) return error.AbiHashMismatch;
        if (!std.mem.eql(u8, p.staticSchemaHash, st.staticSchemaHash)) return error.StaticSchemaMismatch;
        for (p.functions) |f| {
            for (st.cells) |cell| {
                if (std.mem.eql(u8, f.functionId, cell.functionId)) {
                    if (!std.mem.eql(u8, f.signatureHash, cell.signatureHash)) return error.SignatureMismatch;
                    if (!std.mem.eql(u8, f.effectHash, cell.effectHash)) return error.EffectMismatch;
                    if (!std.mem.eql(u8, f.captureLayoutHash, cell.captureLayoutHash)) return error.CaptureLayoutMismatch;
                }
            }
        }
    }
}

// ============================================================================
// 4. tsfg.module-reload (v1)
// ============================================================================
pub const ModuleReloadPayload = struct {
    abiHash: []const u8,
    fromEpoch: u64,
    migrationHookFunctionId: []const u8,
    migrationMode: []const u8,
    moduleId: []const u8,
    nextSchemaHash: []const u8,
    patchDigest: []const u8,
    phase: []const u8,
    previousSchemaHash: []const u8,
    rollbackPolicy: []const u8,
    toEpoch: u64,
    transactionId: []const u8,
};

pub fn validateModuleReload(allocator: std.mem.Allocator, bytes: []const u8) ProtocolError!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const env = try id.verifyEnvelope(a, bytes, "tsfg.module-reload", 1, "1", id.SCHEMA_MODULE_RELOAD, 4194304, 32);
    const parsed = std.json.parseFromSlice(ModuleReloadPayload, a, env.value.payload, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedJson;

    const p = parsed.value;
    const valid_phase = std.mem.eql(u8, p.phase, "begin") or std.mem.eql(u8, p.phase, "validate") or
        std.mem.eql(u8, p.phase, "stage") or std.mem.eql(u8, p.phase, "commit") or std.mem.eql(u8, p.phase, "rollback");
    if (!valid_phase) return error.InvalidReloadPhase;

    const valid_mode = std.mem.eql(u8, p.migrationMode, "none") or
        std.mem.eql(u8, p.migrationMode, "explicit_transform") or
        std.mem.eql(u8, p.migrationMode, "reset_state");
    if (!valid_mode) return error.InvalidMigrationMode;

    if (p.toEpoch != p.fromEpoch + 1) return error.InvalidEpochSequence;
    if (!std.mem.eql(u8, p.rollbackPolicy, "restore_previous_snapshot")) return error.InvalidRollbackPolicy;
    if (!id.isValidDigest(p.abiHash) or !id.isValidDigest(p.previousSchemaHash) or
        !id.isValidDigest(p.nextSchemaHash) or !id.isValidDigest(p.patchDigest))
    {
        return error.InvalidDigest;
    }

    const schema_changed = !std.mem.eql(u8, p.previousSchemaHash, p.nextSchemaHash);
    if (schema_changed and std.mem.eql(u8, p.migrationMode, "none")) return error.DataMigrationForbidden;
    if (std.mem.eql(u8, p.migrationMode, "explicit_transform") and !id.isValidDigest(p.migrationHookFunctionId)) {
        return error.MissingMigrationHook;
    }
}

// ============================================================================
// 5. tsfg.compiler-service (v1)
// ============================================================================
pub const CompilerServicePayload = struct {
    direction: []const u8,
    operation: []const u8,
    epoch: u64,
    requestId: []const u8,
    contractSetId: ?[]const u8 = null,
    inputDigest: ?[]const u8 = null,
    status: ?[]const u8 = null,
    diagnosticCode: ?[]const u8 = null,
};

pub fn validateCompilerServiceMessage(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    min_epoch: u64,
    expected_contract_set: ?[]const u8,
) ProtocolError!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const env = try id.verifyEnvelope(a, bytes, "tsfg.compiler-service", 1, "1", id.SCHEMA_COMPILER_SERVICE, 8388608, 32);
    const parsed = std.json.parseFromSlice(CompilerServicePayload, a, env.value.payload, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedJson;

    const p = parsed.value;
    if (!inAllowList(&VALID_SERVICE_OPERATIONS, p.operation)) return error.InvalidServiceOperation;
    if (p.epoch < min_epoch) return error.StaleEpoch;

    if (std.mem.eql(u8, p.direction, "request")) {
        const cs = p.contractSetId orelse return error.InvalidDigest;
        const inp = p.inputDigest orelse return error.InvalidDigest;
        if (!id.isValidDigest(cs) or !id.isValidDigest(inp)) return error.InvalidDigest;
        if (expected_contract_set) |exp| {
            if (!std.mem.eql(u8, cs, exp)) return error.ContractSetMismatch;
        }
    } else if (std.mem.eql(u8, p.direction, "response")) {
        const st = p.status orelse return error.InvalidServiceStatus;
        const diag = p.diagnosticCode orelse "";
        const valid_st = std.mem.eql(u8, st, "ok") or std.mem.eql(u8, st, "rejected") or std.mem.eql(u8, st, "error");
        if (!valid_st) return error.InvalidServiceStatus;
        if (std.mem.eql(u8, st, "ok") and diag.len != 0) return error.InvalidDiagnosticState;
        if (!std.mem.eql(u8, st, "ok") and diag.len == 0) return error.InvalidDiagnosticState;
    } else {
        return error.InvalidServiceDirection;
    }
}

test "protocols v1.3.0 allow-lists accept ARM64 targets, static-obj formats, wasm_table_slot, and all 12 compiler-service ops" {
    try std.testing.expect(inAllowList(&VALID_ARTIFACT_FORMATS, "coff-dll"));
    try std.testing.expect(inAllowList(&VALID_ARTIFACT_FORMATS, "coff-obj"));
    try std.testing.expect(inAllowList(&VALID_ARTIFACT_FORMATS, "elf-so"));
    try std.testing.expect(inAllowList(&VALID_ARTIFACT_FORMATS, "elf-static-obj"));
    try std.testing.expect(inAllowList(&VALID_ARTIFACT_FORMATS, "macho-dylib"));
    try std.testing.expect(inAllowList(&VALID_ARTIFACT_FORMATS, "macho-static-obj"));
    try std.testing.expect(inAllowList(&VALID_ARTIFACT_FORMATS, "wasm-module"));
    try std.testing.expect(inAllowList(&VALID_ARTIFACT_FORMATS, "wasm-dylink"));
    try std.testing.expect(!inAllowList(&VALID_ARTIFACT_FORMATS, "wasm-mod"));

    try validateTarget(.{
        .target = id.WASM32_WEB_TARGET,
        .triple = id.WASM32_WEB_TRIPLE,
        .llvmDataLayout = id.WASM32_WEB_DATALAYOUT,
        .pointerBits = 32,
    });
    try validateTarget(.{
        .target = id.LINUX_ARM64_TARGET,
        .triple = id.LINUX_ARM64_TRIPLE,
        .llvmDataLayout = id.ARM64_ELF_DATALAYOUT,
        .pointerBits = 64,
    });
    try validateTarget(.{
        .target = id.LINUX_ARM64_MUSL_TARGET,
        .triple = id.LINUX_ARM64_MUSL_TRIPLE,
        .llvmDataLayout = id.ARM64_ELF_DATALAYOUT,
        .pointerBits = 64,
    });
    try validateTarget(.{
        .target = id.ANDROID_ARM64_TARGET,
        .triple = id.ANDROID_ARM64_TRIPLE,
        .llvmDataLayout = id.ARM64_ELF_DATALAYOUT,
        .pointerBits = 64,
    });
    try validateTarget(.{
        .target = id.MACOS_ARM64_TARGET,
        .triple = id.MACOS_ARM64_TRIPLE,
        .llvmDataLayout = id.ARM64_MACHO_DATALAYOUT,
        .pointerBits = 64,
    });
    try validateTarget(.{
        .target = id.IOS_ARM64_TARGET,
        .triple = id.IOS_ARM64_TRIPLE,
        .llvmDataLayout = id.ARM64_MACHO_DATALAYOUT,
        .pointerBits = 64,
    });
    try validateTarget(.{
        .target = id.IOS_ARM64_SIM_TARGET,
        .triple = id.IOS_ARM64_SIM_TRIPLE,
        .llvmDataLayout = id.ARM64_MACHO_DATALAYOUT,
        .pointerBits = 64,
    });
    try std.testing.expectError(error.WrongTarget, validateTarget(.{
        .target = id.WASM32_WEB_TARGET,
        .triple = id.WASM32_WEB_TRIPLE,
        .llvmDataLayout = id.WASM32_WEB_DATALAYOUT,
        .pointerBits = 64,
    }));

    try std.testing.expect(inAllowList(&VALID_TIER_ADAPTERS, "direct_c_abi"));
    try std.testing.expect(inAllowList(&VALID_TIER_ADAPTERS, "vm_trampoline"));
    try std.testing.expect(inAllowList(&VALID_TIER_ADAPTERS, "aot_to_vm_thunk"));
    try std.testing.expect(inAllowList(&VALID_TIER_ADAPTERS, "wasm_table_slot"));
    try std.testing.expect(!inAllowList(&VALID_TIER_ADAPTERS, "unknown_adapter"));

    try std.testing.expectEqual(@as(usize, 12), VALID_SERVICE_OPERATIONS.len);
    for (VALID_SERVICE_OPERATIONS) |op| {
        try std.testing.expect(inAllowList(&VALID_SERVICE_OPERATIONS, op));
    }
    try std.testing.expect(!inAllowList(&VALID_SERVICE_OPERATIONS, "drop_database"));

    // Explicit x86_64 allowlists (no cross-OS format or callingConvention leakage)
    try std.testing.expect(isValidFormatForTarget(id.WINDOWS_X64_TARGET, "coff-dll"));
    try std.testing.expect(isValidFormatForTarget(id.WINDOWS_X64_TARGET, "coff-obj"));
    try std.testing.expect(!isValidFormatForTarget(id.WINDOWS_X64_TARGET, "elf-so"));
    try std.testing.expect(!isValidFormatForTarget(id.WINDOWS_X64_TARGET, "macho-dylib"));
    try std.testing.expect(isValidCallConvForTarget(id.WINDOWS_X64_TARGET, "win64_c"));
    try std.testing.expect(!isValidCallConvForTarget(id.WINDOWS_X64_TARGET, "sysv_c"));

    try std.testing.expect(isValidFormatForTarget(id.LINUX_X64_TARGET, "elf-so"));
    try std.testing.expect(isValidFormatForTarget(id.LINUX_X64_TARGET, "elf-static-obj"));
    try std.testing.expect(!isValidFormatForTarget(id.LINUX_X64_TARGET, "coff-dll"));
    try std.testing.expect(!isValidFormatForTarget(id.LINUX_X64_TARGET, "macho-dylib"));
    try std.testing.expect(isValidCallConvForTarget(id.LINUX_X64_TARGET, "sysv_c"));
    try std.testing.expect(!isValidCallConvForTarget(id.LINUX_X64_TARGET, "win64_c"));

    // iOS strictly permits macho-static-obj only (never macho-dylib)
    try std.testing.expect(isValidFormatForTarget(id.IOS_ARM64_TARGET, "macho-static-obj"));
    try std.testing.expect(!isValidFormatForTarget(id.IOS_ARM64_TARGET, "macho-dylib"));
    try std.testing.expect(isValidFormatForTarget(id.IOS_ARM64_SIM_TARGET, "macho-static-obj"));
    try std.testing.expect(!isValidFormatForTarget(id.IOS_ARM64_SIM_TARGET, "macho-dylib"));
    try std.testing.expect(isValidFormatForTarget(id.MACOS_ARM64_TARGET, "macho-dylib"));
    try std.testing.expect(isValidCallConvForTarget(id.LINUX_ARM64_TARGET, "aapcs64_c"));
    try std.testing.expect(isValidCallConvForTarget(id.LINUX_ARM64_MUSL_TARGET, "aapcs64_c"));
    try std.testing.expect(!isValidCallConvForTarget(id.LINUX_ARM64_TARGET, "darwin_arm64_c"));
    try std.testing.expect(isValidCallConvForTarget(id.IOS_ARM64_TARGET, "darwin_arm64_c"));
    try std.testing.expect(!isValidCallConvForTarget(id.IOS_ARM64_TARGET, "aapcs64_c"));

    // Tier adapter parity with JS validator
    try std.testing.expect(isValidTierAdapterForTarget(id.WASM32_WEB_TARGET, "wasm_table_slot"));
    try std.testing.expect(isValidTierAdapterForTarget(id.WASM32_WEB_TARGET, "vm_trampoline"));
    try std.testing.expect(!isValidTierAdapterForTarget(id.WASM32_WEB_TARGET, "direct_c_abi"));
    try std.testing.expect(isValidTierAdapterForTarget(id.WINDOWS_X64_TARGET, "direct_c_abi"));
    try std.testing.expect(!isValidTierAdapterForTarget(id.WINDOWS_X64_TARGET, "wasm_table_slot"));
    try std.testing.expect(!isValidTierAdapterForTarget(id.IOS_ARM64_TARGET, "wasm_table_slot"));
}

test "validateNativePatch enforces wasm32-web format/callconv/tierAdapter cross-checks, x86_64 locks, and full pointer-width slot bounds" {
    const alloc = std.testing.allocator;
    const d = id.sha256Parts(&.{"native-patch-test"});
    const buildEnvelope = struct {
        fn make(a: std.mem.Allocator, payload: []const u8) ![]u8 {
            const ph = id.payloadHash("tsfg.native-patch", "1", payload);
            const env_json = try std.json.Stringify.valueAlloc(a, id.RawEnvelope{
                .family = "tsfg.native-patch",
                .payload = payload,
                .payloadHash = &ph,
                .schemaHash = id.SCHEMA_NATIVE_PATCH,
                .version = 1,
            }, .{});
            defer a.free(env_json);
            return a.print("{s}\n", .{env_json});
        }
    }.make;

    // 1. Valid wasm32-web patch (`wasm-dylink` + `wasm32_c` + `wasm_table_slot` + slotOffset=12 + 4 <= frameSize=16)
    const ok_p = try alloc.print(
        "{{\"abiHash\":\"{s}\",\"artifact\":{{\"byteSize\":64,\"format\":\"wasm-dylink\",\"sha256\":\"{s}\"}},\"codeVersion\":1,\"epoch\":1,\"forbidDataMigration\":true,\"functions\":[{{\"abiCallConv\":\"wasm32_c\",\"captureLayoutHash\":\"{s}\",\"effectHash\":\"{s}\",\"entrySymbol\":\"f\",\"functionId\":\"{s}\",\"signatureHash\":\"{s}\",\"stackMap\":[{{\"frameSize\":16,\"pcOffset\":0,\"roots\":[{{\"kind\":\"live_ref\",\"slotOffset\":12,\"tagOffset\":-1}}]}}],\"tierAdapter\":\"wasm_table_slot\"}}],\"moduleId\":\"{s}\",\"patchId\":\"{s}\",\"staticSchemaHash\":\"{s}\",\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":32,\"target\":\"wasm32-web\",\"triple\":\"wasm32-unknown-unknown\"}}}}",
        .{ d, d, d, d, d, d, d, d, d, id.WASM32_WEB_DATALAYOUT },
    );
    defer alloc.free(ok_p);
    const ok_env = try buildEnvelope(alloc, ok_p);
    defer alloc.free(ok_env);
    try validateNativePatch(alloc, ok_env, null);

    // 1b. wasm32-web with direct_c_abi MUST fail InvalidTierAdapter
    const bad_wasm_adapter_p = try std.mem.replaceOwned(u8, alloc, ok_p, "\"wasm_table_slot\"", "\"direct_c_abi\"");
    defer alloc.free(bad_wasm_adapter_p);
    const bad_wasm_adapter_env = try buildEnvelope(alloc, bad_wasm_adapter_p);
    defer alloc.free(bad_wasm_adapter_env);
    try std.testing.expectError(error.InvalidTierAdapter, validateNativePatch(alloc, bad_wasm_adapter_env, null));

    // 2. wasm32-web with coff-dll MUST fail InvalidArtifactFormat
    const bad_fmt_p = try std.mem.replaceOwned(u8, alloc, ok_p, "\"wasm-dylink\"", "\"coff-dll\"");
    defer alloc.free(bad_fmt_p);
    const bad_fmt_env = try buildEnvelope(alloc, bad_fmt_p);
    defer alloc.free(bad_fmt_env);
    try std.testing.expectError(error.InvalidArtifactFormat, validateNativePatch(alloc, bad_fmt_env, null));

    // 3. wasm32-web with win64_c MUST fail UnsupportedCallingConvention
    const bad_cc_p = try std.mem.replaceOwned(u8, alloc, ok_p, "\"wasm32_c\"", "\"win64_c\"");
    defer alloc.free(bad_cc_p);
    const bad_cc_env = try buildEnvelope(alloc, bad_cc_p);
    defer alloc.free(bad_cc_env);
    try std.testing.expectError(error.UnsupportedCallingConvention, validateNativePatch(alloc, bad_cc_env, null));

    // 4. Root slot overflowing frameSize (`slotOffset=14 + 4 = 18 > 16`) MUST fail InvalidRootSlot
    const bad_slot_p = try std.mem.replaceOwned(u8, alloc, ok_p, "\"slotOffset\":12", "\"slotOffset\":14");
    defer alloc.free(bad_slot_p);
    const bad_slot_env = try buildEnvelope(alloc, bad_slot_p);
    defer alloc.free(bad_slot_env);
    try std.testing.expectError(error.InvalidRootSlot, validateNativePatch(alloc, bad_slot_env, null));

    // 5. ios-arm64 with macho-static-obj + darwin_arm64_c passes, while macho-dylib and wasm_table_slot fail closed
    const ios_ok_p = try alloc.print(
        "{{\"abiHash\":\"{s}\",\"artifact\":{{\"byteSize\":64,\"format\":\"macho-static-obj\",\"sha256\":\"{s}\"}},\"codeVersion\":1,\"epoch\":1,\"forbidDataMigration\":true,\"functions\":[{{\"abiCallConv\":\"darwin_arm64_c\",\"captureLayoutHash\":\"{s}\",\"effectHash\":\"{s}\",\"entrySymbol\":\"f\",\"functionId\":\"{s}\",\"signatureHash\":\"{s}\",\"stackMap\":[{{\"frameSize\":16,\"pcOffset\":0,\"roots\":[{{\"kind\":\"live_ref\",\"slotOffset\":8,\"tagOffset\":-1}}]}}],\"tierAdapter\":\"direct_c_abi\"}}],\"moduleId\":\"{s}\",\"patchId\":\"{s}\",\"staticSchemaHash\":\"{s}\",\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":64,\"target\":\"ios-arm64\",\"triple\":\"aarch64-apple-ios16.0\"}}}}",
        .{ d, d, d, d, d, d, d, d, d, id.ARM64_MACHO_DATALAYOUT },
    );
    defer alloc.free(ios_ok_p);
    const ios_ok_env = try buildEnvelope(alloc, ios_ok_p);
    defer alloc.free(ios_ok_env);
    try validateNativePatch(alloc, ios_ok_env, null);

    const ios_bad_p = try std.mem.replaceOwned(u8, alloc, ios_ok_p, "\"macho-static-obj\"", "\"macho-dylib\"");
    defer alloc.free(ios_bad_p);
    const ios_bad_env = try buildEnvelope(alloc, ios_bad_p);
    defer alloc.free(ios_bad_env);
    try std.testing.expectError(error.InvalidArtifactFormat, validateNativePatch(alloc, ios_bad_env, null));

    const ios_bad_adapter_p = try std.mem.replaceOwned(u8, alloc, ios_ok_p, "\"direct_c_abi\"", "\"wasm_table_slot\"");
    defer alloc.free(ios_bad_adapter_p);
    const ios_bad_adapter_env = try buildEnvelope(alloc, ios_bad_adapter_p);
    defer alloc.free(ios_bad_adapter_env);
    try std.testing.expectError(error.InvalidTierAdapter, validateNativePatch(alloc, ios_bad_adapter_env, null));

    // 6. Explicit x86_64 format & callingConvention locks
    const win_ok_p = try alloc.print(
        "{{\"abiHash\":\"{s}\",\"artifact\":{{\"byteSize\":64,\"format\":\"coff-dll\",\"sha256\":\"{s}\"}},\"codeVersion\":1,\"epoch\":1,\"forbidDataMigration\":true,\"functions\":[{{\"abiCallConv\":\"win64_c\",\"captureLayoutHash\":\"{s}\",\"effectHash\":\"{s}\",\"entrySymbol\":\"f\",\"functionId\":\"{s}\",\"signatureHash\":\"{s}\",\"stackMap\":[],\"tierAdapter\":\"direct_c_abi\"}}],\"moduleId\":\"{s}\",\"patchId\":\"{s}\",\"staticSchemaHash\":\"{s}\",\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":64,\"target\":\"windows-x86_64-msvc\",\"triple\":\"x86_64-pc-windows-msvc\"}}}}",
        .{ d, d, d, d, d, d, d, d, d, id.WINDOWS_X64_DATALAYOUT },
    );
    defer alloc.free(win_ok_p);
    const win_ok_env = try buildEnvelope(alloc, win_ok_p);
    defer alloc.free(win_ok_env);
    try validateNativePatch(alloc, win_ok_env, null);

    const win_bad_fmt_p = try std.mem.replaceOwned(u8, alloc, win_ok_p, "\"coff-dll\"", "\"elf-so\"");
    defer alloc.free(win_bad_fmt_p);
    const win_bad_fmt_env = try buildEnvelope(alloc, win_bad_fmt_p);
    defer alloc.free(win_bad_fmt_env);
    try std.testing.expectError(error.InvalidArtifactFormat, validateNativePatch(alloc, win_bad_fmt_env, null));

    const win_bad_cc_p = try std.mem.replaceOwned(u8, alloc, win_ok_p, "\"win64_c\"", "\"sysv_c\"");
    defer alloc.free(win_bad_cc_p);
    const win_bad_cc_env = try buildEnvelope(alloc, win_bad_cc_p);
    defer alloc.free(win_bad_cc_env);
    try std.testing.expectError(error.UnsupportedCallingConvention, validateNativePatch(alloc, win_bad_cc_env, null));

    const lin_ok_p = try alloc.print(
        "{{\"abiHash\":\"{s}\",\"artifact\":{{\"byteSize\":64,\"format\":\"elf-so\",\"sha256\":\"{s}\"}},\"codeVersion\":1,\"epoch\":1,\"forbidDataMigration\":true,\"functions\":[{{\"abiCallConv\":\"sysv_c\",\"captureLayoutHash\":\"{s}\",\"effectHash\":\"{s}\",\"entrySymbol\":\"f\",\"functionId\":\"{s}\",\"signatureHash\":\"{s}\",\"stackMap\":[],\"tierAdapter\":\"direct_c_abi\"}}],\"moduleId\":\"{s}\",\"patchId\":\"{s}\",\"staticSchemaHash\":\"{s}\",\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":64,\"target\":\"linux-x86_64-gnu\",\"triple\":\"x86_64-unknown-linux-gnu\"}}}}",
        .{ d, d, d, d, d, d, d, d, d, id.LINUX_X64_DATALAYOUT },
    );
    defer alloc.free(lin_ok_p);
    const lin_ok_env = try buildEnvelope(alloc, lin_ok_p);
    defer alloc.free(lin_ok_env);
    try validateNativePatch(alloc, lin_ok_env, null);

    const lin_bad_fmt_p = try std.mem.replaceOwned(u8, alloc, lin_ok_p, "\"elf-so\"", "\"coff-dll\"");
    defer alloc.free(lin_bad_fmt_p);
    const lin_bad_fmt_env = try buildEnvelope(alloc, lin_bad_fmt_p);
    defer alloc.free(lin_bad_fmt_env);
    try std.testing.expectError(error.InvalidArtifactFormat, validateNativePatch(alloc, lin_bad_fmt_env, null));

    const lin_bad_cc_p = try std.mem.replaceOwned(u8, alloc, lin_ok_p, "\"sysv_c\"", "\"win64_c\"");
    defer alloc.free(lin_bad_cc_p);
    const lin_bad_cc_env = try buildEnvelope(alloc, lin_bad_cc_p);
    defer alloc.free(lin_bad_cc_env);
    try std.testing.expectError(error.UnsupportedCallingConvention, validateNativePatch(alloc, lin_bad_cc_env, null));
}

test "validateTmetaEnvelope accepts valid functionHashes (1.5.0) and rejects malformed entries" {
    const alloc = std.testing.allocator;
    const d = id.sha256Parts(&.{"tmeta-fnhash-test"});
    const buildEnv = struct {
        fn make(a: std.mem.Allocator, digest: []const u8, fn_hashes_json: []const u8) ![]u8 {
            const payload = try a.print(
                "{{\"abiHash\":\"{s}\",\"components\":[],\"contractSetId\":\"{s}\",\"functionHashes\":{s},\"functions\":[],\"inputIdentity\":\"{s}\",\"queries\":[],\"reflectionDigest\":\"{s}\",\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":64,\"target\":\"windows-x86_64-msvc\",\"triple\":\"x86_64-pc-windows-msvc\"}},\"types\":[]}}",
                .{ digest, id.CURRENT_CONTRACT_SET_ID, fn_hashes_json, digest, digest, id.WINDOWS_X64_DATALAYOUT },
            );
            defer a.free(payload);
            const ph = id.payloadHash("tsfg.tmeta", "1", payload);
            const env_json = try std.json.Stringify.valueAlloc(a, id.RawEnvelope{
                .family = "tsfg.tmeta",
                .payload = payload,
                .payloadHash = &ph,
                .schemaHash = id.SCHEMA_TMETA,
                .version = 1,
            }, .{});
            defer a.free(env_json);
            return a.print("{s}\n", .{env_json});
        }
    }.make;

    const ok_env = try buildEnv(alloc, &d, "[{\"fnIndex\":0,\"name\":\"add\",\"semanticHash\":\"0123456789abcdef\"},{\"fnIndex\":1,\"name\":\"mulVec\",\"scalarArgCount\":2,\"semanticHash\":\"fedcba9876543210\",\"unboxedSymbol\":\"__tsfg_ub_mulVec\",\"vregArgCount\":1,\"vregRetSlots\":4}]");
    defer alloc.free(ok_env);
    try validateTmetaEnvelope(alloc, ok_env, &d);

    const bad_cases = [_][]const u8{
        "[{\"fnIndex\":0,\"name\":\"\",\"semanticHash\":\"0123456789abcdef\"}]",
        "[{\"fnIndex\":0,\"name\":\"a\",\"semanticHash\":\"0123456789ABCDEF\"}]",
        "[{\"fnIndex\":0,\"name\":\"a\",\"semanticHash\":\"012345\"}]",
        "[{\"fnIndex\":0,\"name\":\"a\",\"semanticHash\":\"0123456789abcdef\",\"unboxedSymbol\":\"\"}]",
        "[{\"fnIndex\":0,\"name\":\"a\",\"semanticHash\":\"0123456789abcdef\",\"vregRetSlots\":2}]",
        "[{\"fnIndex\":0,\"name\":\"a\",\"semanticHash\":\"0123456789abcdef\"},{\"fnIndex\":0,\"name\":\"b\",\"semanticHash\":\"fedcba9876543210\"}]",
    };
    for (bad_cases) |bad| {
        const bad_env = try buildEnv(alloc, &d, bad);
        defer alloc.free(bad_env);
        try std.testing.expectError(error.MalformedJson, validateTmetaEnvelope(alloc, bad_env, &d));
    }
}

test "validateTmetaEnvelope accepts valid 1.6.0 gpuKernels/accumulateQueries/dodLayouts and rejects malformed entries" {
    const alloc = std.testing.allocator;
    const d = id.sha256Parts(&.{"tmeta-p4-test"});
    const buildEnv = struct {
        fn make(a: std.mem.Allocator, digest: []const u8, extra_fields: []const u8) ![]u8 {
            const payload = try a.print(
                "{{\"abiHash\":\"{s}\"{s},\"components\":[],\"contractSetId\":\"{s}\",\"functions\":[],\"inputIdentity\":\"{s}\",\"queries\":[],\"reflectionDigest\":\"{s}\",\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":64,\"target\":\"windows-x86_64-msvc\",\"triple\":\"x86_64-pc-windows-msvc\"}},\"types\":[]}}",
                .{ digest, extra_fields, id.CURRENT_CONTRACT_SET_ID, digest, digest, id.WINDOWS_X64_DATALAYOUT },
            );
            defer a.free(payload);
            const ph = id.payloadHash("tsfg.tmeta", "1", payload);
            const env_json = try std.json.Stringify.valueAlloc(a, id.RawEnvelope{
                .family = "tsfg.tmeta",
                .payload = payload,
                .payloadHash = &ph,
                .schemaHash = id.SCHEMA_TMETA,
                .version = 1,
            }, .{});
            defer a.free(env_json);
            return a.print("{s}\n", .{env_json});
        }
    }.make;

    const ok_extra =
        ",\"accumulateQueries\":[{\"compName\":\"Health\",\"fieldName\":\"hp\",\"opKind\":\"add\",\"systemName\":\"damage\"}],\"dodLayouts\":[{\"alignment\":8,\"byteSize\":24,\"kind\":\"component\",\"paddingBytes\":4,\"soaCols\":3,\"typeName\":\"Health\"}],\"gpuKernels\":[{\"bindings\":[{\"access\":\"readwrite\",\"binding\":0,\"isBindless\":true,\"kind\":\"bindless_buffer_array\",\"name\":\"particles\",\"nonUniformIndex\":true}],\"indirectDispatch\":true,\"name\":\"stepBoids\",\"pushConstantBytes\":32,\"usesSubgroups\":true,\"webgpuMegaBuffer\":false,\"workgroupSize\":[64,1,1]}]";
    const ok_env = try buildEnv(alloc, &d, ok_extra);
    defer alloc.free(ok_env);
    try validateTmetaEnvelope(alloc, ok_env, &d);

    const bad_extras = [_][]const u8{
        ",\"gpuKernels\":[{\"bindings\":[],\"indirectDispatch\":false,\"name\":\"k\",\"pushConstantBytes\":132,\"usesSubgroups\":false,\"webgpuMegaBuffer\":false,\"workgroupSize\":[64,1,1]}]",
        ",\"gpuKernels\":[{\"bindings\":[],\"indirectDispatch\":false,\"name\":\"k\",\"pushConstantBytes\":0,\"usesSubgroups\":false,\"webgpuMegaBuffer\":false,\"workgroupSize\":[0,1,1]}]",
        ",\"gpuKernels\":[{\"bindings\":[{\"access\":\"readonly\",\"binding\":0,\"isBindless\":false,\"kind\":\"raw_bda_ptr\",\"name\":\"p\",\"nonUniformIndex\":false}],\"indirectDispatch\":false,\"name\":\"k\",\"pushConstantBytes\":0,\"usesSubgroups\":false,\"webgpuMegaBuffer\":false,\"workgroupSize\":[64,1,1]}]",
        ",\"gpuKernels\":[{\"bindings\":[{\"access\":\"readonly\",\"binding\":0,\"isBindless\":false,\"kind\":\"storage_buffer\",\"name\":\"a\",\"nonUniformIndex\":false},{\"access\":\"readonly\",\"binding\":0,\"isBindless\":false,\"kind\":\"storage_buffer\",\"name\":\"b\",\"nonUniformIndex\":false}],\"indirectDispatch\":false,\"name\":\"k\",\"pushConstantBytes\":0,\"usesSubgroups\":false,\"webgpuMegaBuffer\":false,\"workgroupSize\":[64,1,1]}]",
        ",\"accumulateQueries\":[{\"compName\":\"H\",\"fieldName\":\"x\",\"opKind\":\"pow\",\"systemName\":\"s\"}]",
        ",\"accumulateQueries\":[{\"compName\":\"H\",\"fieldName\":\"x\",\"opKind\":\"add\",\"systemName\":\"s\"},{\"compName\":\"H\",\"fieldName\":\"x\",\"opKind\":\"add\",\"systemName\":\"s\"}]",
        ",\"dodLayouts\":[{\"alignment\":6,\"byteSize\":16,\"kind\":\"component\",\"paddingBytes\":0,\"soaCols\":2,\"typeName\":\"BadAlign\"}]",
        ",\"dodLayouts\":[{\"alignment\":8,\"byteSize\":16,\"kind\":\"component\",\"paddingBytes\":20,\"soaCols\":2,\"typeName\":\"BadPad\"}]",
        ",\"dodLayouts\":[{\"alignment\":8,\"byteSize\":16,\"kind\":\"component\",\"paddingBytes\":0,\"soaCols\":2,\"typeName\":\"Dup\"},{\"alignment\":8,\"byteSize\":16,\"kind\":\"component\",\"paddingBytes\":0,\"soaCols\":2,\"typeName\":\"Dup\"}]",
    };
    for (bad_extras) |bad| {
        const bad_env = try buildEnv(alloc, &d, bad);
        defer alloc.free(bad_env);
        try std.testing.expectError(error.MalformedJson, validateTmetaEnvelope(alloc, bad_env, &d));
    }
}
