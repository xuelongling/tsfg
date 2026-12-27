// SPDX-License-Identifier: MIT
//! Engine-Wide Unified Cross-Tier Function-Cell Registry (`CrossTierRegistry`).
//! First-class subsystem owned directly by `TsfgEngine` (independent of `HotReloadRuntime.attached_vm`):
//!   - Allocates monotonic non-overlapping engine-wide `[cell_base, cell_base + fn_count)` ID ranges
//!     for EVERY loaded VM bytecode module AND EVERY loaded AOT `hot-dll`/`hot-so` module.
//!   - Maps every global `fn_id` -> `CrossTierFnCell` (`tier: .vm | .aot`, `module_id`, `local_fn_idx`,
//!     VM/AOT target handles, shared `global_block_idx`, `env_param_shift`, `param_count`, `sig_hash`).
//!   - Eliminates VM closure -> AOT `call_indirect` `TRAP_INVALID_HANDLE` and allows closures &
//!     function references to cross AOT <-> VM <-> VM module boundaries seamlessly.
const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const vm = @import("../tsfg-vm.zig");
const gc = @import("../gen-gc.zig");
const core_rt = @import("../tsfg-core-runtime.zig");
const proto = @import("../protocols.zig");
const globals_mod = @import("module-globals.zig");

pub const TsfgHotNativeFn = core_rt.TsfgHotNativeFn;
pub const TsfgUnboxedNativeFn = core_rt.TsfgUnboxedNativeFn;
pub const TsfgAotFnMetaEntry = core_rt.TsfgAotFnMetaEntry;
pub const ModuleGlobalBlock = globals_mod.ModuleGlobalBlock;
pub const ModuleGlobalTable = globals_mod.ModuleGlobalTable;

pub inline fn isValidVregRetSlots(slots: u8) bool {
    return proto.isValidVregRetSlots(slots);
}

/// Format a 64-bit normalized `fnSemanticHash` as 16 lowercase hex chars (`tmeta.schema.json` 1.5.0).
pub fn formatSemanticHashHex(hash: u64) [16]u8 {
    var be_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &be_bytes, hash, .big);
    return std.fmt.bytesToHex(be_bytes, .lower);
}

/// Parse a 16-char lowercase hex `fnSemanticHash` string into `u64` (big-endian SHA-256 prefix).
pub fn parseSemanticHashHex(text: []const u8) ?u64 {
    if (!proto.isValidSemanticHash16(text)) return null;
    var bytes: [8]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, text) catch return null;
    return std.mem.readInt(u64, &bytes, .big);
}

fn hashInt(h: *std.crypto.hash.sha2.Sha256, comptime T: type, val: T) void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, val, .little);
    h.update(&buf);
}

fn computeLocalFnSemanticHash(mod: *const bc.VerifiedModule, fn_idx: u32) u64 {
    if (fn_idx >= mod.functions.len) return 0;
    const f = &mod.functions[fn_idx];
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("tsfg-r05-fn-semhash-v1\x00");
    hashInt(&h, u16, f.param_count);
    hashInt(&h, u16, f.reg_count);
    hashInt(&h, u64, f.ref_reg_mask);
    h.update(&f.sig_hash);
    h.update(&f.effect_hash);
    h.update(&f.capture_layout_hash);
    hashInt(&h, u32, @intCast(f.unfused_ops.len));
    for (f.unfused_ops) |ins| {
        hashInt(&h, u8, ins.op);
        hashInt(&h, u8, ins.flags);
        hashInt(&h, u16, ins.dst);
        hashInt(&h, u16, ins.a);
        hashInt(&h, u16, ins.b);
        const op_e: bc.Op = std.enums.fromInt(bc.Op, ins.op) orelse {
            hashInt(&h, u8, 0);
            hashInt(&h, i32, ins.imm32);
            continue;
        };
        switch (op_e) {
            .const_f64, .const_i64, .const_u64 => {
                if (ins.imm32 >= 0) {
                    const pidx: usize = @intCast(ins.imm32);
                    if (pidx < mod.const_pool_f64.len) {
                        hashInt(&h, u8, 1);
                        hashInt(&h, u64, mod.const_pool_f64[pidx]);
                        continue;
                    }
                }
                hashInt(&h, u8, 0);
                hashInt(&h, i32, ins.imm32);
            },
            .const_str, .call_host => {
                if (ins.imm32 >= 0) {
                    const sidx: usize = @intCast(ins.imm32);
                    if (sidx < mod.const_pool_str.len) {
                        const s = mod.const_pool_str[sidx];
                        hashInt(&h, u8, 2);
                        hashInt(&h, u32, @intCast(s.len));
                        for (s) |cu| hashInt(&h, u16, cu);
                        continue;
                    }
                }
                hashInt(&h, u8, 0);
                hashInt(&h, i32, ins.imm32);
            },
            .new_obj, .instanceof_op => {
                hashInt(&h, u8, 3);
                hashInt(&h, i32, ins.imm32);
                if (ins.imm32 >= 0) {
                    if (mod.findTypeEntry(@intCast(ins.imm32))) |te| {
                        hashInt(&h, u8, @intFromEnum(te.kind));
                        hashInt(&h, u16, te.scalar_fields);
                        hashInt(&h, u16, te.ref_fields);
                    }
                }
            },
            .call_vtable => {
                hashInt(&h, u8, 4);
                hashInt(&h, i32, ins.imm32);
                if (ins.imm32 >= 0) {
                    const slot: usize = @intCast(ins.imm32);
                    var match_cnt: u32 = 0;
                    for (mod.type_table) |te| {
                        if (slot < te.vtable_fn_indices.len) match_cnt += 1;
                    }
                    hashInt(&h, u32, match_cnt);
                    for (mod.type_table) |te| {
                        if (slot < te.vtable_fn_indices.len) {
                            hashInt(&h, u32, te.numeric_type_id);
                            hashInt(&h, u32, te.vtable_fn_indices[slot]);
                        }
                    }
                }
            },
            else => {
                hashInt(&h, u8, 0);
                hashInt(&h, i32, ins.imm32);
            },
        }
    }
    hashInt(&h, u32, @intCast(f.handlers.len));
    for (f.handlers) |eh| {
        hashInt(&h, u32, eh.try_start);
        hashInt(&h, u32, eh.try_end);
        hashInt(&h, u32, eh.handler_pc);
        hashInt(&h, u8, @intFromBool(eh.is_finally));
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.mem.readInt(u64, digest[0..8], .big);
}

fn directCalleeIdx(mod: *const bc.VerifiedModule, ins: bc.DecodedOp) ?u32 {
    const op_e: bc.Op = std.enums.fromInt(bc.Op, ins.op) orelse return null;
    return switch (op_e) {
        .call_direct, .call_method, .call_hot, .make_closure => blk: {
            if (ins.imm32 < 0) break :blk null;
            const idx: usize = @intCast(ins.imm32);
            if (idx >= mod.functions.len) break :blk null;
            break :blk @intCast(idx);
        },
        else => null,
    };
}

fn isVtableCallOp(ins: bc.DecodedOp) ?usize {
    const op_e: bc.Op = std.enums.fromInt(bc.Op, ins.op) orelse return null;
    if (op_e == .call_vtable and ins.imm32 >= 0) return @intCast(ins.imm32);
    return null;
}

fn opHasAnyCallee(mod: *const bc.VerifiedModule, ins: bc.DecodedOp) bool {
    if (directCalleeIdx(mod, ins) != null) return true;
    if (isVtableCallOp(ins)) |slot| {
        for (mod.type_table) |te| {
            if (slot < te.vtable_fn_indices.len and te.vtable_fn_indices[slot] < mod.functions.len) return true;
        }
    }
    return false;
}

fn computeFnSemanticHashWithAlloc(mod: *const bc.VerifiedModule, fn_idx: u32, alloc: std.mem.Allocator) !u64 {
    const n = mod.functions.len;
    if (fn_idx >= n) return 0;
    const local_hashes = try alloc.alloc(u64, n);
    defer alloc.free(local_hashes);
    const final_hashes = try alloc.alloc(u64, n);
    defer alloc.free(final_hashes);
    const visited = try alloc.alloc(bool, n);
    defer alloc.free(visited);
    @memset(visited, false);
    const index_arr = try alloc.alloc(i32, n);
    defer alloc.free(index_arr);
    @memset(index_arr, -1);
    const low_arr = try alloc.alloc(i32, n);
    defer alloc.free(low_arr);
    @memset(low_arr, 0);
    const on_stack = try alloc.alloc(bool, n);
    defer alloc.free(on_stack);
    @memset(on_stack, false);
    const scc_id = try alloc.alloc(u32, n);
    defer alloc.free(scc_id);
    @memset(scc_id, 0);

    var tarjan_stack: std.ArrayList(u32) = .empty;
    defer tarjan_stack.deinit(alloc);
    var scc_nodes: std.ArrayList(u32) = .empty;
    defer scc_nodes.deinit(alloc);
    var scc_bounds: std.ArrayList([2]usize) = .empty;
    defer scc_bounds.deinit(alloc);

    const Frame = struct { u: u32, op_i: usize, vt_i: usize };
    var dfs: std.ArrayList(Frame) = .empty;
    defer dfs.deinit(alloc);
    var next_idx: i32 = 0;

    // Iterative Tarjan SCC rooted at `fn_idx` (handles arbitrary depth without stack overflow).
    index_arr[fn_idx] = next_idx;
    low_arr[fn_idx] = next_idx;
    next_idx += 1;
    try tarjan_stack.append(alloc, fn_idx);
    on_stack[fn_idx] = true;
    visited[fn_idx] = true;
    local_hashes[fn_idx] = computeLocalFnSemanticHash(mod, fn_idx);
    try dfs.append(alloc, .{ .u = fn_idx, .op_i = 0, .vt_i = 0 });

    while (dfs.items.len > 0) {
        const top = &dfs.items[dfs.items.len - 1];
        const u = top.u;
        const ops = mod.functions[u].unfused_ops;
        var descended = false;
        while (top.op_i < ops.len) {
            const oi = top.op_i;
            var w_opt: ?u32 = null;
            if (isVtableCallOp(ops[oi])) |slot| {
                while (top.vt_i < mod.type_table.len) {
                    const te = mod.type_table[top.vt_i];
                    top.vt_i += 1;
                    if (slot < te.vtable_fn_indices.len and te.vtable_fn_indices[slot] < n) {
                        w_opt = te.vtable_fn_indices[slot];
                        break;
                    }
                }
                if (w_opt == null) {
                    top.op_i += 1;
                    top.vt_i = 0;
                    continue;
                }
            } else {
                top.op_i += 1;
                top.vt_i = 0;
                w_opt = directCalleeIdx(mod, ops[oi]);
            }
            const w = w_opt orelse continue;
            if (index_arr[w] == -1) {
                index_arr[w] = next_idx;
                low_arr[w] = next_idx;
                next_idx += 1;
                try tarjan_stack.append(alloc, w);
                on_stack[w] = true;
                visited[w] = true;
                local_hashes[w] = computeLocalFnSemanticHash(mod, w);
                try dfs.append(alloc, .{ .u = w, .op_i = 0, .vt_i = 0 });
                descended = true;
                break;
            } else if (on_stack[w]) {
                if (index_arr[w] < low_arr[u]) low_arr[u] = index_arr[w];
            }
        }
        if (descended) continue;
        _ = dfs.pop();
        if (dfs.items.len > 0) {
            const parent = dfs.items[dfs.items.len - 1].u;
            if (low_arr[u] < low_arr[parent]) low_arr[parent] = low_arr[u];
        }
        if (low_arr[u] == index_arr[u]) {
            const start = scc_nodes.items.len;
            const cid: u32 = @intCast(scc_bounds.items.len);
            while (true) {
                const w = tarjan_stack.pop().?;
                on_stack[w] = false;
                scc_id[w] = cid;
                try scc_nodes.append(alloc, w);
                if (w == u) break;
            }
            const end = scc_nodes.items.len;
            std.mem.sort(u32, scc_nodes.items[start..end], {}, std.sort.asc(u32));
            try scc_bounds.append(alloc, .{ start, end });
        }
    }

    var ext_deps: std.ArrayList(u64) = .empty;
    defer ext_deps.deinit(alloc);
    var comp_locals: std.ArrayList(u64) = .empty;
    defer comp_locals.deinit(alloc);

    for (scc_bounds.items, 0..) |b, ci| {
        const comp = scc_nodes.items[b[0]..b[1]];
        ext_deps.clearRetainingCapacity();
        for (comp) |u| {
            for (mod.functions[u].unfused_ops) |ins| {
                if (isVtableCallOp(ins)) |slot| {
                    for (mod.type_table) |te| {
                        if (slot < te.vtable_fn_indices.len and te.vtable_fn_indices[slot] < n) {
                            const w = te.vtable_fn_indices[slot];
                            if (scc_id[w] != ci) try ext_deps.append(alloc, final_hashes[w]);
                        }
                    }
                    continue;
                }
                const w = directCalleeIdx(mod, ins) orelse continue;
                if (scc_id[w] != ci) try ext_deps.append(alloc, final_hashes[w]);
            }
        }
        std.mem.sort(u64, ext_deps.items, {}, std.sort.asc(u64));
        var uniq_len: usize = 0;
        for (ext_deps.items) |dv| {
            if (uniq_len == 0 or ext_deps.items[uniq_len - 1] != dv) {
                ext_deps.items[uniq_len] = dv;
                uniq_len += 1;
            }
        }
        const deps = ext_deps.items[0..uniq_len];

        if (comp.len == 1) {
            const u = comp[0];
            if (deps.len == 0) {
                final_hashes[u] = local_hashes[u];
            } else {
                var h = std.crypto.hash.sha2.Sha256.init(.{});
                h.update("tsfg-r05-fn-dep-v1\x00");
                hashInt(&h, u64, local_hashes[u]);
                hashInt(&h, u32, @intCast(deps.len));
                for (deps) |dv| hashInt(&h, u64, dv);
                var dig: [32]u8 = undefined;
                h.final(&dig);
                final_hashes[u] = std.mem.readInt(u64, dig[0..8], .big);
            }
        } else {
            comp_locals.clearRetainingCapacity();
            for (comp) |u| try comp_locals.append(alloc, local_hashes[u]);
            std.mem.sort(u64, comp_locals.items, {}, std.sort.asc(u64));
            var sh = std.crypto.hash.sha2.Sha256.init(.{});
            sh.update("tsfg-r05-fn-scc-v1\x00");
            hashInt(&sh, u32, @intCast(comp_locals.items.len));
            for (comp_locals.items) |lh| hashInt(&sh, u64, lh);
            hashInt(&sh, u32, @intCast(deps.len));
            for (deps) |dv| hashInt(&sh, u64, dv);
            var sdig: [32]u8 = undefined;
            sh.final(&sdig);
            for (comp) |u| {
                var h = std.crypto.hash.sha2.Sha256.init(.{});
                h.update("tsfg-r05-fn-dep-v1\x00");
                hashInt(&h, u64, local_hashes[u]);
                h.update(&sdig);
                var dig: [32]u8 = undefined;
                h.final(&dig);
                final_hashes[u] = std.mem.readInt(u64, dig[0..8], .big);
            }
        }
    }
    return final_hashes[fn_idx];
}

/// Compute normalized 64-bit `fnSemanticHash` (first 8 bytes of SHA-256, big-endian) over an
/// R05 bytecode function's semantics, including a deterministic Tarjan-SCC transitive fold over
/// direct/method/hot/closure callees, stripping `SourceSpan`, `DecodedOp.aux`, `debug_lines`,
/// `debug_files`, `fn.name`, `fn.function_id`, and `module_id`, while dereferencing `const_pool_*`
/// literals so edits to comments, whitespace, line numbers, or unrelated functions leave every
/// unchanged function's hash bit-identical.
pub fn computeFnSemanticHash(mod: *const bc.VerifiedModule, fn_idx: u32) u64 {
    if (fn_idx >= mod.functions.len) return 0;
    // Fast path: leaf function with zero internal callees avoids any scratch arena setup.
    var has_callee = false;
    for (mod.functions[fn_idx].unfused_ops) |ins| {
        if (opHasAnyCallee(mod, ins)) {
            has_callee = true;
            break;
        }
    }
    if (!has_callee) return computeLocalFnSemanticHash(mod, fn_idx);

    var stack_buf: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&stack_buf);
    if (computeFnSemanticHashWithAlloc(mod, fn_idx, fba.allocator())) |h| {
        return h;
    } else |_| {
        return computeFnSemanticHashWithAlloc(mod, fn_idx, std.heap.smp_allocator) catch computeLocalFnSemanticHash(mod, fn_idx);
    }
}

pub const UnboxedFnMeta = struct {
    unboxed_fn: ?TsfgUnboxedNativeFn = null,
    semantic_hash: u64 = 0,
    scalar_arg_count: u16 = 0,
    vreg_arg_count: u16 = 0,
    vreg_ret_slots: u8 = 0,
    ret_tag: ?vm.ValTag = null,
};

fn vecKindToValTag(kind: u8) ?vm.ValTag {
    return switch (kind) {
        0 => .vec2f,
        1 => .vec3f,
        2 => .vec4f,
        3 => .quatf,
        4 => .mat4f,
        else => null,
    };
}

/// Infer a uniform static return `ValTag` from a verified function's unfused ops when every
/// `.ret` site produces the exact same known tag (used by unboxed `VM -> AOT` calls to write
/// exact caller tags with zero `TsfgVal` boxing). Returns `null` when ambiguous.
pub fn inferUniformRetTag(mod: *const bc.VerifiedModule, fn_idx: u32) ?vm.ValTag {
    if (fn_idx >= mod.functions.len) return null;
    const f = &mod.functions[fn_idx];
    if (f.reg_count > 256) return null;
    var state: [256]u8 = @splat(0); // 0 = unset, 1 = exact, 2 = conflict
    var rtags: [256]vm.ValTag = @splat(.@"undefined");
    const vec_math = @import("../core/vec-math.zig");

    for (f.unfused_ops) |ins| {
        const op_e: bc.Op = std.enums.fromInt(bc.Op, ins.op) orelse {
            if (ins.dst < 256) state[ins.dst] = 2;
            continue;
        };
        if (op_e == .ret or op_e == .br or op_e == .cond_br or op_e == .fuel or op_e == .nop or
            op_e == .global_set or op_e == .field_set or op_e == .array_set or op_e == .array_resize or
            op_e == .env_set or op_e == .map_set or op_e == .set_add or op_e == .span_set or
            op_e == .scratch_rewind or op_e == .scratch_span_set or op_e == .byte_view_release or
            op_e == .gc_safepoint or op_e == .mark_uninit or op_e == .mark_init or op_e == .check_init or
            op_e == .console_log or op_e == .throw_exc or op_e == .unreachable_trap)
        {
            continue;
        }
        if (ins.dst >= 256) continue;
        const produced: ?vm.ValTag = switch (op_e) {
            .const_i32, .add_i32, .sub_i32, .mul_i32, .div_i32, .rem_i32, .neg_i32,
            .bit_and, .bit_or, .bit_xor, .bit_not, .shl_i32, .shr_i32, .ushr_i32,
            .narrow_i32, .get_type_id, .str_len, .str_char_code_at, .str_view_len,
            .array_push, .map_size, .set_size,
            => .i32,
            .const_u32, .div_u32, .rem_u32, .str_view_byte_at, .scratch_span_len, .scratch_write => .u32,
            .const_i64, .add_i64, .sub_i64, .mul_i64, .div_i64, .rem_i64, .shl_i64, .shr_i64, .ushr_i64 => .i64,
            .const_u64, .div_u64, .rem_u64 => .u64,
            .const_f32, .add_f32, .sub_f32, .mul_f32, .div_f32, .rem_f32, .neg_f32, .f32_round, .vec_field_get => .f32,
            .const_f64, .add_f64, .sub_f64, .mul_f64, .div_f64, .neg_f64 => .f64,
            .const_bool, .bool_not, .strict_eq,
            .lt_i32, .le_i32, .gt_i32, .ge_i32,
            .lt_f64, .le_f64, .gt_f64, .ge_f64,
            .lt_i64, .le_i64, .gt_i64, .ge_i64,
            .lt_u32, .le_u32, .gt_u32, .ge_u32,
            .lt_u64, .le_u64, .gt_u64, .ge_u64,
            .lt_f32, .le_f32, .gt_f32, .ge_f32,
            .map_has, .map_delete, .set_has, .set_delete, .instanceof_op,
            => .bool,
            .const_undef => .@"undefined",
            .const_null => .@"null",
            .const_str, .str_concat, .str_slice, .str_to_string, .str_to_case, .typeof_op => .string,
            .new_obj, .new_obj_dyn => .ref,
            .array_new, .collection_entries => .array,
            .map_new => .map,
            .set_new => .set,
            .make_closure => .closure,
            .int_wrap => switch (ins.imm32) {
                8, 16, 32 => .i32,
                -8, -16, -32 => .u32,
                64 => .i64,
                -64 => .u64,
                else => null,
            },
            .vec_op => blk: {
                const base_op: u8 = @intCast(ins.imm32 & 0xFF);
                const kind: u8 = @intCast((ins.imm32 >> 8) & 0xFF);
                break :blk switch (base_op) {
                    vec_math.VEC_OP_VEC2F => .vec2f,
                    vec_math.VEC_OP_VEC3F, vec_math.VEC_OP_QUAT_ROTATE_VEC3 => .vec3f,
                    vec_math.VEC_OP_VEC4F, vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 => .vec4f,
                    vec_math.VEC_OP_QUATF_IDENTITY, vec_math.VEC_OP_QUATF_FROM_AXIS_ANGLE, vec_math.VEC_OP_QUAT_MUL, vec_math.VEC_OP_QUAT_SLERP => .quatf,
                    vec_math.VEC_OP_MAT4F_IDENTITY, vec_math.VEC_OP_MAT4F_PERSPECTIVE, vec_math.VEC_OP_MAT4F_TRS, vec_math.VEC_OP_MAT4_MUL, vec_math.VEC_OP_MAT4_TRANSPOSE => .mat4f,
                    vec_math.VEC_OP_DOT, vec_math.VEC_OP_LENGTH, vec_math.VEC_OP_LENGTH_SQ => .f32,
                    vec_math.VEC_OP_ADD, vec_math.VEC_OP_SUB, vec_math.VEC_OP_MUL, vec_math.VEC_OP_SCALE, vec_math.VEC_OP_CROSS, vec_math.VEC_OP_NORMALIZE, vec_math.VEC_OP_LERP, vec_math.VEC_OP_CLAMP => vecKindToValTag(kind),
                    else => null,
                };
            },
            .mov => if (ins.a < 256 and state[ins.a] == 1) rtags[ins.a] else null,
            else => null,
        };
        if (produced) |pt| {
            if (state[ins.dst] == 0) {
                state[ins.dst] = 1;
                rtags[ins.dst] = pt;
            } else if (state[ins.dst] == 1 and rtags[ins.dst] != pt) {
                state[ins.dst] = 2;
            }
        } else {
            state[ins.dst] = 2;
        }
    }

    var ret_seen = false;
    var ret_tag: vm.ValTag = .@"undefined";
    for (f.unfused_ops) |ins| {
        const op_e: bc.Op = std.enums.fromInt(bc.Op, ins.op) orelse continue;
        if (op_e != .ret) continue;
        const cur_t: vm.ValTag = if (ins.a == 0xFFFF)
            .@"undefined"
        else if (ins.a < 256 and state[ins.a] == 1)
            rtags[ins.a]
        else
            return null;
        if (!ret_seen) {
            ret_seen = true;
            ret_tag = cur_t;
        } else if (ret_tag != cur_t) {
            return null;
        }
    }
    return if (ret_seen) ret_tag else null;
}

/// Bit 31 tags global engine cell IDs stored in closure headers (`cl_obj.scalars[0]`).
pub const GLOBAL_CELL_TAG_BIT: u32 = 0x8000_0000;
pub const GLOBAL_CELL_ID_MASK: u32 = 0x7FFF_FFFF;

/// Non-overlapping monotonic cell-ID spaces within a `TsfgEngine`:
///   - `0x0000_0000 .. 0x0FFF_FFFF`: Static AOT bootstrap (`tsfg_aot_bootstrap`) & R09 base slots
///   - `0x1000_0000 .. 0x1FFF_FFFF`: Dynamic ad-hoc closures / runtime-registered cells
///   - `0x2000_0000 .. 0x2FFF_FFFF`: Dynamic AOT `hot-dll`/`hot-so` modules
///   - `0x3000_0000 .. 0x6FFF_FFFF`: Loaded VM `.tbc` modules
pub const DYNAMIC_CELL_BASE: u32 = 0x1000_0000;
pub const AOT_MODULE_CELL_BASE: u32 = 0x2000_0000;
pub const VM_MODULE_CELL_BASE: u32 = 0x3000_0000;
pub const CELL_ID_LIMIT: u32 = 0x7000_0000;

pub const TierKind = enum(u8) {
    vm = 0,
    aot = 1,
};

pub const CrossTierFnCell = struct {
    fn_id: u32,
    tier: TierKind,
    module_id: u32 = 0,
    local_fn_idx: u32 = 0,
    vm_mod: ?*const bc.VerifiedModule = null,
    vm_inst: ?*vm.VmInstance = null,
    aot_fn_ptr: ?TsfgHotNativeFn = null,
    unboxed_fn: ?TsfgUnboxedNativeFn = null,
    semantic_hash: u64 = 0,
    scalar_arg_count: u16 = 0,
    vreg_arg_count: u16 = 0,
    vreg_ret_slots: u8 = 0,
    ret_tag: ?vm.ValTag = null,
    global_block_idx: u32 = 0,
    env_param_shift: bool = false,
    param_count: u16 = 0,
    sig_hash: [32]u8 = @splat(0),
    active: bool = true,
};

pub const ModuleRegistration = struct {
    module_id: u32,
    cell_base: u32,
    fn_count: u32,
    global_block: *ModuleGlobalBlock,
};

pub const ModuleCellRange = struct {
    module_id: u32,
    tier: TierKind,
    cell_base: u32,
    fn_count: u32,
    global_block_idx: u32,
    vm_mod: ?*const bc.VerifiedModule = null,
    vm_inst: ?*vm.VmInstance = null,
};

/// Engine-wide unified function-cell & module-global registry owned by `TsfgEngine`.
pub const CrossTierRegistry = struct {
    allocator: std.mem.Allocator,
    globals: ModuleGlobalTable,
    cells: std.AutoHashMapUnmanaged(u32, CrossTierFnCell) = .empty,
    modules: std.AutoHashMapUnmanaged(u32, ModuleCellRange) = .empty,
    /// Reverse index from `(VerifiedModule ptr, local_fn_idx)` -> global `fn_id` for O(1) closure registration.
    vm_fn_lookup: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    next_module_id: u32 = 1,
    next_dynamic_cell_id: u32 = DYNAMIC_CELL_BASE,
    next_aot_cell_base: u32 = AOT_MODULE_CELL_BASE,
    next_vm_cell_base: u32 = VM_MODULE_CELL_BASE,
    generation: u64 = 1,

    pub fn init(allocator: std.mem.Allocator) !CrossTierRegistry {
        const globals = try ModuleGlobalTable.init(allocator);
        return .{
            .allocator = allocator,
            .globals = globals,
        };
    }

    pub fn attachGcHooks(self: *CrossTierRegistry, gen_gc: *gc.GenGc) !void {
        try self.globals.attachGcHook(gen_gc);
    }

    pub fn deinit(self: *CrossTierRegistry, gen_gc: ?*gc.GenGc) void {
        self.cells.deinit(self.allocator);
        self.modules.deinit(self.allocator);
        self.vm_fn_lookup.deinit(self.allocator);
        self.globals.deinit(gen_gc);
        self.cells = .empty;
        self.modules = .empty;
        self.vm_fn_lookup = .empty;
    }

    inline fn vmFnKey(mod_ptr: *const bc.VerifiedModule, local_fn_idx: u32) u64 {
        const ptr_bits: u64 = @intFromPtr(mod_ptr);
        return (ptr_bits *% 0x9e3779b97f4a7c15) ^ (@as(u64, local_fn_idx) *% 0xbf58476d1ce4e5b9);
    }

    fn allocModuleId(self: *CrossTierRegistry) u32 {
        const id = self.next_module_id;
        self.next_module_id +|= 1;
        return id;
    }

    /// Inspect a verified bytecode function to determine whether register `r0` carries a
    /// compiler-synthesized lexical environment pointer (`parentEnvReg == 0`).
    pub fn fnExpectsEnvParam(f: *const bc.VerifiedFunction) bool {
        if (f.param_count == 0) return false;
        const op_env_get = @intFromEnum(bc.Op.env_get);
        const op_env_set = @intFromEnum(bc.Op.env_set);
        const op_env_new = @intFromEnum(bc.Op.env_new);
        const op_make_closure = @intFromEnum(bc.Op.make_closure);
        for (f.unfused_ops, 0..) |ins, pc| {
            if (ins.op == op_env_get and ins.a == 0) return true;
            if (ins.op == op_env_set and ins.a == 0) return true;
            if (ins.op == op_make_closure and ins.a == 0) return true;
            if (ins.op == op_env_new and ins.b == 0 and (pc == 1 or ins.imm32 != 0)) return true;
        }
        return false;
    }

    fn findCollisionEnd(self: *const CrossTierRegistry, base: u32, count: u32) ?u32 {
        const end = base +| count;
        var max_end: u32 = 0;
        var mod_it = self.modules.valueIterator();
        while (mod_it.next()) |m| {
            const m_span = @max(m.fn_count, 1);
            const m_end = m.cell_base +| m_span;
            if (base < m_end and m.cell_base < end) {
                if (m_end > max_end) max_end = m_end;
            }
        }
        if (max_end > base) return max_end;
        const cell_count = self.cells.count();
        if (cell_count == 0) return null;
        if (cell_count < count) {
            var cell_it = self.cells.keyIterator();
            while (cell_it.next()) |k| {
                const cid = k.*;
                if (cid >= base and cid < end) {
                    const next_end = cid +| 1;
                    if (next_end > max_end) max_end = next_end;
                }
            }
        } else {
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                if (self.cells.contains(base + i)) {
                    max_end = base + i + 1;
                }
            }
        }
        return if (max_end > base) max_end else null;
    }

    /// Reserve a collision-free `[base, base + max(fn_count, 1))` cell range inside `[floor, ceiling)`.
    /// Never overwrites live module ranges or cells on wrap-around and returns `error.CellRangeExhausted`
    /// if the partition cannot satisfy `fn_count`.
    pub fn reserveRange(self: *const CrossTierRegistry, cursor: *u32, floor: u32, ceiling: u32, fn_count: u32) !u32 {
        if (ceiling <= floor) return error.CellRangeExhausted;
        const capacity = ceiling - floor;
        const effective_count = @max(fn_count, 1);
        if (effective_count > capacity) return error.CellRangeExhausted;
        const pad_span = std.math.add(u32, effective_count, 16) catch effective_count;
        const step_span = @min(pad_span, capacity);

        var start = cursor.*;
        if (start < floor or start >= ceiling or ceiling - start < effective_count) {
            start = floor;
        }
        var candidate = start;
        var wrapped = false;
        while (true) {
            if (ceiling - candidate >= effective_count) {
                if (self.findCollisionEnd(candidate, effective_count)) |coll_end| {
                    if (coll_end >= ceiling or ceiling - coll_end < effective_count) {
                        if (wrapped) return error.CellRangeExhausted;
                        wrapped = true;
                        candidate = floor;
                    } else {
                        candidate = coll_end;
                    }
                    if (wrapped and candidate >= start) return error.CellRangeExhausted;
                    continue;
                }
                const next = candidate +| step_span;
                cursor.* = if (next >= ceiling) floor else next;
                return candidate;
            }
            if (wrapped) return error.CellRangeExhausted;
            wrapped = true;
            candidate = floor;
            if (candidate >= start) return error.CellRangeExhausted;
        }
    }

    pub fn bumpGeneration(self: *CrossTierRegistry) void {
        self.generation +%= 1;
        if (self.generation == 0) self.generation = 1;
    }

    pub fn lookup(self: *const CrossTierRegistry, raw_fn_id: u32) ?CrossTierFnCell {
        const clean_id = raw_fn_id & GLOBAL_CELL_ID_MASK;
        const cell = self.cells.get(clean_id) orelse return null;
        if (!cell.active) return null;
        return cell;
    }

    pub fn lookupPtr(self: *CrossTierRegistry, raw_fn_id: u32) ?*CrossTierFnCell {
        const clean_id = raw_fn_id & GLOBAL_CELL_ID_MASK;
        const cell = self.cells.getPtr(clean_id) orelse return null;
        if (!cell.active) return null;
        return cell;
    }

    /// Register or update a single AOT native function cell at explicit `fn_id`
    /// (used by `tsfg_rt_register_hot_native`, `tsfg_aot_bootstrap`, and `loadHotLibraryEx`).
    pub fn registerAotCell(
        self: *CrossTierRegistry,
        raw_fn_id: u32,
        fn_ptr: ?TsfgHotNativeFn,
        module_id: u32,
        local_fn_idx: u32,
        global_block_idx: u32,
        env_param_shift: bool,
        param_count: u16,
    ) !void {
        const clean_id = raw_fn_id & GLOBAL_CELL_ID_MASK;
        const fp = fn_ptr orelse {
            if (self.cells.remove(clean_id)) {
                self.bumpGeneration();
            }
            return;
        };
        if (self.cells.getPtr(clean_id)) |existing| {
            if (existing.active and
                existing.tier == .aot and
                existing.aot_fn_ptr == fp and
                existing.module_id == module_id and
                existing.local_fn_idx == local_fn_idx and
                existing.global_block_idx == global_block_idx and
                existing.env_param_shift == env_param_shift and
                existing.param_count == param_count)
            {
                return;
            }
        }
        try self.cells.put(self.allocator, clean_id, .{
            .fn_id = clean_id,
            .tier = .aot,
            .module_id = module_id,
            .local_fn_idx = local_fn_idx,
            .vm_mod = null,
            .vm_inst = null,
            .aot_fn_ptr = fp,
            .global_block_idx = global_block_idx,
            .env_param_shift = env_param_shift,
            .param_count = param_count,
            .active = true,
        });
        self.bumpGeneration();
    }

    /// Register or update an AOT native function cell with optional zero-marshaling unboxed
    /// entrypoint (`__tsfg_ub_*`) and normalized `fnSemanticHash` metadata.
    pub fn registerAotCellUnboxed(
        self: *CrossTierRegistry,
        raw_fn_id: u32,
        fn_ptr: ?TsfgHotNativeFn,
        meta: UnboxedFnMeta,
        module_id: u32,
        local_fn_idx: u32,
        global_block_idx: u32,
        env_param_shift: bool,
        param_count: u16,
    ) !void {
        if (!isValidVregRetSlots(meta.vreg_ret_slots)) return error.InvalidVregRetSlots;
        const clean_id = raw_fn_id & GLOBAL_CELL_ID_MASK;
        if (fn_ptr == null and meta.unboxed_fn == null) {
            if (self.cells.remove(clean_id)) self.bumpGeneration();
            return;
        }
        try self.cells.put(self.allocator, clean_id, .{
            .fn_id = clean_id,
            .tier = .aot,
            .module_id = module_id,
            .local_fn_idx = local_fn_idx,
            .vm_mod = null,
            .vm_inst = null,
            .aot_fn_ptr = fn_ptr,
            .unboxed_fn = meta.unboxed_fn,
            .semantic_hash = meta.semantic_hash,
            .scalar_arg_count = meta.scalar_arg_count,
            .vreg_arg_count = meta.vreg_arg_count,
            .vreg_ret_slots = meta.vreg_ret_slots,
            .ret_tag = meta.ret_tag,
            .global_block_idx = global_block_idx,
            .env_param_shift = env_param_shift,
            .param_count = param_count,
            .active = true,
        });
        self.bumpGeneration();
    }

    /// Attach or update unboxed metadata on an existing cell without altering its tier or boxed target.
    pub fn setCellUnboxedMeta(self: *CrossTierRegistry, raw_fn_id: u32, meta: UnboxedFnMeta) !void {
        if (!isValidVregRetSlots(meta.vreg_ret_slots)) return error.InvalidVregRetSlots;
        const cell = self.lookupPtr(raw_fn_id) orelse return error.CellNotFound;
        cell.unboxed_fn = meta.unboxed_fn;
        cell.semantic_hash = meta.semantic_hash;
        cell.scalar_arg_count = meta.scalar_arg_count;
        cell.vreg_arg_count = meta.vreg_arg_count;
        cell.vreg_ret_slots = meta.vreg_ret_slots;
        cell.ret_tag = meta.ret_tag;
        self.bumpGeneration();
    }

    /// Register a single VM bytecode function cell at explicit `fn_id`.
    pub fn registerVmCell(
        self: *CrossTierRegistry,
        raw_fn_id: u32,
        module_id: u32,
        vm_mod: *const bc.VerifiedModule,
        vm_inst: *vm.VmInstance,
        local_fn_idx: u32,
        global_block_idx: u32,
        env_param_shift: bool,
    ) !void {
        if (local_fn_idx >= vm_mod.functions.len) return error.InvalidFunctionIndex;
        const clean_id = raw_fn_id & GLOBAL_CELL_ID_MASK;
        const f = &vm_mod.functions[local_fn_idx];
        try self.cells.put(self.allocator, clean_id, .{
            .fn_id = clean_id,
            .tier = .vm,
            .module_id = module_id,
            .local_fn_idx = local_fn_idx,
            .vm_mod = vm_mod,
            .vm_inst = vm_inst,
            .aot_fn_ptr = null,
            .global_block_idx = global_block_idx,
            .env_param_shift = env_param_shift,
            .param_count = f.param_count,
            .sig_hash = f.sig_hash,
            .active = true,
        });
        try self.vm_fn_lookup.put(self.allocator, vmFnKey(vm_mod, local_fn_idx), clean_id);
        self.bumpGeneration();
    }

    /// Allocate a monotonic engine-wide `cell_base` range + isolated (or shared) `ModuleGlobalBlock`
    /// for a loaded VM `.tbc` module, bind `vm_inst.cell_base` & `vm_inst.shared_globals`, and
    /// register every function `0..vm_mod.functions.len-1` in `CrossTierRegistry`.
    pub fn registerVmModule(
        self: *CrossTierRegistry,
        vm_mod: *const bc.VerifiedModule,
        vm_inst: *vm.VmInstance,
        shared_block_opt: ?*ModuleGlobalBlock,
        module_name: []const u8,
    ) !ModuleRegistration {
        const fn_count: u32 = @intCast(vm_mod.functions.len);
        const cell_base = try self.reserveRange(&self.next_vm_cell_base, VM_MODULE_CELL_BASE, CELL_ID_LIMIT, fn_count);
        const mod_id = self.allocModuleId();

        const gblock = if (shared_block_opt) |sb| blk: {
            try sb.ensureCapacitySlots(self.allocator, vm_mod.global_count);
            if (sb.block_idx != 0) sb.refcount +|= 1;
            break :blk sb;
        } else try self.globals.allocBlock(vm_mod.global_count, vm_mod.module_id, module_name);
        var module_registered = false;
        errdefer if (!module_registered) self.globals.releaseBlock(gblock.block_idx);

        // Bind VM instance to engine-wide cell base & shared ModuleGlobalBlock!
        vm_inst.cell_base = cell_base;
        vm_inst.has_engine_cell_base = true;
        vm_inst.shared_globals = gblock;

        try self.modules.put(self.allocator, mod_id, .{
            .module_id = mod_id,
            .tier = .vm,
            .cell_base = cell_base,
            .fn_count = fn_count,
            .global_block_idx = gblock.block_idx,
            .vm_mod = vm_mod,
            .vm_inst = vm_inst,
        });
        module_registered = true;
        errdefer self.unregisterModule(mod_id);

        for (0..vm_mod.functions.len) |i| {
            const local_idx: u32 = @intCast(i);
            const cid = cell_base + local_idx;
            const expects_env = fnExpectsEnvParam(&vm_mod.functions[local_idx]);
            try self.registerVmCell(cid, mod_id, vm_mod, vm_inst, local_idx, gblock.block_idx, expects_env);
        }

        return .{
            .module_id = mod_id,
            .cell_base = cell_base,
            .fn_count = fn_count,
            .global_block = gblock,
        };
    }

    /// Bind a companion VM `.tbc` module onto an EXISTING AOT module's `cell_base` and
    /// `ModuleGlobalBlock` (used for `@interpreted` functions and `"vm"` `.tpkg` companion bytecode).
    /// Any slot `cell_base + i` NOT already occupied by an `.aot` function is registered as `.vm`!
    /// Existing `.aot` slots remain `.aot` (with `env_param_shift`/`param_count`/`sig_hash` populated
    /// from companion metadata) so VM -> AOT calls route natively through `vmToAotThunk`!
    pub fn bindCompanionVmModule(
        self: *CrossTierRegistry,
        aot_cell_base: u32,
        global_block: *ModuleGlobalBlock,
        vm_mod: *const bc.VerifiedModule,
        vm_inst: *vm.VmInstance,
    ) !ModuleRegistration {
        const mod_id = self.allocModuleId();
        const fn_count: u32 = @intCast(vm_mod.functions.len);
        try global_block.ensureCapacitySlots(self.allocator, vm_mod.global_count);
        if (global_block.block_idx != 0) global_block.refcount +|= 1;
        var module_registered = false;
        errdefer if (!module_registered) self.globals.releaseBlock(global_block.block_idx);

        vm_inst.cell_base = aot_cell_base;
        vm_inst.has_engine_cell_base = true;
        vm_inst.shared_globals = global_block;

        try self.modules.put(self.allocator, mod_id, .{
            .module_id = mod_id,
            .tier = .vm,
            .cell_base = aot_cell_base,
            .fn_count = fn_count,
            .global_block_idx = global_block.block_idx,
            .vm_mod = vm_mod,
            .vm_inst = vm_inst,
        });
        module_registered = true;
        errdefer self.unregisterModule(mod_id);

        for (0..vm_mod.functions.len) |i| {
            const local_idx: u32 = @intCast(i);
            const cid = aot_cell_base + local_idx;
            const f = &vm_mod.functions[local_idx];
            const expects_env = fnExpectsEnvParam(f);
            if (self.cells.getPtr(cid)) |existing| {
                if (existing.active and existing.tier == .aot) {
                    existing.env_param_shift = expects_env;
                    existing.param_count = f.param_count;
                    existing.sig_hash = f.sig_hash;
                    continue;
                }
            }
            try self.registerVmCell(cid, mod_id, vm_mod, vm_inst, local_idx, global_block.block_idx, expects_env);
        }

        return .{
            .module_id = mod_id,
            .cell_base = aot_cell_base,
            .fn_count = fn_count,
            .global_block = global_block,
        };
    }

    /// Reserve an AOT module's registration with explicit or auto-allocated `cell_base` & `ModuleGlobalBlock`.
    pub fn registerAotModule(
        self: *CrossTierRegistry,
        explicit_cell_base: ?u32,
        fn_count: u32,
        explicit_block_idx: ?u32,
        global_count: usize,
        module_key: ?[32]u8,
        module_name: []const u8,
    ) !ModuleRegistration {
        const cell_base = if (explicit_cell_base) |ecb|
            ecb
        else
            try self.reserveRange(&self.next_aot_cell_base, AOT_MODULE_CELL_BASE, VM_MODULE_CELL_BASE, fn_count);
        const mod_id = self.allocModuleId();
        const gblock = if (explicit_block_idx) |bidx|
            try self.globals.ensureBlockAtIndex(bidx, global_count, module_key, module_name)
        else
            try self.globals.allocBlock(global_count, module_key, module_name);
        errdefer self.globals.releaseBlock(gblock.block_idx);

        try self.modules.put(self.allocator, mod_id, .{
            .module_id = mod_id,
            .tier = .aot,
            .cell_base = cell_base,
            .fn_count = fn_count,
            .global_block_idx = gblock.block_idx,
        });

        return .{
            .module_id = mod_id,
            .cell_base = cell_base,
            .fn_count = fn_count,
            .global_block = gblock,
        };
    }

    /// Register or reuse a dynamic VM bytecode closure cell (e.g. from a patched module without a `cell_base`).
    /// Associates the cell with its owning registered `module_id` so `unregisterModule` purges it cleanly.
    pub fn registerOrReuseVmClosure(
        self: *CrossTierRegistry,
        vm_mod: *const bc.VerifiedModule,
        vm_inst: ?*vm.VmInstance,
        local_fn_idx: u32,
        global_block_idx: u32,
    ) !u32 {
        if (local_fn_idx >= vm_mod.functions.len) return error.InvalidFunctionIndex;
        const key = vmFnKey(vm_mod, local_fn_idx);
        if (self.vm_fn_lookup.get(key)) |existing_id| {
            if (self.cells.get(existing_id)) |c| {
                if (c.active and c.vm_mod == vm_mod and c.local_fn_idx == local_fn_idx) {
                    return existing_id;
                }
            }
        }
        var owner_mod_id: u32 = 0;
        var eff_inst = vm_inst;
        var eff_gblock = global_block_idx;
        var mod_it = self.modules.valueIterator();
        while (mod_it.next()) |m| {
            if (m.vm_mod == vm_mod or (vm_inst != null and m.vm_inst == vm_inst)) {
                owner_mod_id = m.module_id;
                if (eff_inst == null) eff_inst = m.vm_inst;
                if (eff_gblock == 0) eff_gblock = m.global_block_idx;
                break;
            }
        }
        const cid = try self.allocDynamicCellId();
        const f = &vm_mod.functions[local_fn_idx];
        try self.cells.put(self.allocator, cid, .{
            .fn_id = cid,
            .tier = .vm,
            .module_id = owner_mod_id,
            .local_fn_idx = local_fn_idx,
            .vm_mod = vm_mod,
            .vm_inst = eff_inst,
            .aot_fn_ptr = null,
            .global_block_idx = eff_gblock,
            .env_param_shift = fnExpectsEnvParam(f),
            .param_count = f.param_count,
            .sig_hash = f.sig_hash,
            .active = true,
        });
        errdefer _ = self.cells.remove(cid);
        try self.vm_fn_lookup.put(self.allocator, key, cid);
        self.bumpGeneration();
        return cid;
    }

    /// Register a dynamic standalone AOT function cell and return its monotonic engine-wide ID.
    pub fn registerDynamicAotCell(
        self: *CrossTierRegistry,
        fn_ptr: TsfgHotNativeFn,
        global_block_idx: u32,
        env_param_shift: bool,
        param_count: u16,
    ) !u32 {
        const cid = try self.allocDynamicCellId();
        try self.registerAotCell(cid, fn_ptr, 0, 0, global_block_idx, env_param_shift, param_count);
        return cid;
    }

    fn allocDynamicCellId(self: *CrossTierRegistry) !u32 {
        const span = AOT_MODULE_CELL_BASE - DYNAMIC_CELL_BASE;
        var candidate = self.next_dynamic_cell_id;
        if (candidate < DYNAMIC_CELL_BASE or candidate >= AOT_MODULE_CELL_BASE) {
            candidate = DYNAMIC_CELL_BASE;
        }
        var probes: u32 = 0;
        while (probes < span) : (probes += 1) {
            if (!self.cells.contains(candidate)) {
                const next = candidate + 1;
                self.next_dynamic_cell_id = if (next >= AOT_MODULE_CELL_BASE) DYNAMIC_CELL_BASE else next;
                return candidate;
            }
            candidate += 1;
            if (candidate >= AOT_MODULE_CELL_BASE) candidate = DYNAMIC_CELL_BASE;
        }
        return error.CellIdExhausted;
    }

    /// Rebind an already-registered module's `ModuleGlobalBlock` at resolution time (e.g. when a
    /// static module loads after a `.tpak` archive was mounted), atomically updating `vm_inst.shared_globals`,
    /// cell `global_block_idx`, and block refcounts without mutating globals during execution.
    pub fn rebindModuleGlobals(self: *CrossTierRegistry, module_id: u32, new_block_idx: u32) !void {
        if (module_id == 0) return;
        const range_ptr = self.modules.getPtr(module_id) orelse return;
        if (range_ptr.global_block_idx == new_block_idx) return;
        const new_block = self.globals.blockByIndex(new_block_idx) orelse return error.InvalidGlobalBlock;
        if (range_ptr.vm_mod) |vm_mod| {
            try new_block.ensureCapacitySlots(self.allocator, vm_mod.global_count);
        }
        const old_block_idx = range_ptr.global_block_idx;
        if (new_block_idx != 0) new_block.refcount +|= 1;
        range_ptr.global_block_idx = new_block_idx;
        if (range_ptr.vm_inst) |inst| {
            inst.shared_globals = new_block;
        }
        var it = self.cells.valueIterator();
        while (it.next()) |c| {
            if (c.module_id == module_id) {
                c.global_block_idx = new_block_idx;
            }
        }
        if (old_block_idx != 0) {
            self.globals.releaseBlock(old_block_idx);
        }
        self.bumpGeneration();
    }

    /// Unregister all cells owned by `module_id` (including dynamic VM closure cells referencing
    /// its `VerifiedModule`/`VmInstance`) and release its `ModuleGlobalBlock` reference.
    pub fn unregisterModule(self: *CrossTierRegistry, module_id: u32) void {
        if (module_id == 0) return;
        const range = self.modules.fetchRemove(module_id) orelse return;
        const info = range.value;
        while (true) {
            var batch: [64]u32 = undefined;
            var n: usize = 0;
            var it = self.cells.valueIterator();
            while (it.next()) |c| {
                const owned = (c.module_id == module_id) or
                    (info.vm_mod != null and c.vm_mod == info.vm_mod) or
                    (info.vm_inst != null and c.vm_inst == info.vm_inst);
                if (owned) {
                    batch[n] = c.fn_id;
                    n += 1;
                    if (n == batch.len) break;
                }
            }
            if (n == 0) break;
            for (batch[0..n]) |cid| {
                if (self.cells.fetchRemove(cid)) |kv| {
                    if (kv.value.vm_mod) |vm_m| {
                        const k = vmFnKey(vm_m, kv.value.local_fn_idx);
                        if (self.vm_fn_lookup.get(k)) |mapped_id| {
                            if (mapped_id == cid) _ = self.vm_fn_lookup.remove(k);
                        }
                    }
                }
            }
        }
        if (info.vm_inst) |inst| {
            inst.shared_globals = null;
            inst.has_engine_cell_base = false;
            inst.cell_base = 0;
        }
        self.globals.releaseBlock(info.global_block_idx);
        self.bumpGeneration();
    }

    pub fn activeCellCount(self: *const CrossTierRegistry) usize {
        return self.cells.count();
    }
};
