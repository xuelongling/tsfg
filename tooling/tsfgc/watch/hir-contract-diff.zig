// SPDX-License-Identifier: MIT
//! Published Call Contract, Per-Function Bytecode Fingerprinting, Call-Graph Closure,
//! and Static Schema Diff Engine for Native 3-Phase Hot-Reload (`tsfgc watch`).
//! Enforces signatureHash, captureLayoutHash, staticSchemaHash, and S2 effect subset invariants.
const std = @import("std");
const rt = @import("tsfg_runtime");
const ju = @import("../json-util.zig");

pub const FnContract = struct {
    id: []u8,
    name: []u8,
    kind: []u8,
    fn_idx: u32,
    exported: bool,
    sig_hash: []u8,
    effect_hash: []u8,
    capture_layout_hash: []u8,
    effects: [][]u8 = &.{},
    markers: [][]u8 = &.{},

    pub fn deinit(self: *FnContract, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.kind);
        allocator.free(self.sig_hash);
        allocator.free(self.effect_hash);
        allocator.free(self.capture_layout_hash);
        for (self.effects) |e| allocator.free(e);
        if (self.effects.len > 0) allocator.free(self.effects);
        for (self.markers) |m| allocator.free(m);
        if (self.markers.len > 0) allocator.free(self.markers);
    }
};

pub const GlobalSlot = struct {
    name: []u8,
    slot: u32,
    type_name: []u8,

    pub fn deinit(self: *GlobalSlot, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.type_name);
    }
};

pub const ModuleSnapshot = struct {
    allocator: std.mem.Allocator,
    abi_hash: []u8,
    static_schema_hash: []u8,
    functions: []FnContract,
    globals: []GlobalSlot,
    init_fn_indices: []u32,

    pub fn deinit(self: *ModuleSnapshot) void {
        self.allocator.free(self.abi_hash);
        self.allocator.free(self.static_schema_hash);
        for (self.functions) |*f| f.deinit(self.allocator);
        self.allocator.free(self.functions);
        for (self.globals) |*g| g.deinit(self.allocator);
        self.allocator.free(self.globals);
        self.allocator.free(self.init_fn_indices);
        self.* = undefined;
    }

    pub fn findById(self: *const ModuleSnapshot, id: []const u8) ?*const FnContract {
        for (self.functions) |*f| {
            if (std.mem.eql(u8, f.id, id)) return f;
        }
        return null;
    }

    pub fn findByName(self: *const ModuleSnapshot, name: []const u8) ?*const FnContract {
        for (self.functions) |*f| {
            if (std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
    }

    pub fn findByFnIdx(self: *const ModuleSnapshot, fn_idx: u32) ?*const FnContract {
        for (self.functions) |*f| {
            if (f.fn_idx == fn_idx) return f;
        }
        return null;
    }
};

pub const Rejection = struct {
    fn_name: []u8,
    hir_id: []u8,
    code: []u8,
    message: []u8,

    pub fn deinit(self: *Rejection, allocator: std.mem.Allocator) void {
        allocator.free(self.fn_name);
        allocator.free(self.hir_id);
        allocator.free(self.code);
        allocator.free(self.message);
    }
};

pub const PreserveSlot = struct {
    from_slot: u32,
    to_slot: u32,
};

pub const ChangedTarget = struct {
    hir_id: []u8,
    name: []u8,
    base_fn_idx: u32,
    patch_fn_idx: u32,
    sig_hash: []u8,
    effect_hash: []u8,
    capture_layout_hash: []u8,

    pub fn deinit(self: *ChangedTarget, allocator: std.mem.Allocator) void {
        allocator.free(self.hir_id);
        allocator.free(self.name);
        allocator.free(self.sig_hash);
        allocator.free(self.effect_hash);
        allocator.free(self.capture_layout_hash);
    }
};

pub const ContractDiffResult = struct {
    allocator: std.mem.Allocator,
    static_schema_compatible: bool = true,
    changed: []ChangedTarget = &.{},
    rejections: []Rejection = &.{},
    preserve_slots: []PreserveSlot = &.{},

    pub fn deinit(self: *ContractDiffResult) void {
        for (self.changed) |*c| c.deinit(self.allocator);
        if (self.changed.len > 0) self.allocator.free(self.changed);
        for (self.rejections) |*r| r.deinit(self.allocator);
        if (self.rejections.len > 0) self.allocator.free(self.rejections);
        if (self.preserve_slots.len > 0) self.allocator.free(self.preserve_slots);
        self.* = undefined;
    }
};

fn strField(obj: std.json.ObjectMap, key: []const u8, fallback: []const u8) []const u8 {
    if (obj.get(key)) |v| {
        if (v == .string) return v.string;
    }
    return fallback;
}

fn strArrayAlloc(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ![][]u8 {
    const v = obj.get(key) orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }
    for (v.array.items) |it| {
        if (it == .string) try out.append(allocator, try allocator.dupe(u8, it.string));
    }
    return out.toOwnedSlice(allocator);
}

/// Extract a canonical `ModuleSnapshot` from unified `.tmeta` JSON bytes (emitted by `CoreIrBridge`).
pub fn parseModuleSnapshotFromTmeta(allocator: std.mem.Allocator, tmeta_json: []const u8) !ModuleSnapshot {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, tmeta_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidTmeta;
    const obj = parsed.value.object;

    const abi_hash = try allocator.dupe(u8, strField(obj, "abiHash", ""));
    errdefer allocator.free(abi_hash);
    const schema_hash = try allocator.dupe(u8, strField(obj, "staticSchemaHash", ""));
    errdefer allocator.free(schema_hash);

    var fns: std.ArrayListUnmanaged(FnContract) = .empty;
    errdefer {
        for (fns.items) |*f| f.deinit(allocator);
        fns.deinit(allocator);
    }
    if (obj.get("functions")) |fv| {
        if (fv == .array) {
            for (fv.array.items, 0..) |item, i| {
                if (item != .object) continue;
                const fo = item.object;
                const idx: u32 = if (fo.get("index")) |iv| (if (iv == .integer and iv.integer >= 0) @intCast(iv.integer) else @intCast(i)) else @intCast(i);
                const name = strField(fo, "name", "");
                const id = strField(fo, "id", name);
                const kind = strField(fo, "kind", "function");
                const exported = if (fo.get("exported")) |ev| (ev == .bool and ev.bool) else false;
                try fns.append(allocator, .{
                    .id = try allocator.dupe(u8, id),
                    .name = try allocator.dupe(u8, if (name.len > 0) name else id),
                    .kind = try allocator.dupe(u8, kind),
                    .fn_idx = idx,
                    .exported = exported,
                    .sig_hash = try allocator.dupe(u8, strField(fo, "signatureHash", "")),
                    .effect_hash = try allocator.dupe(u8, strField(fo, "effectHash", "")),
                    .capture_layout_hash = try allocator.dupe(u8, strField(fo, "captureLayoutHash", "")),
                    .effects = try strArrayAlloc(allocator, fo, "effects"),
                    .markers = try strArrayAlloc(allocator, fo, "markers"),
                });
            }
        }
    }

    var globs: std.ArrayListUnmanaged(GlobalSlot) = .empty;
    errdefer {
        for (globs.items) |*g| g.deinit(allocator);
        globs.deinit(allocator);
    }
    if (obj.get("globals")) |gv| {
        if (gv == .array) {
            for (gv.array.items, 0..) |item, i| {
                if (item != .object) continue;
                const go = item.object;
                const slot: u32 = if (go.get("slot")) |sv| (if (sv == .integer and sv.integer >= 0) @intCast(sv.integer) else @intCast(i)) else @intCast(i);
                try globs.append(allocator, .{
                    .name = try allocator.dupe(u8, strField(go, "name", "")),
                    .slot = slot,
                    .type_name = try allocator.dupe(u8, strField(go, "type", "unknown")),
                });
            }
        }
    }

    var inits: std.ArrayListUnmanaged(u32) = .empty;
    errdefer inits.deinit(allocator);
    if (obj.get("initFnIndices")) |iv| {
        if (iv == .array) {
            for (iv.array.items) |it| {
                if (it == .integer and it.integer >= 0) try inits.append(allocator, @intCast(it.integer));
            }
        }
    }

    return .{
        .allocator = allocator,
        .abi_hash = abi_hash,
        .static_schema_hash = schema_hash,
        .functions = try fns.toOwnedSlice(allocator),
        .globals = try globs.toOwnedSlice(allocator),
        .init_fn_indices = try inits.toOwnedSlice(allocator),
    };
}

fn effectSetContains(list: []const []u8, needle: []const u8) bool {
    for (list) |s| if (std.mem.eql(u8, s, needle)) return true;
    return false;
}

fn s2EffectDiagCode(eff: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, eff, "heap_alloc")) return "r03-effect-no-alloc";
    if (std.mem.eql(u8, eff, "gc_touch")) return "r03-effect-no-gc";
    if (std.mem.eql(u8, eff, "host_io")) return "r03-effect-no-host-io";
    return null;
}

fn hashInt(h: *std.crypto.hash.sha2.Sha256, comptime T: type, v: T) void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    h.update(&buf);
}

/// Compute a semantic SHA-256 fingerprint for a single verified function body.
/// Resolves `const_f64`, `const_str`, `call_direct`, and `make_closure` operands
/// through the module pools/snapshot so constant-pool reordering or whitespace edits
/// never trigger spurious hot-reloads while any real body change is detected.
fn hashVerifiedFunction(
    mod: *const rt.bytecode.VerifiedModule,
    snap: *const ModuleSnapshot,
    fn_idx: usize,
) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    const f = &mod.functions[fn_idx];
    hashInt(&h, u16, f.param_count);
    hashInt(&h, u16, f.reg_count);
    hashInt(&h, u64, f.ref_reg_mask);
    hashInt(&h, u32, @intCast(f.unfused_ops.len));
    hashInt(&h, u32, @intCast(f.handlers.len));

    const op_const_f64 = @intFromEnum(rt.bytecode.Op.const_f64);
    const op_const_str = @intFromEnum(rt.bytecode.Op.const_str);
    const op_call_direct = @intFromEnum(rt.bytecode.Op.call_direct);
    const op_make_closure = @intFromEnum(rt.bytecode.Op.make_closure);

    for (f.unfused_ops) |op| {
        h.update(&.{ op.op, op.flags });
        hashInt(&h, u16, op.dst);
        hashInt(&h, u16, op.a);
        hashInt(&h, u16, op.b);
        if (op.op == op_const_f64 and op.imm32 >= 0 and @as(usize, @intCast(op.imm32)) < mod.const_pool_f64.len) {
            h.update("F");
            hashInt(&h, u64, mod.const_pool_f64[@intCast(op.imm32)]);
        } else if (op.op == op_const_str and op.imm32 >= 0 and @as(usize, @intCast(op.imm32)) < mod.const_pool_str.len) {
            h.update("S");
            const units = mod.const_pool_str[@intCast(op.imm32)];
            hashInt(&h, u32, @intCast(units.len));
            for (units) |cu| hashInt(&h, u16, cu);
        } else if ((op.op == op_call_direct or op.op == op_make_closure) and op.imm32 >= 0) {
            const target_u32: u32 = @intCast(op.imm32);
            h.update("C");
            if (snap.findByFnIdx(target_u32)) |cf| {
                h.update(cf.id);
                h.update(&.{0});
                h.update(cf.name);
            } else if (target_u32 < mod.functions.len) {
                h.update(&mod.functions[target_u32].function_id);
                h.update(mod.functions[target_u32].name);
            } else {
                hashInt(&h, i32, op.imm32);
            }
        } else {
            hashInt(&h, i32, op.imm32);
        }
    }

    for (f.handlers) |eh| {
        hashInt(&h, u32, eh.try_start);
        hashInt(&h, u32, eh.try_end);
        hashInt(&h, u32, eh.handler_pc);
        h.update(&.{if (eh.is_finally) 1 else 0});
    }

    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// Build the `cellMap` (`patchFnIdx -> baseFnIdx | 0xFFFFFFFF`) passed to `tsfg_hot_bind_cell_map`
/// during Phase-3 `patch_native` RPC so hot-patch DLLs route cross-function calls and closures
/// directly through the host's live `FunctionCell` slots.
pub fn buildCellMapAlloc(
    allocator: std.mem.Allocator,
    published_snap: *const ModuleSnapshot,
    new_snap: *const ModuleSnapshot,
) ![]u32 {
    var fn_count: usize = new_snap.functions.len;
    for (new_snap.functions) |f| {
        if (@as(usize, f.fn_idx) + 1 > fn_count) fn_count = @as(usize, f.fn_idx) + 1;
    }
    const map = try allocator.alloc(u32, fn_count);
    @memset(map, 0xFFFF_FFFF);
    for (new_snap.functions) |nfn| {
        if (published_snap.findById(nfn.id)) |pfn| {
            map[nfn.fn_idx] = pfn.fn_idx;
        }
    }
    return map;
}

/// Diff published baseline contracts against a candidate compiled module snapshot.
/// Backward-compatible wrapper when bytecode bodies are not provided (marks all compatible
/// non-init functions as candidates).
pub fn diffModuleContracts(
    allocator: std.mem.Allocator,
    old_snap: *const ModuleSnapshot,
    new_snap: *const ModuleSnapshot,
) !ContractDiffResult {
    return diffModuleContractsWithBytecode(allocator, old_snap, old_snap, null, new_snap, null);
}

/// Diff published baseline contracts against a candidate compiled module snapshot, using
/// decoded `TSFGR05B` bytecode bodies to restrict `changed` strictly to modified functions
/// and live callers referencing newly added/modified unmapped helpers.
pub fn diffModuleContractsWithBytecode(
    allocator: std.mem.Allocator,
    published_snap: *const ModuleSnapshot,
    prev_snap: *const ModuleSnapshot,
    prev_bc_opt: ?[]const u8,
    new_snap: *const ModuleSnapshot,
    new_bc_opt: ?[]const u8,
) !ContractDiffResult {
    const schema_ok = std.mem.eql(u8, published_snap.static_schema_hash, new_snap.static_schema_hash);
    var changed: std.ArrayListUnmanaged(ChangedTarget) = .empty;
    var rejections: std.ArrayListUnmanaged(Rejection) = .empty;
    var preserve: std.ArrayListUnmanaged(PreserveSlot) = .empty;
    errdefer {
        for (changed.items) |*c| c.deinit(allocator);
        changed.deinit(allocator);
        for (rejections.items) |*r| r.deinit(allocator);
        rejections.deinit(allocator);
        preserve.deinit(allocator);
    }

    for (new_snap.globals) |ng| {
        for (published_snap.globals) |og| {
            if (std.mem.eql(u8, og.name, ng.name) and std.mem.eql(u8, og.type_name, ng.type_name)) {
                try preserve.append(allocator, .{ .from_slot = og.slot, .to_slot = ng.slot });
                break;
            }
        }
    }

    if (!schema_ok) {
        try rejections.append(allocator, .{
            .fn_name = try allocator.dupe(u8, if (published_snap.functions.len > 0) published_snap.functions[0].name else "module"),
            .hir_id = try allocator.dupe(u8, if (published_snap.functions.len > 0) published_snap.functions[0].id else ""),
            .code = try allocator.dupe(u8, "r09-static-schema-mismatch"),
            .message = try std.fmt.allocPrint(allocator, "r09-static-schema-mismatch: staticSchemaHash changed ({s} -> {s})", .{ published_snap.static_schema_hash, new_snap.static_schema_hash }),
        });
        return .{
            .allocator = allocator,
            .static_schema_compatible = false,
            .changed = try changed.toOwnedSlice(allocator),
            .rejections = try rejections.toOwnedSlice(allocator),
            .preserve_slots = try preserve.toOwnedSlice(allocator),
        };
    }

    // Check removed exported functions against immutable published baseline
    for (published_snap.functions) |ofn| {
        if (!ofn.exported or std.mem.eql(u8, ofn.kind, "module_init")) continue;
        const nfn = new_snap.findById(ofn.id) orelse new_snap.findByName(ofn.name);
        if (nfn == null or !nfn.?.exported) {
            try rejections.append(allocator, .{
                .fn_name = try allocator.dupe(u8, ofn.name),
                .hir_id = try allocator.dupe(u8, ofn.id),
                .code = try allocator.dupe(u8, "r09-export-removed"),
                .message = try std.fmt.allocPrint(allocator, "r09-export-removed: exported function '{s}' was removed", .{ofn.name}),
            });
        }
    }

    // Optional bytecode verification & per-function semantic fingerprinting
    var prev_mod_opt: ?rt.bytecode.VerifiedModule = null;
    defer if (prev_mod_opt) |*m| m.deinit();
    var new_mod_opt: ?rt.bytecode.VerifiedModule = null;
    defer if (new_mod_opt) |*m| m.deinit();

    if (prev_bc_opt) |pbc| {
        if (new_bc_opt) |nbc| {
            if (rt.bytecode.verifyAndPredecode(allocator, pbc, null)) |pm| {
                if (rt.bytecode.verifyAndPredecode(allocator, nbc, null)) |nm| {
                    prev_mod_opt = pm;
                    new_mod_opt = nm;
                } else |_| {
                    var tmp = pm;
                    tmp.deinit();
                }
            } else |_| {}
        }
    }

    // Determine which functions in `new_mod` are unmapped (post-start added helpers) and changed
    var dirty_unmapped: []bool = &.{};
    defer if (dirty_unmapped.len > 0) allocator.free(dirty_unmapped);
    if (new_mod_opt) |*nm| {
        const pm = &prev_mod_opt.?;
        dirty_unmapped = try allocator.alloc(bool, nm.functions.len);
        @memset(dirty_unmapped, false);
        for (new_snap.functions) |nfn| {
            if (std.mem.eql(u8, nfn.kind, "module_init")) continue;
            if (published_snap.findById(nfn.id) != null) continue;
            if (nfn.fn_idx >= nm.functions.len) continue;
            const prev_unmapped = prev_snap.findById(nfn.id);
            if (prev_unmapped == null or prev_unmapped.?.fn_idx >= pm.functions.len) {
                dirty_unmapped[nfn.fn_idx] = true;
            } else {
                const oh = hashVerifiedFunction(pm, prev_snap, prev_unmapped.?.fn_idx);
                const nh = hashVerifiedFunction(nm, new_snap, nfn.fn_idx);
                if (!std.mem.eql(u8, &oh, &nh)) {
                    dirty_unmapped[nfn.fn_idx] = true;
                }
            }
        }
        // Transitive closure over unmapped helpers in `new_mod` call graph
        const op_call_direct = @intFromEnum(rt.bytecode.Op.call_direct);
        const op_make_closure = @intFromEnum(rt.bytecode.Op.make_closure);
        var propagated = true;
        while (propagated) {
            propagated = false;
            for (nm.functions, 0..) |nf, fi| {
                if (dirty_unmapped[fi]) continue;
                const nmeta = new_snap.findByFnIdx(@intCast(fi)) orelse continue;
                if (published_snap.findById(nmeta.id) != null) continue;
                for (nf.unfused_ops) |op| {
                    if ((op.op == op_call_direct or op.op == op_make_closure) and op.imm32 >= 0) {
                        const target: usize = @intCast(op.imm32);
                        if (target < dirty_unmapped.len and dirty_unmapped[target]) {
                            dirty_unmapped[fi] = true;
                            propagated = true;
                            break;
                        }
                    }
                }
            }
        }
    }

    // Check Published Call Contract & body change per function
    for (new_snap.functions) |nfn| {
        if (std.mem.eql(u8, nfn.kind, "module_init")) continue;
        const ofn = published_snap.findById(nfn.id) orelse continue;
        if (!std.mem.eql(u8, ofn.sig_hash, nfn.sig_hash)) {
            try rejections.append(allocator, .{
                .fn_name = try allocator.dupe(u8, nfn.name),
                .hir_id = try allocator.dupe(u8, nfn.id),
                .code = try allocator.dupe(u8, "r09-signature-mismatch"),
                .message = try std.fmt.allocPrint(allocator, "r09-signature-mismatch: function '{s}' signature changed", .{nfn.name}),
            });
            continue;
        }
        if (!std.mem.eql(u8, ofn.capture_layout_hash, nfn.capture_layout_hash)) {
            try rejections.append(allocator, .{
                .fn_name = try allocator.dupe(u8, nfn.name),
                .hir_id = try allocator.dupe(u8, nfn.id),
                .code = try allocator.dupe(u8, "r09-capture-layout-mismatch"),
                .message = try std.fmt.allocPrint(allocator, "r09-capture-layout-mismatch: function '{s}' capture layout changed", .{nfn.name}),
            });
            continue;
        }
        // Effect subset check: new effects MUST be a subset of published effects
        if (nfn.effects.len > 0 or ofn.effects.len > 0) {
            var widened: ?[]const u8 = null;
            for (nfn.effects) |ne| {
                if (!effectSetContains(ofn.effects, ne)) {
                    widened = ne;
                    break;
                }
            }
            if (widened) |we| {
                const code = s2EffectDiagCode(we) orelse "r09-effect-mismatch";
                try rejections.append(allocator, .{
                    .fn_name = try allocator.dupe(u8, nfn.name),
                    .hir_id = try allocator.dupe(u8, nfn.id),
                    .code = try allocator.dupe(u8, code),
                    .message = try std.fmt.allocPrint(allocator, "{s}: hot-reload patch for '{s}' widens Published Call Contract into '{s}'", .{ code, nfn.name, we }),
                });
                continue;
            }
        } else if (!std.mem.eql(u8, ofn.effect_hash, nfn.effect_hash)) {
            try rejections.append(allocator, .{
                .fn_name = try allocator.dupe(u8, nfn.name),
                .hir_id = try allocator.dupe(u8, nfn.id),
                .code = try allocator.dupe(u8, "r09-effect-mismatch"),
                .message = try std.fmt.allocPrint(allocator, "r09-effect-mismatch: function '{s}' effect hash changed", .{nfn.name}),
            });
            continue;
        }

        // Incremental body-change filter when compiled bytecode is available
        var body_changed = true;
        if (new_mod_opt) |*nm| {
            const pm = &prev_mod_opt.?;
            const prev_fn = prev_snap.findById(nfn.id);
            if (prev_fn != null and prev_fn.?.fn_idx < pm.functions.len and nfn.fn_idx < nm.functions.len) {
                const old_hash = hashVerifiedFunction(pm, prev_snap, prev_fn.?.fn_idx);
                const new_hash = hashVerifiedFunction(nm, new_snap, nfn.fn_idx);
                body_changed = !std.mem.eql(u8, &old_hash, &new_hash);
                if (!body_changed) {
                    // Check if this function calls or captures a dirty unmapped helper
                    const op_call_direct = @intFromEnum(rt.bytecode.Op.call_direct);
                    const op_make_closure = @intFromEnum(rt.bytecode.Op.make_closure);
                    for (nm.functions[nfn.fn_idx].unfused_ops) |op| {
                        if ((op.op == op_call_direct or op.op == op_make_closure) and op.imm32 >= 0) {
                            const target: usize = @intCast(op.imm32);
                            if (target < dirty_unmapped.len and dirty_unmapped[target]) {
                                body_changed = true;
                                break;
                            }
                        }
                    }
                }
            }
        }
        if (!body_changed) continue;

        try changed.append(allocator, .{
            .hir_id = try allocator.dupe(u8, nfn.id),
            .name = try allocator.dupe(u8, nfn.name),
            .base_fn_idx = ofn.fn_idx,
            .patch_fn_idx = nfn.fn_idx,
            .sig_hash = try allocator.dupe(u8, ofn.sig_hash),
            .effect_hash = try allocator.dupe(u8, ofn.effect_hash),
            .capture_layout_hash = try allocator.dupe(u8, ofn.capture_layout_hash),
        });
    }

    return .{
        .allocator = allocator,
        .static_schema_compatible = true,
        .changed = try changed.toOwnedSlice(allocator),
        .rejections = try rejections.toOwnedSlice(allocator),
        .preserve_slots = try preserve.toOwnedSlice(allocator),
    };
}

/// Build the JSON functions manifest array consumed by `tsfg-runtime --serve --functions-manifest`.
pub fn buildRuntimeManifestJsonAlloc(allocator: std.mem.Allocator, snap: *const ModuleSnapshot) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '[');
    for (snap.functions, 0..) |f, i| {
        if (i > 0) try out.append(allocator, ',');
        const kind_rt = if (std.mem.eql(u8, f.kind, "function") and !f.exported) "internal_helper" else f.kind;
        try out.print(allocator, "{{\"fnIdx\":{d},\"hirId\":", .{f.fn_idx});
        try ju.appendJsonString(&out, allocator, f.id);
        try out.appendSlice(allocator, ",\"name\":");
        try ju.appendJsonString(&out, allocator, f.name);
        try out.appendSlice(allocator, ",\"kind\":");
        try ju.appendJsonString(&out, allocator, kind_rt);
        try out.print(allocator, ",\"exported\":{s},\"sigHash\":", .{if (f.exported) "true" else "false"});
        try ju.appendJsonString(&out, allocator, f.sig_hash);
        try out.appendSlice(allocator, ",\"effectHash\":");
        try ju.appendJsonString(&out, allocator, f.effect_hash);
        try out.appendSlice(allocator, ",\"captureLayoutHash\":");
        try ju.appendJsonString(&out, allocator, f.capture_layout_hash);
        try out.appendSlice(allocator, ",\"staticSchemaHash\":");
        try ju.appendJsonString(&out, allocator, snap.static_schema_hash);
        try out.append(allocator, '}');
    }
    try out.append(allocator, ']');
    return out.toOwnedSlice(allocator);
}

test "diffModuleContractsWithBytecode isolates changed functions, detects unchanged, and builds cellMap" {
    const alloc = std.testing.allocator;
    const tmeta =
        \\{"abiHash":"sha256:aa","staticSchemaHash":"sha256:ss1","initFnIndices":[],"globals":[],"functions":[{"index":0,"id":"fn:a","name":"a","kind":"function","exported":true,"signatureHash":"sha256:s1","effectHash":"sha256:e1","captureLayoutHash":"sha256:c1","effects":[]},{"index":1,"id":"fn:b","name":"b","kind":"function","exported":true,"signatureHash":"sha256:s2","effectHash":"sha256:e2","captureLayoutHash":"sha256:c2","effects":[]}]}
    ;
    var snap = try parseModuleSnapshotFromTmeta(alloc, tmeta);
    defer snap.deinit();

    var id_a: [32]u8 = [_]u8{0} ** 32;
    id_a[0] = 1;
    var id_b: [32]u8 = [_]u8{0} ** 32;
    id_b[0] = 2;

    const ops_a1 = [_]rt.bytecode.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 10 },
        .{ .op = .ret, .a = 0 },
    };
    const ops_a2 = [_]rt.bytecode.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 99 },
        .{ .op = .ret, .a = 0 },
    };
    const ops_b = [_]rt.bytecode.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 7 },
        .{ .op = .ret, .a = 0 },
    };

    const bc1 = try rt.bytecode.encodeModule(alloc, .{
        .module_id = [_]u8{1} ** 32,
        .abi_hash = [_]u8{2} ** 32,
        .static_schema_hash = [_]u8{3} ** 32,
        .functions = &.{
            .{ .function_id = id_a, .param_count = 0, .reg_count = 1, .is_exported = true, .name = "a", .ops = &ops_a1 },
            .{ .function_id = id_b, .param_count = 0, .reg_count = 1, .is_exported = true, .name = "b", .ops = &ops_b },
        },
        .force_v3 = true,
    });
    defer alloc.free(bc1);

    const bc2 = try rt.bytecode.encodeModule(alloc, .{
        .module_id = [_]u8{1} ** 32,
        .abi_hash = [_]u8{2} ** 32,
        .static_schema_hash = [_]u8{3} ** 32,
        .functions = &.{
            .{ .function_id = id_a, .param_count = 0, .reg_count = 1, .is_exported = true, .name = "a", .ops = &ops_a2 },
            .{ .function_id = id_b, .param_count = 0, .reg_count = 1, .is_exported = true, .name = "b", .ops = &ops_b },
        },
        .force_v3 = true,
    });
    defer alloc.free(bc2);

    // Identical bytecode -> 0 changed targets (unchanged edit)
    var d_same = try diffModuleContractsWithBytecode(alloc, &snap, &snap, bc1, &snap, bc1);
    defer d_same.deinit();
    try std.testing.expectEqual(@as(usize, 0), d_same.rejections.len);
    try std.testing.expectEqual(@as(usize, 0), d_same.changed.len);

    // Only fn:a changed -> ONLY fn:a returned in changed
    var d_one = try diffModuleContractsWithBytecode(alloc, &snap, &snap, bc1, &snap, bc2);
    defer d_one.deinit();
    try std.testing.expectEqual(@as(usize, 0), d_one.rejections.len);
    try std.testing.expectEqual(@as(usize, 1), d_one.changed.len);
    try std.testing.expectEqualStrings("fn:a", d_one.changed[0].hir_id);

    // Cell map with reordered + newly added helper
    const reordered_tmeta =
        \\{"abiHash":"sha256:aa","staticSchemaHash":"sha256:ss1","initFnIndices":[],"globals":[],"functions":[{"index":0,"id":"fn:b","name":"b","kind":"function","exported":true,"signatureHash":"sha256:s2","effectHash":"sha256:e2","captureLayoutHash":"sha256:c2","effects":[]},{"index":1,"id":"fn:new_helper","name":"new_helper","kind":"function","exported":false,"signatureHash":"sha256:s3","effectHash":"sha256:e3","captureLayoutHash":"sha256:c3","effects":[]},{"index":2,"id":"fn:a","name":"a","kind":"function","exported":true,"signatureHash":"sha256:s1","effectHash":"sha256:e1","captureLayoutHash":"sha256:c1","effects":[]}]}
    ;
    var rsnap = try parseModuleSnapshotFromTmeta(alloc, reordered_tmeta);
    defer rsnap.deinit();
    const cm = try buildCellMapAlloc(alloc, &snap, &rsnap);
    defer alloc.free(cm);
    try std.testing.expectEqualSlices(u32, &.{ 1, 0xFFFF_FFFF, 0 }, cm);
}
