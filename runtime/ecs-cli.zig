// SPDX-License-Identifier: MIT
//! R10 Production ECS Workload & Dynamic Manifest CLI (`tsfg-r10-ecs.exe`).
//! Supports TWO modes:
//!   1. Legacy 3-Way Benchmark Mode:
//!        tsfg-r10-ecs.exe <vectorized_kernel.dll> [entity_count]
//!      Runs Scalar Reference Oracle, 4-Wide Batch SIMD Interpreter (PersistentThreadPool),
//!      and REAL Windows x64 Vectorized `<4 x float>` AOT Patch DLL (PersistentThreadPool),
//!      verifying bit-exact f32 equivalence across ALL entities with zero per-step thread spawns.
//!   2. Arbitrary `@component` / `@system` JSON Manifest Mode (compatible with `tsfg.hir.v1`):
//!        tsfg-r10-ecs.exe --manifest <manifest.json>
//!        tsfg-r10-ecs.exe --manifest-stdin
//!      Dynamically registers arbitrary `@component` schemas, populates entities, applies optional
//!      structural migrations, builds automatic static conflict-graph waves, executes compiled
//!      `@system` kernels (SIMD batch ops + optional native AOT DLLs) on `PersistentThreadPool`,
//!      optionally validates deterministic snapshot round-trip, and reads back entity state as JSON.
const std = @import("std");
const ecs = @import("ecs-jobs.zig");
const platform = @import("tsfg-platform.zig");

const AotChunkFn = ecs.NativeIntegrate2DFn;

fn writeStdout(io: std.Io, bytes: []const u8) !void {
    const stdout_file = std.Io.File.stdout();
    var write_buf: [4096]u8 = undefined;
    var writer = stdout_file.writer(io, &write_buf);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

fn readStdinAll(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    const stdin_file = std.Io.File.stdin();
    var read_buf: [4096]u8 = undefined;
    var reader = stdin_file.reader(io, &read_buf);
    return reader.interface.allocRemaining(allocator, .limited(16 * 1024 * 1024));
}

fn buildWorld(allocator: std.mem.Allocator, entity_count: usize) !ecs.EcsWorld {
    var w = ecs.EcsWorld.init(allocator);
    errdefer w.deinit();
    for (0..entity_count) |i| {
        const fi: f32 = @floatFromInt(i);
        _ = try w.spawn(
            ecs.COMP_POS | ecs.COMP_VEL,
            .{ .x = fi * 0.25, .y = fi * -0.125 },
            .{ .x = 1.5 + @as(f32, @floatFromInt(i % 7)), .y = -2.0 + @as(f32, @floatFromInt(i % 5)) },
            null,
        );
    }
    return w;
}

fn jsonAsF64(val: std.json.Value) !f64 {
    return switch (val) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| try std.fmt.parseFloat(f64, s),
        else => error.InvalidManifestValue,
    };
}

fn jsonAsI64(val: std.json.Value) !i64 {
    return switch (val) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        .number_string => |s| try std.fmt.parseInt(i64, s, 10),
        else => error.InvalidManifestValue,
    };
}

fn jsonAsU64(val: std.json.Value) !u64 {
    return switch (val) {
        .integer => |i| if (i < 0) return error.InvalidManifestValue else @intCast(i),
        .float => |f| if (f < 0) return error.InvalidManifestValue else @intFromFloat(f),
        .number_string => |s| try std.fmt.parseInt(u64, s, 10),
        else => error.InvalidManifestValue,
    };
}

fn parseBatchOpKind(name: []const u8) !ecs.ChunkBatchOpKind {
    inline for (@typeInfo(ecs.ChunkBatchOpKind).@"enum".fields) |f| {
        if (std.mem.eql(u8, name, f.name)) return @enumFromInt(f.value);
    }
    return error.UnknownBatchOpKind;
}

fn parseFieldRef(val: std.json.Value) !ecs.FieldRef {
    switch (val) {
        .array => |arr| {
            if (arr.items.len < 2) return error.InvalidFieldRef;
            return .{
                .access_idx = @intCast(try jsonAsU64(arr.items[0])),
                .field_idx = @intCast(try jsonAsU64(arr.items[1])),
            };
        },
        .object => |obj| {
            const ai = obj.get("accessIndex") orelse obj.get("access_idx") orelse return error.InvalidFieldRef;
            const fi = obj.get("fieldIndex") orelse obj.get("field_idx") orelse return error.InvalidFieldRef;
            return .{
                .access_idx = @intCast(try jsonAsU64(ai)),
                .field_idx = @intCast(try jsonAsU64(fi)),
            };
        },
        else => return error.InvalidFieldRef,
    }
}

fn applyComponentFieldValues(
    world: *ecs.DynamicEcsWorld,
    e: ecs.EntityHandle,
    comp_id: u32,
    field_map: std.json.ObjectMap,
) !void {
    const schema = world.getSchema(comp_id) orelse return error.InvalidSchema;
    var it = field_map.iterator();
    while (it.next()) |entry| {
        const fname = entry.key_ptr.*;
        const fval = entry.value_ptr.*;
        const fidx = schema.findField(fname) orelse return error.FieldOutOfBounds;
        const kind = schema.fields[fidx].kind;
        const typed: ecs.FieldValue = switch (kind) {
            .f32 => .{ .f32 = @floatCast(try jsonAsF64(fval)) },
            .f64 => .{ .f64 = try jsonAsF64(fval) },
            .i32 => .{ .i32 = @intCast(try jsonAsI64(fval)) },
            .u32 => .{ .u32 = @intCast(try jsonAsU64(fval)) },
            .i64 => .{ .i64 = try jsonAsI64(fval) },
            .u64 => .{ .u64 = try jsonAsU64(fval) },
            .bool => .{ .bool = switch (fval) {
                .bool => |b| b,
                .integer => |i| i != 0,
                else => return error.InvalidManifestValue,
            } },
            .i8 => .{ .i8 = @intCast(try jsonAsI64(fval)) },
            .u8 => .{ .u8 = @intCast(try jsonAsU64(fval)) },
            .i16 => .{ .i16 = @intCast(try jsonAsI64(fval)) },
            .u16 => .{ .u16 = @intCast(try jsonAsU64(fval)) },
            .fixed_blob => return error.InvalidManifestValue,
        };
        try world.setFieldValue(e, comp_id, fidx, typed);
    }
}

fn appendJsonEscaped(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"', '\\' => {
                try out.append(allocator, '\\');
                try out.append(allocator, ch);
            },
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => try out.append(allocator, ch),
        }
    }
    try out.append(allocator, '"');
}

fn runManifestMode(allocator: std.mem.Allocator, io: std.Io, json_bytes: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifest;
    const root = parsed.value.object;

    const workers: usize = if (root.get("workers")) |w| @intCast(@max(1, try jsonAsU64(w))) else 4;
    const deterministic: bool = if (root.get("deterministic")) |d| (d == .bool and d.bool) else false;
    const steps: usize = if (root.get("steps")) |s| @intCast(try jsonAsU64(s)) else 1;
    const verify_snapshot: bool = if (root.get("verifySnapshot")) |v| (v == .bool and v.bool) else false;

    var world = ecs.DynamicEcsWorld.init(allocator);
    defer world.deinit();

    // 1. Register arbitrary @component schemas (supports explicit `components` OR `tsfg.hir.v1` `types`!)
    const comp_array_val = root.get("components") orelse root.get("types") orelse return error.MissingComponents;
    if (comp_array_val != .array) return error.InvalidManifest;
    for (comp_array_val.array.items) |cv| {
        if (cv != .object) return error.InvalidManifest;
        const co = cv.object;
        if (co.get("kind")) |kv| {
            if (kv == .string and !std.mem.eql(u8, kv.string, "component") and !std.mem.eql(u8, kv.string, "value")) continue;
        }
        const cname_v = co.get("name") orelse return error.InvalidManifest;
        if (cname_v != .string) return error.InvalidManifest;
        const f_arr_v = co.get("fields") orelse return error.InvalidManifest;
        if (f_arr_v != .array) return error.InvalidManifest;

        var finits = try allocator.alloc(ecs.ComponentFieldInit, f_arr_v.array.items.len);
        defer allocator.free(finits);
        for (f_arr_v.array.items, 0..) |fv, fi| {
            if (fv != .object) return error.InvalidManifest;
            const fo = fv.object;
            const fname_v = fo.get("name") orelse return error.InvalidManifest;
            const fkind_v = fo.get("kind") orelse fo.get("type") orelse return error.InvalidManifest;
            if (fname_v != .string or fkind_v != .string) return error.InvalidManifest;
            const kind = ecs.ComponentFieldKind.fromName(fkind_v.string) orelse return error.InvalidSchema;
            const explicit_off: ?usize = if (fo.get("offset")) |ov| @intCast(try jsonAsU64(ov)) else null;
            finits[fi] = .{ .name = fname_v.string, .kind = kind, .offset = explicit_off };
        }
        _ = try world.registerComponentSchema(cname_v.string, finits);
    }

    // 2. Populate arbitrary entities
    var handles: std.ArrayListUnmanaged(ecs.EntityHandle) = .empty;
    defer handles.deinit(allocator);

    if (root.get("entities")) |ents_v| {
        if (ents_v != .array) return error.InvalidManifest;
        for (ents_v.array.items) |ev| {
            if (ev != .object) return error.InvalidManifest;
            const comp_map_v = ev.object.get("components") orelse ev;
            if (comp_map_v != .object) return error.InvalidManifest;
            var mask: u64 = 0;
            var it = comp_map_v.object.iterator();
            while (it.next()) |entry| {
                const cid = world.findComponentByName(entry.key_ptr.*) orelse return error.InvalidSchema;
                mask |= ecs.DynamicEcsWorld.maskFor(cid);
            }
            const e = try world.spawn(mask);
            try handles.append(allocator, e);
            var it2 = comp_map_v.object.iterator();
            while (it2.next()) |entry| {
                const cid = world.findComponentByName(entry.key_ptr.*) orelse return error.InvalidSchema;
                if (entry.value_ptr.* == .object) {
                    try applyComponentFieldValues(&world, e, cid, entry.value_ptr.*.object);
                }
            }
        }
    }

    // 3. Apply optional structural operations (`addComponent`, `removeComponent`, `despawn`)
    if (root.get("structuralOps")) |sops_v| {
        if (sops_v != .array) return error.InvalidManifest;
        for (sops_v.array.items) |sv| {
            if (sv != .object) return error.InvalidManifest;
            const so = sv.object;
            const op_v = so.get("op") orelse return error.InvalidManifest;
            const idx_v = so.get("entityIndex") orelse return error.InvalidManifest;
            if (op_v != .string) return error.InvalidManifest;
            const eidx: usize = @intCast(try jsonAsU64(idx_v));
            if (eidx >= handles.items.len) return error.InvalidManifest;
            const handle = handles.items[eidx];
            if (std.mem.eql(u8, op_v.string, "addComponent")) {
                const cname = (so.get("component") orelse return error.InvalidManifest).string;
                const cid = world.findComponentByName(cname) orelse return error.InvalidSchema;
                try world.addComponent(handle, cid, null);
                if (so.get("values")) |vals_v| {
                    if (vals_v == .object) try applyComponentFieldValues(&world, handle, cid, vals_v.object);
                }
            } else if (std.mem.eql(u8, op_v.string, "removeComponent")) {
                const cname = (so.get("component") orelse return error.InvalidManifest).string;
                const cid = world.findComponentByName(cname) orelse return error.InvalidSchema;
                try world.removeComponent(handle, cid);
            } else if (std.mem.eql(u8, op_v.string, "despawn")) {
                try world.despawn(handle);
            } else {
                return error.InvalidManifest;
            }
        }
    }

    // 4. Parse & build arbitrary @system descriptors + optional loaded native AOT DLLs
    var loaded_dlls: std.ArrayListUnmanaged(platform.DynLibHandle) = .empty;
    defer {
        for (loaded_dlls.items) |h| platform.closeLibrary(h);
        loaded_dlls.deinit(allocator);
    }
    var sys_descs: std.ArrayListUnmanaged(ecs.SystemDesc) = .empty;
    defer sys_descs.deinit(allocator);
    var alloc_accesses: std.ArrayListUnmanaged([]ecs.ColumnAccess) = .empty;
    defer {
        for (alloc_accesses.items) |a| allocator.free(a);
        alloc_accesses.deinit(allocator);
    }
    var alloc_ops: std.ArrayListUnmanaged([]ecs.ChunkBatchOp) = .empty;
    defer {
        for (alloc_ops.items) |o| allocator.free(o);
        alloc_ops.deinit(allocator);
    }
    var alloc_f32s: std.ArrayListUnmanaged([]f32) = .empty;
    defer {
        for (alloc_f32s.items) |p| allocator.free(p);
        alloc_f32s.deinit(allocator);
    }
    var alloc_i32s: std.ArrayListUnmanaged([]i32) = .empty;
    defer {
        for (alloc_i32s.items) |p| allocator.free(p);
        alloc_i32s.deinit(allocator);
    }
    var alloc_filters: std.ArrayListUnmanaged([]u32) = .empty;
    defer {
        for (alloc_filters.items) |f| allocator.free(f);
        alloc_filters.deinit(allocator);
    }

    if (root.get("systems")) |syss_v| {
        if (syss_v != .array) return error.InvalidManifest;
        for (syss_v.array.items) |sv| {
            if (sv != .object) return error.InvalidManifest;
            const so = sv.object;
            const sname = (so.get("name") orelse return error.InvalidManifest).string;
            const acc_v = so.get("accesses") orelse so.get("query") orelse return error.InvalidManifest;
            if (acc_v != .array) return error.InvalidManifest;

            const accs = try allocator.alloc(ecs.ColumnAccess, acc_v.array.items.len);
            try alloc_accesses.append(allocator, accs);
            for (acc_v.array.items, 0..) |av, ai| {
                if (av != .object) return error.InvalidManifest;
                const cname = (av.object.get("component") orelse return error.InvalidManifest).string;
                const mode_s = (av.object.get("access") orelse return error.InvalidManifest).string;
                const cid = world.findComponentByName(cname) orelse return error.InvalidSchema;
                const mode: ecs.AccessMode = if (std.mem.eql(u8, mode_s, "write")) .write else if (std.mem.eql(u8, mode_s, "read")) .read else return error.InvalidManifest;
                accs[ai] = .{ .comp_id = cid, .access = mode };
            }

            var pf32: []f32 = &.{};
            if (so.get("paramsF32")) |pv| {
                if (pv == .array and pv.array.items.len > 0) {
                    pf32 = try allocator.alloc(f32, pv.array.items.len);
                    try alloc_f32s.append(allocator, pf32);
                    for (pv.array.items, 0..) |x, pi| pf32[pi] = @floatCast(try jsonAsF64(x));
                }
            }
            var pi32: []i32 = &.{};
            if (so.get("paramsI32")) |pv| {
                if (pv == .array and pv.array.items.len > 0) {
                    pi32 = try allocator.alloc(i32, pv.array.items.len);
                    try alloc_i32s.append(allocator, pi32);
                    for (pv.array.items, 0..) |x, pi| pi32[pi] = @intCast(try jsonAsI64(x));
                }
            }

            const kernel: ecs.SystemKernel = if (so.get("nativeDll")) |dll_v| blk: {
                if (dll_v != .string) return error.InvalidManifest;
                const sym_s = (so.get("nativeSymbol") orelse return error.InvalidManifest).string;
                const kind_s = if (so.get("nativeKind")) |kv| kv.string else "scale_add_1d";
                const hmod = platform.openLibrary(allocator, dll_v.string) orelse return error.LibraryLoadFailed;
                try loaded_dlls.append(allocator, hmod);
                const resolved = ecs.resolveKernelSymbol(allocator, hmod, sym_s) orelse return error.SymbolNotFound;
                const raw = resolved.ptr;
                if (std.mem.eql(u8, kind_s, "integrate_2d")) {
                    const px = if (so.get("posX")) |v| try parseFieldRef(v) else ecs.FieldRef{ .access_idx = 0, .field_idx = 0 };
                    const py = if (so.get("posY")) |v| try parseFieldRef(v) else ecs.FieldRef{ .access_idx = 0, .field_idx = 1 };
                    const vx = if (so.get("velX")) |v| try parseFieldRef(v) else ecs.FieldRef{ .access_idx = 1, .field_idx = 0 };
                    const vy = if (so.get("velY")) |v| try parseFieldRef(v) else ecs.FieldRef{ .access_idx = 1, .field_idx = 1 };
                    break :blk .{ .native_aot_integrate_2d = .{
                        .func = @ptrCast(@alignCast(raw)),
                        .pos_x = px,
                        .pos_y = py,
                        .vel_x = vx,
                        .vel_y = vy,
                        .param_idx = 0,
                    } };
                } else {
                    const dst_r = if (so.get("dst")) |v| try parseFieldRef(v) else ecs.FieldRef{ .access_idx = 0, .field_idx = 0 };
                    const src_r = if (so.get("src")) |v| try parseFieldRef(v) else ecs.FieldRef{ .access_idx = 1, .field_idx = 0 };
                    break :blk .{ .native_aot_scale_add_1d = .{
                        .func = @ptrCast(@alignCast(raw)),
                        .dst = dst_r,
                        .src = src_r,
                        .param_idx = 0,
                    } };
                }
            } else blk: {
                const ops_v = so.get("ops") orelse return error.InvalidManifest;
                if (ops_v != .array) return error.InvalidManifest;
                const ops = try allocator.alloc(ecs.ChunkBatchOp, ops_v.array.items.len);
                try alloc_ops.append(allocator, ops);
                for (ops_v.array.items, 0..) |ov, oi| {
                    if (ov != .object) return error.InvalidManifest;
                    const oo = ov.object;
                    const k = try parseBatchOpKind((oo.get("kind") orelse return error.InvalidManifest).string);
                    const dst_r = try parseFieldRef(oo.get("dst") orelse return error.InvalidManifest);
                    const a_r = try parseFieldRef(oo.get("a") orelse return error.InvalidManifest);
                    const b_r = if (oo.get("b")) |bv| try parseFieldRef(bv) else ecs.FieldRef{ .access_idx = 0, .field_idx = 0 };
                    const pidx: u16 = if (oo.get("param")) |pv| @intCast(try jsonAsU64(pv)) else 0;
                    ops[oi] = .{ .kind = k, .dst = dst_r, .a = a_r, .b = b_r, .param_idx = pidx };
                }
                break :blk .{ .bytecode_ops = ops };
            };

            const with_ids = try ecs.parseFilterComponentIdsJson(allocator, &world, so, "withComponents");
            if (with_ids.len > 0) try alloc_filters.append(allocator, with_ids);
            const without_ids = try ecs.parseFilterComponentIdsJson(allocator, &world, so, "withoutComponents");
            if (without_ids.len > 0) try alloc_filters.append(allocator, without_ids);
            const changed_ids = try ecs.parseFilterComponentIdsJson(allocator, &world, so, "changedComponents");
            if (changed_ids.len > 0) try alloc_filters.append(allocator, changed_ids);

            try sys_descs.append(allocator, .{
                .name = sname,
                .accesses = accs,
                .kernel = kernel,
                .params_f32 = pf32,
                .params_i32 = pi32,
                .with_components = with_ids,
                .without_components = without_ids,
                .changed_components = changed_ids,
            });
        }
    }

    var schedule = try ecs.buildConflictGraphSchedule(allocator, sys_descs.items);
    defer schedule.deinit();

    const pool = try ecs.PersistentThreadPool.createWithMode(allocator, workers, deterministic);
    defer pool.deinit();

    var total_chunks: usize = 0;
    var total_skipped: usize = 0;
    var total_tasks: usize = 0;
    var total_stolen: usize = 0;
    var used_simd = false;
    var trapped = false;
    var first_trap_sys: usize = 0;
    var first_trap_row: usize = 0;

    for (0..steps) |_| {
        const st = try ecs.executeSchedule(&world, pool, &schedule, null);
        total_chunks += st.chunks_processed;
        total_skipped += st.chunks_skipped_unchanged;
        total_tasks += st.tasks_completed;
        total_stolen += st.tasks_stolen;
        if (st.used_simd) used_simd = true;
        if (st.trapped) {
            trapped = true;
            first_trap_sys = st.first_trap_system;
            first_trap_row = st.first_trap_row;
            break;
        }
    }

    const digest_hex = ecs.formatDigestHex(ecs.computeWorldStateDigest(&world));
    const soa_mismatches = ecs.countSoaPackedMismatches(&world);

    var snapshot_roundtrip_ok = false;
    if (verify_snapshot) {
        const snap1 = try world.serialize(allocator);
        defer allocator.free(snap1);
        var restored = try ecs.DynamicEcsWorld.deserialize(allocator, snap1);
        defer restored.deinit();
        const snap2 = try restored.serialize(allocator);
        defer allocator.free(snap2);
        snapshot_roundtrip_ok = std.mem.eql(u8, snap1, snap2);
    }

    // Deterministic JSON read-back
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\"status\":\"ok\",\"liveCount\":{d},\"steps\":{d},\"waves\":[",
        .{ world.live_count, steps },
    );
    for (schedule.waves, 0..) |w, wi| {
        if (wi > 0) try out.append(allocator, ',');
        try out.append(allocator, '[');
        for (w, 0..) |si, j| {
            if (j > 0) try out.append(allocator, ',');
            try appendJsonEscaped(allocator, &out, sys_descs.items[si].name);
        }
        try out.append(allocator, ']');
    }
    try out.print(
        allocator,
        "],\"conflictCount\":{d},\"chunksProcessed\":{d},\"chunksSkippedUnchanged\":{d},\"changeTick\":{d},\"worldDigestSha256\":\"sha256:{s}\",\"soaPackedMismatches\":{d},\"tasksCompleted\":{d},\"tasksStolen\":{d},\"threadsSpawned\":{d},\"poolDispatches\":{d},\"deterministic\":{},\"usedSimd\":{},\"activeIsa\":\"{s}\",\"trapped\":{},\"firstTrapSystem\":{d},\"firstTrapRow\":{d},\"snapshotRoundtripOk\":{},\"entities\":[",
        .{
            schedule.conflicts.len,
            total_chunks,
            total_skipped,
            world.currentTick(),
            digest_hex,
            soa_mismatches,
            total_tasks,
            total_stolen,
            pool.getSpawnedThreadCount(),
            pool.getTotalDispatches(),
            deterministic,
            used_simd,
            ecs.activeIsa().name(),
            trapped,
            first_trap_sys,
            first_trap_row,
            snapshot_roundtrip_ok,
        },
    );

    var emitted_ents: usize = 0;
    for (handles.items, 0..) |h, hi| {
        // Skip despawned entities
        _ = world.hasComponent(h, 0) catch continue;
        if (emitted_ents > 0) try out.append(allocator, ',');
        emitted_ents += 1;
        try out.print(allocator, "{{\"index\":{d},\"generation\":{d},\"components\":{{", .{ hi, h.generation });
        var emitted_comps: usize = 0;
        for (world.schemas.items) |sc| {
            if (!(try world.hasComponent(h, sc.id))) continue;
            if (emitted_comps > 0) try out.append(allocator, ',');
            emitted_comps += 1;
            try appendJsonEscaped(allocator, &out, sc.name);
            try out.appendSlice(allocator, ":{");
            for (sc.fields, 0..) |f, fi| {
                if (fi > 0) try out.append(allocator, ',');
                try appendJsonEscaped(allocator, &out, f.name);
                try out.append(allocator, ':');
                const fv = try world.getFieldValue(h, sc.id, fi);
                switch (fv) {
                    .f32 => |v| try out.print(allocator, "{d}", .{v}),
                    .f64 => |v| try out.print(allocator, "{d}", .{v}),
                    .i32 => |v| try out.print(allocator, "{d}", .{v}),
                    .u32 => |v| try out.print(allocator, "{d}", .{v}),
                    .i64 => |v| try out.print(allocator, "{d}", .{v}),
                    .u64 => |v| try out.print(allocator, "{d}", .{v}),
                    .bool => |v| try out.print(allocator, "{}", .{v}),
                    .i8 => |v| try out.print(allocator, "{d}", .{v}),
                    .u8 => |v| try out.print(allocator, "{d}", .{v}),
                    .i16 => |v| try out.print(allocator, "{d}", .{v}),
                    .u16 => |v| try out.print(allocator, "{d}", .{v}),
                    .fixed_blob => |bytes| {
                        try out.appendSlice(allocator, "\"0x");
                        const hex = "0123456789abcdef";
                        for (bytes) |b| {
                            try out.append(allocator, hex[b >> 4]);
                            try out.append(allocator, hex[b & 0x0f]);
                        }
                        try out.append(allocator, '"');
                    },
                }
            }
            try out.append(allocator, '}');
        }
        try out.appendSlice(allocator, "}}");
    }
    try out.appendSlice(allocator, "]}\n");
    try writeStdout(io, out.items);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        std.debug.print("usage: r10-ecs-cli <vectorized_kernel.dll> [entity_count] | --manifest <path.json> | --manifest-stdin\n", .{});
        std.process.exit(2);
    }

    if (std.mem.eql(u8, args[1], "--manifest-stdin")) {
        const bytes = try readStdinAll(allocator, io);
        defer allocator.free(bytes);
        try runManifestMode(allocator, io, bytes);
        return;
    }
    if (std.mem.eql(u8, args[1], "--manifest")) {
        if (args.len < 3) {
            std.debug.print("r10-ecs-cli: --manifest requires a JSON file path\n", .{});
            std.process.exit(2);
        }
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, args[2], allocator, .limited(16 * 1024 * 1024));
        defer allocator.free(bytes);
        try runManifestMode(allocator, io, bytes);
        return;
    }

    const dll_path = args[1];
    const entity_count: usize = if (args.len >= 3) try std.fmt.parseInt(usize, args[2], 10) else 16384;
    const dt: f32 = 0.016666668;
    const steps: usize = 8;

    const hmod = platform.openLibrary(allocator, dll_path) orelse return error.LibraryLoadFailed;
    defer platform.closeLibrary(hmod);

    const raw_sym = platform.lookupSymbol(hmod, "tsfg_chunk_integrate_f32_vec4") orelse return error.SymbolNotFound;
    const aot_fn: AotChunkFn = @ptrCast(@alignCast(raw_sym));

    const freq = platform.ticksPerSecond();

    var w_scalar = try buildWorld(allocator, entity_count);
    defer w_scalar.deinit();
    var w_batch = try buildWorld(allocator, entity_count);
    defer w_batch.deinit();
    var w_aot = try buildWorld(allocator, entity_count);
    defer w_aot.deinit();

    var c_scalar: std.ArrayListUnmanaged(*ecs.Chunk) = .empty;
    defer c_scalar.deinit(allocator);
    try w_scalar.queryChunks(ecs.COMP_POS | ecs.COMP_VEL, &c_scalar);

    var c_batch: std.ArrayListUnmanaged(*ecs.Chunk) = .empty;
    defer c_batch.deinit(allocator);
    try w_batch.queryChunks(ecs.COMP_POS | ecs.COMP_VEL, &c_batch);

    var c_aot: std.ArrayListUnmanaged(*ecs.Chunk) = .empty;
    defer c_aot.deinit(allocator);
    try w_aot.queryChunks(ecs.COMP_POS | ecs.COMP_VEL, &c_aot);

    // 1. Scalar Reference
    const t0 = platform.monotonicTicks();
    for (0..steps) |_| {
        for (c_scalar.items) |ch| try ecs.runScalarIntegrateChunk(ch, dt);
    }
    const t1 = platform.monotonicTicks();

    // Create ONE PersistentThreadPool reused across ALL Batch SIMD and AOT steps!
    const pool = try ecs.PersistentThreadPool.create(allocator, 4);
    defer pool.deinit();

    // 2. 4-Thread PersistentThreadPool Batch SIMD Interpreter
    const BatchCtx = struct {
        chunks: []*ecs.Chunk,
        dt: f32,
        fn exec(c: @This(), idx: usize) !void {
            _ = try ecs.runBatchSimdIntegrateChunk(c.chunks[idx], c.dt, true);
        }
    };
    const t2 = platform.monotonicTicks();
    var batch_stolen: usize = 0;
    for (0..steps) |_| {
        const st = try pool.parallelFor(c_batch.items.len, null, BatchCtx{ .chunks = c_batch.items, .dt = dt }, BatchCtx.exec);
        batch_stolen += st.tasks_stolen;
    }
    const t3 = platform.monotonicTicks();

    // 3. 4-Thread PersistentThreadPool REAL Windows x64 Vectorized AOT DLL
    const AotCtx = struct {
        chunks: []*ecs.Chunk,
        dt: f32,
        aot_fn: AotChunkFn,
        fn exec(c: @This(), idx: usize) !void {
            const ch = c.chunks[idx];
            try ch.acquireWritePos();
            defer ch.releaseWritePos();
            try ch.acquireReadVel();
            defer ch.releaseReadVel();
            _ = c.aot_fn(&ch.pos_x, &ch.pos_y, &ch.vel_x, &ch.vel_y, @intCast(ch.len), c.dt);
        }
    };
    const t4 = platform.monotonicTicks();
    var aot_stolen: usize = 0;
    for (0..steps) |_| {
        const st = try pool.parallelFor(c_aot.items.len, null, AotCtx{ .chunks = c_aot.items, .dt = dt, .aot_fn = aot_fn }, AotCtx.exec);
        aot_stolen += st.tasks_stolen;
    }
    const t5 = platform.monotonicTicks();

    // Bit-exact f32 equivalence check across ALL entities!
    var mismatches: usize = 0;
    for (0..c_scalar.items.len) |ci| {
        const cs = c_scalar.items[ci];
        const cb = c_batch.items[ci];
        const ca = c_aot.items[ci];
        for (0..cs.len) |r| {
            const sx: u32 = @bitCast(cs.pos_x[r]);
            const sy: u32 = @bitCast(cs.pos_y[r]);
            const bx: u32 = @bitCast(cb.pos_x[r]);
            const by: u32 = @bitCast(cb.pos_y[r]);
            const ax: u32 = @bitCast(ca.pos_x[r]);
            const ay: u32 = @bitCast(ca.pos_y[r]);
            if (sx != bx or sy != by or sx != ax or sy != ay) mismatches += 1;
        }
    }

    const toUs = struct {
        fn calc(delta: i64, f: i64) u64 {
            if (delta <= 0) return 0;
            return @intCast(@divTrunc(@as(i128, delta) * 1_000_000, f));
        }
    }.calc;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\"entities\":{d},\"chunks\":{d},\"steps\":{d},\"bitExactMismatches\":{d},\"scalarUs\":{d},\"batchSimdUs\":{d},\"aotVec4Us\":{d},\"batchStolen\":{d},\"aotStolen\":{d},\"threadsSpawned\":{d},\"poolDispatches\":{d}}}\n",
        .{
            entity_count,
            c_scalar.items.len,
            steps,
            mismatches,
            toUs(t1 - t0, freq),
            toUs(t3 - t2, freq),
            toUs(t5 - t4, freq),
            batch_stolen,
            aot_stolen,
            pool.getSpawnedThreadCount(),
            pool.getTotalDispatches(),
        },
    );
    try writeStdout(io, out.items);
}
