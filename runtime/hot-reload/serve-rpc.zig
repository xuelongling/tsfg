// SPDX-License-Identifier: MIT
//! Persistent `--serve` JSON-RPC Handler for Atomic Batch Hot-Reload (`patch_batch_stage`,
//! `patch_batch_native`, `commit_pending_hot_reload`, `discard_pending_hot_reload`) and
//! Transactional Module Schema Migration (`migrate_begin`, `migrate_stage`, `migrate_commit`,
//! `migrate_rollback`), extracted from `runtime/tsfg-runtime-cli.zig`.
const std = @import("std");
const engine = @import("../tsfg-runtime.zig");
const hot_abi = @import("../c-abi/hot-reload-abi.zig");

const hr = engine.hot_reload;

pub const FunctionBinding = struct {
    fn_idx: u32,
    name: []u8,
    hir_id: []u8,
    kind: hr.FunctionKind,
    exported: bool,

    pub fn deinit(self: *FunctionBinding, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.hir_id);
    }
};

pub const FnManifestEntry = struct {
    fnIdx: u32,
    hirId: ?[]const u8 = null,
    name: []const u8,
    kind: ?[]const u8 = null,
    exported: ?bool = null,
    sigHash: ?[]const u8 = null,
    effectHash: ?[]const u8 = null,
    captureLayoutHash: ?[]const u8 = null,
    staticSchemaHash: ?[]const u8 = null,
};

pub const PreserveSlotReq = struct {
    fromSlot: u32,
    toSlot: u32,
};

pub const DefaultValueReq = struct {
    slot: u32,
    value: []const u8,
};

pub const BatchTargetReq = struct {
    @"fn": ?[]const u8 = null,
    hirId: ?[]const u8 = null,
    fnIdx: ?u32 = null,
    functionId: ?u32 = null,
    patchFnIdx: ?u32 = null,
    symbol: ?[]const u8 = null,
    sigHash: ?[]const u8 = null,
    effectHash: ?[]const u8 = null,
    captureLayoutHash: ?[]const u8 = null,
    staticSchemaHash: ?[]const u8 = null,
    codeVersion: ?u64 = null,
};

pub const BatchModuleReq = struct {
    bcPath: []const u8,
    targets: []const BatchTargetReq,
};

const BatchServeReq = struct {
    op: []const u8,
    txId: ?u64 = null,
    bcPath: ?[]const u8 = null,
    dllPath: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    cellMap: ?[]const u32 = null,
    tmetaPath: ?[]const u8 = null,
    abiHash: ?[]const u8 = null,
    staticSchemaHash: ?[]const u8 = null,
    targetTriple: ?[]const u8 = null,
    codeVersion: ?u64 = null,
    moduleCount: ?u32 = null,
    autoCommit: ?bool = null,
    deferCommit: ?bool = null,
    targets: ?[]const BatchTargetReq = null,
    modules: ?[]const BatchModuleReq = null,
    migrationHooks: ?[]const u32 = null,
    // Transactional ModuleReloadTx fields
    toEpoch: ?u64 = null,
    preserveSlots: ?[]const PreserveSlotReq = null,
    defaultValues: ?[]const DefaultValueReq = null,
    initFnIndices: ?[]const u32 = null,
    failTransform: ?bool = null,
    functions: ?[]const FnManifestEntry = null,
};

pub const ParseArgFn = *const fn (*engine.vm.VmInstance, std.mem.Allocator, []const u8) anyerror!engine.vm.TypedVal;

pub fn mapHotErrorName(err: hr.HotReloadError) []const u8 {
    return switch (err) {
        error.DataMigrationForbidden => "StaticSchemaMismatch",
        error.EffectContractMismatch, error.CaptureLayoutMismatch => "ContractMismatch",
        error.AbiHandshakeMismatch => "AbiHashMismatch",
        error.DllDigestMismatch => "DigestMismatch",
        else => @errorName(err),
    };
}

pub fn upsertBinding(
    allocator: std.mem.Allocator,
    bindings: *std.ArrayListUnmanaged(FunctionBinding),
    fn_idx: u32,
    name: []const u8,
    hir_id: []const u8,
    kind: hr.FunctionKind,
    exported: bool,
) !void {
    for (bindings.items) |*b| {
        if (b.fn_idx == fn_idx) {
            if (name.len > 0) {
                allocator.free(b.name);
                b.name = try allocator.dupe(u8, name);
            }
            if (hir_id.len > 0) {
                allocator.free(b.hir_id);
                b.hir_id = try allocator.dupe(u8, hir_id);
            }
            b.kind = kind;
            b.exported = exported;
            return;
        }
    }
    const n_copy = try allocator.dupe(u8, name);
    errdefer allocator.free(n_copy);
    const h_copy = try allocator.dupe(u8, hir_id);
    errdefer allocator.free(h_copy);
    try bindings.append(allocator, .{
        .fn_idx = fn_idx,
        .name = n_copy,
        .hir_id = h_copy,
        .kind = kind,
        .exported = exported,
    });
}

pub fn fillRemainingCells(
    allocator: std.mem.Allocator,
    eng: *engine.TsfgEngine,
    bindings: *std.ArrayListUnmanaged(FunctionBinding),
    fn_count: usize,
) !void {
    for (0..fn_count) |fi| {
        const fid: u32 = @intCast(fi);
        if (!eng.hot.cells.contains(fid)) {
            var name_buf: [32]u8 = undefined;
            const auto_name = std.fmt.bufPrint(&name_buf, "fn_{d}", .{fid}) catch "fn";
            try eng.hot.registerVmBaseFunction(fid, .internal_helper, false, auto_name, .{
                .signature_hash = &hr.ZERO_DIGEST,
                .effect_hash = &hr.ZERO_DIGEST,
                .capture_layout_hash = &hr.ZERO_DIGEST,
                .static_schema_hash = &eng.hot.static_state.schema_hash,
            });
            try upsertBinding(allocator, bindings, fid, auto_name, "", .internal_helper, false);
        }
    }
}

fn resolveBatchTargetFnIdx(bindings: []const FunctionBinding, t: BatchTargetReq, fn_count: usize) ?u32 {
    if (t.functionId) |fid| return if (fid < fn_count) fid else null;
    if (t.fnIdx) |idx| return if (idx < fn_count) idx else null;
    if (t.hirId) |hid| {
        for (bindings) |b| {
            if (b.hir_id.len > 0 and std.mem.eql(u8, b.hir_id, hid)) {
                return if (b.fn_idx < fn_count) b.fn_idx else null;
            }
        }
    }
    if (t.@"fn") |name| {
        for (bindings) |b| {
            if (b.hir_id.len > 0 and std.mem.eql(u8, b.hir_id, name)) {
                return if (b.fn_idx < fn_count) b.fn_idx else null;
            }
        }
        for (bindings) |b| {
            if (std.mem.eql(u8, b.name, name)) {
                return if (b.fn_idx < fn_count) b.fn_idx else null;
            }
        }
    }
    return null;
}

fn isBatchOrMigrateOp(op: []const u8) bool {
    return std.mem.eql(u8, op, "patch_batch_stage") or
        std.mem.eql(u8, op, "patch_batch_native") or
        std.mem.eql(u8, op, "commit_pending_hot_reload") or
        std.mem.eql(u8, op, "discard_pending_hot_reload") or
        std.mem.eql(u8, op, "migrate_begin") or
        std.mem.eql(u8, op, "migrate_stage") or
        std.mem.eql(u8, op, "migrate_commit") or
        std.mem.eql(u8, op, "migrate_rollback");
}

/// Attempt to handle a `--serve` JSON line for S5 batch hot-reload or transactional migration ops.
/// Returns `true` if handled (response written to `out`), `false` to let `tsfg-runtime-cli.zig` dispatch it.
pub fn tryHandleLine(
    allocator: std.mem.Allocator,
    io: std.Io,
    eng: *engine.TsfgEngine,
    inst: *engine.vm.VmInstance,
    bindings: *std.ArrayListUnmanaged(FunctionBinding),
    parse_arg_fn: ParseArgFn,
    line: []const u8,
    out: *std.ArrayListUnmanaged(u8),
) !bool {
    if (comptime @import("../tsfg-platform.zig").IS_WASM) return false;
    const parsed = std.json.parseFromSlice(BatchServeReq, allocator, line, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    const req = parsed.value;
    if (!isBatchOrMigrateOp(req.op)) return false;

    if (std.mem.eql(u8, req.op, "patch_batch_stage")) {
        try handlePatchBatchStage(allocator, io, eng, inst, bindings.items, req, out);
        return true;
    }
    if (std.mem.eql(u8, req.op, "patch_batch_native")) {
        try handlePatchBatchNative(allocator, io, eng, inst, bindings.items, req, out);
        return true;
    }
    if (std.mem.eql(u8, req.op, "commit_pending_hot_reload")) {
        try handleCommitPending(allocator, eng, out);
        return true;
    }
    if (std.mem.eql(u8, req.op, "discard_pending_hot_reload")) {
        const discarded = eng.hot.discardPendingBatch();
        try out.print(
            allocator,
            "{{\"ok\":true,\"op\":\"discard_pending_hot_reload\",\"discarded\":{s},\"staticEpoch\":{d}}}\n",
            .{ if (discarded) "true" else "false", eng.hot.static_state.epoch },
        );
        return true;
    }
    if (std.mem.eql(u8, req.op, "migrate_begin")) {
        try handleMigrateBegin(allocator, eng, req, out);
        return true;
    }
    if (std.mem.eql(u8, req.op, "migrate_stage")) {
        try handleMigrateStage(allocator, io, eng, inst, parse_arg_fn, req, out);
        return true;
    }
    if (std.mem.eql(u8, req.op, "migrate_commit")) {
        try handleMigrateCommit(allocator, io, eng, inst, bindings, req, out);
        return true;
    }
    if (std.mem.eql(u8, req.op, "migrate_rollback")) {
        eng.hot.rollbackModuleReload() catch |err| {
            try out.print(
                allocator,
                "{{\"ok\":false,\"error\":\"{s}\",\"staticEpoch\":{d}}}\n",
                .{ @errorName(err), eng.hot.static_state.epoch },
            );
            return true;
        };
        try out.print(
            allocator,
            "{{\"ok\":true,\"staticEpoch\":{d},\"staticSchemaHash\":\"{s}\"}}\n",
            .{ eng.hot.static_state.epoch, eng.hot.static_state.schema_hash },
        );
        return true;
    }
    return false;
}

fn handlePatchBatchStage(
    allocator: std.mem.Allocator,
    io: std.Io,
    eng: *engine.TsfgEngine,
    inst: *engine.vm.VmInstance,
    bindings: []const FunctionBinding,
    req: BatchServeReq,
    out: *std.ArrayListUnmanaged(u8),
) !void {
    const tx_id = req.txId orelse 0;
    var owned_bc_bufs: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (owned_bc_bufs.items) |b| allocator.free(b);
        owned_bc_bufs.deinit(allocator);
    }
    var owned_spec_slices: std.ArrayListUnmanaged([]hr.BatchFnSpec) = .empty;
    defer {
        for (owned_spec_slices.items) |s| allocator.free(s);
        owned_spec_slices.deinit(allocator);
    }
    var mod_inputs: std.ArrayListUnmanaged(hr.BytecodeModuleBatchInput) = .empty;
    defer mod_inputs.deinit(allocator);

    var tmeta_bytes: ?[]u8 = null;
    defer if (tmeta_bytes) |tb| allocator.free(tb);
    if (req.tmetaPath) |tp| {
        tmeta_bytes = std.Io.Dir.cwd().readFileAlloc(io, tp, allocator, .limited(8 * 1024 * 1024)) catch {
            try out.print(allocator, "{{\"ok\":false,\"op\":\"patch_batch_stage\",\"txId\":{d},\"error\":\"tmeta-read-failed\",\"staged\":false,\"committed\":false,\"appliedCount\":0,\"staticEpoch\":{d}}}\n", .{ tx_id, eng.hot.static_state.epoch });
            return;
        };
    }

    var total_targets: usize = 0;
    const default_schema = req.staticSchemaHash orelse &eng.hot.static_state.schema_hash;

    if (req.modules) |mods| {
        if (mods.len == 0) {
            try out.print(allocator, "{{\"ok\":false,\"op\":\"patch_batch_stage\",\"txId\":{d},\"error\":\"empty-batch\",\"staged\":false,\"committed\":false,\"appliedCount\":0,\"staticEpoch\":{d}}}\n", .{ tx_id, eng.hot.static_state.epoch });
            return;
        }
        for (mods) |m| {
            const p_bytes = std.Io.Dir.cwd().readFileAlloc(io, m.bcPath, allocator, .limited(16 * 1024 * 1024)) catch {
                try out.print(allocator, "{{\"ok\":false,\"op\":\"patch_batch_stage\",\"txId\":{d},\"error\":\"bc-read-failed\",\"staged\":false,\"committed\":false,\"appliedCount\":0,\"staticEpoch\":{d}}}\n", .{ tx_id, eng.hot.static_state.epoch });
                return;
            };
            try owned_bc_bufs.append(allocator, p_bytes);

            const specs = try buildBytecodeSpecsAlloc(allocator, bindings, inst.mod.functions.len, m.targets, default_schema) orelse {
                try out.print(allocator, "{{\"ok\":false,\"op\":\"patch_batch_stage\",\"txId\":{d},\"error\":\"unknown-function\",\"staged\":false,\"committed\":false,\"appliedCount\":0,\"staticEpoch\":{d}}}\n", .{ tx_id, eng.hot.static_state.epoch });
                return;
            };
            try owned_spec_slices.append(allocator, specs);
            total_targets += specs.len;
            try mod_inputs.append(allocator, .{ .bytecode_bytes = p_bytes, .specs = specs });
        }
    } else {
        const bc_path = req.bcPath orelse {
            try out.print(allocator, "{{\"ok\":false,\"op\":\"patch_batch_stage\",\"txId\":{d},\"error\":\"missing-bcPath\",\"staged\":false,\"committed\":false,\"appliedCount\":0,\"staticEpoch\":{d}}}\n", .{ tx_id, eng.hot.static_state.epoch });
            return;
        };
        const targets = req.targets orelse {
            try out.print(allocator, "{{\"ok\":false,\"op\":\"patch_batch_stage\",\"txId\":{d},\"error\":\"missing-targets\",\"staged\":false,\"committed\":false,\"appliedCount\":0,\"staticEpoch\":{d}}}\n", .{ tx_id, eng.hot.static_state.epoch });
            return;
        };
        const p_bytes = std.Io.Dir.cwd().readFileAlloc(io, bc_path, allocator, .limited(16 * 1024 * 1024)) catch {
            try out.print(allocator, "{{\"ok\":false,\"op\":\"patch_batch_stage\",\"txId\":{d},\"error\":\"bc-read-failed\",\"staged\":false,\"committed\":false,\"appliedCount\":0,\"staticEpoch\":{d}}}\n", .{ tx_id, eng.hot.static_state.epoch });
            return;
        };
        try owned_bc_bufs.append(allocator, p_bytes);

        const specs = try buildBytecodeSpecsAlloc(allocator, bindings, inst.mod.functions.len, targets, default_schema) orelse {
            try out.print(allocator, "{{\"ok\":false,\"op\":\"patch_batch_stage\",\"txId\":{d},\"error\":\"unknown-function\",\"staged\":false,\"committed\":false,\"appliedCount\":0,\"staticEpoch\":{d}}}\n", .{ tx_id, eng.hot.static_state.epoch });
            return;
        };
        try owned_spec_slices.append(allocator, specs);
        total_targets = specs.len;
        try mod_inputs.append(allocator, .{ .bytecode_bytes = p_bytes, .specs = specs });
    }

    const batch_id = eng.hot.stageMultiModuleBytecodeBatch(
        mod_inputs.items,
        req.abiHash orelse "",
        req.targetTriple orelse "",
        req.codeVersion orelse 0,
        tmeta_bytes,
        req.migrationHooks orelse &.{},
    ) catch |err| {
        try out.print(
            allocator,
            "{{\"ok\":false,\"op\":\"patch_batch_stage\",\"txId\":{d},\"error\":\"{s}\",\"reason\":\"{s}\",\"staged\":false,\"committed\":false,\"appliedCount\":0,\"staticEpoch\":{d}}}\n",
            .{ tx_id, mapHotErrorName(err), @errorName(err), eng.hot.static_state.epoch },
        );
        return;
    };

    if (req.modules == null) {
        if (req.moduleCount) |mc| {
            if (mc > 1) {
                eng.hot.publish_lock.lock();
                if (eng.hot.pending_batch) |pb| {
                    if (pb.batch_id == batch_id) pb.module_count = mc;
                }
                eng.hot.publish_lock.unlock();
            }
        }
    }

    if (req.autoCommit orelse false) {
        const cstats = hot_abi.commitEnginePendingHotReload(eng) catch |err| {
            try out.print(
                allocator,
                "{{\"ok\":false,\"op\":\"patch_batch_stage\",\"txId\":{d},\"batchId\":{d},\"error\":\"{s}\",\"reason\":\"{s}\",\"staged\":true,\"committed\":false,\"appliedCount\":0,\"staticEpoch\":{d}}}\n",
                .{ tx_id, batch_id, mapHotErrorName(err), @errorName(err), eng.hot.static_state.epoch },
            );
            return;
        };
        try out.print(
            allocator,
            "{{\"ok\":true,\"op\":\"patch_batch_stage\",\"txId\":{d},\"batchId\":{d},\"staged\":true,\"committed\":true,\"appliedCount\":{d},\"verifiedModules\":{d},\"totalBcVerifies\":{d},\"epochBefore\":{d},\"epochAfter\":{d},\"ecsComponentsMigrated\":{d},\"reclaimedDescriptors\":{d},\"unloadedDlls\":{d},\"staticEpoch\":{d}}}\n",
            .{
                tx_id,
                batch_id,
                cstats.functions_committed,
                mod_inputs.items.len,
                eng.hot.total_bc_verifies,
                cstats.epoch_before,
                cstats.epoch_after,
                cstats.ecs_components_migrated,
                cstats.reclaimed_descriptors,
                cstats.unloaded_dlls,
                eng.hot.static_state.epoch,
            },
        );
        return;
    }

    try out.print(
        allocator,
        "{{\"ok\":true,\"op\":\"patch_batch_stage\",\"txId\":{d},\"batchId\":{d},\"staged\":true,\"committed\":false,\"stagedCount\":{d},\"verifiedModules\":{d},\"totalBcVerifies\":{d},\"staticEpoch\":{d}}}\n",
        .{ tx_id, batch_id, total_targets, mod_inputs.items.len, eng.hot.total_bc_verifies, eng.hot.static_state.epoch },
    );
}

fn buildBytecodeSpecsAlloc(
    allocator: std.mem.Allocator,
    bindings: []const FunctionBinding,
    fn_count: usize,
    targets: []const BatchTargetReq,
    default_schema: []const u8,
) !?[]hr.BatchFnSpec {
    const specs = try allocator.alloc(hr.BatchFnSpec, targets.len);
    errdefer allocator.free(specs);
    for (targets, 0..) |t, i| {
        const fid = resolveBatchTargetFnIdx(bindings, t, fn_count) orelse {
            allocator.free(specs);
            return null;
        };
        specs[i] = .{
            .function_id = fid,
            .patch_fn_idx = t.patchFnIdx orelse 0,
            .code_version = t.codeVersion orelse 0,
            .contract = .{
                .signature_hash = t.sigHash orelse "",
                .effect_hash = t.effectHash orelse "",
                .capture_layout_hash = t.captureLayoutHash orelse "",
                .static_schema_hash = t.staticSchemaHash orelse default_schema,
            },
        };
    }
    return specs;
}

fn handlePatchBatchNative(
    allocator: std.mem.Allocator,
    io: std.Io,
    eng: *engine.TsfgEngine,
    inst: *engine.vm.VmInstance,
    bindings: []const FunctionBinding,
    req: BatchServeReq,
    out: *std.ArrayListUnmanaged(u8),
) !void {
    const tx_id = req.txId orelse 0;
    const dll_path = req.dllPath orelse {
        try out.print(allocator, "{{\"ok\":false,\"op\":\"patch_batch_native\",\"txId\":{d},\"error\":\"missing-dllPath\",\"appliedCount\":0,\"staticEpoch\":{d}}}\n", .{ tx_id, eng.hot.static_state.epoch });
        return;
    };
    const targets = req.targets orelse {
        try out.print(allocator, "{{\"ok\":false,\"op\":\"patch_batch_native\",\"txId\":{d},\"error\":\"missing-targets\",\"appliedCount\":0,\"staticEpoch\":{d}}}\n", .{ tx_id, eng.hot.static_state.epoch });
        return;
    };

    var syms_owned: std.ArrayListUnmanaged([:0]u8) = .empty;
    defer {
        for (syms_owned.items) |s| allocator.free(s);
        syms_owned.deinit(allocator);
    }

    const specs = try allocator.alloc(hr.BatchFnSpec, targets.len);
    defer allocator.free(specs);
    const default_schema = req.staticSchemaHash orelse &eng.hot.static_state.schema_hash;

    for (targets, 0..) |t, i| {
        const fid = resolveBatchTargetFnIdx(bindings, t, inst.mod.functions.len) orelse {
            try out.print(allocator, "{{\"ok\":false,\"op\":\"patch_batch_native\",\"txId\":{d},\"error\":\"unknown-function\",\"appliedCount\":0,\"staticEpoch\":{d}}}\n", .{ tx_id, eng.hot.static_state.epoch });
            return;
        };
        const sym_s = t.symbol orelse {
            try out.print(allocator, "{{\"ok\":false,\"op\":\"patch_batch_native\",\"txId\":{d},\"error\":\"missing-symbol\",\"appliedCount\":0,\"staticEpoch\":{d}}}\n", .{ tx_id, eng.hot.static_state.epoch });
            return;
        };
        const sym_z = try allocator.dupeZ(u8, sym_s);
        try syms_owned.append(allocator, sym_z);
        specs[i] = .{
            .function_id = fid,
            .symbol_name = sym_z,
            .code_version = t.codeVersion orelse 0,
            .contract = .{
                .signature_hash = t.sigHash orelse "",
                .effect_hash = t.effectHash orelse "",
                .capture_layout_hash = t.captureLayoutHash orelse "",
                .static_schema_hash = t.staticSchemaHash orelse default_schema,
            },
        };
    }

    var tmeta_bytes: ?[]u8 = null;
    defer if (tmeta_bytes) |tb| allocator.free(tb);
    if (req.tmetaPath) |tp| {
        tmeta_bytes = std.Io.Dir.cwd().readFileAlloc(io, tp, allocator, .limited(8 * 1024 * 1024)) catch {
            try out.print(allocator, "{{\"ok\":false,\"op\":\"patch_batch_native\",\"txId\":{d},\"error\":\"tmeta-read-failed\",\"appliedCount\":0,\"staticEpoch\":{d}}}\n", .{ tx_id, eng.hot.static_state.epoch });
            return;
        };
    }

    const batch_id = eng.hot.stageNativeDllBatch(
        io,
        dll_path,
        req.sha256 orelse "",
        req.cellMap,
        specs,
        req.abiHash orelse "",
        req.targetTriple orelse "",
        req.codeVersion orelse 0,
        req.moduleCount orelse 1,
        tmeta_bytes,
    ) catch |err| {
        try out.print(
            allocator,
            "{{\"ok\":false,\"op\":\"patch_batch_native\",\"txId\":{d},\"error\":\"{s}\",\"reason\":\"{s}\",\"appliedCount\":0,\"staticEpoch\":{d}}}\n",
            .{ tx_id, mapHotErrorName(err), @errorName(err), eng.hot.static_state.epoch },
        );
        return;
    };

    if (req.deferCommit orelse false) {
        try out.print(
            allocator,
            "{{\"ok\":true,\"op\":\"patch_batch_native\",\"txId\":{d},\"batchId\":{d},\"staged\":true,\"committed\":false,\"stagedCount\":{d},\"tier\":\"patch_native\",\"totalNativeOpens\":{d},\"staticEpoch\":{d}}}\n",
            .{ tx_id, batch_id, specs.len, eng.hot.total_native_opens, eng.hot.static_state.epoch },
        );
        return;
    }

    const cstats = hot_abi.commitEnginePendingHotReload(eng) catch |err| {
        try out.print(
            allocator,
            "{{\"ok\":false,\"op\":\"patch_batch_native\",\"txId\":{d},\"batchId\":{d},\"error\":\"{s}\",\"reason\":\"{s}\",\"staged\":true,\"committed\":false,\"appliedCount\":0,\"staticEpoch\":{d}}}\n",
            .{ tx_id, batch_id, mapHotErrorName(err), @errorName(err), eng.hot.static_state.epoch },
        );
        return;
    };

    try out.print(
        allocator,
        "{{\"ok\":true,\"op\":\"patch_batch_native\",\"txId\":{d},\"batchId\":{d},\"staged\":true,\"committed\":true,\"appliedCount\":{d},\"tier\":\"patch_native\",\"totalNativeOpens\":{d},\"epochBefore\":{d},\"epochAfter\":{d},\"ecsComponentsMigrated\":{d},\"reclaimedDescriptors\":{d},\"unloadedDlls\":{d},\"staticEpoch\":{d}}}\n",
        .{
            tx_id,
            batch_id,
            cstats.functions_committed,
            eng.hot.total_native_opens,
            cstats.epoch_before,
            cstats.epoch_after,
            cstats.ecs_components_migrated,
            cstats.reclaimed_descriptors,
            cstats.unloaded_dlls,
            eng.hot.static_state.epoch,
        },
    );
}

fn handleCommitPending(
    allocator: std.mem.Allocator,
    eng: *engine.TsfgEngine,
    out: *std.ArrayListUnmanaged(u8),
) !void {
    const cstats = hot_abi.commitEnginePendingHotReload(eng) catch |err| {
        try out.print(
            allocator,
            "{{\"ok\":false,\"op\":\"commit_pending_hot_reload\",\"error\":\"{s}\",\"reason\":\"{s}\",\"committed\":false,\"staticEpoch\":{d}}}\n",
            .{ mapHotErrorName(err), @errorName(err), eng.hot.static_state.epoch },
        );
        return;
    };
    try out.print(
        allocator,
        "{{\"ok\":true,\"op\":\"commit_pending_hot_reload\",\"committed\":{s},\"batchId\":{d},\"epochBefore\":{d},\"epochAfter\":{d},\"appliedCount\":{d},\"modulesCommitted\":{d},\"ecsComponentsMigrated\":{d},\"reclaimedDescriptors\":{d},\"unloadedDlls\":{d},\"deferredActive\":{d},\"staticEpoch\":{d}}}\n",
        .{
            if (cstats.batch_id != 0) "true" else "false",
            cstats.batch_id,
            cstats.epoch_before,
            cstats.epoch_after,
            cstats.functions_committed,
            cstats.modules_committed,
            cstats.ecs_components_migrated,
            cstats.reclaimed_descriptors,
            cstats.unloaded_dlls,
            cstats.deferred_active,
            eng.hot.static_state.epoch,
        },
    );
}

fn handleMigrateBegin(
    allocator: std.mem.Allocator,
    eng: *engine.TsfgEngine,
    req: BatchServeReq,
    out: *std.ArrayListUnmanaged(u8),
) !void {
    const new_schema = req.staticSchemaHash orelse {
        try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"missing-staticSchemaHash\"}\n");
        return;
    };
    const to_ep = req.toEpoch orelse (eng.hot.static_state.epoch + 1);
    eng.hot.beginModuleReload(new_schema, to_ep) catch |err| {
        try out.print(allocator, "{{\"ok\":false,\"error\":\"{s}\",\"staticEpoch\":{d}}}\n", .{ @errorName(err), eng.hot.static_state.epoch });
        return;
    };
    try out.print(
        allocator,
        "{{\"ok\":true,\"fromEpoch\":{d},\"toEpoch\":{d},\"staticEpoch\":{d},\"staticSchemaHash\":\"{s}\"}}\n",
        .{ eng.hot.static_state.epoch, to_ep, eng.hot.static_state.epoch, new_schema },
    );
}

fn handleMigrateStage(
    allocator: std.mem.Allocator,
    io: std.Io,
    eng: *engine.TsfgEngine,
    inst: *engine.vm.VmInstance,
    parse_arg_fn: ParseArgFn,
    req: BatchServeReq,
    out: *std.ArrayListUnmanaged(u8),
) !void {
    const bc_path = req.bcPath orelse {
        try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"missing-bcPath\"}\n");
        return;
    };
    const p_bytes = std.Io.Dir.cwd().readFileAlloc(io, bc_path, allocator, .limited(8 * 1024 * 1024)) catch {
        _ = eng.hot.rollbackModuleReload() catch {};
        try out.print(allocator, "{{\"ok\":false,\"error\":\"bc-read-failed\",\"staticEpoch\":{d}}}\n", .{eng.hot.static_state.epoch});
        return;
    };
    defer allocator.free(p_bytes);

    var tmeta_bytes: ?[]u8 = null;
    defer if (tmeta_bytes) |tb| allocator.free(tb);
    if (req.tmetaPath) |tp| {
        tmeta_bytes = std.Io.Dir.cwd().readFileAlloc(io, tp, allocator, .limited(8 * 1024 * 1024)) catch {
            _ = eng.hot.rollbackModuleReload() catch {};
            try out.print(allocator, "{{\"ok\":false,\"error\":\"tmeta-read-failed\",\"staticEpoch\":{d}}}\n", .{eng.hot.static_state.epoch});
            return;
        };
    }

    var preserve_list: std.ArrayListUnmanaged(hr.SlotCopyMapping) = .empty;
    defer preserve_list.deinit(allocator);
    if (req.preserveSlots) |ps| {
        for (ps) |m| try preserve_list.append(allocator, .{ .from_slot = m.fromSlot, .to_slot = m.toSlot });
    }

    var default_list: std.ArrayListUnmanaged(hr.SlotDefaultTyped) = .empty;
    defer default_list.deinit(allocator);
    if (req.defaultValues) |dvs| {
        for (dvs) |dv| {
            const tv = parse_arg_fn(inst, allocator, dv.value) catch {
                _ = eng.hot.rollbackModuleReload() catch {};
                try out.print(allocator, "{{\"ok\":false,\"error\":\"invalid-migration-value\",\"staticEpoch\":{d}}}\n", .{eng.hot.static_state.epoch});
                return;
            };
            try default_list.append(allocator, .{ .slot = dv.slot, .value = tv });
        }
    }

    const init_fns: []const u32 = req.initFnIndices orelse &.{};
    const staged_globals = eng.hot.stageVmModuleMigration(
        p_bytes,
        preserve_list.items,
        default_list.items,
        init_fns,
        req.failTransform orelse false,
    ) catch |err| {
        try out.print(allocator, "{{\"ok\":false,\"error\":\"{s}\",\"staticEpoch\":{d}}}\n", .{ @errorName(err), eng.hot.static_state.epoch });
        return;
    };

    if (tmeta_bytes) |tb| {
        const owned_tm = eng.hot.allocator.dupe(u8, tb) catch {
            _ = eng.hot.rollbackModuleReload() catch {};
            try out.print(allocator, "{{\"ok\":false,\"error\":\"OutOfMemory\",\"staticEpoch\":{d}}}\n", .{eng.hot.static_state.epoch});
            return;
        };
        eng.hot.publish_lock.lock();
        if (eng.hot.active_tx) |*tx| {
            if (tx.staged_tmeta_json) |old_tm| eng.hot.allocator.free(old_tm);
            tx.staged_tmeta_json = owned_tm;
        } else {
            eng.hot.allocator.free(owned_tm);
        }
        eng.hot.publish_lock.unlock();
    }

    const next_ep = if (eng.hot.active_tx) |tx| tx.to_epoch else eng.hot.static_state.epoch;
    try out.print(
        allocator,
        "{{\"ok\":true,\"stagedGlobals\":{d},\"toEpoch\":{d},\"staticEpoch\":{d},\"validated\":true}}\n",
        .{ staged_globals, next_ep, eng.hot.static_state.epoch },
    );
}

fn handleMigrateCommit(
    allocator: std.mem.Allocator,
    io: std.Io,
    eng: *engine.TsfgEngine,
    inst: *engine.vm.VmInstance,
    bindings: *std.ArrayListUnmanaged(FunctionBinding),
    req: BatchServeReq,
    out: *std.ArrayListUnmanaged(u8),
) !void {
    if (!hot_abi.isEngineQuiescent(eng)) {
        try out.print(allocator, "{{\"ok\":false,\"error\":\"ExecutionBusy\",\"staticEpoch\":{d}}}\n", .{eng.hot.static_state.epoch});
        return;
    }
    if (req.tmetaPath) |tp| {
        const tm = std.Io.Dir.cwd().readFileAlloc(io, tp, eng.hot.allocator, .limited(8 * 1024 * 1024)) catch {
            try out.print(allocator, "{{\"ok\":false,\"error\":\"tmeta-read-failed\",\"staticEpoch\":{d}}}\n", .{eng.hot.static_state.epoch});
            return;
        };
        eng.hot.publish_lock.lock();
        if (eng.hot.active_tx) |*tx| {
            if (tx.staged_tmeta_json) |old_tm| eng.hot.allocator.free(old_tm);
            tx.staged_tmeta_json = tm;
        } else {
            eng.hot.allocator.free(tm);
        }
        eng.hot.publish_lock.unlock();
    }
    if (eng.hot.ecs_migration_hook == null) {
        eng.hot.setEcsMigrationHook(.{
            .ctx = eng,
            .migrate_fn = &hot_abi.defaultEngineEcsMigrateHook,
        });
    }

    const rec = eng.hot.commitVmModuleMigration() catch |err| {
        try out.print(allocator, "{{\"ok\":false,\"error\":\"{s}\",\"staticEpoch\":{d}}}\n", .{ @errorName(err), eng.hot.static_state.epoch });
        return;
    };
    for (bindings.items) |*b| b.deinit(allocator);
    bindings.clearRetainingCapacity();
    if (req.functions) |fns| {
        for (fns) |entry| {
            if (entry.fnIdx >= inst.mod.functions.len) continue;
            const kind = if (entry.kind) |ks| hr.FunctionKind.parse(ks) else .function;
            const is_exp = entry.exported orelse false;
            eng.hot.registerVmBaseFunction(entry.fnIdx, kind, is_exp, entry.name, .{
                .signature_hash = entry.sigHash orelse &hr.ZERO_DIGEST,
                .effect_hash = entry.effectHash orelse &hr.ZERO_DIGEST,
                .capture_layout_hash = entry.captureLayoutHash orelse &hr.ZERO_DIGEST,
                .static_schema_hash = entry.staticSchemaHash orelse &eng.hot.static_state.schema_hash,
            }) catch {};
            try upsertBinding(allocator, bindings, entry.fnIdx, entry.name, entry.hirId orelse "", kind, is_exp);
        }
    }
    try fillRemainingCells(allocator, eng, bindings, inst.mod.functions.len);

    try out.print(
        allocator,
        "{{\"ok\":true,\"staticEpoch\":{d},\"staticSchemaHash\":\"{s}\",\"globalCount\":{d},\"functions\":{d},\"ecsComponentsMigrated\":{d},\"reclaimedDescriptors\":{d},\"unloadedDlls\":{d}}}\n",
        .{
            eng.hot.static_state.epoch,
            eng.hot.static_state.schema_hash,
            inst.globals.len,
            inst.mod.functions.len,
            rec.ecs_components_migrated,
            rec.reclaimed_descriptors,
            rec.unloaded_dlls,
        },
    );
}
