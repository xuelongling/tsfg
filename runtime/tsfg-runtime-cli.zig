// SPDX-License-Identifier: MIT
//! Unified Standalone Cross-Platform `tsfg-runtime` CLI (Windows x64 MSVC & Linux x86_64 GNU).
//! Single zero-compiler-dependency runtime host supporting:
//!   - `--version` / `--info` (reports ABI version, CPU target, subsystems)
//!   - `--verify <bc-file>` (strict R05 bytecode verification)
//!   - `--run <bc-file> <fn_idx> [--init-fns i0,i1] [--args ...] [--frames N] [--profile-trace]`
//!   - `--serve <bc-file> [--init-fns i0,i1] [--exports name=idx=sig,...] [--functions-manifest path.json]`
//!     Persistent JSON-RPC live runtime routing ALL hot-reload, rollback, reclamation,
//!     interactive debug hooks, and transactional schema migration commands directly through
//!     `eng.hot` (`HotReloadRuntime`) so exported functions, non-exported helpers, class methods,
//!     and closures ALL live in `eng.hot.cells` (no separate shadow `hot_slots` table!).
const std = @import("std");
const engine = @import("tsfg-runtime.zig");
const platform = @import("tsfg-platform.zig");
const ecs_rpc_mod = @import("ecs/serve-rpc.zig");

const hr = engine.hot_reload;
const r04_id = engine.r04_identity;

fn writeStdout(io: std.Io, bytes: []const u8) !void {
    const stdout_file = std.Io.File.stdout();
    var write_buf: [4096]u8 = undefined;
    var writer = stdout_file.writer(io, &write_buf);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

fn appendJsonEscaped(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => {
                if (c < 0x20) {
                    try out.print(allocator, "\\u{x:0>4}", .{c});
                } else {
                    try out.append(allocator, c);
                }
            },
        }
    }
    try out.append(allocator, '"');
}

fn parseArgToken(inst: *engine.vm.VmInstance, allocator: std.mem.Allocator, tok: []const u8) !engine.vm.TypedVal {
    if (std.mem.eql(u8, tok, "undefined")) return engine.vm.TypedVal.undef();
    if (std.mem.eql(u8, tok, "null")) return engine.vm.TypedVal.nullVal();
    if (std.mem.eql(u8, tok, "true")) return engine.vm.TypedVal.fromBool(true);
    if (std.mem.eql(u8, tok, "false")) return engine.vm.TypedVal.fromBool(false);
    if (std.mem.startsWith(u8, tok, "bool:")) {
        const v = tok[5..];
        if (std.mem.eql(u8, v, "true")) return engine.vm.TypedVal.fromBool(true);
        if (std.mem.eql(u8, v, "false")) return engine.vm.TypedVal.fromBool(false);
        return error.InvalidCharacter;
    }
    if (std.mem.startsWith(u8, tok, "f64:")) {
        const d = try std.fmt.parseFloat(f64, tok[4..]);
        return engine.vm.TypedVal.fromF64Bits(@bitCast(d));
    }
    if (std.mem.startsWith(u8, tok, "f32:")) {
        const f = try std.fmt.parseFloat(f32, tok[4..]);
        return engine.vm.TypedVal.fromF32Bits(@bitCast(f));
    }
    if (std.mem.startsWith(u8, tok, "f16:")) {
        const f = try std.fmt.parseFloat(f32, tok[4..]);
        const h: f16 = @floatCast(f);
        const f32v: f32 = @floatCast(h);
        return engine.vm.TypedVal.fromF32Bits(@bitCast(f32v));
    }
    if (std.mem.startsWith(u8, tok, "i8:")) {
        const v = try std.fmt.parseInt(i8, tok[3..], 10);
        return engine.vm.TypedVal.fromI32(v);
    }
    if (std.mem.startsWith(u8, tok, "i16:")) {
        const v = try std.fmt.parseInt(i16, tok[4..], 10);
        return engine.vm.TypedVal.fromI32(v);
    }
    if (std.mem.startsWith(u8, tok, "i32:")) {
        const v = try std.fmt.parseInt(i32, tok[4..], 10);
        return engine.vm.TypedVal.fromI32(v);
    }
    if (std.mem.startsWith(u8, tok, "i64:")) {
        const v = try std.fmt.parseInt(i64, tok[4..], 10);
        return engine.vm.TypedVal.fromI64(v);
    }
    if (std.mem.startsWith(u8, tok, "isize:")) {
        const v = try std.fmt.parseInt(i64, tok[6..], 10);
        return engine.vm.TypedVal.fromI64(v);
    }
    if (std.mem.startsWith(u8, tok, "u8:")) {
        const v = try std.fmt.parseInt(u8, tok[3..], 10);
        return engine.vm.TypedVal.fromU32(v);
    }
    if (std.mem.startsWith(u8, tok, "u16:")) {
        const v = try std.fmt.parseInt(u16, tok[4..], 10);
        return engine.vm.TypedVal.fromU32(v);
    }
    if (std.mem.startsWith(u8, tok, "u32:")) {
        const v = try std.fmt.parseInt(u32, tok[4..], 10);
        return engine.vm.TypedVal.fromU32(v);
    }
    if (std.mem.startsWith(u8, tok, "u64:")) {
        const v = try std.fmt.parseInt(u64, tok[4..], 10);
        return engine.vm.TypedVal.fromU64(v);
    }
    if (std.mem.startsWith(u8, tok, "usize:")) {
        const v = try std.fmt.parseInt(u64, tok[6..], 10);
        return engine.vm.TypedVal.fromU64(v);
    }
    if (std.mem.startsWith(u8, tok, "string:")) {
        const utf16 = try std.unicode.utf8ToUtf16LeAlloc(allocator, tok[7..]);
        defer allocator.free(utf16);
        return try inst.allocString(utf16);
    }
    const n = try std.fmt.parseInt(i32, tok, 10);
    return engine.vm.TypedVal.fromI32(n);
}

const FunctionBinding = struct {
    fn_idx: u32,
    name: []u8,
    hir_id: []u8,
    kind: hr.FunctionKind,
    exported: bool,

    fn deinit(self: *FunctionBinding, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.hir_id);
    }
};

const FnManifestEntry = struct {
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

const PreserveSlotReq = struct {
    fromSlot: u32,
    toSlot: u32,
};

const DefaultValueReq = struct {
    slot: u32,
    value: []const u8,
};

const ServeReq = struct {
    op: []const u8,
    @"fn": ?[]const u8 = null,
    hirId: ?[]const u8 = null,
    fnIdx: ?u32 = null,
    functionId: ?u32 = null,
    args: ?[]const []const u8 = null,
    bcPath: ?[]const u8 = null,
    patchFnIdx: ?u32 = null,
    dllPath: ?[]const u8 = null,
    tpatchPath: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    symbol: ?[]const u8 = null,
    cellMap: ?[]const u32 = null,
    sigHash: ?[]const u8 = null,
    effectHash: ?[]const u8 = null,
    captureLayoutHash: ?[]const u8 = null,
    staticSchemaHash: ?[]const u8 = null,
    abiHash: ?[]const u8 = null,
    targetTriple: ?[]const u8 = null,
    codeVersion: ?u64 = null,
    // Transactional ModuleReloadTx fields
    toEpoch: ?u64 = null,
    preserveSlots: ?[]const PreserveSlotReq = null,
    defaultValues: ?[]const DefaultValueReq = null,
    initFnIndices: ?[]const u32 = null,
    failTransform: ?bool = null,
    functions: ?[]const FnManifestEntry = null,
    // Interactive debug hook fields
    fuel: ?u64 = null,
    breakpointPc: ?u32 = null,
    breakpointOffset: ?u32 = null,
    debugStep: ?bool = null,
};

fn mapHotErrorName(err: hr.HotReloadError) []const u8 {
    return switch (err) {
        error.DataMigrationForbidden => "StaticSchemaMismatch",
        error.EffectContractMismatch, error.CaptureLayoutMismatch => "ContractMismatch",
        error.AbiHandshakeMismatch => "AbiHashMismatch",
        error.DllDigestMismatch => "DigestMismatch",
        else => @errorName(err),
    };
}

fn readNextLine(reader: anytype, allocator: std.mem.Allocator, line_buf: *std.ArrayListUnmanaged(u8)) !bool {
    while (true) {
        line_buf.clearRetainingCapacity();
        var saw_any = false;
        while (true) {
            var byte_slice: [1]u8 = undefined;
            const got = reader.interface.readSliceShort(&byte_slice) catch 0;
            if (got == 0) break;
            saw_any = true;
            if (byte_slice[0] == '\n') break;
            if (byte_slice[0] != '\r') {
                try line_buf.append(allocator, byte_slice[0]);
            }
        }
        if (line_buf.items.len > 0) return true;
        if (!saw_any) return false;
    }
}

fn resolveTargetFnIdx(bindings: []const FunctionBinding, req: ServeReq, fn_count: usize) ?u32 {
    if (req.functionId) |fid| {
        if (fid >= fn_count) return null;
        return fid;
    }
    if (req.fnIdx) |idx| {
        if (idx >= fn_count) return null;
        return idx;
    }
    if (req.hirId) |hid| {
        for (bindings) |b| {
            if (b.hir_id.len > 0 and std.mem.eql(u8, b.hir_id, hid)) {
                if (b.fn_idx >= fn_count) return null;
                return b.fn_idx;
            }
        }
    }
    if (req.@"fn") |name| {
        // First try exact hir_id match, then exact name match
        for (bindings) |b| {
            if (b.hir_id.len > 0 and std.mem.eql(u8, b.hir_id, name)) {
                if (b.fn_idx >= fn_count) return null;
                return b.fn_idx;
            }
        }
        for (bindings) |b| {
            if (std.mem.eql(u8, b.name, name)) {
                if (b.fn_idx >= fn_count) return null;
                return b.fn_idx;
            }
        }
    }
    return null;
}

fn upsertBinding(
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

fn fillRemainingCells(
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

fn runServeMode(allocator: std.mem.Allocator, io: std.Io, args: []const [:0]const u8) !void {
    const bc_bytes = try std.Io.Dir.cwd().readFileAlloc(io, args[2], allocator, .limited(8 * 1024 * 1024));
    defer allocator.free(bc_bytes);

    var init_indices: std.ArrayListUnmanaged(usize) = .empty;
    defer init_indices.deinit(allocator);
    var bindings: std.ArrayListUnmanaged(FunctionBinding) = .empty;
    defer {
        for (bindings.items) |*b| b.deinit(allocator);
        bindings.deinit(allocator);
    }

    // Pre-scan optional `--static-schema`
    var initial_schema: []const u8 = &hr.ZERO_DIGEST;
    {
        var scan_i: usize = 3;
        while (scan_i < args.len) : (scan_i += 1) {
            if (std.mem.eql(u8, args[scan_i], "--static-schema") and scan_i + 1 < args.len) {
                initial_schema = args[scan_i + 1];
                break;
            }
        }
    }

    const eng = try engine.TsfgEngine.create(allocator, 16 * 1024 * 1024, 65536, 4, initial_schema);
    defer eng.destroy();

    const inst = try eng.loadBytecodeInstance(bc_bytes, null);
    try eng.hot.attachVmInstance(inst, null);
    eng.hot.setRollbackHistoryDepth(8);

    var ecs_rpc = ecs_rpc_mod.ServeEcsState.init(allocator);
    defer ecs_rpc.deinit();

    var ai: usize = 3;
    while (ai < args.len) : (ai += 1) {
        if (std.mem.eql(u8, args[ai], "--static-schema") and ai + 1 < args.len) {
            ai += 1;
        } else if (std.mem.eql(u8, args[ai], "--tmeta") and ai + 1 < args.len) {
            ai += 1;
            _ = try ecs_rpc_mod.loadTmetaFileIntoWorld(allocator, io, eng, args[ai]);
        } else if (std.mem.eql(u8, args[ai], "--init-fns") and ai + 1 < args.len) {
            ai += 1;
            var it = std.mem.splitScalar(u8, args[ai], ',');
            while (it.next()) |tok| {
                if (tok.len == 0) continue;
                try init_indices.append(allocator, try std.fmt.parseInt(usize, tok, 10));
            }
        } else if (std.mem.eql(u8, args[ai], "--functions-manifest") and ai + 1 < args.len) {
            ai += 1;
            const mf_bytes = try std.Io.Dir.cwd().readFileAlloc(io, args[ai], allocator, .limited(4 * 1024 * 1024));
            defer allocator.free(mf_bytes);
            const mf_parsed = try std.json.parseFromSlice([]const FnManifestEntry, allocator, mf_bytes, .{ .ignore_unknown_fields = true });
            defer mf_parsed.deinit();
            for (mf_parsed.value) |entry| {
                if (entry.fnIdx >= inst.mod.functions.len) return error.InvalidFunctionIndex;
                const kind = if (entry.kind) |ks| hr.FunctionKind.parse(ks) else .function;
                const is_exp = entry.exported orelse false;
                try eng.hot.registerVmBaseFunction(entry.fnIdx, kind, is_exp, entry.name, .{
                    .signature_hash = entry.sigHash orelse &hr.ZERO_DIGEST,
                    .effect_hash = entry.effectHash orelse &hr.ZERO_DIGEST,
                    .capture_layout_hash = entry.captureLayoutHash orelse &hr.ZERO_DIGEST,
                    .static_schema_hash = entry.staticSchemaHash orelse &eng.hot.static_state.schema_hash,
                });
                try upsertBinding(allocator, &bindings, entry.fnIdx, entry.name, entry.hirId orelse "", kind, is_exp);
            }
        } else if (std.mem.eql(u8, args[ai], "--exports") and ai + 1 < args.len) {
            ai += 1;
            var it = std.mem.splitScalar(u8, args[ai], ',');
            while (it.next()) |entry| {
                if (entry.len == 0) continue;
                // Format: name=idx or name=idx=sigHash[=effectHash=captureHash=staticSchemaHash]
                var parts = std.mem.splitScalar(u8, entry, '=');
                const name = parts.next() orelse return error.InvalidExportBinding;
                const idx_s = parts.next() orelse return error.InvalidExportBinding;
                if (name.len == 0 or idx_s.len == 0) return error.InvalidExportBinding;
                const sig_opt = parts.next() orelse "";
                const eff_opt = parts.next() orelse "";
                const cap_opt = parts.next() orelse "";
                const schema_opt = parts.next() orelse "";
                if (parts.next() != null) return error.InvalidExportBinding;
                const fn_idx = try std.fmt.parseInt(u32, idx_s, 10);
                if (fn_idx >= inst.mod.functions.len) return error.InvalidFunctionIndex;
                try eng.hot.registerVmBaseFunction(fn_idx, .function, true, name, .{
                    .signature_hash = if (sig_opt.len == 71) sig_opt else &hr.ZERO_DIGEST,
                    .effect_hash = if (eff_opt.len == 71) eff_opt else &hr.ZERO_DIGEST,
                    .capture_layout_hash = if (cap_opt.len == 71) cap_opt else &hr.ZERO_DIGEST,
                    .static_schema_hash = if (schema_opt.len == 71) schema_opt else &eng.hot.static_state.schema_hash,
                });
                try upsertBinding(allocator, &bindings, fn_idx, name, "", .function, true);
            }
        }
    }

    // Ensure EVERY function unit in the module (exported, internal helper, method, closure) lives in eng.hot.cells!
    try fillRemainingCells(allocator, eng, &bindings, inst.mod.functions.len);

    for (init_indices.items) |ii| {
        if (ii < inst.mod.functions.len) {
            _ = eng.hot.invokeVmFunction(@intCast(ii), &.{}, .{}, null) catch {};
        }
    }

    var export_count: usize = 0;
    for (bindings.items) |b| if (b.exported) {
        export_count += 1;
    };

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\"status\":\"ready\",\"target\":\"{s}\",\"functions\":{d},\"exports\":{d},\"cells\":{d},\"staticEpoch\":{d},\"staticSchemaHash\":\"{s}\"}}\n",
        .{
            platform.TARGET_NAME,
            inst.mod.functions.len,
            export_count,
            eng.hot.cells.count(),
            eng.hot.static_state.epoch,
            eng.hot.static_state.schema_hash,
        },
    );
    try writeStdout(io, out.items);

    const stdin_file = std.Io.File.stdin();
    var line_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer line_buf.deinit(allocator);
    var read_chunk: [1024]u8 = undefined;
    var reader = stdin_file.reader(io, &read_chunk);

    while (try readNextLine(&reader, allocator, &line_buf)) {
        out.clearRetainingCapacity();
        if (try ecs_rpc_mod.tryHandleLine(allocator, io, eng, &ecs_rpc, line_buf.items, &out)) {
            try writeStdout(io, out.items);
            continue;
        }
        const parsed = std.json.parseFromSlice(ServeReq, allocator, line_buf.items, .{ .ignore_unknown_fields = true }) catch |err| {
            try out.print(allocator, "{{\"ok\":false,\"error\":\"json-parse:{s}\"}}\n", .{@errorName(err)});
            try writeStdout(io, out.items);
            continue;
        };
        defer parsed.deinit();
        const req = parsed.value;

        if (std.mem.eql(u8, req.op, "shutdown") or std.mem.eql(u8, req.op, "stop")) {
            eng.hot.stop();
            try out.print(
                allocator,
                "{{\"ok\":true,\"status\":\"shutdown\",\"reclaimedDescriptors\":{d},\"unloadedDlls\":{d},\"staticEpoch\":{d}}}\n",
                .{ eng.hot.total_reclaimed, eng.hot.total_dlls_unloaded, eng.hot.static_state.epoch },
            );
            try writeStdout(io, out.items);
            break;
        }

        if (std.mem.eql(u8, req.op, "status")) {
            try out.print(
                allocator,
                "{{\"ok\":true,\"patches\":{d},\"rejections\":{d},\"rollbacks\":{d},\"reclaimed\":{d},\"reclaimedDescriptors\":{d},\"unloadedDlls\":{d},\"retiredCount\":{d},\"staticEpoch\":{d},\"staticSchemaHash\":\"{s}\",\"txActive\":{s},\"gcMinor\":{d},\"gcRelocated\":{d},\"slots\":[",
                .{
                    eng.hot.total_patches,
                    eng.hot.total_rejections,
                    eng.hot.total_rollbacks,
                    eng.hot.total_reclaimed,
                    eng.hot.total_reclaimed,
                    eng.hot.total_dlls_unloaded,
                    eng.hot.retired.items.len,
                    eng.hot.static_state.epoch,
                    eng.hot.static_state.schema_hash,
                    if (eng.hot.active_tx != null) "true" else "false",
                    eng.rt.gc.stats.minor_collections,
                    eng.rt.gc.stats.objects_relocated,
                },
            );
            var emitted: usize = 0;
            for (bindings.items) |b| {
                const cell = eng.hot.cells.get(b.fn_idx) orelse continue;
                const desc = cell.current.load(.acquire);
                if (emitted > 0) try out.append(allocator, ',');
                emitted += 1;
                try out.appendSlice(allocator, "{\"fn\":");
                try appendJsonEscaped(&out, allocator, b.name);
                if (b.hir_id.len > 0) {
                    try out.appendSlice(allocator, ",\"hirId\":");
                    try appendJsonEscaped(&out, allocator, b.hir_id);
                }
                try out.print(
                    allocator,
                    ",\"functionId\":{d},\"idx\":{d},\"kind\":\"{s}\",\"exported\":{s},\"codeVersion\":{d},\"tier\":\"{s}\",\"historyDepth\":{d},\"activeFrames\":{d}}}",
                    .{
                        b.fn_idx,
                        b.fn_idx,
                        @tagName(cell.kind),
                        if (cell.is_exported) "true" else "false",
                        desc.code_version,
                        desc.serveTierName(),
                        cell.history.items.len,
                        desc.active_frames.load(.acquire),
                    },
                );
            }
            try out.appendSlice(allocator, "]}\n");
            try writeStdout(io, out.items);
            continue;
        }

        if (std.mem.eql(u8, req.op, "reclaim")) {
            const rec = eng.hot.reclaimRetired();
            try out.print(
                allocator,
                "{{\"ok\":true,\"reclaimedDescriptors\":{d},\"unloadedDlls\":{d},\"deferredActive\":{d},\"remainingRetired\":{d},\"totalReclaimed\":{d},\"totalDllsUnloaded\":{d},\"staticEpoch\":{d}}}\n",
                .{
                    rec.reclaimed_descriptors,
                    rec.unloaded_dlls,
                    rec.deferred_active,
                    eng.hot.retired.items.len,
                    eng.hot.total_reclaimed,
                    eng.hot.total_dlls_unloaded,
                    eng.hot.static_state.epoch,
                },
            );
            try writeStdout(io, out.items);
            continue;
        }

        if (std.mem.eql(u8, req.op, "migrate_begin")) {
            const new_schema = req.staticSchemaHash orelse {
                try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"missing-staticSchemaHash\"}\n");
                try writeStdout(io, out.items);
                continue;
            };
            const to_ep = req.toEpoch orelse (eng.hot.static_state.epoch + 1);
            eng.hot.beginModuleReload(new_schema, to_ep) catch |err| {
                try out.print(
                    allocator,
                    "{{\"ok\":false,\"error\":\"{s}\",\"staticEpoch\":{d}}}\n",
                    .{ @errorName(err), eng.hot.static_state.epoch },
                );
                try writeStdout(io, out.items);
                continue;
            };
            try out.print(
                allocator,
                "{{\"ok\":true,\"fromEpoch\":{d},\"toEpoch\":{d},\"staticEpoch\":{d},\"staticSchemaHash\":\"{s}\"}}\n",
                .{ eng.hot.static_state.epoch, to_ep, eng.hot.static_state.epoch, new_schema },
            );
            try writeStdout(io, out.items);
            continue;
        }

        if (std.mem.eql(u8, req.op, "migrate_stage")) {
            const bc_path = req.bcPath orelse {
                try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"missing-bcPath\"}\n");
                try writeStdout(io, out.items);
                continue;
            };
            const p_bytes = std.Io.Dir.cwd().readFileAlloc(io, bc_path, allocator, .limited(8 * 1024 * 1024)) catch {
                _ = eng.hot.rollbackModuleReload() catch {};
                try out.print(
                    allocator,
                    "{{\"ok\":false,\"error\":\"bc-read-failed\",\"staticEpoch\":{d}}}\n",
                    .{eng.hot.static_state.epoch},
                );
                try writeStdout(io, out.items);
                continue;
            };
            defer allocator.free(p_bytes);

            var preserve_list: std.ArrayListUnmanaged(hr.SlotCopyMapping) = .empty;
            defer preserve_list.deinit(allocator);
            if (req.preserveSlots) |ps| {
                for (ps) |m| {
                    try preserve_list.append(allocator, .{ .from_slot = m.fromSlot, .to_slot = m.toSlot });
                }
            }

            var default_list: std.ArrayListUnmanaged(hr.SlotDefaultTyped) = .empty;
            defer default_list.deinit(allocator);
            var parse_err = false;
            if (req.defaultValues) |dvs| {
                for (dvs) |dv| {
                    const tv = parseArgToken(inst, allocator, dv.value) catch {
                        parse_err = true;
                        break;
                    };
                    try default_list.append(allocator, .{ .slot = dv.slot, .value = tv });
                }
            }
            if (parse_err) {
                _ = eng.hot.rollbackModuleReload() catch {};
                try out.print(
                    allocator,
                    "{{\"ok\":false,\"error\":\"invalid-migration-value\",\"staticEpoch\":{d}}}\n",
                    .{eng.hot.static_state.epoch},
                );
                try writeStdout(io, out.items);
                continue;
            }

            const init_fns: []const u32 = req.initFnIndices orelse &.{};
            const staged_globals = eng.hot.stageVmModuleMigration(
                p_bytes,
                preserve_list.items,
                default_list.items,
                init_fns,
                req.failTransform orelse false,
            ) catch |err| {
                try out.print(
                    allocator,
                    "{{\"ok\":false,\"error\":\"{s}\",\"staticEpoch\":{d}}}\n",
                    .{ @errorName(err), eng.hot.static_state.epoch },
                );
                try writeStdout(io, out.items);
                continue;
            };
            const next_ep = if (eng.hot.active_tx) |tx| tx.to_epoch else eng.hot.static_state.epoch;
            try out.print(
                allocator,
                "{{\"ok\":true,\"stagedGlobals\":{d},\"toEpoch\":{d},\"staticEpoch\":{d},\"validated\":true}}\n",
                .{ staged_globals, next_ep, eng.hot.static_state.epoch },
            );
            try writeStdout(io, out.items);
            continue;
        }

        if (std.mem.eql(u8, req.op, "migrate_commit")) {
            const rec = eng.hot.commitVmModuleMigration() catch |err| {
                try out.print(
                    allocator,
                    "{{\"ok\":false,\"error\":\"{s}\",\"staticEpoch\":{d}}}\n",
                    .{ @errorName(err), eng.hot.static_state.epoch },
                );
                try writeStdout(io, out.items);
                continue;
            };
            // Refresh function bindings & contracts for the newly committed module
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
                    try upsertBinding(allocator, &bindings, entry.fnIdx, entry.name, entry.hirId orelse "", kind, is_exp);
                }
            }
            try fillRemainingCells(allocator, eng, &bindings, inst.mod.functions.len);

            try out.print(
                allocator,
                "{{\"ok\":true,\"staticEpoch\":{d},\"staticSchemaHash\":\"{s}\",\"globalCount\":{d},\"functions\":{d},\"reclaimedDescriptors\":{d},\"unloadedDlls\":{d}}}\n",
                .{
                    eng.hot.static_state.epoch,
                    eng.hot.static_state.schema_hash,
                    inst.globals.len,
                    inst.mod.functions.len,
                    rec.reclaimed_descriptors,
                    rec.unloaded_dlls,
                },
            );
            try writeStdout(io, out.items);
            continue;
        }

        if (std.mem.eql(u8, req.op, "migrate_rollback")) {
            eng.hot.rollbackModuleReload() catch |err| {
                try out.print(
                    allocator,
                    "{{\"ok\":false,\"error\":\"{s}\",\"staticEpoch\":{d}}}\n",
                    .{ @errorName(err), eng.hot.static_state.epoch },
                );
                try writeStdout(io, out.items);
                continue;
            };
            try out.print(
                allocator,
                "{{\"ok\":true,\"staticEpoch\":{d},\"staticSchemaHash\":\"{s}\"}}\n",
                .{ eng.hot.static_state.epoch, eng.hot.static_state.schema_hash },
            );
            try writeStdout(io, out.items);
            continue;
        }

        const is_patch_bc = std.mem.eql(u8, req.op, "patch_bc") or std.mem.eql(u8, req.op, "patch_bytecode");
        const is_known_fn_op = std.mem.eql(u8, req.op, "call") or
            is_patch_bc or
            std.mem.eql(u8, req.op, "patch_native") or
            std.mem.eql(u8, req.op, "rollback");
        if (!is_known_fn_op) {
            try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"unknown-op\"}\n");
            try writeStdout(io, out.items);
            continue;
        }

        const target_idx = resolveTargetFnIdx(bindings.items, req, inst.mod.functions.len) orelse {
            try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"unknown-function\"}\n");
            try writeStdout(io, out.items);
            continue;
        };

        if (std.mem.eql(u8, req.op, "call")) {
            var call_args: std.ArrayListUnmanaged(engine.vm.TypedVal) = .empty;
            defer call_args.deinit(allocator);
            var arg_err = false;
            if (req.args) |raw_args| {
                for (raw_args) |tok| {
                    const tv = parseArgToken(inst, allocator, tok) catch {
                        try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"invalid-arg\"}\n");
                        try writeStdout(io, out.items);
                        arg_err = true;
                        break;
                    };
                    try call_args.append(allocator, tv);
                }
            }
            if (arg_err) continue;

            var dbg_hook = engine.vm.DebugHook{};
            defer dbg_hook.deinit(allocator);
            var bps_buf: [1]engine.vm.DebugBreakpoint = undefined;
            var use_dbg = false;
            if (req.debugStep orelse false) {
                dbg_hook.step_all = true;
                use_dbg = true;
            } else if (req.breakpointPc != null or req.breakpointOffset != null) {
                bps_buf[0] = .{
                    .fn_idx = target_idx,
                    .pc = req.breakpointPc,
                    .source_offset = req.breakpointOffset,
                };
                dbg_hook.breakpoints = &bps_buf;
                use_dbg = true;
            }

            var limits = engine.vm.RequestLimits{};
            if (req.fuel) |f| limits.semantic_fuel = f;
            if (use_dbg) {
                limits.use_superinstructions = false;
                limits.debug_hook = &dbg_hook;
            }

            var str_buf: std.ArrayListUnmanaged(u8) = .empty;
            defer str_buf.deinit(allocator);
            const res = eng.hot.invokeVmFunction(target_idx, call_args.items, limits, &str_buf) catch |err| {
                try out.print(allocator, "{{\"ok\":false,\"error\":\"{s}\"}}\n", .{@errorName(err)});
                try writeStdout(io, out.items);
                continue;
            };
            try out.print(
                allocator,
                "{{\"ok\":{s},\"status\":\"{s}\",\"functionId\":{d},\"fnIdx\":{d},\"tag\":{d},\"i32\":{d},\"f64Bits\":\"{x:0>16}\",\"bool\":{s},\"str\":",
                .{
                    if (res.status == .ok) "true" else "false",
                    @tagName(res.status),
                    target_idx,
                    target_idx,
                    res.value.tag,
                    res.value.asI32(),
                    res.value.payload,
                    if (res.value.payload != 0) "true" else "false",
                },
            );
            try appendJsonEscaped(&out, allocator, str_buf.items);
            try out.print(
                allocator,
                ",\"code\":\"{s}\",\"codeVersion\":{d},\"tier\":\"{s}\",\"gcMinor\":{d},\"staticEpoch\":{d}",
                .{ res.code, res.code_version, res.serve_tier, eng.rt.gc.stats.minor_collections, eng.hot.static_state.epoch },
            );
            if (use_dbg) {
                try out.appendSlice(allocator, ",\"debugEvents\":[");
                for (dbg_hook.events.items, 0..) |ev, ei| {
                    if (ei > 0) try out.append(allocator, ',');
                    try out.print(
                        allocator,
                        "{{\"fnIdx\":{d},\"pc\":{d},\"start\":{d},\"end\":{d},\"depth\":{d},\"locals\":{d}}}",
                        .{ ev.fn_idx, ev.pc, ev.source_start, ev.source_end, ev.call_depth, ev.local_count },
                    );
                }
                try out.append(allocator, ']');
            }
            try out.appendSlice(allocator, "}\n");
            try writeStdout(io, out.items);
            continue;
        }

        if (is_patch_bc) {
            const bc_path = req.bcPath orelse {
                try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"missing-bcPath\"}\n");
                try writeStdout(io, out.items);
                continue;
            };
            const p_bytes = std.Io.Dir.cwd().readFileAlloc(io, bc_path, allocator, .limited(8 * 1024 * 1024)) catch {
                try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"bc-read-failed\"}\n");
                try writeStdout(io, out.items);
                continue;
            };
            defer allocator.free(p_bytes);
            const p_idx = req.patchFnIdx orelse 0;
            const cell_before = eng.hot.cells.get(target_idx) orelse {
                try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"unknown-function\"}\n");
                try writeStdout(io, out.items);
                continue;
            };
            const cur_ver = cell_before.current.load(.acquire).code_version;
            const ver = req.codeVersion orelse (cur_ver + 1);
            const contract = hr.FunctionContract{
                .signature_hash = req.sigHash orelse "",
                .effect_hash = req.effectHash orelse "",
                .capture_layout_hash = req.captureLayoutHash orelse "",
                .static_schema_hash = req.staticSchemaHash orelse "",
            };
            eng.hot.publishVmBytecodePatch(
                target_idx,
                p_bytes,
                p_idx,
                contract,
                req.abiHash orelse "",
                req.targetTriple orelse "",
                ver,
            ) catch |err| {
                try out.print(
                    allocator,
                    "{{\"ok\":false,\"error\":\"{s}\",\"reason\":\"{s}\",\"functionId\":{d},\"staticEpoch\":{d}}}\n",
                    .{ mapHotErrorName(err), @errorName(err), target_idx, eng.hot.static_state.epoch },
                );
                try writeStdout(io, out.items);
                continue;
            };
            const cell_after = eng.hot.cells.get(target_idx) orelse {
                try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"unknown-function\"}\n");
                try writeStdout(io, out.items);
                continue;
            };
            const desc_after = cell_after.current.load(.acquire);
            try out.print(
                allocator,
                "{{\"ok\":true,\"functionId\":{d},\"fnIdx\":{d},\"codeVersion\":{d},\"tier\":\"{s}\",\"reclaimedDescriptors\":{d},\"unloadedDlls\":{d},\"staticEpoch\":{d}}}\n",
                .{
                    target_idx,
                    target_idx,
                    desc_after.code_version,
                    desc_after.serveTierName(),
                    eng.hot.total_reclaimed,
                    eng.hot.total_dlls_unloaded,
                    eng.hot.static_state.epoch,
                },
            );
            try writeStdout(io, out.items);
            continue;
        }

        if (std.mem.eql(u8, req.op, "patch_native")) {
            const dll_path = req.dllPath orelse {
                try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"missing-dllPath\"}\n");
                try writeStdout(io, out.items);
                continue;
            };
            const sym_s = req.symbol orelse {
                try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"missing-symbol\"}\n");
                try writeStdout(io, out.items);
                continue;
            };
            const sym_z = try allocator.dupeZ(u8, sym_s);
            defer allocator.free(sym_z);
            const contract = hr.FunctionContract{
                .signature_hash = req.sigHash orelse "",
                .effect_hash = req.effectHash orelse "",
                .capture_layout_hash = req.captureLayoutHash orelse "",
                .static_schema_hash = req.staticSchemaHash orelse "",
            };
            if (req.tpatchPath) |tp_path| {
                _ = eng.hot.publishHotNativeDll(io, target_idx, sym_z, dll_path, tp_path, contract) catch |err| {
                    try out.print(
                        allocator,
                        "{{\"ok\":false,\"error\":\"{s}\",\"reason\":\"{s}\",\"functionId\":{d},\"staticEpoch\":{d}}}\n",
                        .{ mapHotErrorName(err), @errorName(err), target_idx, eng.hot.static_state.epoch },
                    );
                    try writeStdout(io, out.items);
                    continue;
                };
            } else {
                const expected_sha = req.sha256 orelse "";
                const cell_before = eng.hot.cells.get(target_idx) orelse {
                    try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"unknown-function\"}\n");
                    try writeStdout(io, out.items);
                    continue;
                };
                const cur_ver = cell_before.current.load(.acquire).code_version;
                const ver = req.codeVersion orelse (cur_ver + 1);
                eng.hot.publishVmAotNativePatchWithMap(
                    io,
                    target_idx,
                    dll_path,
                    expected_sha,
                    sym_z,
                    req.cellMap,
                    contract,
                    req.abiHash orelse "",
                    req.targetTriple orelse "",
                    ver,
                ) catch |err| {
                    try out.print(
                        allocator,
                        "{{\"ok\":false,\"error\":\"{s}\",\"reason\":\"{s}\",\"functionId\":{d},\"staticEpoch\":{d}}}\n",
                        .{ mapHotErrorName(err), @errorName(err), target_idx, eng.hot.static_state.epoch },
                    );
                    try writeStdout(io, out.items);
                    continue;
                };
            }
            const cell_after = eng.hot.cells.get(target_idx) orelse {
                try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"unknown-function\"}\n");
                try writeStdout(io, out.items);
                continue;
            };
            const desc_after = cell_after.current.load(.acquire);
            try out.print(
                allocator,
                "{{\"ok\":true,\"functionId\":{d},\"fnIdx\":{d},\"codeVersion\":{d},\"tier\":\"{s}\",\"reclaimedDescriptors\":{d},\"unloadedDlls\":{d},\"staticEpoch\":{d}}}\n",
                .{
                    target_idx,
                    target_idx,
                    desc_after.code_version,
                    desc_after.serveTierName(),
                    eng.hot.total_reclaimed,
                    eng.hot.total_dlls_unloaded,
                    eng.hot.static_state.epoch,
                },
            );
            try writeStdout(io, out.items);
            continue;
        }

        if (std.mem.eql(u8, req.op, "rollback")) {
            const rb = eng.hot.rollbackFunction(target_idx) catch |err| {
                try out.print(
                    allocator,
                    "{{\"ok\":false,\"error\":\"{s}\",\"functionId\":{d},\"staticEpoch\":{d}}}\n",
                    .{ @errorName(err), target_idx, eng.hot.static_state.epoch },
                );
                try writeStdout(io, out.items);
                continue;
            };
            try out.print(
                allocator,
                "{{\"ok\":true,\"functionId\":{d},\"fnIdx\":{d},\"codeVersion\":{d},\"tier\":\"{s}\",\"reclaimed\":{d},\"reclaimedDescriptors\":{d},\"unloadedDlls\":{d},\"staticEpoch\":{d}}}\n",
                .{
                    target_idx,
                    target_idx,
                    rb.code_version,
                    rb.serve_tier,
                    eng.hot.total_reclaimed,
                    rb.reclaim.reclaimed_descriptors,
                    rb.reclaim.unloaded_dlls,
                    eng.hot.static_state.epoch,
                },
            );
            try writeStdout(io, out.items);
            continue;
        }

        try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"unknown-op\"}\n");
        try writeStdout(io, out.items);
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len >= 2 and std.mem.eql(u8, args[1], "--version")) {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(allocator);
        try out.print(
            allocator,
            "{{\"name\":\"tsfg-runtime\",\"version\":\"1.0.0\",\"abiVersion\":{d},\"target\":\"{s}\"}}\n",
            .{ engine.ABI_VERSION, platform.TARGET_NAME },
        );
        try writeStdout(io, out.items);
        return;
    }

    if (args.len < 2 or std.mem.eql(u8, args[1], "--info")) {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(allocator);
        try out.print(
            allocator,
            "{{\"runtime\":\"tsfg-runtime\",\"version\":\"1.0.0\",\"abiVersion\":{d},\"target\":\"{s}\",\"subsystems\":[\"r04-abi\",\"r05-vm\",\"r06-gen-gc\",\"r09-hot-reload\",\"r10-ecs-jobs\",\"r11-vulkan-gpu\",\"qpc-profiler\",\"live-serve\"]}}\n",
            .{ engine.ABI_VERSION, platform.TARGET_NAME },
        );
        try writeStdout(io, out.items);
        return;
    }

    if (std.mem.eql(u8, args[1], "--serve") and args.len >= 3) {
        try runServeMode(allocator, io, args);
        return;
    }

    if (std.mem.eql(u8, args[1], "--verify") and args.len >= 3) {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, args[2], allocator, .limited(8 * 1024 * 1024));
        defer allocator.free(bytes);
        var mod = engine.bytecode.verifyAndPredecode(allocator, bytes, null) catch |err| {
            std.debug.print("tsfg-runtime-verify-reject:{s}\n", .{@errorName(err)});
            std.process.exit(4);
        };
        defer mod.deinit();
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(allocator);
        try out.print(allocator, "{{\"status\":\"verified\",\"functions\":{d},\"globals\":{d}}}\n", .{ mod.functions.len, mod.global_count });
        try writeStdout(io, out.items);
        return;
    }

    if (std.mem.eql(u8, args[1], "--run") and args.len >= 4) {
        const bc_bytes = try std.Io.Dir.cwd().readFileAlloc(io, args[2], allocator, .limited(8 * 1024 * 1024));
        defer allocator.free(bc_bytes);
        const fn_selector = args[3];

        var frames: usize = 1;
        var profile = false;
        var init_indices: std.ArrayListUnmanaged(usize) = .empty;
        defer init_indices.deinit(allocator);
        var call_args: std.ArrayListUnmanaged(engine.vm.TypedVal) = .empty;
        defer call_args.deinit(allocator);

        const schema = "sha256:0000000000000000000000000000000000000000000000000000000000000000";
        const eng = try engine.TsfgEngine.create(allocator, 16 * 1024 * 1024, 65536, 4, schema);
        defer eng.destroy();

        const inst = try eng.loadBytecodeInstance(bc_bytes, null);

        var fn_idx: usize = inst.mod.functions.len;
        if (std.fmt.parseInt(usize, fn_selector, 10)) |parsed_idx| {
            fn_idx = parsed_idx;
        } else |_| {
            for (inst.mod.functions, 0..) |f, i| {
                if (std.mem.eql(u8, f.name, fn_selector)) {
                    fn_idx = i;
                    break;
                }
            }
        }

        var ai: usize = 4;
        while (ai < args.len) : (ai += 1) {
            if (std.mem.eql(u8, args[ai], "--profile-trace")) {
                profile = true;
            } else if (std.mem.eql(u8, args[ai], "--frames") and ai + 1 < args.len) {
                ai += 1;
                frames = try std.fmt.parseInt(usize, args[ai], 10);
            } else if (std.mem.eql(u8, args[ai], "--init-fns") and ai + 1 < args.len) {
                ai += 1;
                var it = std.mem.splitScalar(u8, args[ai], ',');
                while (it.next()) |tok| {
                    if (tok.len == 0) continue;
                    try init_indices.append(allocator, try std.fmt.parseInt(usize, tok, 10));
                }
            } else if (std.mem.eql(u8, args[ai], "--args") and ai + 1 < args.len) {
                ai += 1;
                var it = std.mem.splitScalar(u8, args[ai], ',');
                while (it.next()) |tok| {
                    if (tok.len == 0) continue;
                    try call_args.append(allocator, try parseArgToken(inst, allocator, tok));
                }
            }
        }
        eng.enableProfiling(profile);

        if (fn_idx >= inst.mod.functions.len) {
            std.debug.print("tsfg-runtime: function '{s}' not found\n", .{fn_selector});
            std.process.exit(5);
        }
        for (init_indices.items) |ii| {
            if (ii < inst.mod.functions.len) {
                _ = inst.callFunction(inst.mod.functions[ii].function_id, &.{}, .{}, null);
            }
        }

        var last = engine.vm.ExecutionOutcome{ .status = .ok };
        var str_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer str_buf.deinit(allocator);
        for (0..frames) |_| {
            str_buf.clearRetainingCapacity();
            last = inst.callFunction(inst.mod.functions[fn_idx].function_id, call_args.items, .{}, &str_buf);
            if (last.status != .ok) break;
        }

        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(allocator);
        try out.print(
            allocator,
            "{{\"status\":\"{s}\",\"frames\":{d},\"tag\":{d},\"i32\":{d},\"i64\":{d},\"i64Str\":\"{d}\",\"u32\":{d},\"u64\":{d},\"u64Str\":\"{d}\",\"f32Bits\":\"{x:0>8}\",\"f64Bits\":\"{x:0>16}\",\"bool\":{},\"str\":",
            .{
                @tagName(last.status),
                frames,
                @intFromEnum(last.value.tag),
                last.value.asI32(),
                last.value.asI64(),
                last.value.asI64(),
                last.value.asU32(),
                last.value.asU64(),
                last.value.asU64(),
                @as(u32, @truncate(last.value.payload)),
                last.value.payload,
                last.value.payload != 0,
            },
        );
        try appendJsonEscaped(&out, allocator, str_buf.items);
        try out.print(
            allocator,
            ",\"code\":\"{s}\",\"fuelConsumed\":{d},\"gcMinor\":{d},\"gcRelocated\":{d}",
            .{ last.code, last.fuel_consumed, eng.rt.gc.stats.minor_collections, eng.rt.gc.stats.objects_relocated },
        );
        if (profile) {
            const tj = try eng.exportChromeTraceJsonAlloc(allocator);
            defer allocator.free(tj);
            try out.appendSlice(allocator, ",\"trace\":");
            try out.appendSlice(allocator, tj);
        }
        try out.appendSlice(allocator, "}\n");
        try writeStdout(io, out.items);
        if (last.status != .ok) std.process.exit(2);
        return;
    }

    std.debug.print("tsfg-runtime-usage: --info | --version | --verify <file.tbc> | --run <file.tbc> <fn_idx_or_name> [--args a,b] [--frames N] [--profile-trace] | --serve <file.tbc>\n", .{});
    std.process.exit(2);
}
