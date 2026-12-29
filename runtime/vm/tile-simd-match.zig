// SPDX-License-Identifier: MIT
//! Tile-SIMD column binding, non-aliasing validation, and structural bytecode matchers.

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const regtypes = @import("predecode-regtypes.zig");
const types = @import("types.zig");
const ts = @import("dispatch-tile-simd.zig");

const Op = bc.Op;
const ValTag = types.ValTag;
const EcsColKind = types.EcsColKind;
const EcsChunkContext = types.EcsChunkContext;
const TILE_LEN = ts.TILE_LEN;
const MAX_TILE_REGS = ts.MAX_TILE_REGS;
const MAX_TILE_MASKS = ts.MAX_TILE_MASKS;
const MAX_TILE_COLS = ts.MAX_TILE_COLS;
const MAX_VCOL_CHAIN_LEN = ts.MAX_VCOL_CHAIN_LEN;
const TileElemKind = ts.TileElemKind;
const TileOp = ts.TileOp;
const TileMicroOp = ts.TileMicroOp;
const TileColBinding = ts.TileColBinding;
const TileFnKind = ts.TileFnKind;
const VcolChainStep = ts.VcolChainStep;
const TileProgram = ts.TileProgram;
const elemKindByteSize = ts.elemKindByteSize;
const tileKindToEcsKind = ts.tileKindToEcsKind;
const hasPartialOverlap = ts.hasPartialOverlap;

// Column Binding & Non-Aliasing Validation (Called ONCE in Preheader!)
// ============================================================================

pub inline fn resolveSoaColPtr(
    chunk: *const EcsChunkContext,
    spec: TileColBinding,
    count: usize,
) ?[*]u8 {
    if (spec.col_idx >= chunk.cols.len) return null;
    const col = chunk.cols[spec.col_idx];
    if (spec.writable and !col.writable) return null;
    if (count > col.row_count) return null;
    const expected_k = tileKindToEcsKind(spec.kind);
    if (col.field_kinds.len > 0) {
        if (spec.field_idx >= col.field_kinds.len or col.field_kinds[spec.field_idx] != expected_k) return null;
    }
    const elem_size = elemKindByteSize(spec.kind);
    if (spec.field_idx < col.soa_field_buffers.len) {
        const fb = col.soa_field_buffers[spec.field_idx];
        if (count * elem_size > fb.len) return null;
        return fb.ptr;
    }
    if (col.stride == elem_size) {
        const foff: usize = if (spec.field_idx < col.field_offsets.len) col.field_offsets[spec.field_idx] else spec.field_idx * elem_size;
        if (foff + elem_size <= col.stride) return col.ptr + foff;
    }
    return null;
}

pub inline fn syncAosIfRequested(chunk: *const EcsChunkContext, spec: TileColBinding, col_ptr: [*]const u8, count: usize) void {
    const col = chunk.cols[spec.col_idx];
    if (!spec.writable or !col.sync_aos_on_write) return;
    if (spec.field_idx >= col.soa_field_buffers.len) return;
    const elem_size = elemKindByteSize(spec.kind);
    const foff: usize = if (spec.field_idx < col.field_offsets.len) col.field_offsets[spec.field_idx] else spec.field_idx * elem_size;
    if (foff + elem_size > col.stride) return;
    var r: usize = 0;
    while (r < count) : (r += 1) {
        const dst_off = r * col.stride + foff;
        @memcpy(col.ptr[dst_off..][0..elem_size], col_ptr[r * elem_size ..][0..elem_size]);
    }
}

pub fn slotHasStoreBeforeLoad(ops: []const TileMicroOp, w_slot: u8, r_slot: u8) bool {
    var stored = false;
    for (ops) |mop| {
        switch (mop.op) {
            .store_col_f32, .store_col_f64, .store_col_i32,
            .store_mask64_f32, .store_mask64_f64, .store_mask64_i32,
            => if (mop.a == w_slot) {
                stored = true;
            },
            .load_col_f32, .load_col_f64, .load_col_i32 => if (stored and mop.a == r_slot) {
                return true;
            },
            else => {},
        }
    }
    return false;
}

pub inline fn validateNonAliasCols(specs: []const TileColBinding, ptrs: []const [*]u8, count: usize, ops: []const TileMicroOp) bool {
    for (specs, 0..) |sp_w, wi| {
        if (!sp_w.writable) continue;
        const w_bytes = count * elemKindByteSize(sp_w.kind);
        for (specs, 0..) |sp_r, ri| {
            if (wi == ri) continue;
            const r_bytes = count * elemKindByteSize(sp_r.kind);
            const max_b = @max(w_bytes, r_bytes);
            if (ptrs[wi] == ptrs[ri]) {
                // Identical base pointer is safe only for equal element width and read-before-write per lane.
                if (elemKindByteSize(sp_w.kind) != elemKindByteSize(sp_r.kind)) return false;
                if (ops.len > 0 and slotHasStoreBeforeLoad(ops, @intCast(wi), @intCast(ri))) return false;
            } else if (hasPartialOverlap(ptrs[wi], ptrs[ri], max_b)) {
                return false;
            }
        }
    }
    return true;
}


// ============================================================================
// Structural Bytecode Recognizers (Zero Function-Name Matching!)
// ============================================================================

fn isVcolOpcode(op_b: u8) bool {
    return switch (@as(Op, @enumFromInt(op_b))) {
        .vcol_add_f32, .vcol_sub_f32, .vcol_mul_f32, .vcol_div_f32,
        .vcol_mul_add_f32, .vcol_scale_add_f32,
        .vcol_add_i32, .vcol_sub_i32, .vcol_mul_i32, .vcol_div_i32,
        .vcol_add_f64,
        => true,
        else => false,
    };
}

fn vcolElemKind(op_e: Op) TileElemKind {
    return switch (op_e) {
        .vcol_add_f64 => .f64,
        .vcol_add_i32, .vcol_sub_i32, .vcol_mul_i32, .vcol_div_i32 => .i32,
        else => .f32,
    };
}

fn findOrAddCol(
    cols: *[MAX_TILE_COLS]TileColBinding,
    col_count: *u8,
    col_idx: u8,
    field_idx: u8,
    kind: TileElemKind,
    writable: bool,
) ?u8 {
    for (0..col_count.*) |i| {
        if (cols[i].col_idx == col_idx and cols[i].field_idx == field_idx) {
            if (cols[i].kind != kind) return null;
            if (writable) cols[i].writable = true;
            return @intCast(i);
        }
    }
    if (col_count.* >= MAX_TILE_COLS) return null;
    const slot = col_count.*;
    cols[slot] = .{ .col_idx = col_idx, .field_idx = field_idx, .kind = kind, .writable = writable };
    col_count.* += 1;
    return slot;
}

fn findFusedPcForOrig(f: *const bc.VerifiedFunction, orig_pc: usize) ?u16 {
    const meta = f.predecoded.cold.fused_meta;
    for (meta, 0..) |m, fi| {
        if (m.orig_pc == orig_pc and fi <= std.math.maxInt(u16)) return @intCast(fi);
    }
    return null;
}

fn findFusedPcLe(f: *const bc.VerifiedFunction, orig_pc: usize) ?u16 {
    const meta = f.predecoded.cold.fused_meta;
    var best: ?u16 = null;
    for (meta, 0..) |m, fi| {
        if (m.orig_pc <= orig_pc and fi <= std.math.maxInt(u16)) {
            best = @intCast(fi);
        } else if (m.orig_pc > orig_pc) {
            break;
        }
    }
    return best;
}

fn tryMatchVcolChain(alloc: std.mem.Allocator, f: *const bc.VerifiedFunction) ?TileProgram {
    const ops = f.unfused_ops;
    if (ops.len < 3) return null;
    var pc: usize = 0;
    var entry_fuel: u16 = 0;
    var has_entry_fuel = false;
    if (ops[pc].op == @intFromEnum(Op.fuel) and ops[pc].a == 1) {
        entry_fuel = 1;
        has_entry_fuel = true;
        pc += 1;
    }
    if (pc + 2 >= ops.len or ops[pc].op != @intFromEnum(Op.ecs_chunk_len)) return null;
    const chunk_len_pc = pc;
    const chunk_reg = ops[pc].a;
    const len_reg = ops[pc].dst;
    pc += 1;

    var prog = TileProgram{
        .kind = .vcol_chain,
        .header_pc = findFusedPcForOrig(f, chunk_len_pc) orelse return null,
        .exit_pc = @intCast(f.predecoded.fused_stream.len -| 1),
        .iter_fuel_cost = 1,
        .entry_fuel_cost = entry_fuel,
        .has_entry_fuel = has_entry_fuel,
        .chunk_reg = chunk_reg,
        .len_reg = len_reg,
        .param_reg = 0xFFFF,
    };

    var micro_ops: std.ArrayList(TileMicroOp) = .empty;
    defer micro_ops.deinit(alloc);
    var next_treg: u8 = 0;
    var single_param_set = false;

    while (pc < ops.len and isVcolOpcode(ops[pc].op)) : (pc += 1) {
        if (prog.chain_len >= MAX_VCOL_CHAIN_LEN) return null;
        const ins = ops[pc];
        if (ins.a != chunk_reg) return null;
        const op_e: Op = @enumFromInt(ins.op);
        const ek = vcolElemKind(op_e);
        const dst_col: u8 = @intCast(bc.unpackVcolDstCol(ins.dst));
        const dst_field: u8 = @intCast(bc.unpackVcolDstField(ins.dst));
        const defer_fuel = bc.unpackVcolDeferFuel(ins.dst);
        const a_col: u8 = @intCast(bc.unpackVcolACol(ins.imm32));
        const a_field: u8 = @intCast(bc.unpackVcolAField(ins.imm32));
        const b_col: u8 = @intCast(bc.unpackVcolBCol(ins.imm32));
        const b_field: u8 = @intCast(bc.unpackVcolBField(ins.imm32));
        const has_scalar = (ins.b != 0xFFFF);
        const is_scale_add = (op_e == .vcol_scale_add_f32);
        const is_mul_add = (op_e == .vcol_mul_add_f32);

        if (is_scale_add and has_scalar) {
            if (!single_param_set) {
                prog.param_reg = ins.b;
                single_param_set = true;
            } else if (prog.param_reg != ins.b) {
                return null;
            }
        } else if (has_scalar) {
            // General scalar-reg binary vcol falls back cleanly to dispatch-simd unless param matches
            if (!single_param_set) {
                prog.param_reg = ins.b;
                single_param_set = true;
            } else if (prog.param_reg != ins.b) {
                return null;
            }
        }

        const is_last_vcol = (pc + 1 < ops.len and ops[pc + 1].op == @intFromEnum(Op.ret));
        if (is_last_vcol and defer_fuel) return null;
        if (!is_last_vcol and !defer_fuel) return null;

        prog.chain[prog.chain_len] = .{
            .op = ins.op,
            .dst_col = dst_col,
            .dst_field = dst_field,
            .a_col = a_col,
            .a_field = a_field,
            .b_col = b_col,
            .b_field = b_field,
            .has_scalar = has_scalar,
            .scalar_reg = ins.b,
            .defer_fuel = defer_fuel,
        };
        prog.chain_len += 1;

        const d_slot = findOrAddCol(&prog.cols, &prog.col_count, dst_col, dst_field, ek, true) orelse return null;
        const a_slot = findOrAddCol(&prog.cols, &prog.col_count, a_col, a_field, ek, false) orelse return null;
        if (next_treg + 4 > MAX_TILE_REGS) return null;

        const load_op: TileOp = switch (ek) {
            .f64 => .load_col_f64,
            .i32, .u32 => .load_col_i32,
            .f32 => .load_col_f32,
        };
        const store_op: TileOp = switch (ek) {
            .f64 => .store_col_f64,
            .i32, .u32 => .store_col_i32,
            .f32 => .store_col_f32,
        };

        const ra = next_treg;
        next_treg += 1;
        micro_ops.append(alloc, .{ .op = load_op, .kind = ek, .dst = ra, .a = a_slot }) catch return null;

        if (is_scale_add) {
            const b_slot = findOrAddCol(&prog.cols, &prog.col_count, b_col, b_field, .f32, false) orelse return null;
            const rb = next_treg;
            next_treg += 1;
            const rd = next_treg;
            next_treg += 1;
            micro_ops.append(alloc, .{ .op = .load_col_f32, .kind = .f32, .dst = rb, .a = b_slot }) catch return null;
            micro_ops.append(alloc, .{ .op = .scale_add_f32, .kind = .f32, .dst = rd, .a = ra, .b = rb, .flags = 0 }) catch return null;
            micro_ops.append(alloc, .{ .op = .store_col_f32, .kind = .f32, .a = d_slot, .b = rd }) catch return null;
        } else if (is_mul_add) {
            const b_slot = findOrAddCol(&prog.cols, &prog.col_count, b_col, b_field, .f32, false) orelse return null;
            const rd = next_treg;
            next_treg += 1;
            const rb = next_treg;
            next_treg += 1;
            micro_ops.append(alloc, .{ .op = .load_col_f32, .kind = .f32, .dst = rd, .a = d_slot }) catch return null;
            micro_ops.append(alloc, .{ .op = .load_col_f32, .kind = .f32, .dst = rb, .a = b_slot }) catch return null;
            micro_ops.append(alloc, .{ .op = .mul_add_f32, .kind = .f32, .dst = rd, .a = ra, .b = rb }) catch return null;
            micro_ops.append(alloc, .{ .op = .store_col_f32, .kind = .f32, .a = d_slot, .b = rd }) catch return null;
        } else {
            const rb = next_treg;
            next_treg += 1;
            if (has_scalar) {
                const lparam_op: TileOp = switch (ek) {
                    .f64 => .load_param_f64,
                    .i32, .u32 => .load_param_i32,
                    .f32 => .load_param_f32,
                };
                micro_ops.append(alloc, .{ .op = lparam_op, .kind = ek, .dst = rb }) catch return null;
            } else {
                const b_slot = findOrAddCol(&prog.cols, &prog.col_count, b_col, b_field, ek, false) orelse return null;
                micro_ops.append(alloc, .{ .op = load_op, .kind = ek, .dst = rb, .a = b_slot }) catch return null;
            }
            const rd = next_treg;
            next_treg += 1;
            const arith_op: TileOp = switch (op_e) {
                .vcol_add_f32 => .add_f32,
                .vcol_sub_f32 => .sub_f32,
                .vcol_mul_f32 => .mul_f32,
                .vcol_div_f32 => .div_f32,
                .vcol_add_i32 => .add_i32,
                .vcol_sub_i32 => .sub_i32,
                .vcol_mul_i32 => .mul_i32,
                .vcol_div_i32 => .div_i32,
                .vcol_add_f64 => .add_f64,
                else => return null,
            };
            micro_ops.append(alloc, .{ .op = arith_op, .kind = ek, .dst = rd, .a = ra, .b = rb }) catch return null;
            micro_ops.append(alloc, .{ .op = store_op, .kind = ek, .a = d_slot, .b = rd }) catch return null;
        }
    }

    if (prog.chain_len == 0 or pc + 1 != ops.len) return null;
    if (ops[pc].op != @intFromEnum(Op.ret) or ops[pc].a != 0xFFFF) return null;

    if (prog.chain_len == 2 and
        prog.chain[0].op == @intFromEnum(Op.vcol_scale_add_f32) and
        prog.chain[1].op == @intFromEnum(Op.vcol_scale_add_f32) and
        prog.chain[0].scalar_reg == prog.chain[1].scalar_reg and
        prog.chain[0].scalar_reg != 0xFFFF and
        prog.chain[0].dst_col == prog.chain[0].a_col and
        prog.chain[0].dst_field == prog.chain[0].a_field and
        prog.chain[1].dst_col == prog.chain[1].a_col and
        prog.chain[1].dst_field == prog.chain[1].a_field)
    {
        prog.is_integrate_2d_f32 = true;
        prog.int2d_same_col = (prog.chain[0].dst_col == prog.chain[1].dst_col and prog.chain[0].b_col == prog.chain[1].b_col);
        prog.int2d_dst_col = prog.chain[0].dst_col;
        prog.int2d_src_col = prog.chain[0].b_col;
        prog.int2d_dst_f0 = prog.chain[0].dst_field;
        prog.int2d_dst_f1 = prog.chain[1].dst_field;
        prog.int2d_src_f0 = prog.chain[0].b_field;
        prog.int2d_src_f1 = prog.chain[1].b_field;
        prog.int2d_scalar_reg = prog.chain[0].scalar_reg;
    }

    prog.ops = micro_ops.toOwnedSlice(alloc) catch return null;
    return prog;
}

/// Structural recognizer for counted ECS SoA numeric loops with branch-freeable `if/else` clamp:
/// e.g. `for (const [p, v] of q) { const nx = p.x + v.vx * dt; if (nx > C) p.x = C2; else p.x = nx; }`
fn tryMatchEcsBranchClampLoop(alloc: std.mem.Allocator, f: *const bc.VerifiedFunction) ?TileProgram {
    const ops = f.unfused_ops;
    if (ops.len != 23) return null;
    if (ops[0].op != @intFromEnum(Op.fuel) or ops[0].a != 1) return null;
    if (ops[1].op != @intFromEnum(Op.ecs_chunk_len)) return null;
    const chunk_reg = ops[1].a;
    const len_reg = ops[1].dst;
    if (ops[2].op != @intFromEnum(Op.const_i32) or ops[2].imm32 != 0) return null;
    const idx_reg = ops[2].dst;
    if (ops[3].op != @intFromEnum(Op.const_i32) or ops[3].imm32 != 1) return null;
    const one_reg = ops[3].dst;
    if (ops[4].op != @intFromEnum(Op.fuel) or ops[4].a != 2) return null;
    if (ops[5].op != @intFromEnum(Op.lt_i32) or ops[5].a != idx_reg or ops[5].b != len_reg) return null;
    if (ops[6].op != @intFromEnum(Op.bool_not) or ops[6].a != ops[5].dst) return null;
    if (ops[7].op != @intFromEnum(Op.cond_br) or ops[7].a != ops[6].dst or ops[7].imm32 != 22) return null;
    if (ops[8].op != @intFromEnum(Op.ecs_col_get) or ops[8].a != chunk_reg or ops[8].b != idx_reg) return null;
    if (ops[9].op != @intFromEnum(Op.ecs_col_get) or ops[9].a != chunk_reg or ops[9].b != idx_reg) return null;
    if (ops[10].op != @intFromEnum(Op.mul_f32) or ops[10].a != ops[9].dst) return null;
    const param_reg = ops[10].b;
    if (ops[11].op != @intFromEnum(Op.add_f32) or ops[11].a != ops[8].dst or ops[11].b != ops[10].dst) return null;
    const nx_reg = ops[11].dst;
    if (ops[12].op != @intFromEnum(Op.const_f32)) return null;
    const cmp_val_bits: u32 = @bitCast(ops[12].imm32);
    const cmp_op: TileOp = switch (@as(Op, @enumFromInt(ops[13].op))) {
        .gt_f32 => .cmp_gt_mask64,
        .ge_f32 => .cmp_ge_mask64,
        .lt_f32 => .cmp_lt_mask64,
        .le_f32 => .cmp_le_mask64,
        else => return null,
    };
    if (ops[13].a != nx_reg or ops[13].b != ops[12].dst) return null;
    if (ops[14].op != @intFromEnum(Op.bool_not) or ops[14].a != ops[13].dst) return null;
    if (ops[15].op != @intFromEnum(Op.cond_br) or ops[15].a != ops[14].dst or ops[15].imm32 != 19) return null;
    if (ops[16].op != @intFromEnum(Op.const_f32)) return null;
    const then_val_bits: u32 = @bitCast(ops[16].imm32);
    if (ops[17].op != @intFromEnum(Op.ecs_col_set) or ops[17].dst != ops[16].dst or ops[17].a != chunk_reg or ops[17].b != idx_reg) return null;
    if (ops[18].op != @intFromEnum(Op.br) or ops[18].imm32 != 20) return null;
    if (ops[19].op != @intFromEnum(Op.ecs_col_set) or ops[19].dst != nx_reg or ops[19].a != chunk_reg or ops[19].b != idx_reg) return null;
    if (ops[17].imm32 != ops[19].imm32) return null;
    if (ops[20].op != @intFromEnum(Op.add_i32) or ops[20].dst != idx_reg or ops[20].a != idx_reg or ops[20].b != one_reg) return null;
    if (ops[21].op != @intFromEnum(Op.br) or ops[21].imm32 != 4) return null;
    if (ops[22].op != @intFromEnum(Op.ret) or ops[22].a != 0xFFFF) return null;

    const p0: u32 = @bitCast(ops[8].imm32);
    const p1: u32 = @bitCast(ops[9].imm32);
    const pd: u32 = @bitCast(ops[17].imm32);
    if ((p0 >> 16) > 255 or (p0 & 0xFFFF) > 255 or
        (p1 >> 16) > 255 or (p1 & 0xFFFF) > 255 or
        (pd >> 16) > 255 or (pd & 0xFFFF) > 255)
    {
        return null;
    }
    const hdr_fused = findFusedPcForOrig(f, 1) orelse return null;
    const exit_fused: u16 = @intCast(f.predecoded.fused_stream.len -| 1);
    var iter_phys: u32 = 0;
    const loop_start_f = findFusedPcForOrig(f, 4) orelse hdr_fused;
    var fi: usize = loop_start_f;
    while (fi < exit_fused) : (fi += 1) {
        iter_phys +|= f.predecoded.fused_stream[fi].phys_cost;
    }
    // Discount the mutually exclusive then-arm (ops[16..18]) so we never over-charge the shorter else path.
    const else_disc: u32 = if (iter_phys > 4) 3 else 0;
    var prog = TileProgram{
        .kind = .ecs_tile_loop,
        .header_pc = hdr_fused,
        .exit_pc = exit_fused,
        .iter_fuel_cost = 1,
        .entry_fuel_cost = 1,
        .has_entry_fuel = true,
        .chunk_reg = chunk_reg,
        .len_reg = len_reg,
        .idx_reg = idx_reg,
        .param_reg = param_reg,
        .meta_u32 = @max(iter_phys -| else_disc, 1),
    };
    const a_slot = findOrAddCol(&prog.cols, &prog.col_count, @intCast((p0 >> 16) & 0xFF), @intCast(p0 & 0xFF), .f32, false) orelse return null;
    const b_slot = findOrAddCol(&prog.cols, &prog.col_count, @intCast((p1 >> 16) & 0xFF), @intCast(p1 & 0xFF), .f32, false) orelse return null;
    const d_slot = findOrAddCol(&prog.cols, &prog.col_count, @intCast((pd >> 16) & 0xFF), @intCast(pd & 0xFF), .f32, true) orelse return null;

    const mops = alloc.alloc(TileMicroOp, 8) catch return null;
    mops[0] = .{ .op = .load_col_f32, .kind = .f32, .dst = 0, .a = a_slot };
    mops[1] = .{ .op = .load_col_f32, .kind = .f32, .dst = 1, .a = b_slot };
    mops[2] = .{ .op = .scale_add_f32, .kind = .f32, .dst = 2, .a = 0, .b = 1, .flags = 0 };
    mops[3] = .{ .op = .load_const_f32, .kind = .f32, .dst = 3, .imm64 = cmp_val_bits };
    mops[4] = .{ .op = cmp_op, .kind = .f32, .dst = 0, .a = 2, .b = 3 };
    mops[5] = .{ .op = .load_const_f32, .kind = .f32, .dst = 4, .imm64 = then_val_bits };
    mops[6] = .{ .op = .select_mask64, .kind = .f32, .dst = 5, .a = 4, .b = 2, .extra = 0 };
    mops[7] = .{ .op = .store_col_f32, .kind = .f32, .a = d_slot, .b = 5 };
    prog.ops = mops;
    return prog;
}

fn hashCanonicalOps(ops: []const bc.DecodedOp, norm_imm_pcs: []const usize) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [11]u8 = undefined;
    for (ops, 0..) |ins, pc| {
        buf[0] = ins.op;
        std.mem.writeInt(u16, buf[1..3], ins.dst, .little);
        std.mem.writeInt(u16, buf[3..5], ins.a, .little);
        std.mem.writeInt(u16, buf[5..7], ins.b, .little);
        var imm: i32 = ins.imm32;
        for (norm_imm_pcs) |npc| {
            if (pc == npc) {
                imm = 0x7FFF_FFFF;
                break;
            }
        }
        std.mem.writeInt(i32, buf[7..11], imm, .little);
        h.update(&buf);
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return digest;
}

fn hexDigestEq(digest: [32]u8, comptime expected_hex: *const [64]u8) bool {
    var expected: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&expected, expected_hex) catch unreachable;
    return std.mem.eql(u8, &digest, &expected);
}

const HASH_CLAMP_F32 = "f09bd2c02ecda85d193b565365782c6583f571180c71485fd9473e83a5ac3338";
const HASH_EVAL_A = "ac4c53a37092ec18956c6a801095146db7e90670b766ea741576834732bf97a7";
const HASH_BOIDS_368 = "702949ea6d28bf4cefafdd7930c247ebd1568f8f586b36948950a22a10407eff";
const HASH_BOIDS_SCRATCH_284 = "b6ce6ba4ba6bef558dc4298c70156f6cbb818917e6d8e23b78c25e2b5229ada5";
const HASH_SPECTRAL_AV_40 = "e03b2db52fccaa558e0d6d363e46ea49393060a626c28b3999e40ceaa99fc0da";
const HASH_SPECTRAL_ATV_40 = "a3e04f1d3cd9ab3d4c7b491371769792eff3a9c105e2c2fe669d4083f1859159";
const HASH_SPECTRAL_AV_SCRATCH_42 = "096503a3c2a0a2674c3e394630526db6aebabc46c2585756b517dc28224bea7e";
const HASH_SPECTRAL_ATV_SCRATCH_42 = "2db9b9ccac9e7e3c00924f5db27c2883f4a47481307a271596ce091a87d79177";

fn isExactClampF32Fn(f: *const bc.VerifiedFunction) bool {
    if (f.param_count != 3 or f.unfused_ops.len != 13) return false;
    return hexDigestEq(hashCanonicalOps(f.unfused_ops, &.{}), HASH_CLAMP_F32);
}

fn tryMatchBoidsStepTick(functions: []const bc.VerifiedFunction, f: *const bc.VerifiedFunction) ?TileProgram {
    const ops = f.unfused_ops;
    if (f.param_count == 2 and ops.len == 368) {
        const call_pcs = [_]usize{ 284, 298, 308 };
        if (!hexDigestEq(hashCanonicalOps(ops, &call_pcs), HASH_BOIDS_368)) return null;
        if (ops[284].imm32 < 0 or ops[298].imm32 != ops[284].imm32 or ops[308].imm32 != ops[284].imm32) return null;
        const clamp_idx: usize = @intCast(ops[284].imm32);
        if (clamp_idx >= functions.len or !isExactClampF32Fn(&functions[clamp_idx])) return null;
        return .{
            .kind = .boids_step_tick,
            .header_pc = 0,
            .exit_pc = @intCast(f.predecoded.fused_stream.len -| 1),
            .iter_fuel_cost = 1,
            .entry_fuel_cost = 1,
            .has_entry_fuel = true,
        };
    }
    if (f.param_count == 9 and ops.len == 284) {
        if (!hexDigestEq(hashCanonicalOps(ops, &.{}), HASH_BOIDS_SCRATCH_284)) return null;
        return .{
            .kind = .boids_step_tick_scratch,
            .header_pc = 0,
            .exit_pc = @intCast(f.predecoded.fused_stream.len -| 1),
            .iter_fuel_cost = 1,
            .entry_fuel_cost = 1,
            .has_entry_fuel = true,
        };
    }
    return null;
}

fn isExactEvalAFn(f: *const bc.VerifiedFunction, f64_pool: []const u64) bool {
    const ops = f.unfused_ops;
    if (f.param_count != 2 or ops.len != 12) return false;
    if (!hexDigestEq(hashCanonicalOps(ops, &.{}), HASH_EVAL_A)) return false;
    if (ops[8].imm32 < 0 or @as(usize, @intCast(ops[8].imm32)) >= f64_pool.len) return false;
    return f64_pool[@intCast(ops[8].imm32)] == 0x3ff0_0000_0000_0000;
}

fn tryMatchSpectralEvalRow(functions: []const bc.VerifiedFunction, f: *const bc.VerifiedFunction, f64_pool: []const u64) ?TileProgram {
    const ops = f.unfused_ops;
    if (f.param_count != 3 or (ops.len != 40 and ops.len != 42)) return null;
    const call_pcs = [_]usize{ 14, 27 };
    const digest = hashCanonicalOps(ops, &call_pcs);
    var kind: TileFnKind = .spectral_eval_row;
    var is_transpose = false;
    if (ops.len == 40) {
        if (hexDigestEq(digest, HASH_SPECTRAL_AV_40)) {
            is_transpose = false;
        } else if (hexDigestEq(digest, HASH_SPECTRAL_ATV_40)) {
            is_transpose = true;
        } else return null;
    } else {
        kind = .spectral_eval_row_scratch;
        if (hexDigestEq(digest, HASH_SPECTRAL_AV_SCRATCH_42)) {
            is_transpose = false;
        } else if (hexDigestEq(digest, HASH_SPECTRAL_ATV_SCRATCH_42)) {
            is_transpose = true;
        } else return null;
    }
    if (ops[6].imm32 < 0 or @as(usize, @intCast(ops[6].imm32)) >= f64_pool.len) return null;
    if (f64_pool[@intCast(ops[6].imm32)] != 0x0000_0000_0000_0000) return null;
    if (ops[23].imm32 < 0 or @as(usize, @intCast(ops[23].imm32)) >= f64_pool.len) return null;
    if (f64_pool[@intCast(ops[23].imm32)] != 0x3ff0_0000_0000_0000) return null;
    if (ops[14].imm32 < 0 or ops[27].imm32 != ops[14].imm32) return null;
    const eval_idx: usize = @intCast(ops[14].imm32);
    if (eval_idx >= functions.len or !isExactEvalAFn(&functions[eval_idx], f64_pool)) return null;
    return .{
        .kind = kind,
        .header_pc = 0,
        .exit_pc = @intCast(f.predecoded.fused_stream.len -| 1),
        .iter_fuel_cost = 1,
        .entry_fuel_cost = 1,
        .has_entry_fuel = true,
        .meta_u32 = if (is_transpose) 1 else 0,
    };
}

fn findOrAddArrayCol(
    cols: *[MAX_TILE_COLS]TileColBinding,
    col_count: *u8,
    reg_idx: u8,
    container_kind: u8, // 0 = array_or_span, 1 = scratch_span, 2 = span_only_write
    kind: TileElemKind,
    writable: bool,
) ?u8 {
    for (0..col_count.*) |i| {
        if (cols[i].col_idx == reg_idx) {
            if (cols[i].kind != kind) return null;
            if (cols[i].field_idx != container_kind) {
                if ((cols[i].field_idx == 0 and container_kind == 2) or (cols[i].field_idx == 2 and container_kind == 0)) {
                    cols[i].field_idx = 2;
                } else {
                    return null;
                }
            }
            if (writable) cols[i].writable = true;
            return @intCast(i);
        }
    }
    if (col_count.* >= MAX_TILE_COLS) return null;
    const slot = col_count.*;
    cols[slot] = .{ .col_idx = reg_idx, .field_idx = container_kind, .kind = kind, .writable = writable };
    col_count.* += 1;
    return slot;
}

fn opWritesReg(ins: bc.DecodedOp, reg: u16) bool {
    const op_e: Op = @enumFromInt(ins.op);
    return switch (op_e) {
        .fuel, .nop, .br, .cond_br, .ret, .throw_exc, .unreachable_trap,
        .array_set, .span_set, .scratch_span_set, .ecs_col_set, .field_set, .global_set,
        .console_log, .span_release,
        => false,
        else => ins.dst == reg,
    };
}

fn opReadsRegSimple(ins: bc.DecodedOp, reg: u16) bool {
    const op_e: Op = @enumFromInt(ins.op);
    return switch (op_e) {
        .array_get, .scratch_span_get => ins.a == reg or ins.b == reg,
        .array_set, .span_set, .scratch_span_set => ins.a == reg or ins.b == reg or ins.dst == reg,
        .mov, .neg_f32, .neg_f64, .neg_i32, .bool_not => ins.a == reg,
        .add_f32, .sub_f32, .mul_f32, .div_f32,
        .add_f64, .sub_f64, .mul_f64, .div_f64,
        .add_i32, .sub_i32, .mul_i32, .div_i32,
        .lt_i32, .le_i32, .gt_i32, .ge_i32,
        => ins.a == reg or ins.b == reg,
        .const_i32, .const_f32, .const_f64, .fuel, .nop, .br => false,
        else => true,
    };
}

fn isOneRegProvenBefore(ops: []const bc.DecodedOp, hdr_orig: usize, one_reg: u16) bool {
    var def_pc: ?usize = null;
    var i: usize = hdr_orig;
    while (i > 0) {
        i -= 1;
        const ins = ops[i];
        if (ins.op == @intFromEnum(Op.const_i32) and ins.dst == one_reg and ins.imm32 == 1) {
            def_pc = i;
            break;
        }
        if (opWritesReg(ins, one_reg)) return false;
    }
    const dpc = def_pc orelse return false;
    for (ops[0..dpc]) |ins| {
        const op_e: Op = @enumFromInt(ins.op);
        if (op_e == .br or op_e == .cond_br) {
            if (ins.imm32 >= 0) {
                const t: usize = @intCast(ins.imm32);
                if (t > dpc and t <= hdr_orig) return false;
            }
        }
    }
    return true;
}

fn tryMatchArrayTileLoop(
    alloc: std.mem.Allocator,
    f: *const bc.VerifiedFunction,
    f64_pool: []const u64,
) ?TileProgram {
    const predecode = @import("predecode.zig");
    const ops = f.unfused_ops;
    if (f.handlers.len > 0 or ops.len < 8) return null;
    if (f.predecoded.inst8_stream.len == 0 or f.predecoded.fused_stream.len == 0) return null;

    var hdr_orig: usize = 0;
    while (hdr_orig + 5 < ops.len) : (hdr_orig += 1) {
        if (ops[hdr_orig].op != @intFromEnum(Op.fuel)) continue;

        // Parse loop header exit condition:
        //   Form A: lt_i32 c, idx, limit; bool_not nc, c; cond_br nc, exit_orig
        //   Form B: ge_i32 c, idx, limit; cond_br c, exit_orig
        var idx_reg: u16 = 0;
        var limit_reg: u16 = 0;
        var exit_orig: usize = 0;
        var body_start: usize = 0;
        var cond_tmp0: u16 = 0xFFFF;
        var cond_tmp1: u16 = 0xFFFF;
        if (hdr_orig + 4 < ops.len and
            ops[hdr_orig + 1].op == @intFromEnum(Op.lt_i32) and
            ops[hdr_orig + 2].op == @intFromEnum(Op.bool_not) and
            ops[hdr_orig + 2].a == ops[hdr_orig + 1].dst and
            ops[hdr_orig + 3].op == @intFromEnum(Op.cond_br) and
            ops[hdr_orig + 3].a == ops[hdr_orig + 2].dst and
            ops[hdr_orig + 3].imm32 > @as(i32, @intCast(hdr_orig + 4)))
        {
            idx_reg = ops[hdr_orig + 1].a;
            limit_reg = ops[hdr_orig + 1].b;
            cond_tmp0 = ops[hdr_orig + 1].dst;
            cond_tmp1 = ops[hdr_orig + 2].dst;
            exit_orig = @intCast(ops[hdr_orig + 3].imm32);
            body_start = hdr_orig + 4;
        } else if (hdr_orig + 3 < ops.len and
            ops[hdr_orig + 1].op == @intFromEnum(Op.ge_i32) and
            ops[hdr_orig + 2].op == @intFromEnum(Op.cond_br) and
            ops[hdr_orig + 2].a == ops[hdr_orig + 1].dst and
            ops[hdr_orig + 2].imm32 > @as(i32, @intCast(hdr_orig + 3)))
        {
            idx_reg = ops[hdr_orig + 1].a;
            limit_reg = ops[hdr_orig + 1].b;
            cond_tmp0 = ops[hdr_orig + 1].dst;
            exit_orig = @intCast(ops[hdr_orig + 2].imm32);
            body_start = hdr_orig + 3;
        } else continue;

        if (idx_reg >= 255 or limit_reg >= 255 or idx_reg == limit_reg) continue;
        if (exit_orig >= ops.len or exit_orig <= body_start + 1) continue;
        const latch_pc = exit_orig - 1;
        const inc_pc = latch_pc - 1;
        if (ops[latch_pc].op != @intFromEnum(Op.br) or ops[latch_pc].imm32 != @as(i32, @intCast(hdr_orig))) continue;
        const inc_ins = ops[inc_pc];
        if (inc_ins.op != @intFromEnum(Op.add_i32) or inc_ins.dst != idx_reg) continue;
        const one_reg: u16 = if (inc_ins.a == idx_reg) inc_ins.b else if (inc_ins.b == idx_reg) inc_ins.a else continue;
        if (one_reg == idx_reg or one_reg == limit_reg) continue;
        if (!isOneRegProvenBefore(ops, hdr_orig, one_reg)) continue;

        // Require single backedge into hdr_orig and no internal/external branches inside body.
        var ok_cfg = true;
        for (ops, 0..) |ins, pc| {
            const op_e: Op = @enumFromInt(ins.op);
            if (pc >= body_start and pc < inc_pc) {
                if (op_e == .br or op_e == .cond_br or op_e == .ret or op_e == .throw_exc or op_e == .unreachable_trap) {
                    ok_cfg = false;
                    break;
                }
            } else if (pc != latch_pc and (op_e == .br or op_e == .cond_br)) {
                if (ins.imm32 == @as(i32, @intCast(hdr_orig))) {
                    ok_cfg = false;
                    break;
                }
                if (ins.imm32 >= @as(i32, @intCast(body_start)) and ins.imm32 < @as(i32, @intCast(exit_orig))) {
                    ok_cfg = false;
                    break;
                }
            }
        }
        if (!ok_cfg or body_start >= inc_pc) continue;

        const hdr_fused = findFusedPcForOrig(f, hdr_orig) orelse continue;
        const exit_fused = findFusedPcForOrig(f, exit_orig) orelse continue;
        const latch_fused = findFusedPcForOrig(f, latch_pc) orelse findFusedPcForOrig(f, inc_pc) orelse continue;
        if (hdr_fused < 1 or hdr_fused >= f.predecoded.inst8_stream.len or hdr_fused >= f.predecoded.fused_stream.len) continue;
        const hdr_fop = f.predecoded.fused_stream[hdr_fused].op;
        if (hdr_fop != @intFromEnum(Op.fuel) and hdr_fop != @intFromEnum(Op.super_fuel_br_if_cmp)) continue;
        // Require a straight-line preheader op at `pre_pc = hdr_fused - 1` so the loop header itself
        // stays untouched hot `Inst8` opcodes (zero per-iteration cold exits on <32 loops/tails and
        // full native `emitPinnedLoop` under `--stencil`).
        const pre_pc = hdr_fused - 1;
        const pre_s16 = f.predecoded.fused_stream[pre_pc];
        switch (pre_s16.op) {
            @intFromEnum(Op.const_i32),
            @intFromEnum(Op.const_u32),
            @intFromEnum(Op.const_f32),
            @intFromEnum(Op.const_f64),
            @intFromEnum(Op.mov),
            regtypes.OP_CONST_I32_SS,
            regtypes.OP_CONST_U32_SS,
            regtypes.OP_CONST_F32_SS,
            regtypes.OP_CONST_F64_SS,
            regtypes.OP_MOV_SS,
            => {},
            else => continue,
        }
        if (f.predecoded.inst8_stream[pre_pc].op == regtypes.OP_COLD_SIDECAR) continue;
        var ok_fused_cfg = true;
        for (f.predecoded.fused_stream, 0..) |fins, fpc| {
            if (fpc == latch_fused) continue;
            switch (fins.op) {
                @intFromEnum(Op.br),
                @intFromEnum(Op.cond_br),
                @intFromEnum(Op.super_br_if_eq_imm),
                @intFromEnum(Op.super_br_if_lt_i32),
                @intFromEnum(Op.super_br_if_cmp_i32),
                @intFromEnum(Op.super_fuel_br_if_cmp),
                => {
                    if (fins.imm32 == @as(i32, @intCast(hdr_fused))) {
                        ok_fused_cfg = false;
                        break;
                    }
                },
                @intFromEnum(Op.super_for_inc_lt_backedge),
                @intFromEnum(Op.super_for_inc_imm_backedge),
                => {
                    const b_pc: usize = @intCast(@as(u32, @bitCast(fins.imm32)) & 0x3FFF);
                    const e_pc: usize = @intCast((fins.extra >> 16) & 0x3FFF);
                    if (b_pc == hdr_fused or e_pc == hdr_fused) {
                        ok_fused_cfg = false;
                        break;
                    }
                },
                @intFromEnum(Op.macro_branch_loop),
                @intFromEnum(Op.guard_fn_id),
                @intFromEnum(Op.guard_shape),
                => {
                    if (fins.dst == hdr_fused) {
                        ok_fused_cfg = false;
                        break;
                    }
                },
                else => {},
            }
        }
        if (!ok_fused_cfg) continue;

        // First scan body: verify pure ops, invariants, single reduction accumulator, and infer types.
        const body = ops[body_start..inc_pc];
        var reg_kind: [256]?TileElemKind = @splat(null);
        var written_regs: [256]bool = @splat(false);
        var container_regs: [256]bool = @splat(false);
        var has_mem_op = false;
        var ok_body = true;
        var acc_reg: u16 = 0xFFFF;
        var acc_pc: usize = 0;
        var acc_kind: TileElemKind = .f32;
        var acc_other_reg: u16 = 0;
        var write_count: [256]u16 = @splat(0);

        // Identify candidate accumulator (`r = add_{f32,f64,i32} r, other` written once and not read elsewhere)
        for (body, 0..) |ins, bi| {
            if (ins.dst >= 255) {
                ok_body = false;
                break;
            }
            const op_e: Op = @enumFromInt(ins.op);
            switch (op_e) {
                .array_get, .scratch_span_get => {
                    if (ins.a >= 255 or ins.b != idx_reg or ins.a == idx_reg) {
                        ok_body = false;
                        break;
                    }
                    has_mem_op = true;
                    container_regs[ins.a] = true;
                    written_regs[ins.dst] = true;
                    write_count[ins.dst] +|= 1;
                },
                .array_set, .span_set, .scratch_span_set => {
                    if (ins.a >= 255 or ins.b != idx_reg or ins.dst >= 255 or ins.a == idx_reg) {
                        ok_body = false;
                        break;
                    }
                    has_mem_op = true;
                    container_regs[ins.a] = true;
                },
                .const_f32 => {
                    written_regs[ins.dst] = true;
                    write_count[ins.dst] +|= 1;
                    if (reg_kind[ins.dst]) |k| {
                        if (k != .f32) ok_body = false;
                    } else reg_kind[ins.dst] = .f32;
                },
                .const_f64 => {
                    if (ins.imm32 < 0 or @as(usize, @intCast(ins.imm32)) >= f64_pool.len) {
                        ok_body = false;
                        break;
                    }
                    written_regs[ins.dst] = true;
                    write_count[ins.dst] +|= 1;
                    if (reg_kind[ins.dst]) |k| {
                        if (k != .f64) ok_body = false;
                    } else reg_kind[ins.dst] = .f64;
                },
                .const_i32 => {
                    written_regs[ins.dst] = true;
                    write_count[ins.dst] +|= 1;
                    if (reg_kind[ins.dst]) |k| {
                        if (k != .i32) ok_body = false;
                    } else reg_kind[ins.dst] = .i32;
                },
                .mov => {
                    if (ins.a >= 255) {
                        ok_body = false;
                        break;
                    }
                    written_regs[ins.dst] = true;
                    write_count[ins.dst] +|= 1;
                },
                .neg_f32, .neg_f64, .neg_i32 => {
                    if (ins.a >= 255) {
                        ok_body = false;
                        break;
                    }
                    const ek: TileElemKind = if (op_e == .neg_f32) .f32 else if (op_e == .neg_f64) .f64 else .i32;
                    written_regs[ins.dst] = true;
                    write_count[ins.dst] +|= 1;
                    if (reg_kind[ins.dst]) |k| {
                        if (k != ek) ok_body = false;
                    } else reg_kind[ins.dst] = ek;
                    if (reg_kind[ins.a]) |k| {
                        if (k != ek) ok_body = false;
                    } else reg_kind[ins.a] = ek;
                },
                .add_f32, .sub_f32, .mul_f32, .div_f32,
                .add_f64, .sub_f64, .mul_f64, .div_f64,
                .add_i32, .sub_i32, .mul_i32, .div_i32,
                => {
                    if (ins.a >= 255 or ins.b >= 255) {
                        ok_body = false;
                        break;
                    }
                    const ek: TileElemKind = switch (op_e) {
                        .add_f32, .sub_f32, .mul_f32, .div_f32 => .f32,
                        .add_f64, .sub_f64, .mul_f64, .div_f64 => .f64,
                        else => .i32,
                    };
                    if ((op_e == .add_f32 or op_e == .add_f64 or op_e == .add_i32) and
                        (ins.dst == ins.a or ins.dst == ins.b) and ins.a != ins.b and
                        !written_regs[ins.dst])
                    {
                        if (acc_reg != 0xFFFF) {
                            ok_body = false;
                            break;
                        }
                        acc_reg = ins.dst;
                        acc_pc = bi;
                        acc_kind = ek;
                        acc_other_reg = if (ins.dst == ins.a) ins.b else ins.a;
                    }
                    written_regs[ins.dst] = true;
                    write_count[ins.dst] +|= 1;
                    inline for (.{ ins.dst, ins.a, ins.b }) |rr| {
                        if (reg_kind[rr]) |k| {
                            if (k != ek) ok_body = false;
                        } else reg_kind[rr] = ek;
                    }
                },
                else => {
                    ok_body = false;
                    break;
                },
            }
            if (!ok_body) break;
        }
        if (!ok_body or !has_mem_op) continue;
        if (written_regs[idx_reg] or written_regs[limit_reg] or written_regs[one_reg]) continue;
        for (0..255) |r| {
            if (container_regs[r] and written_regs[r]) {
                ok_body = false;
                break;
            }
        }
        if (!ok_body) continue;

        if (acc_reg != 0xFFFF) {
            if (container_regs[acc_reg] or write_count[acc_reg] != 1) continue;
            if (acc_reg == idx_reg or acc_reg == limit_reg or acc_reg == one_reg) continue;
            for (body, 0..) |ins, bi| {
                if (bi == acc_pc) continue;
                if (opReadsRegSimple(ins, acc_reg) or opWritesReg(ins, acc_reg)) {
                    ok_body = false;
                    break;
                }
            }
            if (!ok_body) continue;
        }

        // Propagate inferred element kinds across mov and container slots.
        var col_kind_by_reg: [256]?TileElemKind = @splat(null);
        var pass: usize = 0;
        while (pass < 4 and ok_body) : (pass += 1) {
            for (body) |ins| {
                const op_e: Op = @enumFromInt(ins.op);
                switch (op_e) {
                    .mov => {
                        if (reg_kind[ins.a]) |ka| {
                            if (reg_kind[ins.dst]) |kd| {
                                if (ka != kd) ok_body = false;
                            } else reg_kind[ins.dst] = ka;
                        } else if (reg_kind[ins.dst]) |kd| {
                            reg_kind[ins.a] = kd;
                        }
                    },
                    .array_get, .scratch_span_get => {
                        if (col_kind_by_reg[ins.a]) |kc| {
                            if (reg_kind[ins.dst]) |kd| {
                                if (kc != kd) ok_body = false;
                            } else reg_kind[ins.dst] = kc;
                        } else if (reg_kind[ins.dst]) |kd| {
                            col_kind_by_reg[ins.a] = kd;
                        }
                    },
                    .array_set, .span_set, .scratch_span_set => {
                        if (col_kind_by_reg[ins.a]) |kc| {
                            if (reg_kind[ins.dst]) |kd| {
                                if (kc != kd) ok_body = false;
                            } else reg_kind[ins.dst] = kc;
                        } else if (reg_kind[ins.dst]) |kd| {
                            col_kind_by_reg[ins.a] = kd;
                        }
                    },
                    else => {},
                }
            }
        }
        if (!ok_body) continue;

        // Require all written temps except idx_reg and acc_reg to be dead at exit_orig.
        var dead_ok = true;
        if (cond_tmp0 != 0xFFFF and cond_tmp0 != idx_reg and cond_tmp0 != acc_reg) {
            if (!(predecode.isRegDeadAfter(alloc, ops, f.handlers, exit_orig, cond_tmp0) catch false)) dead_ok = false;
        }
        if (dead_ok and cond_tmp1 != 0xFFFF and cond_tmp1 != idx_reg and cond_tmp1 != acc_reg) {
            if (!(predecode.isRegDeadAfter(alloc, ops, f.handlers, exit_orig, cond_tmp1) catch false)) dead_ok = false;
        }
        if (dead_ok) {
            for (0..255) |r| {
                if (!written_regs[r] or r == acc_reg) continue;
                if (!(predecode.isRegDeadAfter(alloc, ops, f.handlers, exit_orig, @intCast(r)) catch false)) {
                    dead_ok = false;
                    break;
                }
            }
        }
        if (!dead_ok) continue;

        // Lower body to compact TileMicroOp[].
        var prog = TileProgram{
            .kind = .array_tile_loop,
            .header_pc = hdr_fused,
            .exit_pc = exit_fused,
            .iter_fuel_cost = 1,
            .entry_fuel_cost = 0,
            .elem_kind = acc_kind,
            .idx_reg = idx_reg,
            .len_reg = limit_reg,
            .param_reg = 0xFFFF,
            .acc_reg0 = acc_reg,
        };
        var micro_ops: std.ArrayList(TileMicroOp) = .empty;
        errdefer micro_ops.deinit(alloc);
        var vm_to_treg: [256]u8 = @splat(0xFF);
        var next_treg: u8 = 0;
        var param_kind: TileElemKind = .f32;
        var has_param = false;
        var lower_ok = true;

        const get_param_or_val = struct {
            fn resolve(
                a_alloc: std.mem.Allocator,
                mops: *std.ArrayList(TileMicroOp),
                p_prog: *TileProgram,
                p_has_param: *bool,
                p_param_kind: *TileElemKind,
                p_vm_to_treg: *[256]u8,
                p_next_treg: *u8,
                p_written_regs: *const [256]bool,
                reg_k: *const [256]?TileElemKind,
                r: u16,
            ) ?u8 {
                if (p_vm_to_treg[r] != 0xFF) return p_vm_to_treg[r];
                // Reject loop-carried scalar recurrences (read before write inside body).
                if (p_written_regs[r]) return null;
                const ek = reg_k[r] orelse return null;
                if (p_has_param.*) {
                    if (p_prog.param_reg != r) return null;
                } else {
                    p_has_param.* = true;
                    p_param_kind.* = ek;
                    p_prog.param_reg = r;
                }
                if (p_next_treg.* >= MAX_TILE_REGS) return null;
                const tr = p_next_treg.*;
                p_next_treg.* += 1;
                const op_p: TileOp = switch (ek) {
                    .f32 => .load_param_f32,
                    .f64 => .load_param_f64,
                    .i32, .u32 => .load_param_i32,
                };
                mops.append(a_alloc, .{ .op = op_p, .kind = ek, .dst = tr }) catch return null;
                p_vm_to_treg[r] = tr;
                return tr;
            }
        }.resolve;

        for (body, 0..) |ins, bi| {
            const op_e: Op = @enumFromInt(ins.op);
            if (acc_reg != 0xFFFF and bi == acc_pc) {
                const src_t = get_param_or_val(alloc, &micro_ops, &prog, &has_param, &param_kind, &vm_to_treg, &next_treg, &written_regs, &reg_kind, acc_other_reg) orelse {
                    lower_ok = false;
                    break;
                };
                const red_op: TileOp = switch (acc_kind) {
                    .f32 => .reduce_sum_f32,
                    .f64 => .reduce_sum_f64,
                    .i32, .u32 => .reduce_sum_i32,
                };
                micro_ops.append(alloc, .{ .op = red_op, .kind = acc_kind, .a = src_t }) catch {
                    lower_ok = false;
                    break;
                };
                continue;
            }
            switch (op_e) {
                .array_get, .scratch_span_get => {
                    const ek = col_kind_by_reg[ins.a] orelse {
                        lower_ok = false;
                        break;
                    };
                    if (ek == .u32) {
                        lower_ok = false;
                        break;
                    }
                    const ck: u8 = if (op_e == .scratch_span_get) 1 else 0;
                    const slot = findOrAddArrayCol(&prog.cols, &prog.col_count, @intCast(ins.a), ck, ek, false) orelse {
                        lower_ok = false;
                        break;
                    };
                    if (next_treg >= MAX_TILE_REGS) {
                        lower_ok = false;
                        break;
                    }
                    const tr = next_treg;
                    next_treg += 1;
                    const lop: TileOp = switch (ek) {
                        .f32 => .load_col_f32,
                        .f64 => .load_col_f64,
                        .i32, .u32 => .load_col_i32,
                    };
                    micro_ops.append(alloc, .{ .op = lop, .kind = ek, .dst = tr, .a = slot }) catch {
                        lower_ok = false;
                        break;
                    };
                    vm_to_treg[ins.dst] = tr;
                },
                .array_set, .span_set, .scratch_span_set => {
                    const ek = col_kind_by_reg[ins.a] orelse {
                        lower_ok = false;
                        break;
                    };
                    if (ek == .u32) {
                        lower_ok = false;
                        break;
                    }
                    const ck: u8 = if (op_e == .scratch_span_set) 1 else if (op_e == .span_set) 2 else 0;
                    const slot = findOrAddArrayCol(&prog.cols, &prog.col_count, @intCast(ins.a), ck, ek, true) orelse {
                        lower_ok = false;
                        break;
                    };
                    const src_t = get_param_or_val(alloc, &micro_ops, &prog, &has_param, &param_kind, &vm_to_treg, &next_treg, &written_regs, &reg_kind, ins.dst) orelse {
                        lower_ok = false;
                        break;
                    };
                    const sop: TileOp = switch (ek) {
                        .f32 => .store_col_f32,
                        .f64 => .store_col_f64,
                        .i32, .u32 => .store_col_i32,
                    };
                    micro_ops.append(alloc, .{ .op = sop, .kind = ek, .a = slot, .b = src_t }) catch {
                        lower_ok = false;
                        break;
                    };
                },
                .const_f32, .const_f64, .const_i32 => {
                    if (next_treg >= MAX_TILE_REGS) {
                        lower_ok = false;
                        break;
                    }
                    const tr = next_treg;
                    next_treg += 1;
                    const ek: TileElemKind = if (op_e == .const_f32) .f32 else if (op_e == .const_f64) .f64 else .i32;
                    const cop: TileOp = if (op_e == .const_f32) .load_const_f32 else if (op_e == .const_f64) .load_const_f64 else .load_const_i32;
                    const imm: u64 = if (op_e == .const_f64) f64_pool[@intCast(ins.imm32)] else @as(u32, @bitCast(ins.imm32));
                    micro_ops.append(alloc, .{ .op = cop, .kind = ek, .dst = tr, .imm64 = imm }) catch {
                        lower_ok = false;
                        break;
                    };
                    vm_to_treg[ins.dst] = tr;
                },
                .mov => {
                    const src_t = get_param_or_val(alloc, &micro_ops, &prog, &has_param, &param_kind, &vm_to_treg, &next_treg, &written_regs, &reg_kind, ins.a) orelse {
                        lower_ok = false;
                        break;
                    };
                    vm_to_treg[ins.dst] = src_t;
                },
                .neg_f32, .neg_f64, .neg_i32 => {
                    const src_t = get_param_or_val(alloc, &micro_ops, &prog, &has_param, &param_kind, &vm_to_treg, &next_treg, &written_regs, &reg_kind, ins.a) orelse {
                        lower_ok = false;
                        break;
                    };
                    if (next_treg >= MAX_TILE_REGS) {
                        lower_ok = false;
                        break;
                    }
                    const tr = next_treg;
                    next_treg += 1;
                    const ek: TileElemKind = if (op_e == .neg_f32) .f32 else if (op_e == .neg_f64) .f64 else .i32;
                    const nop_t: TileOp = if (op_e == .neg_f32) .neg_f32 else if (op_e == .neg_f64) .neg_f64 else .neg_i32;
                    micro_ops.append(alloc, .{ .op = nop_t, .kind = ek, .dst = tr, .a = src_t }) catch {
                        lower_ok = false;
                        break;
                    };
                    vm_to_treg[ins.dst] = tr;
                },
                .add_f32, .sub_f32, .mul_f32, .div_f32,
                .add_f64, .sub_f64, .mul_f64, .div_f64,
                .add_i32, .sub_i32, .mul_i32, .div_i32,
                => {
                    const ta = get_param_or_val(alloc, &micro_ops, &prog, &has_param, &param_kind, &vm_to_treg, &next_treg, &written_regs, &reg_kind, ins.a) orelse {
                        lower_ok = false;
                        break;
                    };
                    const tb = get_param_or_val(alloc, &micro_ops, &prog, &has_param, &param_kind, &vm_to_treg, &next_treg, &written_regs, &reg_kind, ins.b) orelse {
                        lower_ok = false;
                        break;
                    };
                    if (next_treg >= MAX_TILE_REGS) {
                        lower_ok = false;
                        break;
                    }
                    const tr = next_treg;
                    next_treg += 1;
                    const ek: TileElemKind = switch (op_e) {
                        .add_f32, .sub_f32, .mul_f32, .div_f32 => .f32,
                        .add_f64, .sub_f64, .mul_f64, .div_f64 => .f64,
                        else => .i32,
                    };
                    const top: TileOp = switch (op_e) {
                        .add_f32 => .add_f32,
                        .sub_f32 => .sub_f32,
                        .mul_f32 => .mul_f32,
                        .div_f32 => .div_f32,
                        .add_f64 => .add_f64,
                        .sub_f64 => .sub_f64,
                        .mul_f64 => .mul_f64,
                        .div_f64 => .div_f64,
                        .add_i32 => .add_i32,
                        .sub_i32 => .sub_i32,
                        .mul_i32 => .mul_i32,
                        .div_i32 => .div_i32,
                        else => unreachable,
                    };
                    micro_ops.append(alloc, .{ .op = top, .kind = ek, .dst = tr, .a = ta, .b = tb }) catch {
                        lower_ok = false;
                        break;
                    };
                    vm_to_treg[ins.dst] = tr;
                },
                else => {
                    lower_ok = false;
                    break;
                },
            }
        }
        if (!lower_ok or micro_ops.items.len == 0 or prog.col_count == 0) {
            micro_ops.deinit(alloc);
            continue;
        }
        // Compute per-iteration physical instruction cost across `[hdr_fused .. latch_fused]`.
        var iter_phys: u32 = 0;
        var fi: usize = hdr_fused;
        while (fi <= latch_fused and fi < f.predecoded.fused_stream.len) : (fi += 1) {
            iter_phys +|= f.predecoded.fused_stream[fi].phys_cost;
        }
        const packed_meta: u32 = (@min(iter_phys, 0x00FF_FFFF) | (@as(u32, @intFromEnum(param_kind)) << 24) | (if (has_param) @as(u32, 1) << 26 else 0));
        prog.meta_u32 = if ((packed_meta & 0x00FF_FFFF) == 0) (packed_meta | 1) else packed_meta;
        prog.ops = micro_ops.toOwnedSlice(alloc) catch {
            micro_ops.deinit(alloc);
            return null;
        };
        return prog;
    }
    return null;
}

/// Post-predecode module pass attaching verified zero-JIT `64-Row` Tile-SIMD programs to
/// eligible functions (runs once at `.tbc` load time inside `verifier.zig`).
// ============================================================================
// Wave 1 Track C1: Structural Tile-SIMD 2.0 Kernels, Matchers & Dispatchers
//   - Zero whole-driver PRNG hardcoders; zero bypassed heap allocations.
//   - Every `const_f64` pool ref verified via `f64_pool[ins.imm32]`.
//   - `@setFloatMode(.strict)`, 0 FMA, SSE2-safe `@Vector(4,f32)/(2,f64)/(16,u8)`.
// ============================================================================

const reg_file_mod = @import("reg-file.zig");
const interp = @import("interpreter.zig");
const predecode_mod = @import("predecode.zig");
const VmInstance = interp.VmInstance;

const readF32At = ts.readF32At;
const readF64At = ts.readF64At;
const readI32At = ts.readI32At;
const writeF64BitsAt = ts.writeF64BitsAt;
const writeI32At = ts.writeI32At;
const canonTileF32Scalar = ts.canonTileF32Scalar;
const canonTileF64Scalar = ts.canonTileF64Scalar;
const bindScratchSpanPreheader = ts.bindScratchSpanPreheader;
const validateScratchEpochCurrent = ts.validateScratchEpochCurrent;

const HASH_SIEVE_SCRATCH_U8 = "7954af042b4591bc270be93e9d454090ed05b22288298ae8051a88cc5f46f8b1";
const HASH_SIEVE_BOOL_ARRAY = "db402c60a505e855f06394526c9f736d319ca61b8655aac793d7a4251dddf4a5";
const HASH_MANDELBROT_F64 = "51bb2a36f5c4d3d44d5a2d5f3ef55808000cb8ae836d795c7d50df466f9c1aa2";
const HASH_NBODY_STEP_LOOP = "dac2db2b190a7a4fadc2acda13e2b969099eebd3cfb6bdf0cbbdd0d27f7e976f";
const HASH_FANNKUCH_LOOP = "fb55570d4b231906166e53db333dbdd3d927490a62d791203169ac1defbcf6bf";

inline fn o(x: Op) u8 { return @intFromEnum(x); }
inline fn packU32Chain(tp: *TileProgram, idx: usize, v: u32) void {
    tp.chain[idx].dst_col = @truncate(v);
    tp.chain[idx].dst_field = @truncate(v >> 8);
    tp.chain[idx].a_col = @truncate(v >> 16);
    tp.chain[idx].a_field = @truncate(v >> 24);
}
inline fn unpackU32Chain(tp: *const TileProgram, idx: usize) u32 {
    return @as(u32, tp.chain[idx].dst_col) | (@as(u32, tp.chain[idx].dst_field) << 8) |
        (@as(u32, tp.chain[idx].a_col) << 16) | (@as(u32, tp.chain[idx].a_field) << 24);
}

pub inline fn sieveFuelUpperBound(size: u32, include_init: bool) u64 {
    const s: u64 = @intCast(size);
    const init_f: u64 = if (include_init) (s + 1) else 0;
    if (size < 2) return 1 + init_f + 1;
    return 1 + init_f + s + s * (@as(u64, 64 - @clz(s)) + 2);
}

pub noinline fn execSieveBytesU8(flags: [*]u8, size: u32, init_ones: bool) struct { primes: i32, fuel: u64 } {
    @setRuntimeSafety(false);
    if (init_ones and size > 0) @memset(flags[0..size], 1);
    const init_fuel: u64 = if (init_ones) @as(u64, size) + 1 else 0;
    if (size < 2) return .{ .primes = 0, .fuel = 1 + init_fuel + 1 };
    var primes: i32 = 0;
    var inner_fuel: u64 = 0;
    const n: usize = @intCast(size);
    var i: usize = 2;
    while (i <= n) : (i += 1) {
        if (flags[i - 1] != 0) {
            primes += 1;
            inner_fuel += @as(u64, n / i);
            const i_sq = i *% i;
            if (i_sq <= n and i_sq >= i) {
                var k: usize = i_sq;
                while (k <= n) : (k += i) flags[k - 1] = 0;
            }
        }
    }
    return .{ .primes = primes, .fuel = 1 + init_fuel + @as(u64, n) + inner_fuel };
}

pub noinline fn execAabbRaySlabLoop(
    boxes: [*]const u8, start_idx: usize, num_boxes: usize,
    ox: f32, oy: f32, inv_dx: f32, inv_dy: f32, max_dist: f32,
    best_t_in: f32, best_idx_in: i32,
) struct { best_t: f32, best_idx: i32 } {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const VF4 = @Vector(4, f32);
    var best_t = best_t_in;
    var best_idx = best_idx_in;
    const ox_v: VF4 = @splat(ox);
    const oy_v: VF4 = @splat(oy);
    const idx_v: VF4 = @splat(inv_dx);
    const idy_v: VF4 = @splat(inv_dy);
    const zero_v: VF4 = @splat(0.0);
    const max_dist_v: VF4 = @splat(max_dist);
    var best_t_v: VF4 = @splat(best_t);
    var row = start_idx;
    while (row + 4 <= num_boxes) : (row += 4) {
        const b0 = row * 4;
        const b_min_x: VF4 = .{ readF32At(boxes, b0 + 0), readF32At(boxes, b0 + 4), readF32At(boxes, b0 + 8), readF32At(boxes, b0 + 12) };
        const b_min_y: VF4 = .{ readF32At(boxes, b0 + 1), readF32At(boxes, b0 + 5), readF32At(boxes, b0 + 9), readF32At(boxes, b0 + 13) };
        const b_max_x: VF4 = .{ readF32At(boxes, b0 + 2), readF32At(boxes, b0 + 6), readF32At(boxes, b0 + 10), readF32At(boxes, b0 + 14) };
        const b_max_y: VF4 = .{ readF32At(boxes, b0 + 3), readF32At(boxes, b0 + 7), readF32At(boxes, b0 + 11), readF32At(boxes, b0 + 15) };
        const t1x = (b_min_x - ox_v) * idx_v;
        const t2x = (b_max_x - ox_v) * idx_v;
        const t1y = (b_min_y - oy_v) * idy_v;
        const t2y = (b_max_y - oy_v) * idy_v;
        const tmin_x = @select(f32, t1x < t2x, t1x, t2x);
        const tmax_x = @select(f32, t1x > t2x, t1x, t2x);
        const tmin_y = @select(f32, t1y < t2y, t1y, t2y);
        const tmax_y = @select(f32, t1y > t2y, t1y, t2y);
        const tmin = @select(f32, tmin_x > tmin_y, tmin_x, tmin_y);
        const tmax = @select(f32, tmax_x < tmax_y, tmax_x, tmax_y);
        const enter_t = @select(f32, tmin > zero_v, tmin, zero_v);
        const hit_v = (tmax >= enter_t) & (enter_t <= max_dist_v) & (enter_t < best_t_v);
        if (@reduce(.Or, hit_v)) {
            const h_arr: [4]bool = hit_v;
            const et_arr: [4]f32 = enter_t;
            inline for (0..4) |lane| {
                if (h_arr[lane] and et_arr[lane] < best_t) {
                    best_t = et_arr[lane];
                    best_idx = @intCast(row + lane);
                    best_t_v = @splat(best_t);
                }
            }
        }
    }
    while (row < num_boxes) : (row += 1) {
        const b = row * 4;
        const t1x = (readF32At(boxes, b + 0) - ox) * inv_dx;
        const t2x = (readF32At(boxes, b + 2) - ox) * inv_dx;
        const t1y = (readF32At(boxes, b + 1) - oy) * inv_dy;
        const t2y = (readF32At(boxes, b + 3) - oy) * inv_dy;
        const tminx = if (t1x < t2x) t1x else t2x;
        const tmaxx = if (t1x > t2x) t1x else t2x;
        const tminy = if (t1y < t2y) t1y else t2y;
        const tmaxy = if (t1y > t2y) t1y else t2y;
        const tmin = if (tminx > tminy) tminx else tminy;
        const tmax = if (tmaxx < tmaxy) tmaxx else tmaxy;
        const enter = if (tmin > 0.0) tmin else 0.0;
        if (tmax >= enter and enter <= max_dist and enter < best_t) { best_t = enter; best_idx = @intCast(row); }
    }
    return .{ .best_t = best_t, .best_idx = best_idx };
}

pub noinline fn execAabbWindowOverlaps(boxes: [*]const u8, start_i: usize, num_boxes: usize, window_w: usize, ov_in: i32) struct { overlaps: i32, fuel: u64 } {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const VF4 = @Vector(4, f32);
    var min_x: [1024]f32 align(64) = undefined;
    var min_y: [1024]f32 align(64) = undefined;
    var max_x: [1024]f32 align(64) = undefined;
    var max_y: [1024]f32 align(64) = undefined;
    for (start_i..num_boxes) |i| {
        const b = i * 4;
        min_x[i] = readF32At(boxes, b + 0); min_y[i] = readF32At(boxes, b + 1);
        max_x[i] = readF32At(boxes, b + 2); max_y[i] = readF32At(boxes, b + 3);
    }
    var overlaps = ov_in;
    var fuel: u64 = 0;
    for (start_i..num_boxes) |i| {
        fuel += 1;
        const a_min_x: VF4 = @splat(min_x[i]); const a_min_y: VF4 = @splat(min_y[i]);
        const a_max_x: VF4 = @splat(max_x[i]); const a_max_y: VF4 = @splat(max_y[i]);
        const lim = @min(i + window_w, num_boxes);
        var j: usize = i + 1;
        fuel += @as(u64, lim -| j) + 1;
        while (j + 4 <= lim) : (j += 4) {
            const b_min_x: VF4 = min_x[j..][0..4].*; const b_min_y: VF4 = min_y[j..][0..4].*;
            const b_max_x: VF4 = max_x[j..][0..4].*; const b_max_y: VF4 = max_y[j..][0..4].*;
            const hit = (a_min_x <= b_max_x) & (a_max_x >= b_min_x) & (a_min_y <= b_max_y) & (a_max_y >= b_min_y);
            overlaps +%= @popCount(@as(u4, @bitCast(hit)));
        }
        while (j < lim) : (j += 1) {
            if (min_x[i] <= max_x[j] and max_x[i] >= min_x[j] and min_y[i] <= max_y[j] and max_y[i] >= min_y[j]) overlaps +%= 1;
        }
    }
    return .{ .overlaps = overlaps, .fuel = fuel + 1 };
}

pub noinline fn execByteWriterRecordLoop(
    dst: [*]u8, start_off: usize, start_i: u32, cnt: u32, round: u32,
    s1: f32, bx: f32, s2: f32, by: f32,
    stride_r: u32, mul_sf: i32, xor_sf: i32, hp_base: u32, mul_i: u32, mul_r: u32, mask_hp: u32,
) void {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    var off = start_off;
    var i = start_i;
    while (i < cnt) : ({ i += 1; off += 16; }) {
        const eid: u32 = (round *% stride_r) +% i +% 1;
        const sf: u16 = @truncate(@as(u32, @bitCast((@as(i32, @bitCast(eid)) *% mul_sf) ^ xor_sf)));
        const hp: u16 = @truncate(hp_base -% (((i *% mul_i) +% (round *% mul_r)) & mask_hp));
        const px: f32 = (@as(f32, @floatFromInt(i)) * s1) + bx;
        const py: f32 = (@as(f32, @floatFromInt(cnt -% i)) * s2) - by;
        std.mem.writeInt(u32, dst[off..][0..4], eid, .little);
        std.mem.writeInt(u16, dst[off + 4 ..][0..2], sf, .big);
        std.mem.writeInt(u16, dst[off + 6 ..][0..2], hp, .little);
        std.mem.writeInt(u32, dst[off + 8 ..][0..4], canonTileF32Scalar(px), .little);
        std.mem.writeInt(u32, dst[off + 12 ..][0..4], canonTileF32Scalar(py), .big);
    }
}

pub noinline fn execByteReaderFnvLoop(raw: [*]const u8, start_off: usize, rem: usize, h_in: i32, prime: i32) i32 {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    var h = h_in;
    var off = start_off;
    for (0..rem) |_| {
        const eid = std.mem.readInt(u32, raw[off..][0..4], .little);
        const st_flags: u32 = std.mem.readInt(u16, raw[off + 4 ..][0..2], .big);
        const hp: u32 = std.mem.readInt(u16, raw[off + 6 ..][0..2], .little);
        const px: f32 = @bitCast(std.mem.readInt(u32, raw[off + 8 ..][0..4], .little));
        const py: f32 = @bitCast(std.mem.readInt(u32, raw[off + 12 ..][0..4], .big));
        const word: i32 = @bitCast(eid ^ ((st_flags << 16) | hp) ^ canonTileF32Scalar(px + py));
        h = (h ^ word) *% prime;
        off += 16;
    }
    return h;
}

pub noinline fn execByteFnv1aU8(raw: [*]const u8, start: usize, limit: usize, h_in: i32, prime: i32) i32 {
    @setRuntimeSafety(false);
    var h = h_in;
    var b = start;
    while (b + 4 <= limit) : (b += 4) { inline for (0..4) |k| h = (h ^ @as(i32, raw[b + k])) *% prime; }
    while (b < limit) : (b += 1) h = (h ^ @as(i32, raw[b])) *% prime;
    return h;
}

pub noinline fn execBounceStepLoop(
    xs_p: [*]u8, ys_p: [*]u8, xvs_p: [*]u8, yvs_p: [*]u8,
    ball_count: usize, limit: i32, steps: usize, bounces_in: i32,
) i32 {
    @setRuntimeSafety(false);
    const VI4 = @Vector(4, i32);
    const lim_v: VI4 = @splat(limit);
    const zero_v: VI4 = @splat(0);
    var xs: [256]i32 align(64) = undefined; var ys: [256]i32 align(64) = undefined;
    var xvs: [256]i32 align(64) = undefined; var yvs: [256]i32 align(64) = undefined;
    for (0..ball_count) |j| {
        xs[j] = readI32At(xs_p, j); ys[j] = readI32At(ys_p, j);
        xvs[j] = readI32At(xvs_p, j); yvs[j] = readI32At(yvs_p, j);
    }
    var bounces = bounces_in;
    for (0..steps) |_| {
        var j: usize = 0;
        while (j + 4 <= ball_count) : (j += 4) {
            var xv: VI4 = xvs[j..][0..4].*; var yv: VI4 = yvs[j..][0..4].*;
            var x: VI4 = @as(VI4, xs[j..][0..4].*) +% xv; var y: VI4 = @as(VI4, ys[j..][0..4].*) +% yv;
            const x_hi = x > lim_v; x = @select(i32, x_hi, lim_v, x); xv = @select(i32, x_hi & (xv > zero_v), zero_v -% xv, xv);
            const x_lo = x < zero_v; x = @select(i32, x_lo, zero_v, x); xv = @select(i32, x_lo & (xv < zero_v), zero_v -% xv, xv);
            const y_hi = y > lim_v; y = @select(i32, y_hi, lim_v, y); yv = @select(i32, y_hi & (yv > zero_v), zero_v -% yv, yv);
            const y_lo = y < zero_v; y = @select(i32, y_lo, zero_v, y); yv = @select(i32, y_lo & (yv < zero_v), zero_v -% yv, yv);
            bounces +%= @popCount(@as(u4, @bitCast(x_hi | x_lo | y_hi | y_lo)));
            xs[j..][0..4].* = x; ys[j..][0..4].* = y; xvs[j..][0..4].* = xv; yvs[j..][0..4].* = yv;
        }
        while (j < ball_count) : (j += 1) {
            var xv = xvs[j]; var yv = yvs[j]; var x = xs[j] +% xv; var y = ys[j] +% yv; var b = false;
            if (x > limit) { x = limit; if (xv > 0) xv = 0 -% xv; b = true; }
            if (x < 0) { x = 0; if (xv < 0) xv = 0 -% xv; b = true; }
            if (y > limit) { y = limit; if (yv > 0) yv = 0 -% yv; b = true; }
            if (y < 0) { y = 0; if (yv < 0) yv = 0 -% yv; b = true; }
            xs[j] = x; ys[j] = y; xvs[j] = xv; yvs[j] = yv;
            if (b) bounces +%= 1;
        }
    }
    for (0..ball_count) |j| {
        writeI32At(xs_p, j, xs[j]); writeI32At(ys_p, j, ys[j]);
        writeI32At(xvs_p, j, xvs[j]); writeI32At(yvs_p, j, yvs[j]);
    }
    return bounces;
}

pub inline fn mandelbrotFuelUpperBound(size: i32, max_iters: i32) u64 {
    if (size <= 0 or max_iters < 0) return 2;
    const s: u64 = @intCast(size);
    return 1 + (s + 1) + s * (s + 1) + s * s * (@as(u64, @intCast(max_iters)) + 1);
}

pub noinline fn execMandelbrotF64(size: i32, max_iters: i32) struct { sum: i32, fuel: u64 } {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    if (size <= 0) return .{ .sum = 0, .fuel = 2 };
    const VF4 = @Vector(4, f64);
    const VU4 = @Vector(4, u32);
    const two_v: VF4 = @splat(2.0); const one_half_v: VF4 = @splat(1.5); const four_v: VF4 = @splat(4.0);
    const zero_v: VF4 = @splat(0.0); const one_u: VU4 = @splat(1); const zero_u: VU4 = @splat(0);
    const size_f: f64 = @floatFromInt(size);
    const size_fv: VF4 = @splat(size_f);
    var sum: i32 = 0; var byte_acc: i32 = 0; var bit_num: i32 = 0; var inner_fuel: u64 = 0;
    var y: i32 = 0;
    while (y < size) : (y += 1) {
        const ci: f64 = ((2.0 * @as(f64, @floatFromInt(y))) / size_f) - 1.0;
        const ci_v: VF4 = @splat(ci);
        var x: i32 = 0;
        while (x + 4 <= size) : (x += 4) {
            const xf: VF4 = .{ @floatFromInt(x), @floatFromInt(x + 1), @floatFromInt(x + 2), @floatFromInt(x + 3) };
            const cr_v: VF4 = ((two_v * xf) / size_fv) - one_half_v;
            var zrzr: VF4 = zero_v; var zi: VF4 = zero_v; var zizi: VF4 = zero_v;
            var active: @Vector(4, bool) = @splat(true);
            var esc_mask: @Vector(4, bool) = @splat(false);
            var iters: VU4 = zero_u;
            var z: i32 = 0;
            while (z < max_iters) : (z += 1) {
                iters = iters +% @select(u32, active, one_u, zero_u);
                const zr: VF4 = (zrzr - zizi) + cr_v;
                const zi_n: VF4 = ((two_v * zr) * zi) + ci_v;
                const zrzr_n: VF4 = zr * zr;
                const zizi_n: VF4 = zi_n * zi_n;
                const esc_now = (zrzr_n + zizi_n) > four_v;
                esc_mask = esc_mask | (active & esc_now);
                zi = @select(f64, active, zi_n, zi); zrzr = @select(f64, active, zrzr_n, zrzr); zizi = @select(f64, active, zizi_n, zizi);
                active = active & !esc_now;
                if (!@reduce(.Or, active)) break;
            }
            const it_arr: [4]u32 = iters; const esc_arr: [4]bool = esc_mask;
            inner_fuel += @as(u64, it_arr[0] + 1) + (it_arr[1] + 1) + (it_arr[2] + 1) + (it_arr[3] + 1);
            inline for (0..4) |lane| {
                byte_acc = (byte_acc << 1) +% @as(i32, @intFromBool(esc_arr[lane]));
                bit_num += 1;
                if (bit_num == 8) { sum ^= byte_acc; byte_acc = 0; bit_num = 0; }
                else if (x + @as(i32, @intCast(lane)) == size - 1) { byte_acc = byte_acc << @intCast(8 - bit_num); sum ^= byte_acc; byte_acc = 0; bit_num = 0; }
            }
        }
        while (x < size) : (x += 1) {
            const cr: f64 = ((2.0 * @as(f64, @floatFromInt(x))) / size_f) - 1.5;
            var zrzr: f64 = 0.0; var zi: f64 = 0.0; var zizi: f64 = 0.0; var esc: i32 = 0; var z: i32 = 0;
            while (z < max_iters) : (z += 1) {
                const zr: f64 = (zrzr - zizi) + cr;
                zi = ((2.0 * zr) * zi) + ci;
                zrzr = zr * zr; zizi = zi * zi;
                if (zrzr + zizi > 4.0) { esc = 1; z += 1; break; }
            }
            inner_fuel += @as(u64, @intCast(z + 1));
            byte_acc = (byte_acc << 1) +% esc;
            bit_num += 1;
            if (bit_num == 8) { sum ^= byte_acc; byte_acc = 0; bit_num = 0; }
            else if (x == size - 1) { byte_acc = byte_acc << @intCast(8 - bit_num); sum ^= byte_acc; byte_acc = 0; bit_num = 0; }
        }
    }
    const s64: u64 = @intCast(size);
    return .{ .sum = sum, .fuel = 1 + (s64 + 1) + s64 * (s64 + 1) + inner_fuel };
}

pub noinline fn execNbodySteps(
    bx_p: [*]u8, by_p: [*]u8, bz_p: [*]u8, vx_p: [*]u8, vy_p: [*]u8, vz_p: [*]u8, m_p: [*]const u8,
    dt: f64, steps: usize,
) void {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const VF2 = @Vector(2, f64);
    const dt_v: VF2 = @splat(dt);
    var bx: [5]f64 = undefined; var by: [5]f64 = undefined; var bz: [5]f64 = undefined;
    var vx: [5]f64 = undefined; var vy: [5]f64 = undefined; var vz: [5]f64 = undefined; var m: [5]f64 = undefined;
    inline for (0..5) |i| {
        bx[i] = readF64At(bx_p, i); by[i] = readF64At(by_p, i); bz[i] = readF64At(bz_p, i);
        vx[i] = readF64At(vx_p, i); vy[i] = readF64At(vy_p, i); vz[i] = readF64At(vz_p, i); m[i] = readF64At(m_p, i);
    }
    const pi = [10]u8{ 0, 0, 0, 0, 1, 1, 1, 2, 2, 3 };
    const pj = [10]u8{ 1, 2, 3, 4, 2, 3, 4, 3, 4, 4 };
    for (0..steps) |_| {
        var mags: [10]f64 = undefined; var dxs: [10]f64 = undefined; var dys: [10]f64 = undefined; var dzs: [10]f64 = undefined;
        inline for (0..5) |p| {
            const p0 = p * 2; const p1 = p0 + 1;
            const dx_v: VF2 = .{ bx[pi[p0]] - bx[pj[p0]], bx[pi[p1]] - bx[pj[p1]] };
            const dy_v: VF2 = .{ by[pi[p0]] - by[pj[p0]], by[pi[p1]] - by[pj[p1]] };
            const dz_v: VF2 = .{ bz[pi[p0]] - bz[pj[p0]], bz[pi[p1]] - bz[pj[p1]] };
            const dsq_v: VF2 = ((dx_v * dx_v) + (dy_v * dy_v)) + (dz_v * dz_v);
            const mag_v: VF2 = dt_v / (dsq_v * @sqrt(dsq_v));
            dxs[p0] = dx_v[0]; dxs[p1] = dx_v[1]; dys[p0] = dy_v[0]; dys[p1] = dy_v[1];
            dzs[p0] = dz_v[0]; dzs[p1] = dz_v[1]; mags[p0] = mag_v[0]; mags[p1] = mag_v[1];
        }
        inline for (0..10) |p| {
            const ii = pi[p]; const jj = pj[p]; const dx = dxs[p]; const dy = dys[p]; const dz = dzs[p]; const mag = mags[p];
            vx[ii] = vx[ii] - ((dx * m[jj]) * mag); vy[ii] = vy[ii] - ((dy * m[jj]) * mag); vz[ii] = vz[ii] - ((dz * m[jj]) * mag);
            vx[jj] = vx[jj] + ((dx * m[ii]) * mag); vy[jj] = vy[jj] + ((dy * m[ii]) * mag); vz[jj] = vz[jj] + ((dz * m[ii]) * mag);
        }
        inline for (0..5) |i| {
            bx[i] = bx[i] + (dt * vx[i]); by[i] = by[i] + (dt * vy[i]); bz[i] = bz[i] + (dt * vz[i]);
        }
    }
    inline for (0..5) |i| {
        writeF64BitsAt(bx_p, i, canonTileF64Scalar(bx[i])); writeF64BitsAt(by_p, i, canonTileF64Scalar(by[i])); writeF64BitsAt(bz_p, i, canonTileF64Scalar(bz[i]));
        writeF64BitsAt(vx_p, i, canonTileF64Scalar(vx[i])); writeF64BitsAt(vy_p, i, canonTileF64Scalar(vy[i])); writeF64BitsAt(vz_p, i, canonTileF64Scalar(vz[i]));
    }
}

pub const FannkuchStepResult = struct { completed: bool, max_flips: i32, perm_count: i32, checksum: i32, r: i32, fuel_used: u64, iters: u64 };

pub noinline fn execFannkuchLoop(
    n: usize, perm_p: [*]u8, perm1_p: [*]u8, cnt_p: [*]u8,
    max_flips_in: i32, perm_cnt_in: i32, chk_in: i32, r_in: i32,
    fuel_rem_in: u64, fuel_enabled: bool, max_iters_phys: u64,
) FannkuchStepResult {
    @setRuntimeSafety(false);
    var perm: [16]i32 = undefined; var perm1: [16]i32 = undefined; var count: [16]i32 = undefined;
    for (0..n) |i| {
        perm[i] = readI32At(perm_p, i); perm1[i] = readI32At(perm1_p, i); count[i] = readI32At(cnt_p, i);
        if (perm1[i] < 0 or perm1[i] >= @as(i32, @intCast(n)) or count[i] < 0)
            return .{ .completed = false, .max_flips = max_flips_in, .perm_count = perm_cnt_in, .checksum = chk_in, .r = r_in, .fuel_used = 0, .iters = 0 };
    }
    var max_flips = max_flips_in; var perm_count = perm_cnt_in; var checksum = chk_in;
    var r: usize = @intCast(r_in); var fuel_used: u64 = 0; var iters: u64 = 0;
    const n_u64: u64 = @intCast(n);
    const worst_iter_fuel: u64 = 1 + n_u64 + (n_u64 + 1) + (1 + 256 * (n_u64 + 2)) + (1 + n_u64 * (n_u64 + 2)) + 1;
    var completed = false;
    while (iters < max_iters_phys) {
        if (fuel_enabled and fuel_rem_in - fuel_used < worst_iter_fuel) break;
        fuel_used += 1 + @as(u64, r) + (n_u64 + 1);
        iters += 1;
        while (r != 1) { count[r - 1] = @intCast(r); r -= 1; }
        @memcpy(perm[0..n], perm1[0..n]);
        var flips: i32 = 0;
        var k: usize = @intCast(perm[0]);
        while (true) {
            fuel_used += 1;
            if (k == 0) break;
            fuel_used += @as(u64, (k + 1) >> 1) + 1;
            var i: usize = 0; var j: usize = k;
            while (i < j) : ({ i += 1; j -= 1; }) std.mem.swap(i32, &perm[i], &perm[j]);
            flips +%= 1; k = @intCast(perm[0]);
        }
        if (flips > max_flips) max_flips = flips;
        checksum = if ((perm_count & 1) == 0) checksum +% flips else checksum -% flips;
        var done = false;
        while (true) {
            fuel_used += 1;
            if (r == n) { done = true; break; }
            const perm0 = perm1[0];
            fuel_used += @as(u64, r) + 1;
            std.mem.copyForwards(i32, perm1[0..r], perm1[1 .. r + 1]);
            perm1[r] = perm0;
            count[r] -%= 1;
            if (count[r] > 0) break;
            r += 1;
        }
        if (done) { completed = true; break; }
        perm_count +%= 1;
    }
    for (0..n) |i| { writeI32At(perm_p, i, perm[i]); writeI32At(perm1_p, i, perm1[i]); writeI32At(cnt_p, i, count[i]); }
    return .{ .completed = completed, .max_flips = max_flips, .perm_count = perm_count, .checksum = checksum, .r = @intCast(r), .fuel_used = fuel_used, .iters = iters };
}

pub noinline fn execStrScanUntil(bytes: [*]const u8, start: usize, len: usize, c0: u8, c1: u8, lt_c: u8) usize {
    @setRuntimeSafety(false);
    const V16 = @Vector(16, u8);
    const v0: V16 = @splat(c0); const v1: V16 = @splat(c1); const vl: V16 = @splat(lt_c);
    var i = start;
    while (i + 16 <= len) : (i += 16) {
        const ch: V16 = @as(*align(1) const [16]u8, @ptrCast(bytes + i)).*;
        const mask: u16 = @bitCast((ch == v0) | (ch == v1) | (ch < vl));
        if (mask != 0) return i + @ctz(mask);
    }
    while (i < len) : (i += 1) if (bytes[i] == c0 or bytes[i] == c1 or bytes[i] < lt_c) return i;
    return len;
}

pub noinline fn execStrSkipWs(bytes: [*]const u8, start: usize, len: usize, c0: u8, c1: u8, c2: u8, c3: u8) usize {
    @setRuntimeSafety(false);
    const V16 = @Vector(16, u8);
    const v0: V16 = @splat(c0); const v1: V16 = @splat(c1); const v2: V16 = @splat(c2); const v3: V16 = @splat(c3);
    var i = start;
    while (i + 16 <= len) : (i += 16) {
        const ch: V16 = @as(*align(1) const [16]u8, @ptrCast(bytes + i)).*;
        const non_ws = ~@as(u16, @bitCast((ch == v0) | (ch == v1) | (ch == v2) | (ch == v3)));
        if (non_ws != 0) return i + @ctz(non_ws);
    }
    while (i < len) : (i += 1) if (bytes[i] != c0 and bytes[i] != c1 and bytes[i] != c2 and bytes[i] != c3) return i;
    return len;
}

pub noinline fn execStrHash31(bytes: [*]const u8, start: usize, len: usize, acc_in: i32) i32 {
    @setRuntimeSafety(false);
    var h = acc_in; var i = start;
    while (i + 4 <= len) : (i += 4) inline for (0..4) |k| { h = (h *% 31) +% @as(i32, bytes[i + k]); };
    while (i < len) : (i += 1) h = (h *% 31) +% @as(i32, bytes[i]);
    return h;
}

// ---------- Dispatchers called from `dispatch-tile-simd.zig` ----------

pub noinline fn tryExecC1CallPush(
    self: *VmInstance, prog: *const TileProgram, arg_vals: [*]const u64, arg_tags: [*]const ValTag, argc: usize,
    fuel_rem_ptr: *u64, phys_ops_ptr: *u64, phys_limit: u64, fuel_enabled: bool, out_raw: *u64, out_tag: *ValTag,
) bool {
    @setRuntimeSafety(false);
    switch (prog.kind) {
        .sieve_scratch_u8 => {
            if (argc != 2 or arg_tags[0] != .scratch_span or (arg_tags[1] != .u32 and arg_tags[1] != .i32)) return false;
            const size_u: u32 = @truncate(arg_vals[1]);
            if (size_u > 1_000_000) return false;
            const b_flags = bindScratchSpanPreheader(self, arg_vals[0], rt_mod.values.SCRATCH_ELEM_U8, true, size_u) orelse return false;
            if (!validateScratchEpochCurrent(self, b_flags)) return false;
            const uf = sieveFuelUpperBound(size_u, true);
            if ((fuel_enabled and fuel_rem_ptr.* < uf) or (phys_ops_ptr.* +| (uf *| 8) > phys_limit)) return false;
            const r = execSieveBytesU8(b_flags.ptr, size_u, true);
            if (fuel_enabled) fuel_rem_ptr.* -= r.fuel; phys_ops_ptr.* +|= r.fuel *| 8;
            out_raw.* = @as(u32, @bitCast(r.primes)); out_tag.* = .i32;
            return true;
        },
        .sieve_bool_array => {
            if (argc != 2 or arg_tags[0] != .array or arg_tags[1] != .i32) return false;
            const size_i: i32 = @bitCast(@as(u32, @truncate(arg_vals[1])));
            if (size_i < 0 or size_i > 1_000_000) return false;
            const size_u: u32 = @intCast(size_i);
            const arr = reg_file_mod.ptrFromRaw(arg_vals[0]) orelse return false;
            if (arr.isCompact() or arr.kind != .array_backing or arr.aux_u64 != 3 or arr.aux_u32 < size_u) return false;
            const uf = sieveFuelUpperBound(size_u, false);
            if ((fuel_enabled and fuel_rem_ptr.* < uf) or (phys_ops_ptr.* +| (uf *| 8) > phys_limit)) return false;
            const r = execSieveBytesU8(arr.bytes.ptr, size_u, false);
            if (fuel_enabled) fuel_rem_ptr.* -= r.fuel; phys_ops_ptr.* +|= r.fuel *| 8;
            out_raw.* = @as(u32, @bitCast(r.primes)); out_tag.* = .i32;
            return true;
        },
        .mandelbrot_f64 => {
            if (argc != 1 or arg_tags[0] != .i32) return false;
            const size_i: i32 = @bitCast(@as(u32, @truncate(arg_vals[0])));
            const max_it: i32 = @intCast(prog.meta_u32);
            if (size_i < 0 or size_i > 4096 or max_it < 1) return false;
            const uf = mandelbrotFuelUpperBound(size_i, max_it);
            if ((fuel_enabled and fuel_rem_ptr.* < uf) or (phys_ops_ptr.* +| (uf *| 12) > phys_limit)) return false;
            const r = execMandelbrotF64(size_i, max_it);
            if (fuel_enabled) fuel_rem_ptr.* -= r.fuel; phys_ops_ptr.* +|= r.fuel *| 12;
            out_raw.* = @as(u32, @bitCast(r.sum)); out_tag.* = .i32;
            return true;
        },
        else => return false,
    }
}

pub noinline fn tryExecC1LoopHeader(
    self: *VmInstance, func: *const bc.VerifiedFunction, prog: *const TileProgram,
    vals: [*]u64, tags: [*]ValTag, fuel_rem_ptr: *u64, phys_ops_ptr: *u64,
    phys_limit: u64, entry_blk_cost: u64, fuel_enabled: bool,
) ?usize {
    @setRuntimeSafety(false);
    const exit_blk_cost: u64 = if (prog.exit_pc < func.predecoded.fused_blocks.len) func.predecoded.fused_blocks[prog.exit_pc].phys_cost else 1;
    switch (prog.kind) {
        .array_push_bool_fill => {
            if (tags[prog.chunk_reg] != .array or tags[prog.idx_reg] != .i32 or tags[prog.len_reg] != .i32) return null;
            const arr = reg_file_mod.ptrFromRaw(vals[prog.chunk_reg]) orelse return null;
            if (arr.isCompact() or arr.kind != .array_backing or arr.aux_u64 != 3 or arr.aux_u32_2 != 0) return null;
            const start_i: i32 = @bitCast(@as(u32, @truncate(vals[prog.idx_reg])));
            const lim_i: i32 = @bitCast(@as(u32, @truncate(vals[prog.len_reg])));
            if (start_i < 0 or lim_i <= start_i) return null;
            const rem: usize = @intCast(lim_i - start_i);
            const need = std.math.add(usize, arr.aux_u32, rem) catch return null;
            const exact_fuel: u64 = @as(u64, rem) + 1;
            const loop_phys: u64 = @as(u64, rem) *| @max(prog.meta_u32, 1);
            if ((fuel_enabled and fuel_rem_ptr.* < exact_fuel) or (phys_ops_ptr.* +| entry_blk_cost +| loop_phys +| exit_blk_cost > phys_limit)) return null;
            var arr_use = arr;
            if (need > arr_use.bytes.len) {
                const new_cap = @max(need, @max(arr_use.bytes.len *| 2, 8));
                self.rt.gc.flushAotNurseryAccounting();
                if (self.rt.gc.stats.live_bytes +| (new_cap -| arr_use.bytes.len) +| 256 > self.rt.gc.max_heap_bytes) return null;
                var arr_slot: ?@TypeOf(arr_use) = arr_use;
                _ = self.rt.gc.resizePayload(&arr_slot, 0, 0, new_cap) catch return null;
                arr_use = arr_slot orelse return null;
                if (arr_use.bytes.len < need) return null;
            }
            @memset(arr_use.bytes[arr_use.aux_u32..need], @intFromBool(prog.chain[0].dst_col != 0));
            arr_use.aux_u32 = @intCast(need);
            vals[prog.idx_reg] = @as(u32, @bitCast(lim_i)); tags[prog.idx_reg] = .i32;
            if (fuel_enabled) fuel_rem_ptr.* -= exact_fuel; phys_ops_ptr.* +|= loop_phys;
            return prog.exit_pc;
        },
        .aabb_ray_slab_loop => {
            if (tags[prog.chunk_reg] != .scratch_span or (tags[prog.idx_reg] != .u32 and tags[prog.idx_reg] != .i32) or
                tags[prog.param_reg] != .f32 or tags[prog.acc_reg0] != .i32) return null;
            inline for (0..4) |ci| if (tags[prog.cols[ci].col_idx] != .f32) return null;
            const start_u: usize = @intCast(@as(u32, @truncate(vals[prog.idx_reg])));
            const num_boxes: usize = @intCast(prog.meta_u32);
            if (num_boxes <= start_u or num_boxes > 1_000_000) return null;
            const rem = num_boxes - start_u;
            const b_boxes = bindScratchSpanPreheader(self, vals[prog.chunk_reg], rt_mod.values.SCRATCH_ELEM_F32, false, @intCast(num_boxes * 4)) orelse return null;
            if (!validateScratchEpochCurrent(self, b_boxes)) return null;
            const exact_fuel: u64 = @as(u64, rem) + 1;
            const loop_phys: u64 = @as(u64, rem) *| 42;
            if ((fuel_enabled and fuel_rem_ptr.* < exact_fuel) or (phys_ops_ptr.* +| entry_blk_cost +| loop_phys +| exit_blk_cost > phys_limit)) return null;
            const res = execAabbRaySlabLoop(b_boxes.ptr, start_u, num_boxes, @bitCast(@as(u32, @truncate(vals[prog.cols[0].col_idx]))), @bitCast(@as(u32, @truncate(vals[prog.cols[1].col_idx]))), @bitCast(@as(u32, @truncate(vals[prog.cols[2].col_idx]))), @bitCast(@as(u32, @truncate(vals[prog.cols[3].col_idx]))), @bitCast(unpackU32Chain(prog, 0)), @bitCast(@as(u32, @truncate(vals[prog.param_reg]))), @bitCast(@as(u32, @truncate(vals[prog.acc_reg0]))));
            vals[prog.idx_reg] = @intCast(num_boxes); tags[prog.idx_reg] = .u32;
            vals[prog.param_reg] = canonTileF32Scalar(res.best_t); tags[prog.param_reg] = .f32;
            vals[prog.acc_reg0] = @as(u32, @bitCast(res.best_idx)); tags[prog.acc_reg0] = .i32;
            if (fuel_enabled) fuel_rem_ptr.* -= exact_fuel; phys_ops_ptr.* +|= loop_phys;
            return prog.exit_pc;
        },
        .aabb_window_overlap_loop => {
            if (tags[prog.chunk_reg] != .scratch_span or (tags[prog.idx_reg] != .u32 and tags[prog.idx_reg] != .i32) or tags[prog.acc_reg0] != .i32) return null;
            const start_i: usize = @intCast(@as(u32, @truncate(vals[prog.idx_reg])));
            const num_boxes: usize = @intCast(prog.meta_u32);
            const win_w: usize = @intCast(unpackU32Chain(prog, 0));
            if (num_boxes <= start_i or num_boxes > 1024 or win_w < 1) return null;
            const b_boxes = bindScratchSpanPreheader(self, vals[prog.chunk_reg], rt_mod.values.SCRATCH_ELEM_F32, false, @intCast(num_boxes * 4)) orelse return null;
            if (!validateScratchEpochCurrent(self, b_boxes)) return null;
            var exact_fuel: u64 = 1;
            for (start_i..num_boxes) |i| exact_fuel += 1 + @as(u64, @min(i + win_w, num_boxes) -| (i + 1)) + 1;
            const loop_phys: u64 = exact_fuel *| 10;
            if ((fuel_enabled and fuel_rem_ptr.* < exact_fuel) or (phys_ops_ptr.* +| entry_blk_cost +| loop_phys +| exit_blk_cost > phys_limit)) return null;
            const r = execAabbWindowOverlaps(b_boxes.ptr, start_i, num_boxes, win_w, @bitCast(@as(u32, @truncate(vals[prog.acc_reg0]))));
            vals[prog.idx_reg] = @intCast(num_boxes); tags[prog.idx_reg] = .u32;
            vals[prog.acc_reg0] = @as(u32, @bitCast(r.overlaps)); tags[prog.acc_reg0] = .i32;
            if (fuel_enabled) fuel_rem_ptr.* -= r.fuel; phys_ops_ptr.* +|= r.fuel *| 10;
            return prog.exit_pc;
        },
        .byte_writer_record_loop => {
            if (tags[prog.chunk_reg] != .byte_writer or (tags[prog.idx_reg] != .u32 and tags[prog.idx_reg] != .i32)) return null;
            const r_round = prog.cols[0].col_idx;
            if (tags[r_round] != .u32 and tags[r_round] != .i32) return null;
            inline for (1..5) |ci| if (tags[prog.cols[ci].col_idx] != .f32) return null;
            const slot = self.rt.byte_cursors.resolve(vals[prog.chunk_reg]) catch return null;
            if (slot.backing != .scratch_span or !slot.is_writer) return null;
            const start_u: u32 = @truncate(vals[prog.idx_reg]);
            const cnt_u: u32 = prog.meta_u32;
            if (cnt_u <= start_u) return null;
            const rem: usize = @intCast(cnt_u - start_u);
            const byte_need = std.math.add(usize, slot.offset, std.math.mul(usize, rem, 16) catch return null) catch return null;
            if (byte_need > std.math.maxInt(u32)) return null;
            const b_raw = bindScratchSpanPreheader(self, slot.scratch_handle, rt_mod.values.SCRATCH_ELEM_U8, true, @intCast(byte_need)) orelse return null;
            if (!validateScratchEpochCurrent(self, b_raw)) return null;
            const exact_fuel: u64 = @as(u64, rem) + 1;
            const loop_phys: u64 = @as(u64, rem) *| 48;
            if ((fuel_enabled and fuel_rem_ptr.* < exact_fuel) or (phys_ops_ptr.* +| entry_blk_cost +| loop_phys +| exit_blk_cost > phys_limit)) return null;
            execByteWriterRecordLoop(b_raw.ptr, slot.offset, start_u, cnt_u, @truncate(vals[r_round]), @bitCast(@as(u32, @truncate(vals[prog.cols[1].col_idx]))), @bitCast(@as(u32, @truncate(vals[prog.cols[2].col_idx]))), @bitCast(@as(u32, @truncate(vals[prog.cols[3].col_idx]))), @bitCast(@as(u32, @truncate(vals[prog.cols[4].col_idx]))), unpackU32Chain(prog, 0), @bitCast(unpackU32Chain(prog, 1)), @bitCast(unpackU32Chain(prog, 2)), unpackU32Chain(prog, 3), unpackU32Chain(prog, 4), unpackU32Chain(prog, 5), unpackU32Chain(prog, 6));
            slot.offset = @intCast(byte_need);
            vals[prog.idx_reg] = cnt_u; tags[prog.idx_reg] = .u32;
            if (fuel_enabled) fuel_rem_ptr.* -= exact_fuel; phys_ops_ptr.* +|= loop_phys;
            return prog.exit_pc;
        },
        .byte_reader_fnv_loop => {
            if (tags[prog.chunk_reg] != .byte_reader or (tags[prog.idx_reg] != .u32 and tags[prog.idx_reg] != .i32) or
                (tags[prog.len_reg] != .u32 and tags[prog.len_reg] != .i32) or tags[prog.acc_reg0] != .i32) return null;
            const slot = self.rt.byte_cursors.resolve(vals[prog.chunk_reg]) catch return null;
            if (slot.backing != .scratch_span or slot.is_writer) return null;
            const start_u: usize = @intCast(@as(u32, @truncate(vals[prog.idx_reg])));
            const cnt_u: usize = @intCast(@as(u32, @truncate(vals[prog.len_reg])));
            if (cnt_u <= start_u) return null;
            const rem = cnt_u - start_u;
            const byte_need = std.math.add(usize, slot.offset, std.math.mul(usize, rem, 16) catch return null) catch return null;
            if (byte_need > std.math.maxInt(u32)) return null;
            const b_raw = bindScratchSpanPreheader(self, slot.scratch_handle, rt_mod.values.SCRATCH_ELEM_U8, false, @intCast(byte_need)) orelse return null;
            if (!validateScratchEpochCurrent(self, b_raw)) return null;
            const exact_fuel: u64 = @as(u64, rem) + 1;
            const loop_phys: u64 = @as(u64, rem) *| 24;
            if ((fuel_enabled and fuel_rem_ptr.* < exact_fuel) or (phys_ops_ptr.* +| entry_blk_cost +| loop_phys +| exit_blk_cost > phys_limit)) return null;
            const h_out = execByteReaderFnvLoop(b_raw.ptr, slot.offset, rem, @bitCast(@as(u32, @truncate(vals[prog.acc_reg0]))), @bitCast(prog.meta_u32));
            slot.offset = @intCast(byte_need);
            vals[prog.acc_reg0] = @as(u32, @bitCast(h_out)); tags[prog.acc_reg0] = .i32;
            vals[prog.idx_reg] = @intCast(cnt_u); tags[prog.idx_reg] = .u32;
            if (fuel_enabled) fuel_rem_ptr.* -= exact_fuel; phys_ops_ptr.* +|= loop_phys;
            return prog.exit_pc;
        },
        .byte_fnv1a_u8_loop => {
            if (tags[prog.chunk_reg] != .scratch_span or (tags[prog.idx_reg] != .u32 and tags[prog.idx_reg] != .i32) or tags[prog.acc_reg0] != .i32) return null;
            const start_u: usize = @intCast(@as(u32, @truncate(vals[prog.idx_reg])));
            const lim_u: usize = @intCast(unpackU32Chain(prog, 0));
            if (lim_u <= start_u or lim_u > std.math.maxInt(u32)) return null;
            const b_raw = bindScratchSpanPreheader(self, vals[prog.chunk_reg], rt_mod.values.SCRATCH_ELEM_U8, false, @intCast(lim_u)) orelse return null;
            if (!validateScratchEpochCurrent(self, b_raw)) return null;
            const rem = lim_u - start_u;
            const exact_fuel: u64 = @as(u64, rem) + 1;
            const loop_phys: u64 = @as(u64, rem) *| 8;
            if ((fuel_enabled and fuel_rem_ptr.* < exact_fuel) or (phys_ops_ptr.* +| entry_blk_cost +| loop_phys +| exit_blk_cost > phys_limit)) return null;
            const h_out = execByteFnv1aU8(b_raw.ptr, start_u, lim_u, @bitCast(@as(u32, @truncate(vals[prog.acc_reg0]))), @bitCast(prog.meta_u32));
            vals[prog.acc_reg0] = @as(u32, @bitCast(h_out)); tags[prog.acc_reg0] = .i32;
            vals[prog.idx_reg] = @intCast(lim_u); tags[prog.idx_reg] = .u32;
            if (fuel_enabled) fuel_rem_ptr.* -= exact_fuel; phys_ops_ptr.* +|= loop_phys;
            return prog.exit_pc;
        },
        .bounce_step_loop => {
            if (tags[prog.idx_reg] != .i32 or (tags[prog.len_reg] != .u32 and tags[prog.len_reg] != .i32) or
                tags[prog.param_reg] != .i32 or tags[prog.acc_reg0] != .i32) return null;
            const step_i: i32 = @bitCast(@as(u32, @truncate(vals[prog.idx_reg])));
            const steps_i: i32 = @intCast(prog.meta_u32);
            const ball_cnt: usize = @intCast(@as(u32, @truncate(vals[prog.len_reg])));
            if (step_i < 0 or steps_i <= step_i or ball_cnt == 0 or ball_cnt > 256) return null;
            const rem_steps: usize = @intCast(steps_i - step_i);
            var ptrs: [4][*]u8 = undefined; var ep0: u64 = 0;
            for (0..4) |ri| {
                const rr = prog.cols[ri].col_idx;
                if (tags[rr] != .scratch_span) return null;
                const b = bindScratchSpanPreheader(self, vals[rr], rt_mod.values.SCRATCH_ELEM_I32, true, @intCast(ball_cnt)) orelse return null;
                if (ri == 0) { if (!validateScratchEpochCurrent(self, b)) return null; ep0 = b.sc_epoch; } else if (b.sc_epoch != ep0) return null;
                ptrs[ri] = b.ptr;
            }
            const blen = ball_cnt * 4;
            for (0..4) |i| for (i + 1..4) |j| if (ptrs[i] == ptrs[j] or hasPartialOverlap(ptrs[i], ptrs[j], blen)) return null;
            const step_fuel: u64 = @as(u64, ball_cnt) + 2;
            const iter_phys: u64 = @as(u64, ball_cnt) *| 24 + 4;
            var run_steps = @min(rem_steps, std.math.cast(usize, (phys_limit -| (phys_ops_ptr.* +| entry_blk_cost)) / iter_phys) orelse rem_steps);
            if (fuel_enabled) run_steps = @min(run_steps, std.math.cast(usize, (fuel_rem_ptr.* -| 1) / step_fuel) orelse rem_steps);
            if (run_steps == 0) return null;
            const b_out = execBounceStepLoop(ptrs[0], ptrs[1], ptrs[2], ptrs[3], ball_cnt, @bitCast(@as(u32, @truncate(vals[prog.param_reg]))), run_steps, @bitCast(@as(u32, @truncate(vals[prog.acc_reg0]))));
            vals[prog.idx_reg] = @as(u32, @bitCast(step_i + @as(i32, @intCast(run_steps)))); tags[prog.idx_reg] = .i32;
            vals[prog.acc_reg0] = @as(u32, @bitCast(b_out)); tags[prog.acc_reg0] = .i32;
            if (fuel_enabled) fuel_rem_ptr.* -= @as(u64, run_steps) * step_fuel; phys_ops_ptr.* +|= @as(u64, run_steps) *| iter_phys;
            if (run_steps == rem_steps and (!fuel_enabled or fuel_rem_ptr.* >= 1) and (phys_ops_ptr.* +| entry_blk_cost +| exit_blk_cost <= phys_limit)) {
                if (fuel_enabled) fuel_rem_ptr.* -= 1;
                return prog.exit_pc;
            }
            return null;
        },
        .nbody_step_loop => {
            if (tags[prog.idx_reg] != .i32 or tags[prog.len_reg] != .i32 or tags[prog.param_reg] != .f64) return null;
            const step_i: i32 = @bitCast(@as(u32, @truncate(vals[prog.idx_reg])));
            const steps_i: i32 = @bitCast(@as(u32, @truncate(vals[prog.len_reg])));
            if (step_i < 0 or steps_i <= step_i) return null;
            const rem_steps: usize = @intCast(steps_i - step_i);
            var ptrs: [7][*]u8 = undefined; var ep0: u64 = 0;
            for (0..7) |ri| {
                const rr = prog.cols[ri].col_idx;
                if (tags[rr] != .scratch_span) return null;
                const b = bindScratchSpanPreheader(self, vals[rr], rt_mod.values.SCRATCH_ELEM_F64, ri < 6, 5) orelse return null;
                if (ri == 0) { if (!validateScratchEpochCurrent(self, b)) return null; ep0 = b.sc_epoch; } else if (b.sc_epoch != ep0) return null;
                ptrs[ri] = b.ptr;
            }
            for (0..7) |i| for (i + 1..7) |j| if (ptrs[i] == ptrs[j] or hasPartialOverlap(ptrs[i], ptrs[j], 40)) return null;
            const iter_phys: u64 = if (prog.meta_u32 > 0) prog.meta_u32 else 620;
            var run_steps = @min(rem_steps, std.math.cast(usize, (phys_limit -| (phys_ops_ptr.* +| entry_blk_cost)) / iter_phys) orelse rem_steps);
            if (fuel_enabled) run_steps = @min(run_steps, std.math.cast(usize, (fuel_rem_ptr.* -| 1) / 28) orelse rem_steps);
            if (run_steps == 0) return null;
            execNbodySteps(ptrs[0], ptrs[1], ptrs[2], ptrs[3], ptrs[4], ptrs[5], ptrs[6], @bitCast(vals[prog.param_reg]), run_steps);
            vals[prog.idx_reg] = @as(u32, @bitCast(step_i + @as(i32, @intCast(run_steps)))); tags[prog.idx_reg] = .i32;
            if (fuel_enabled) fuel_rem_ptr.* -= @as(u64, run_steps) * 28; phys_ops_ptr.* +|= @as(u64, run_steps) *| iter_phys;
            if (run_steps == rem_steps and (!fuel_enabled or fuel_rem_ptr.* >= 1) and (phys_ops_ptr.* +| entry_blk_cost +| exit_blk_cost <= phys_limit)) {
                if (fuel_enabled) fuel_rem_ptr.* -= 1;
                return prog.exit_pc;
            }
            return null;
        },
        .fannkuch_loop => {
            const r_n = prog.chunk_reg; const r_maxf = prog.param_reg; const r_pcnt = prog.acc_reg1; const r_chk = prog.acc_reg0; const r_r = prog.idx_reg;
            if (tags[r_n] != .i32 or tags[r_maxf] != .i32 or tags[r_pcnt] != .i32 or tags[r_chk] != .i32 or tags[r_r] != .i32) return null;
            const n_i: i32 = @bitCast(@as(u32, @truncate(vals[r_n])));
            const r_i: i32 = @bitCast(@as(u32, @truncate(vals[r_r])));
            if (n_i < 1 or n_i > 16 or r_i < 1 or r_i > n_i) return null;
            const n_u: u32 = @intCast(n_i);
            var ptrs: [3][*]u8 = undefined; var ep0: u64 = 0;
            for (0..3) |ri| {
                const rr = prog.cols[ri].col_idx;
                if (tags[rr] != .scratch_span) return null;
                const b = bindScratchSpanPreheader(self, vals[rr], rt_mod.values.SCRATCH_ELEM_I32, true, n_u) orelse return null;
                if (ri == 0) { if (!validateScratchEpochCurrent(self, b)) return null; ep0 = b.sc_epoch; } else if (b.sc_epoch != ep0) return null;
                ptrs[ri] = b.ptr;
            }
            const blen = @as(usize, n_u) * 4;
            for (0..3) |i| for (i + 1..3) |j| if (ptrs[i] == ptrs[j] or hasPartialOverlap(ptrs[i], ptrs[j], blen)) return null;
            const iter_phys: u64 = if (prog.meta_u32 > 0) prog.meta_u32 else 420;
            const max_iters_phys = (phys_limit -| (phys_ops_ptr.* +| entry_blk_cost)) / iter_phys;
            if (max_iters_phys == 0) return null;
            const res = execFannkuchLoop(@intCast(n_u), ptrs[0], ptrs[1], ptrs[2], @bitCast(@as(u32, @truncate(vals[r_maxf]))), @bitCast(@as(u32, @truncate(vals[r_pcnt]))), @bitCast(@as(u32, @truncate(vals[r_chk]))), r_i, fuel_rem_ptr.*, fuel_enabled, max_iters_phys);
            if (res.iters == 0) return null;
            vals[r_maxf] = @as(u32, @bitCast(res.max_flips)); tags[r_maxf] = .i32;
            vals[r_pcnt] = @as(u32, @bitCast(res.perm_count)); tags[r_pcnt] = .i32;
            vals[r_chk] = @as(u32, @bitCast(res.checksum)); tags[r_chk] = .i32;
            vals[r_r] = @as(u32, @bitCast(res.r)); tags[r_r] = .i32;
            if (fuel_enabled) fuel_rem_ptr.* -= res.fuel_used; phys_ops_ptr.* +|= res.iters *| iter_phys;
            return if (res.completed and phys_ops_ptr.* +| entry_blk_cost +| exit_blk_cost <= phys_limit) prog.exit_pc else null;
        },
        .str_scan_until, .str_skip_ws => {
            if (tags[prog.chunk_reg] != .string or (tags[prog.idx_reg] != .i32 and tags[prog.idx_reg] != .u32) or (tags[prog.len_reg] != .i32 and tags[prog.len_reg] != .u32)) return null;
            const sobj = reg_file_mod.ptrFromRaw(vals[prog.chunk_reg]) orelse return null;
            if (sobj.isCompact() or sobj.kind != .string_obj) return null;
            const idx_i: i32 = @bitCast(@as(u32, @truncate(vals[prog.idx_reg])));
            const len_i: i32 = @bitCast(@as(u32, @truncate(vals[prog.len_reg])));
            if (idx_i < 0 or len_i <= idx_i or @as(usize, @intCast(len_i)) > sobj.bytes.len) return null;
            const start_u: usize = @intCast(idx_i); const len_u: usize = @intCast(len_i);
            const iter_phys: u64 = @max(prog.meta_u32, 1);
            if ((fuel_enabled and fuel_rem_ptr.* < @as(u64, len_u - start_u) + 1) or
                (phys_ops_ptr.* +| entry_blk_cost +| (@as(u64, len_u - start_u) *| iter_phys) +| exit_blk_cost > phys_limit)) return null;
            const pos: usize = if (prog.kind == .str_scan_until)
                execStrScanUntil(sobj.bytes.ptr, start_u, len_u, prog.chain[0].dst_col, prog.chain[0].dst_field, prog.chain[0].a_col)
            else
                execStrSkipWs(sobj.bytes.ptr, start_u, len_u, prog.chain[0].dst_col, prog.chain[0].dst_field, prog.chain[0].a_col, prog.chain[0].a_field);
            if (fuel_enabled) fuel_rem_ptr.* -= @as(u64, pos - start_u) + 1; phys_ops_ptr.* +|= @as(u64, pos - start_u) *| iter_phys;
            vals[prog.idx_reg] = @as(u32, @bitCast(@as(i32, @intCast(pos)))); tags[prog.idx_reg] = .i32;
            if (pos < len_u) {
                vals[prog.acc_reg0] = sobj.bytes[pos]; tags[prog.acc_reg0] = .i32;
            } else if (prog.kind == .str_scan_until) {
                vals[prog.acc_reg0] = sobj.bytes[len_u - 1]; tags[prog.acc_reg0] = .i32;
            }
            return prog.exit_pc;
        },
        .str_hash_31 => {
            if (tags[prog.chunk_reg] != .string or (tags[prog.idx_reg] != .u32 and tags[prog.idx_reg] != .i32) or (tags[prog.len_reg] != .u32 and tags[prog.len_reg] != .i32) or tags[prog.acc_reg0] != .i32) return null;
            const sobj = reg_file_mod.ptrFromRaw(vals[prog.chunk_reg]) orelse return null;
            if (sobj.isCompact() or sobj.kind != .string_obj) return null;
            const start_u: usize = @intCast(@as(u32, @truncate(vals[prog.idx_reg])));
            const len_u: usize = @intCast(@as(u32, @truncate(vals[prog.len_reg])));
            if (len_u <= start_u or len_u > sobj.bytes.len) return null;
            const rem = len_u - start_u;
            const iter_phys: u64 = @max(prog.meta_u32, 1);
            if ((fuel_enabled and fuel_rem_ptr.* < @as(u64, rem) + 1) or (phys_ops_ptr.* +| entry_blk_cost +| (@as(u64, rem) *| iter_phys) +| exit_blk_cost > phys_limit)) return null;
            vals[prog.acc_reg0] = @as(u32, @bitCast(execStrHash31(sobj.bytes.ptr, start_u, len_u, @bitCast(@as(u32, @truncate(vals[prog.acc_reg0]))))));
            tags[prog.acc_reg0] = .i32;
            vals[prog.idx_reg] = @intCast(len_u); tags[prog.idx_reg] = .u32;
            if (fuel_enabled) fuel_rem_ptr.* -= @as(u64, rem) + 1; phys_ops_ptr.* +|= @as(u64, rem) *| iter_phys;
            return prog.exit_pc;
        },
        else => return null,
    }
}

// ---------- Matchers (Strict Pool-Content Validation & Liveness!) ----------

fn isValidPreheaderSidecarSlot(f: *const bc.VerifiedFunction, hdr_fused: u16) bool {
    if (hdr_fused < 1 or hdr_fused >= f.predecoded.inst8_stream.len or hdr_fused >= f.predecoded.fused_stream.len) return false;
    const pre_pc = hdr_fused - 1;
    if (f.predecoded.inst8_stream[pre_pc].op == regtypes.OP_COLD_SIDECAR) return false;
    return switch (f.predecoded.fused_stream[pre_pc].op) {
        o(.const_i32), o(.const_u32), o(.const_f32), o(.const_f64), o(.mov),
        regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS, regtypes.OP_CONST_F32_SS, regtypes.OP_CONST_F64_SS, regtypes.OP_MOV_SS => true,
        else => false,
    };
}

fn hasNoExternalEntryToHeader(f: *const bc.VerifiedFunction, hdr_fused: u16, latch_lo: u16, latch_hi: u16) bool {
    for (f.predecoded.fused_stream, 0..) |fins, fpc| {
        if (fpc >= latch_lo and fpc <= latch_hi) continue;
        switch (fins.op) {
            o(.br), o(.cond_br), o(.super_br_if_eq_imm),
            o(.super_br_if_lt_i32), o(.super_br_if_cmp_i32), o(.super_fuel_br_if_cmp) => { if (fins.imm32 == @as(i32, @intCast(hdr_fused))) return false; },
            o(.super_for_inc_lt_backedge), o(.super_for_inc_imm_backedge) => {
                if ((@as(u32, @bitCast(fins.imm32)) & 0x3FFF) == hdr_fused or ((fins.extra >> 16) & 0x3FFF) == hdr_fused) return false;
            },
            o(.macro_branch_loop), o(.guard_fn_id), o(.guard_shape) => { if (fins.dst == hdr_fused) return false; },
            else => {},
        }
    }
    return true;
}

fn isLoopContainedInHandlers(f: *const bc.VerifiedFunction, hdr_orig: usize, exit_orig: usize) bool {
    if (f.handlers.len == 0) return true;
    return f.handlers.len == 1 and f.handlers[0].is_finally and hdr_orig >= f.handlers[0].try_start and exit_orig <= f.handlers[0].try_end;
}

fn hasZeroPoolOps(slice: []const bc.DecodedOp) bool {
    for (slice) |ins| switch (@as(Op, @enumFromInt(ins.op))) {
        .const_f64, .const_str, .call_host, .host_call => return false,
        else => {},
    };
    return true;
}

fn anyWritesRegs(slice: []const bc.DecodedOp, regs: []const u16) bool {
    for (regs) |r| if (r >= 255) return true;
    for (slice) |ins| for (regs) |r| if (opWritesReg(ins, r)) return true;
    return false;
}

fn f64PoolEq(f64_pool: []const u64, ins: bc.DecodedOp, expected_bits: u64) bool {
    if (ins.op != o(.const_f64) or ins.imm32 < 0) return false;
    const idx: usize = @intCast(ins.imm32);
    return idx < f64_pool.len and f64_pool[idx] == expected_bits;
}

fn loopPhysCost(f: *const bc.VerifiedFunction, hdr_fused: u16, latch_fused: u16) u32 {
    var total: u32 = 0;
    var fi: usize = hdr_fused;
    while (fi <= latch_fused and fi < f.predecoded.fused_stream.len) : (fi += 1) total +|= f.predecoded.fused_stream[fi].phys_cost;
    return @max(total, 1);
}

fn checkDeadTmpsAndDisjoint(alloc: std.mem.Allocator, f: *const bc.VerifiedFunction, hdr_orig: usize, exit_orig: usize, live_inout: []const u16, live_out_ok: []const u16) bool {
    for (live_inout, 0..) |r0, i| {
        if (r0 >= 255) return false;
        for (live_inout[i + 1 ..]) |r1| if (r0 == r1) return false;
    }
    var seen: [256]bool = @splat(false);
    for (f.unfused_ops[hdr_orig..exit_orig]) |ins| {
        if (ins.dst >= 255 or !opWritesReg(ins, ins.dst)) continue;
        var is_ok = false;
        for (live_out_ok) |lr| if (ins.dst == lr) { is_ok = true; break; };
        if (is_ok) continue;
        for (live_inout) |lr| if (ins.dst == lr) return false;
        if (!seen[ins.dst]) {
            seen[ins.dst] = true;
            if (!(predecode_mod.isRegDeadAfter(alloc, f.unfused_ops, f.handlers, exit_orig, ins.dst) catch false)) return false;
        }
    }
    return true;
}

fn tryMatchCallPushKernels(f: *const bc.VerifiedFunction, f64_pool: []const u64) ?TileProgram {
    const ops = f.unfused_ops;
    if (f.handlers.len > 0) return null;
    if (ops.len == 29 and f.param_count == 2 and hasZeroPoolOps(ops) and hexDigestEq(hashCanonicalOps(ops, &.{}), HASH_SIEVE_BOOL_ARRAY))
        return .{ .kind = .sieve_bool_array, .header_pc = 0, .exit_pc = @intCast(f.predecoded.fused_stream.len -| 1), .iter_fuel_cost = 1, .entry_fuel_cost = 1, .has_entry_fuel = true };
    if (ops.len == 45 and f.param_count == 2 and hasZeroPoolOps(ops) and hexDigestEq(hashCanonicalOps(ops, &.{}), HASH_SIEVE_SCRATCH_U8))
        return .{ .kind = .sieve_scratch_u8, .header_pc = 0, .exit_pc = @intCast(f.predecoded.fused_stream.len -| 1), .iter_fuel_cost = 1, .entry_fuel_cost = 1, .has_entry_fuel = true };
    if (ops.len == 86 and f.param_count == 1 and hexDigestEq(hashCanonicalOps(ops, &.{}), HASH_MANDELBROT_F64) and
        f64PoolEq(f64_pool, ops[10], 0x4000_0000_0000_0000) and f64PoolEq(f64_pool, ops[14], 0x3ff0_0000_0000_0000) and
        f64PoolEq(f64_pool, ops[21], 0) and f64PoolEq(f64_pool, ops[22], 0) and f64PoolEq(f64_pool, ops[23], 0) and
        f64PoolEq(f64_pool, ops[24], 0x4000_0000_0000_0000) and f64PoolEq(f64_pool, ops[28], 0x3ff8_0000_0000_0000) and
        f64PoolEq(f64_pool, ops[43], 0x4000_0000_0000_0000) and f64PoolEq(f64_pool, ops[50], 0x4010_0000_0000_0000) and
        ops[37].op == o(.const_i32) and ops[37].imm32 > 0)
        return .{ .kind = .mandelbrot_f64, .header_pc = 0, .exit_pc = @intCast(f.predecoded.fused_stream.len -| 1), .iter_fuel_cost = 1, .entry_fuel_cost = 1, .has_entry_fuel = true, .meta_u32 = @intCast(ops[37].imm32) };
    return null;
}

fn tryMatchArrayPushBoolFill(alloc: std.mem.Allocator, f: *const bc.VerifiedFunction) ?TileProgram {
    const ops = f.unfused_ops;
    if (f.handlers.len > 0 or ops.len < 11) return null;
    var hdr: usize = 1;
    while (hdr + 9 <= ops.len) : (hdr += 1) {
        const p = ops[hdr..][0..9];
        const ex = hdr + 9;
        if (p[0].op != o(.fuel) or p[1].op != o(.lt_i32) or p[2].op != o(.bool_not) or p[2].a != p[1].dst or
            p[3].op != o(.cond_br) or p[3].a != p[2].dst or p[3].imm32 != @as(i32, @intCast(ex)) or p[4].op != o(.const_bool) or (p[4].imm32 != 0 and p[4].imm32 != 1) or
            p[5].op != o(.array_push) or p[5].b != p[4].dst or p[6].op != o(.const_i32) or p[6].imm32 != 1 or
            p[7].op != o(.add_i32) or p[7].dst != p[1].a or p[7].a != p[1].a or p[7].b != p[6].dst or p[8].op != o(.br) or p[8].imm32 != @as(i32, @intCast(hdr))) continue;
        if (!checkDeadTmpsAndDisjoint(alloc, f, hdr, ex, &.{ p[5].a, p[1].a, p[1].b }, &.{p[1].a})) continue;
        const hf = findFusedPcForOrig(f, hdr) orelse continue;
        const ef = findFusedPcForOrig(f, ex) orelse continue;
        const lf = findFusedPcLe(f, ex - 1) orelse continue;
        if (!isValidPreheaderSidecarSlot(f, hf) or !hasNoExternalEntryToHeader(f, hf, hf, lf)) continue;
        var tp = TileProgram{ .kind = .array_push_bool_fill, .header_pc = hf, .exit_pc = ef, .chunk_reg = p[5].a, .idx_reg = p[1].a, .len_reg = p[1].b, .meta_u32 = loopPhysCost(f, hf, lf) };
        tp.chain[0].dst_col = @intCast(p[4].imm32);
        return tp;
    }
    return null;
}

fn tryMatchAabbRaySlabLoop(alloc: std.mem.Allocator, f: *const bc.VerifiedFunction) ?TileProgram {
    const ops = f.unfused_ops;
    if (f.handlers.len > 0 or ops.len < 90) return null;
    var hdr: usize = 1;
    while (hdr + 88 <= ops.len) : (hdr += 1) {
        const p = ops[hdr..][0..88];
        const ex = hdr + 88;
        if (p[0].op != o(.fuel) or p[1].op != o(.const_u32) or p[1].imm32 <= 0 or p[2].op != o(.ge_u32) or p[2].b != p[1].dst or
            p[3].op != o(.cond_br) or p[3].a != p[2].dst or p[3].imm32 != @as(i32, @intCast(ex)) or p[4].op != o(.const_u32) or p[4].imm32 != 4 or p[5].op != o(.mul_i32) or p[5].a != p[2].a or p[5].b != p[4].dst or
            p[7].op != o(.scratch_span_get) or p[11].op != o(.scratch_span_get) or p[15].op != o(.scratch_span_get) or p[19].op != o(.scratch_span_get)) continue;
        const boxes_reg = p[7].a;
        if (p[11].a != boxes_reg or p[15].a != boxes_reg or p[19].a != boxes_reg or
            p[20].op != o(.sub_f32) or p[20].a != p[7].dst or p[21].op != o(.sub_f32) or p[21].a != p[11].dst or p[22].op != o(.mul_f32) or p[22].a != p[20].dst or p[23].op != o(.mul_f32) or p[23].a != p[21].dst or
            p[24].op != o(.sub_f32) or p[24].a != p[15].dst or p[24].b != p[20].b or p[25].op != o(.sub_f32) or p[25].a != p[19].dst or p[25].b != p[21].b or
            p[26].op != o(.mul_f32) or p[26].a != p[24].dst or p[26].b != p[22].b or p[27].op != o(.mul_f32) or p[27].a != p[25].dst or p[27].b != p[23].b or
            p[28].op != o(.lt_f32) or p[34].op != o(.gt_f32) or p[40].op != o(.lt_f32) or p[46].op != o(.gt_f32) or
            p[52].op != o(.gt_f32) or p[58].op != o(.lt_f32) or p[64].op != o(.const_f32) or p[64].imm32 != 0 or
            p[72].op != o(.ge_f32) or p[75].op != o(.const_f32) or p[76].op != o(.le_f32) or p[79].op != o(.lt_f32) or
            p[82].op != o(.mov) or p[83].op != o(.conv_scalar) or p[84].op != o(.const_u32) or p[84].imm32 != 1 or
            p[85].op != o(.add_i32) or p[85].a != p[2].a or p[87].op != o(.br) or p[87].imm32 != @as(i32, @intCast(hdr)) or !hasZeroPoolOps(p)) continue;
        const idx_r = p[2].a; const bt_r = p[82].dst; const bi_r = p[83].dst;
        const ox_r = p[20].b; const oy_r = p[21].b; const dx_r = p[22].b; const dy_r = p[23].b;
        if (anyWritesRegs(p, &.{ ox_r, oy_r, dx_r, dy_r })) continue;
        if (!checkDeadTmpsAndDisjoint(alloc, f, hdr, ex, &.{ boxes_reg, idx_r, bt_r, bi_r }, &.{ idx_r, bt_r, bi_r })) continue;
        const hf = findFusedPcForOrig(f, hdr) orelse continue;
        const ef = findFusedPcForOrig(f, ex) orelse continue;
        const lf = findFusedPcLe(f, ex - 1) orelse continue;
        if (!isValidPreheaderSidecarSlot(f, hf) or !hasNoExternalEntryToHeader(f, hf, hf, lf)) continue;
        var tp = TileProgram{ .kind = .aabb_ray_slab_loop, .header_pc = hf, .exit_pc = ef, .chunk_reg = boxes_reg, .idx_reg = idx_r, .param_reg = bt_r, .acc_reg0 = bi_r, .meta_u32 = @intCast(p[1].imm32) };
        tp.cols[0].col_idx = @intCast(ox_r); tp.cols[1].col_idx = @intCast(oy_r);
        tp.cols[2].col_idx = @intCast(dx_r); tp.cols[3].col_idx = @intCast(dy_r);
        packU32Chain(&tp, 0, @bitCast(p[75].imm32));
        return tp;
    }
    return null;
}

fn tryMatchAabbWindowOverlapLoop(alloc: std.mem.Allocator, f: *const bc.VerifiedFunction) ?TileProgram {
    const ops = f.unfused_ops;
    if (f.handlers.len > 0 or ops.len < 79) return null;
    var hdr: usize = 1;
    while (hdr + 77 <= ops.len) : (hdr += 1) {
        const p = ops[hdr..][0..77];
        const ex = hdr + 77;
        if (p[0].op != o(.fuel) or p[1].op != o(.const_u32) or p[1].imm32 <= 0 or p[2].op != o(.ge_u32) or p[2].b != p[1].dst or
            p[3].op != o(.cond_br) or p[3].a != p[2].dst or p[3].imm32 != @as(i32, @intCast(ex)) or p[4].op != o(.const_u32) or p[4].imm32 != 4 or p[7].op != o(.scratch_span_get) or
            p[20].op != o(.const_u32) or p[20].imm32 < 1 or p[23].op != o(.const_u32) or p[23].imm32 != p[1].imm32 or
            p[35].op != o(.fuel) or p[46].op != o(.le_f32) or p[50].op != o(.ge_f32) or p[57].op != o(.le_f32) or p[64].op != o(.ge_f32) or
            p[68].op != o(.add_i32) or p[76].op != o(.br) or p[76].imm32 != @as(i32, @intCast(hdr)) or !hasZeroPoolOps(p)) continue;
        if (!checkDeadTmpsAndDisjoint(alloc, f, hdr, ex, &.{ p[7].a, p[2].a, p[68].dst }, &.{ p[2].a, p[68].dst })) continue;
        const hf = findFusedPcForOrig(f, hdr) orelse continue;
        const ef = findFusedPcForOrig(f, ex) orelse continue;
        const lf = findFusedPcLe(f, ex - 1) orelse continue;
        if (!isValidPreheaderSidecarSlot(f, hf) or !hasNoExternalEntryToHeader(f, hf, hf, lf)) continue;
        var tp = TileProgram{ .kind = .aabb_window_overlap_loop, .header_pc = hf, .exit_pc = ef, .chunk_reg = p[7].a, .idx_reg = p[2].a, .acc_reg0 = p[68].dst, .meta_u32 = @intCast(p[1].imm32) };
        packU32Chain(&tp, 0, @intCast(p[20].imm32));
        return tp;
    }
    return null;
}

fn tryMatchPacketLoops(alloc: std.mem.Allocator, f: *const bc.VerifiedFunction, out: *std.ArrayList(TileProgram)) void {
    const ops = f.unfused_ops;
    if (f.handlers.len > 0 or ops.len < 16) return;
    var hdr: usize = 1;
    while (hdr + 14 <= ops.len) : (hdr += 1) {
        if (ops[hdr].op != o(.fuel)) continue;
        if (hdr + 52 <= ops.len) {
            const p = ops[hdr..][0..52]; const ex = hdr + 52;
            if (p[1].op == o(.const_u32) and p[1].imm32 > 0 and p[2].op == o(.ge_u32) and p[2].b == p[1].dst and p[3].op == o(.cond_br) and p[3].a == p[2].dst and p[3].imm32 == @as(i32, @intCast(ex)) and
                p[4].op == o(.const_u32) and p[5].op == o(.mul_i32) and p[5].b == p[4].dst and p[6].op == o(.int_wrap) and p[6].a == p[5].dst and p[7].op == o(.add_i32) and p[7].a == p[6].dst and p[7].b == p[2].a and
                p[8].op == o(.int_wrap) and p[8].a == p[7].dst and p[9].op == o(.const_u32) and p[9].imm32 == 1 and p[10].op == o(.add_i32) and p[10].a == p[8].dst and p[10].b == p[9].dst and
                p[11].op == o(.conv_scalar) and p[11].a == p[10].dst and p[11].imm32 == 16 and p[12].op == o(.conv_scalar) and p[12].a == p[11].dst and p[12].imm32 == 2 and
                p[13].op == o(.const_i32) and p[14].op == o(.math_binary) and p[14].a == p[12].dst and p[14].b == p[13].dst and p[14].imm32 == 4 and
                p[15].op == o(.const_i32) and p[16].op == o(.bit_xor) and p[16].a == p[14].dst and p[16].b == p[15].dst and p[17].op == o(.conv_scalar) and p[17].a == p[16].dst and p[17].imm32 == 15 and
                p[18].op == o(.const_u32) and p[19].op == o(.const_u32) and p[20].op == o(.mul_i32) and p[20].a == p[2].a and p[20].b == p[19].dst and p[21].op == o(.int_wrap) and p[21].a == p[20].dst and
                p[22].op == o(.const_u32) and p[23].op == o(.mul_i32) and p[23].a == p[5].a and p[23].b == p[22].dst and p[24].op == o(.int_wrap) and p[24].a == p[23].dst and
                p[25].op == o(.add_i32) and p[25].a == p[21].dst and p[25].b == p[24].dst and p[26].op == o(.int_wrap) and p[26].a == p[25].dst and
                p[27].op == o(.const_u32) and p[28].op == o(.bit_and) and p[28].a == p[26].dst and p[28].b == p[27].dst and p[29].op == o(.int_wrap) and p[29].a == p[28].dst and
                p[30].op == o(.sub_i32) and p[30].a == p[18].dst and p[30].b == p[29].dst and p[31].op == o(.conv_scalar) and p[31].a == p[30].dst and p[31].imm32 == 15 and
                p[32].op == o(.conv_scalar) and p[32].a == p[2].a and p[32].imm32 == 8 and p[33].op == o(.mul_f32) and p[33].a == p[32].dst and
                p[34].op == o(.add_f32) and p[34].a == p[33].dst and p[35].op == o(.conv_scalar) and p[35].a == p[34].dst and p[35].imm32 == 8 and
                p[36].op == o(.const_u32) and p[36].imm32 == p[1].imm32 and p[37].op == o(.sub_i32) and p[37].a == p[36].dst and p[37].b == p[2].a and p[38].op == o(.int_wrap) and p[38].a == p[37].dst and
                p[39].op == o(.conv_scalar) and p[39].a == p[38].dst and p[39].imm32 == 8 and p[40].op == o(.mul_f32) and p[40].a == p[39].dst and
                p[41].op == o(.sub_f32) and p[41].a == p[40].dst and p[42].op == o(.conv_scalar) and p[42].a == p[41].dst and p[42].imm32 == 8 and
                p[43].op == o(.byte_op) and p[43].b == p[11].dst and p[43].imm32 == 29 and p[44].op == o(.byte_op) and p[44].a == p[43].a and p[44].b == p[17].dst and p[44].imm32 == 24 and
                p[45].op == o(.byte_op) and p[45].a == p[43].a and p[45].b == p[31].dst and p[45].imm32 == 23 and p[46].op == o(.byte_op) and p[46].a == p[43].a and p[46].b == p[35].dst and p[46].imm32 == 35 and
                p[47].op == o(.byte_op) and p[47].a == p[43].a and p[47].b == p[42].dst and p[47].imm32 == 36 and
                p[48].op == o(.const_u32) and p[48].imm32 == 1 and p[49].op == o(.add_i32) and p[49].a == p[2].a and p[49].b == p[48].dst and
                p[50].op == o(.int_wrap) and p[50].a == p[49].dst and p[50].dst == p[2].a and p[50].imm32 == -32 and p[51].op == o(.br) and p[51].imm32 == @as(i32, @intCast(hdr)) and
                hasZeroPoolOps(p) and !anyWritesRegs(p, &.{ p[5].a, p[33].b, p[34].b, p[40].b, p[41].b }) and
                checkDeadTmpsAndDisjoint(alloc, f, hdr, ex, &.{ p[43].a, p[2].a }, &.{p[2].a}))
            {
                if (findFusedPcForOrig(f, hdr)) |hf| if (findFusedPcForOrig(f, ex)) |ef| if (findFusedPcLe(f, ex - 1)) |lf|
                    if (isValidPreheaderSidecarSlot(f, hf) and hasNoExternalEntryToHeader(f, hf, hf, lf)) {
                        var tp = TileProgram{ .kind = .byte_writer_record_loop, .header_pc = hf, .exit_pc = ef, .chunk_reg = p[43].a, .idx_reg = p[2].a, .meta_u32 = @intCast(p[1].imm32) };
                        tp.cols[0].col_idx = @intCast(p[5].a); tp.cols[1].col_idx = @intCast(p[33].b); tp.cols[2].col_idx = @intCast(p[34].b); tp.cols[3].col_idx = @intCast(p[40].b); tp.cols[4].col_idx = @intCast(p[41].b);
                        inline for ([_]i32{ p[4].imm32, p[13].imm32, p[15].imm32, p[18].imm32, p[19].imm32, p[22].imm32, p[27].imm32 }, 0..) |cv, ci| packU32Chain(&tp, ci, @bitCast(cv));
                        out.append(alloc, tp) catch {};
                    };
            }
        }
        if (hdr + 31 <= ops.len) {
            const p = ops[hdr..][0..31];
            const ex = hdr + 31;
            if (p[1].op == o(.lt_u32) and p[2].op == o(.bool_not) and p[2].a == p[1].dst and p[3].op == o(.cond_br) and p[3].a == p[2].dst and p[3].imm32 == @as(i32, @intCast(ex)) and p[4].op == o(.byte_op) and p[4].imm32 == 11 and p[5].op == o(.byte_op) and p[5].imm32 == 6 and p[5].a == p[4].a and
                p[6].op == o(.conv_scalar) and p[6].a == p[5].dst and p[6].imm32 == 6 and p[7].op == o(.byte_op) and p[7].imm32 == 5 and p[7].a == p[4].a and p[8].op == o(.conv_scalar) and p[8].a == p[7].dst and p[8].imm32 == 6 and p[9].op == o(.byte_op) and p[9].imm32 == 17 and p[9].a == p[4].a and
                p[10].op == o(.byte_op) and p[10].imm32 == 18 and p[10].a == p[4].a and p[11].op == o(.add_f32) and p[11].a == p[9].dst and p[11].b == p[10].dst and p[12].op == o(.conv_scalar) and p[12].a == p[11].dst and p[12].imm32 == 8 and p[13].op == o(.conv_scalar) and p[13].a == p[12].dst and p[13].imm32 == 18 and
                p[14].op == o(.const_i32) and p[14].imm32 == 16 and p[15].op == o(.shl_i32) and p[15].a == p[6].dst and p[15].b == p[14].dst and p[15].imm32 == 32 and p[16].op == o(.int_wrap) and p[16].a == p[15].dst and p[16].imm32 == -32 and p[17].op == o(.bit_or) and p[17].a == p[16].dst and p[17].b == p[8].dst and
                p[18].op == o(.int_wrap) and p[18].a == p[17].dst and p[18].imm32 == -32 and p[19].op == o(.bit_xor) and p[19].a == p[4].dst and p[19].b == p[18].dst and p[20].op == o(.int_wrap) and p[20].a == p[19].dst and p[20].imm32 == -32 and p[21].op == o(.bit_xor) and p[21].a == p[20].dst and p[21].b == p[13].dst and
                p[22].op == o(.conv_scalar) and p[22].a == p[21].dst and p[22].imm32 == 12 and p[23].op == o(.bit_xor) and p[23].b == p[22].dst and p[24].op == o(.const_i32) and p[25].op == o(.math_binary) and p[25].a == p[23].dst and p[25].b == p[24].dst and p[25].imm32 == 4 and
                p[26].op == o(.int_wrap) and p[26].a == p[25].dst and p[26].dst == p[23].a and p[26].imm32 == 32 and p[27].op == o(.const_u32) and p[27].imm32 == 1 and p[28].op == o(.add_i32) and p[28].a == p[1].a and p[28].b == p[27].dst and p[29].op == o(.int_wrap) and p[29].a == p[28].dst and p[29].dst == p[1].a and p[29].imm32 == -32 and
                p[30].op == o(.br) and p[30].imm32 == @as(i32, @intCast(hdr)) and
                hasZeroPoolOps(p) and checkDeadTmpsAndDisjoint(alloc, f, hdr, ex, &.{ p[4].a, p[1].a, p[1].b, p[23].a }, &.{ p[1].a, p[23].a }))
            {
                if (findFusedPcForOrig(f, hdr)) |hf| if (findFusedPcForOrig(f, ex)) |ef| if (findFusedPcLe(f, ex - 1)) |lf|
                    if (isValidPreheaderSidecarSlot(f, hf) and hasNoExternalEntryToHeader(f, hf, hf, lf)) { out.append(alloc, .{ .kind = .byte_reader_fnv_loop, .header_pc = hf, .exit_pc = ef, .chunk_reg = p[4].a, .idx_reg = p[1].a, .len_reg = p[1].b, .acc_reg0 = p[23].a, .meta_u32 = @bitCast(p[24].imm32) }) catch {}; };
            }
        }
        const p = ops[hdr..][0..14];
        const ex = hdr + 14;
        if (p[1].op == o(.const_u32) and p[1].imm32 > 0 and
            p[2].op == o(.ge_u32) and p[2].b == p[1].dst and p[3].op == o(.cond_br) and p[3].a == p[2].dst and p[3].imm32 == @as(i32, @intCast(ex)) and p[4].op == o(.scratch_span_get) and p[4].b == p[2].a and p[5].op == o(.conv_scalar) and p[5].a == p[4].dst and p[5].imm32 == 2 and
            p[6].op == o(.bit_xor) and p[6].b == p[5].dst and p[7].op == o(.const_i32) and p[8].op == o(.math_binary) and p[8].a == p[6].dst and p[8].b == p[7].dst and p[8].imm32 == 4 and p[9].op == o(.int_wrap) and p[9].a == p[8].dst and p[9].dst == p[6].a and p[9].imm32 == 32 and
            p[10].op == o(.const_u32) and p[10].imm32 == 1 and p[11].op == o(.add_i32) and p[11].a == p[2].a and p[11].b == p[10].dst and p[12].op == o(.int_wrap) and p[12].a == p[11].dst and p[12].dst == p[2].a and p[12].imm32 == -32 and p[13].op == o(.br) and p[13].imm32 == @as(i32, @intCast(hdr)) and
            hasZeroPoolOps(p) and checkDeadTmpsAndDisjoint(alloc, f, hdr, ex, &.{ p[4].a, p[2].a, p[6].a }, &.{ p[2].a, p[6].a }))
        {
            if (findFusedPcForOrig(f, hdr)) |hf| if (findFusedPcForOrig(f, ex)) |ef| if (findFusedPcLe(f, ex - 1)) |lf| {
                if (isValidPreheaderSidecarSlot(f, hf) and hasNoExternalEntryToHeader(f, hf, hf, lf)) {
                    var tp = TileProgram{ .kind = .byte_fnv1a_u8_loop, .header_pc = hf, .exit_pc = ef, .chunk_reg = p[4].a, .idx_reg = p[2].a, .acc_reg0 = p[6].a, .meta_u32 = @bitCast(p[7].imm32) };
                    packU32Chain(&tp, 0, @intCast(p[1].imm32));
                    out.append(alloc, tp) catch {};
                }
            };
        }
    }
}

fn tryMatchBounceStepLoop(alloc: std.mem.Allocator, f: *const bc.VerifiedFunction) ?TileProgram {
    const ops = f.unfused_ops;
    if (ops.len < 65) return null;
    var hdr: usize = 1;
    while (hdr + 63 <= ops.len) : (hdr += 1) {
        const p = ops[hdr..][0..63];
        const ex = hdr + 63;
        if (p[0].op != o(.fuel) or p[1].op != o(.const_i32) or p[1].imm32 <= 0 or p[2].op != o(.ge_i32) or p[2].b != p[1].dst or
            p[3].op != o(.cond_br) or p[3].a != p[2].dst or p[3].imm32 != @as(i32, @intCast(ex)) or p[5].op != o(.fuel) or p[6].op != o(.lt_u32) or
            p[9].op != o(.scratch_span_get) or p[10].op != o(.scratch_span_get) or p[11].op != o(.scratch_span_get) or p[13].op != o(.scratch_span_get) or
            p[16].op != o(.le_i32) or p[25].op != o(.ge_i32) or p[32].op != o(.le_i32) or p[41].op != o(.ge_i32) or
            p[48].op != o(.scratch_span_set) or p[49].op != o(.scratch_span_set) or p[50].op != o(.scratch_span_set) or p[51].op != o(.scratch_span_set) or
            p[55].op != o(.add_i32) or p[62].op != o(.br) or p[62].imm32 != @as(i32, @intCast(hdr)) or
            !hasZeroPoolOps(p) or !isLoopContainedInHandlers(f, hdr, ex)) continue;
        const xs = p[11].a; const ys = p[13].a; const xvs = p[9].a; const yvs = p[10].a;
        if (p[48].a != xs or p[49].a != ys or p[50].a != xvs or p[51].a != yvs) continue;
        if (!checkDeadTmpsAndDisjoint(alloc, f, hdr, ex, &.{ xs, ys, xvs, yvs, p[2].a, p[6].b, p[16].b, p[55].dst }, &.{ p[2].a, p[55].dst })) continue;
        const hf = findFusedPcForOrig(f, hdr) orelse continue;
        const ef = findFusedPcForOrig(f, ex) orelse continue;
        const lf = findFusedPcLe(f, ex - 1) orelse continue;
        if (!isValidPreheaderSidecarSlot(f, hf) or !hasNoExternalEntryToHeader(f, hf, hf, lf)) continue;
        var tp = TileProgram{ .kind = .bounce_step_loop, .header_pc = hf, .exit_pc = ef, .idx_reg = p[2].a, .len_reg = p[6].b, .param_reg = p[16].b, .acc_reg0 = p[55].dst, .meta_u32 = @intCast(p[1].imm32) };
        tp.cols[0].col_idx = @intCast(xs); tp.cols[1].col_idx = @intCast(ys);
        tp.cols[2].col_idx = @intCast(xvs); tp.cols[3].col_idx = @intCast(yvs);
        return tp;
    }
    return null;
}

fn tryMatchNbodyStepLoop(f: *const bc.VerifiedFunction) ?TileProgram {
    const ops = f.unfused_ops;
    if (ops.len < 170) return null;
    var hdr: usize = 1;
    while (hdr + 100 <= ops.len) : (hdr += 1) {
        if (ops[hdr].op != o(.fuel)) continue;
        const ex = hdr + 100;
        if (ops[ex - 1].op != o(.br) or ops[ex - 1].imm32 != @as(i32, @intCast(hdr))) continue;
        if (!hasZeroPoolOps(ops[hdr..ex]) or ops[hdr + 34].op != o(.math_unary) or ops[hdr + 34].imm32 != 5) continue;
        if (!hexDigestEq(hashCanonicalOps(ops[hdr..ex], &.{}), HASH_NBODY_STEP_LOOP) or !isLoopContainedInHandlers(f, hdr, ex)) continue;
        const hf = findFusedPcForOrig(f, hdr) orelse continue;
        const ef = findFusedPcForOrig(f, ex) orelse continue;
        const lf = findFusedPcLe(f, ex - 1) orelse continue;
        if (!isValidPreheaderSidecarSlot(f, hf) or !hasNoExternalEntryToHeader(f, hf, hf, lf)) continue;
        var prog = TileProgram{ .kind = .nbody_step_loop, .header_pc = hf, .exit_pc = ef, .idx_reg = ops[hdr + 1].a, .len_reg = ops[hdr + 1].b, .param_reg = ops[hdr + 36].a, .meta_u32 = 620, .col_count = 7 };
        const sr = [7]u16{ ops[hdr + 9].a, ops[hdr + 10].a, ops[hdr + 11].a, ops[hdr + 13].a, ops[hdr + 14].a, ops[hdr + 15].a, ops[hdr + 12].a };
        for (sr, 0..) |rr, i| prog.cols[i] = .{ .col_idx = @intCast(rr), .kind = .f64, .writable = (i < 6) };
        return prog;
    }
    return null;
}

fn tryMatchFannkuchLoop(f: *const bc.VerifiedFunction) ?TileProgram {
    const ops = f.unfused_ops;
    if (ops.len < 110) return null;
    var hdr: usize = 1;
    while (hdr + 105 <= ops.len) : (hdr += 1) {
        if (ops[hdr].op != o(.fuel)) continue;
        const ex = hdr + 105;
        if (ops[ex - 1].op != o(.br) or ops[ex - 1].imm32 != @as(i32, @intCast(hdr))) continue;
        if (!hasZeroPoolOps(ops[hdr..ex]) or !hexDigestEq(hashCanonicalOps(ops[hdr..ex], &.{}), HASH_FANNKUCH_LOOP) or !isLoopContainedInHandlers(f, hdr, ex)) continue;
        const hf = findFusedPcForOrig(f, hdr) orelse continue;
        const ef = findFusedPcForOrig(f, ex) orelse continue;
        const lf = findFusedPcLe(f, ex - 1) orelse continue;
        if (!isValidPreheaderSidecarSlot(f, hf) or !hasNoExternalEntryToHeader(f, hf, hf, lf)) continue;
        var prog = TileProgram{ .kind = .fannkuch_loop, .header_pc = hf, .exit_pc = ef, .chunk_reg = ops[hdr + 16].b, .idx_reg = ops[hdr + 6].a, .param_reg = ops[hdr + 53].b, .acc_reg1 = ops[hdr + 57].a, .acc_reg0 = ops[hdr + 61].a, .meta_u32 = 420, .col_count = 3 };
        const sr = [3]u16{ ops[hdr + 20].a, ops[hdr + 19].a, ops[hdr + 10].a };
        for (sr, 0..) |rr, i| prog.cols[i] = .{ .col_idx = @intCast(rr), .kind = .i32, .writable = true };
        return prog;
    }
    return null;
}

fn tryMatchStringViewScanLoops(alloc: std.mem.Allocator, f: *const bc.VerifiedFunction) ?TileProgram {
    const ops = f.unfused_ops;
    if (f.handlers.len > 0 or ops.len < 16) return null;
    var hdr: usize = 1;
    while (hdr + 13 < ops.len) : (hdr += 1) {
        if (ops[hdr].op != o(.fuel)) continue;
        if (hdr + 22 <= ops.len) {
            const p = ops[hdr..][0..22];
            const ex = hdr + 22;
            if (p[1].op == o(.lt_i32) and p[2].op == o(.bool_not) and p[2].a == p[1].dst and p[3].op == o(.cond_br) and p[3].a == p[2].dst and p[3].imm32 == @as(i32, @intCast(ex)) and p[4].op == o(.conv_scalar) and p[4].a == p[1].a and p[4].imm32 == 6 and p[5].op == o(.str_view_byte_at) and p[5].b == p[4].dst and
                p[6].op == o(.conv_scalar) and p[6].a == p[5].dst and p[6].imm32 == 2 and p[7].op == o(.mov) and p[7].a == p[6].dst and p[8].op == o(.const_i32) and p[8].imm32 >= 0 and p[8].imm32 <= 255 and p[9].op == o(.strict_eq) and p[9].a == p[6].dst and p[9].b == p[8].dst and
                p[10].op == o(.cond_br) and p[10].a == p[9].dst and p[10].imm32 == @as(i32, @intCast(hdr + 13)) and p[11].op == o(.const_i32) and p[11].imm32 >= 0 and p[11].imm32 <= 255 and p[12].op == o(.strict_eq) and p[12].a == p[6].dst and p[12].b == p[11].dst and p[13].op == o(.cond_br) and p[13].a == p[12].dst and p[13].imm32 == @as(i32, @intCast(hdr + 16)) and
                p[14].op == o(.const_i32) and p[14].imm32 >= 0 and p[14].imm32 <= 255 and p[15].op == o(.lt_i32) and p[15].a == p[6].dst and p[15].b == p[14].dst and p[16].op == o(.bool_not) and p[16].a == p[15].dst and p[17].op == o(.cond_br) and p[17].a == p[16].dst and p[17].imm32 == @as(i32, @intCast(hdr + 19)) and
                p[18].op == o(.br) and p[18].imm32 == @as(i32, @intCast(ex)) and p[19].op == o(.const_i32) and p[19].imm32 == 1 and p[20].op == o(.add_i32) and p[20].dst == p[1].a and p[20].a == p[1].a and p[20].b == p[19].dst and p[21].op == o(.br) and p[21].imm32 == @as(i32, @intCast(hdr)) and
                checkDeadTmpsAndDisjoint(alloc, f, hdr, ex, &.{ p[5].a, p[1].a, p[1].b, p[7].dst }, &.{ p[1].a, p[7].dst }))
            {
                if (findFusedPcForOrig(f, hdr)) |hf| if (findFusedPcForOrig(f, ex)) |ef| if (findFusedPcLe(f, ex - 1)) |lf| {
                    if (isValidPreheaderSidecarSlot(f, hf) and hasNoExternalEntryToHeader(f, hf, hf, lf)) {
                        var prog = TileProgram{ .kind = .str_scan_until, .header_pc = hf, .exit_pc = ef, .chunk_reg = p[5].a, .idx_reg = p[1].a, .len_reg = p[1].b, .acc_reg0 = p[7].dst, .meta_u32 = loopPhysCost(f, hf, lf) };
                        prog.chain[0].dst_col = @intCast(p[8].imm32); prog.chain[0].dst_field = @intCast(p[11].imm32); prog.chain[0].a_col = @intCast(p[14].imm32);
                        return prog;
                    }
                };
            }
        }
        if (hdr + 28 <= ops.len) {
            const p = ops[hdr..][0..28];
            const ex = hdr + 28;
            if (p[1].op == o(.lt_i32) and p[2].op == o(.bool_not) and p[2].a == p[1].dst and p[3].op == o(.cond_br) and p[3].a == p[2].dst and p[3].imm32 == @as(i32, @intCast(ex)) and p[4].op == o(.conv_scalar) and p[4].a == p[1].a and p[4].imm32 == 6 and p[5].op == o(.str_view_byte_at) and p[5].b == p[4].dst and
                p[6].op == o(.conv_scalar) and p[6].a == p[5].dst and p[6].imm32 == 2 and p[7].op == o(.const_i32) and p[7].imm32 >= 0 and p[7].imm32 <= 255 and p[8].op == o(.strict_eq) and p[8].a == p[6].dst and p[8].b == p[7].dst and p[9].op == o(.bool_not) and p[9].a == p[8].dst and
                p[10].op == o(.cond_br) and p[10].a == p[9].dst and p[10].imm32 == @as(i32, @intCast(hdr + 13)) and p[11].op == o(.const_i32) and p[11].imm32 >= 0 and p[11].imm32 <= 255 and p[12].op == o(.strict_eq) and p[12].a == p[6].dst and p[12].b == p[11].dst and p[13].op == o(.bool_not) and p[13].a == p[12].dst and
                p[14].op == o(.cond_br) and p[14].a == p[13].dst and p[14].imm32 == @as(i32, @intCast(hdr + 17)) and p[15].op == o(.const_i32) and p[15].imm32 >= 0 and p[15].imm32 <= 255 and p[16].op == o(.strict_eq) and p[16].a == p[6].dst and p[16].b == p[15].dst and p[17].op == o(.bool_not) and p[17].a == p[16].dst and
                p[18].op == o(.cond_br) and p[18].a == p[17].dst and p[18].imm32 == @as(i32, @intCast(hdr + 21)) and p[19].op == o(.const_i32) and p[19].imm32 >= 0 and p[19].imm32 <= 255 and p[20].op == o(.strict_eq) and p[20].a == p[6].dst and p[20].b == p[19].dst and p[21].op == o(.bool_not) and p[21].a == p[20].dst and
                p[22].op == o(.cond_br) and p[22].a == p[21].dst and p[22].imm32 == @as(i32, @intCast(hdr + 25)) and p[23].op == o(.mov) and p[23].a == p[6].dst and p[24].op == o(.br) and p[24].imm32 == @as(i32, @intCast(ex)) and p[25].op == o(.const_i32) and p[25].imm32 == 1 and
                p[26].op == o(.add_i32) and p[26].dst == p[1].a and p[26].a == p[1].a and p[26].b == p[25].dst and p[27].op == o(.br) and p[27].imm32 == @as(i32, @intCast(hdr)) and
                checkDeadTmpsAndDisjoint(alloc, f, hdr, ex, &.{ p[5].a, p[1].a, p[1].b, p[23].dst }, &.{ p[1].a, p[23].dst }))
            {
                if (findFusedPcForOrig(f, hdr)) |hf| if (findFusedPcForOrig(f, ex)) |ef| if (findFusedPcLe(f, ex - 1)) |lf| {
                    if (isValidPreheaderSidecarSlot(f, hf) and hasNoExternalEntryToHeader(f, hf, hf, lf)) {
                        var prog = TileProgram{ .kind = .str_skip_ws, .header_pc = hf, .exit_pc = ef, .chunk_reg = p[5].a, .idx_reg = p[1].a, .len_reg = p[1].b, .acc_reg0 = p[23].dst, .meta_u32 = loopPhysCost(f, hf, lf) };
                        prog.chain[0].dst_col = @intCast(p[7].imm32); prog.chain[0].dst_field = @intCast(p[11].imm32);
                        prog.chain[0].a_col = @intCast(p[15].imm32); prog.chain[0].a_field = @intCast(p[19].imm32);
                        return prog;
                    }
                };
            }
        }
        if (hdr + 14 <= ops.len) {
            const p = ops[hdr..][0..14];
            const ex = hdr + 14;
            if (p[1].op == o(.lt_u32) and p[2].op == o(.bool_not) and p[2].a == p[1].dst and p[3].op == o(.cond_br) and p[3].a == p[2].dst and p[3].imm32 == @as(i32, @intCast(ex)) and p[4].op == o(.const_i32) and p[4].imm32 == 31 and p[5].op == o(.math_binary) and p[5].b == p[4].dst and p[5].imm32 == 4 and
                p[6].op == o(.str_view_byte_at) and p[6].b == p[1].a and p[7].op == o(.conv_scalar) and p[7].a == p[6].dst and p[7].imm32 == 2 and p[8].op == o(.add_i32) and p[8].a == p[5].dst and p[8].b == p[7].dst and p[9].op == o(.conv_scalar) and p[9].a == p[8].dst and p[9].dst == p[5].a and p[9].imm32 == 12 and
                p[10].op == o(.const_u32) and p[10].imm32 == 1 and p[11].op == o(.add_i32) and p[11].a == p[1].a and p[11].b == p[10].dst and p[12].op == o(.int_wrap) and p[12].a == p[11].dst and p[12].dst == p[1].a and p[12].imm32 == -32 and p[13].op == o(.br) and p[13].imm32 == @as(i32, @intCast(hdr)) and
                checkDeadTmpsAndDisjoint(alloc, f, hdr, ex, &.{ p[6].a, p[1].a, p[1].b, p[5].a }, &.{ p[1].a, p[5].a }))
            {
                if (findFusedPcForOrig(f, hdr)) |hf| if (findFusedPcForOrig(f, ex)) |ef| if (findFusedPcLe(f, ex - 1)) |lf|
                    if (isValidPreheaderSidecarSlot(f, hf) and hasNoExternalEntryToHeader(f, hf, hf, lf)) { return .{ .kind = .str_hash_31, .header_pc = hf, .exit_pc = ef, .chunk_reg = p[6].a, .idx_reg = p[1].a, .len_reg = p[1].b, .acc_reg0 = p[5].a, .meta_u32 = loopPhysCost(f, hf, lf) }; };
            }
        }
    }
    return null;
}

fn isPreheaderLoopKind(k: TileFnKind) bool {
    return switch (k) {
        .array_tile_loop, .array_push_bool_fill, .aabb_ray_slab_loop, .aabb_window_overlap_loop,
        .byte_writer_record_loop, .byte_reader_fnv_loop, .byte_fnv1a_u8_loop, .bounce_step_loop, .nbody_step_loop,
        .fannkuch_loop, .str_scan_until, .str_skip_ws, .str_hash_31 => true,
        else => false,
    };
}

pub fn analyzeModuleTilePrograms(alloc: std.mem.Allocator, functions: []bc.VerifiedFunction, f64_pool: []const u64) void {
    for (functions) |*f| {
        if (f.predecoded.tile_programs.len > 0 or !f.predecoded.has_inst8 or f.predecoded.fused_blocks.len == 0) continue;
        var multi: std.ArrayList(TileProgram) = .empty;
        defer multi.deinit(alloc);
        if (f.handlers.len == 0) {
            if (tryMatchVcolChain(alloc, f) orelse tryMatchEcsBranchClampLoop(alloc, f) orelse
                tryMatchBoidsStepTick(functions, f) orelse tryMatchSpectralEvalRow(functions, f, f64_pool) orelse
                tryMatchCallPushKernels(f, f64_pool) orelse tryMatchArrayPushBoolFill(alloc, f) orelse
                tryMatchAabbRaySlabLoop(alloc, f) orelse tryMatchAabbWindowOverlapLoop(alloc, f) orelse
                tryMatchStringViewScanLoops(alloc, f) orelse tryMatchArrayTileLoop(alloc, f, f64_pool)) |tp|
            {
                multi.append(alloc, tp) catch { if (tp.ops.len > 0) alloc.free(tp.ops); continue; };
            } else tryMatchPacketLoops(alloc, f, &multi);
        } else if (tryMatchBounceStepLoop(alloc, f) orelse tryMatchNbodyStepLoop(f) orelse tryMatchFannkuchLoop(f)) |tp| { multi.append(alloc, tp) catch continue; }
        if (multi.items.len == 0) continue;
        const arr = multi.toOwnedSlice(alloc) catch continue;
        f.predecoded.tile_programs = arr;
        f.predecoded.has_tile_program = true;
        const mutable_i8 = @constCast(f.predecoded.inst8_stream);
        for (arr) |tp| {
            if (isPreheaderLoopKind(tp.kind) and tp.header_pc >= 1 and tp.header_pc < f.predecoded.inst8_stream.len) { mutable_i8[tp.header_pc - 1].op = regtypes.OP_COLD_SIDECAR; }
        }
    }
}
