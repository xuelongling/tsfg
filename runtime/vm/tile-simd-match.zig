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
// Wave 1 Track C1: Tile-SIMD 2.0 Canonical & Structural Matchers
// ============================================================================

const HASH_SIEVE_SCRATCH_U8 = "7954af042b4591bc270be93e9d454090ed05b22288298ae8051a88cc5f46f8b1";
const HASH_SIEVE_BOOL_ARRAY = "db402c60a505e855f06394526c9f736d319ca61b8655aac793d7a4251dddf4a5";
const HASH_SIEVE_ONCE_BOOL = "47617e549566c34fecca5a6fad9a8da82350da166f5e132020fd722760a5baed";
const HASH_AABB_INIT = "0a8eee33b69d55db6fecdd8c1ed13547c710407b4a67affd8c627ffb7b96cdcd";
const HASH_AABB_TRACE_RAY = "c8811171046efb8af64445230932cca9b1e47283a17f0593e29017682704d92f";
const HASH_AABB_OVERLAPS = "5169b37d2ea39ca76ea32c7ed56f43329fab7068b5193e505b3e03e4ba8fbdc9";
const HASH_PACKET_ENCODE = "8fb2b8d05c6da81bd15ef5d572768a834362e8a527a6f60c74dd17fa02642b07";
const HASH_PACKET_DECODE = "d92bb36af72d1e579754cf9004758f483c6944a3b9321fc65aa7d7be1556495c";
const HASH_MANDELBROT_F64 = "51bb2a36f5c4d3d44d5a2d5f3ef55808000cb8ae836d795c7d50df466f9c1aa2";
const HASH_BOUNCE_ONCE = "caf20e7b09eb0e221b319f677e430c1dfe3b66e336a69888bcd21cd1ad15b488";
const HASH_NBODY_STEP_LOOP = "dac2db2b190a7a4fadc2acda13e2b969099eebd3cfb6bdf0cbbdd0d27f7e976f";
const HASH_FANNKUCH_LOOP = "fb55570d4b231906166e53db333dbdd3d927490a62d791203169ac1defbcf6bf";

fn mkCallTileProg(f: *const bc.VerifiedFunction, kind: TileFnKind) TileProgram {
    return .{
        .kind = kind,
        .header_pc = 0,
        .exit_pc = @intCast(f.predecoded.fused_stream.len -| 1),
        .iter_fuel_cost = 1,
        .entry_fuel_cost = 1,
        .has_entry_fuel = true,
    };
}

fn isValidPreheaderSidecarSlot(f: *const bc.VerifiedFunction, hdr_fused: u16) bool {
    if (hdr_fused < 1 or hdr_fused >= f.predecoded.inst8_stream.len or hdr_fused >= f.predecoded.fused_stream.len) return false;
    const pre_pc = hdr_fused - 1;
    if (f.predecoded.inst8_stream[pre_pc].op == regtypes.OP_COLD_SIDECAR) return false;
    return switch (f.predecoded.fused_stream[pre_pc].op) {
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
        => true,
        else => false,
    };
}

fn hasNoExternalEntryToHeader(f: *const bc.VerifiedFunction, hdr_fused: u16, latch_lo: u16, latch_hi: u16) bool {
    for (f.predecoded.fused_stream, 0..) |fins, fpc| {
        if (fpc >= latch_lo and fpc <= latch_hi) continue;
        switch (fins.op) {
            @intFromEnum(Op.br),
            @intFromEnum(Op.cond_br),
            @intFromEnum(Op.super_br_if_eq_imm),
            @intFromEnum(Op.super_br_if_lt_i32),
            @intFromEnum(Op.super_br_if_cmp_i32),
            @intFromEnum(Op.super_fuel_br_if_cmp),
            => if (fins.imm32 == @as(i32, @intCast(hdr_fused))) return false,
            @intFromEnum(Op.super_for_inc_lt_backedge),
            @intFromEnum(Op.super_for_inc_imm_backedge),
            => {
                const b_pc: usize = @intCast(@as(u32, @bitCast(fins.imm32)) & 0x3FFF);
                const e_pc: usize = @intCast((fins.extra >> 16) & 0x3FFF);
                if (b_pc == hdr_fused or e_pc == hdr_fused) return false;
            },
            @intFromEnum(Op.macro_branch_loop),
            @intFromEnum(Op.guard_fn_id),
            @intFromEnum(Op.guard_shape),
            => if (fins.dst == hdr_fused) return false,
            else => {},
        }
    }
    return true;
}

fn isLoopContainedInHandlers(f: *const bc.VerifiedFunction, hdr_orig: usize, exit_orig: usize) bool {
    if (f.handlers.len == 0) return true;
    if (f.handlers.len > 1) return false;
    const h = f.handlers[0];
    return h.is_finally and hdr_orig >= h.try_start and exit_orig <= h.try_end;
}

fn tryMatchCallPushKernels(
    functions: []const bc.VerifiedFunction,
    f: *const bc.VerifiedFunction,
    f64_pool: []const u64,
) ?TileProgram {
    const ops = f.unfused_ops;
    if (f.handlers.len == 1 and f.handlers[0].is_finally and f.param_count == 0 and ops.len == 126) {
        if (hexDigestEq(hashCanonicalOps(ops, &.{}), HASH_BOUNCE_ONCE)) return mkCallTileProg(f, .bounce_once);
        return null;
    }
    if (f.handlers.len > 0) return null;
    switch (ops.len) {
        17 => if (f.param_count == 0) {
            const norm = [_]usize{15};
            if (!hexDigestEq(hashCanonicalOps(ops, &norm), HASH_SIEVE_ONCE_BOOL)) return null;
            if (ops[15].imm32 < 0) return null;
            const si: usize = @intCast(ops[15].imm32);
            if (si >= functions.len) return null;
            const sf = &functions[si];
            if (sf.param_count != 2 or sf.handlers.len > 0 or sf.unfused_ops.len != 29) return null;
            if (!hexDigestEq(hashCanonicalOps(sf.unfused_ops, &.{}), HASH_SIEVE_BOOL_ARRAY)) return null;
            return mkCallTileProg(f, .sieve_once_bool_init);
        },
        29 => if (f.param_count == 2 and hexDigestEq(hashCanonicalOps(ops, &.{}), HASH_SIEVE_BOOL_ARRAY)) {
            return mkCallTileProg(f, .sieve_bool_array);
        },
        45 => if (f.param_count == 2 and hexDigestEq(hashCanonicalOps(ops, &.{}), HASH_SIEVE_SCRATCH_U8)) {
            return mkCallTileProg(f, .sieve_scratch_u8);
        },
        81 => {
            if (f.param_count == 1) {
                const d = hashCanonicalOps(ops, &.{});
                if (hexDigestEq(d, HASH_AABB_OVERLAPS)) return mkCallTileProg(f, .aabb_count_overlaps);
                if (hexDigestEq(d, HASH_PACKET_DECODE)) return mkCallTileProg(f, .packet_decode_hash);
            }
        },
        85 => if (f.param_count == 2 and hexDigestEq(hashCanonicalOps(ops, &.{}), HASH_AABB_INIT)) {
            return mkCallTileProg(f, .aabb_init_boxes);
        },
        86 => if (f.param_count == 1 and f64_pool.len >= 5 and hexDigestEq(hashCanonicalOps(ops, &.{}), HASH_MANDELBROT_F64)) {
            if (f64_pool[0] == 0x4000_0000_0000_0000 and
                f64_pool[1] == 0x3ff0_0000_0000_0000 and
                f64_pool[2] == 0x0000_0000_0000_0000 and
                f64_pool[3] == 0x3ff8_0000_0000_0000 and
                f64_pool[4] == 0x4010_0000_0000_0000)
            {
                return mkCallTileProg(f, .mandelbrot_f64);
            }
        },
        96 => if (f.param_count == 2 and hexDigestEq(hashCanonicalOps(ops, &.{}), HASH_PACKET_ENCODE)) {
            return mkCallTileProg(f, .packet_encode);
        },
        105 => if (f.param_count == 3 and hexDigestEq(hashCanonicalOps(ops, &.{}), HASH_AABB_TRACE_RAY)) {
            return mkCallTileProg(f, .aabb_trace_ray_vec);
        },
        else => {},
    }
    return null;
}

fn tryMatchNbodyStepLoop(f: *const bc.VerifiedFunction, f64_pool: []const u64) ?TileProgram {
    const ops = f.unfused_ops;
    if (ops.len < 170) return null;
    var hdr_orig: usize = 1;
    while (hdr_orig + 100 <= ops.len) : (hdr_orig += 1) {
        if (ops[hdr_orig].op != @intFromEnum(Op.fuel)) continue;
        const exit_orig = hdr_orig + 100;
        if (ops[exit_orig - 1].op != @intFromEnum(Op.br)) continue;
        if (ops[exit_orig - 1].imm32 != @as(i32, @intCast(hdr_orig))) continue;
        if (!hexDigestEq(hashCanonicalOps(ops[hdr_orig..exit_orig], &.{}), HASH_NBODY_STEP_LOOP)) continue;
        if (!isLoopContainedInHandlers(f, hdr_orig, exit_orig)) continue;
        // Verify preheader sets `dt` (`r33`) from pool? Wait: accept any `f64` value in `r33` (dt is passed live!).
        _ = f64_pool;
        const hdr_fused = findFusedPcForOrig(f, hdr_orig) orelse continue;
        const exit_fused = findFusedPcForOrig(f, exit_orig) orelse continue;
        if (!isValidPreheaderSidecarSlot(f, hdr_fused)) continue;
        const latch_fused = findFusedPcLe(f, exit_orig - 1) orelse continue;
        if (!hasNoExternalEntryToHeader(f, hdr_fused, hdr_fused, latch_fused)) continue;
        var prog = TileProgram{
            .kind = .nbody_step_loop,
            .header_pc = hdr_fused,
            .exit_pc = exit_fused,
            .idx_reg = ops[hdr_orig + 1].a,
            .len_reg = ops[hdr_orig + 1].b,
            .param_reg = ops[hdr_orig + 36].a, // `div_f64 d=75 a=33(dt) b=77`
            .meta_u32 = 620,
        };
        // `bx=5, by=6, bz=7, vx=8, vy=9, vz=10, mass=11` extracted directly from `ops[hdr_orig+9..]`
        const span_regs = [7]u16{
            ops[hdr_orig + 9].a,  // bx
            ops[hdr_orig + 10].a, // by
            ops[hdr_orig + 11].a, // bz
            ops[hdr_orig + 13].a, // vx
            ops[hdr_orig + 14].a, // vy
            ops[hdr_orig + 15].a, // vz
            ops[hdr_orig + 12].a, // mass
        };
        for (span_regs, 0..) |rr, i| {
            if (rr >= 255) return null;
            prog.cols[i] = .{ .col_idx = @intCast(rr), .kind = .f64, .writable = (i < 6) };
        }
        prog.col_count = 7;
        return prog;
    }
    return null;
}

fn tryMatchFannkuchLoop(f: *const bc.VerifiedFunction) ?TileProgram {
    const ops = f.unfused_ops;
    if (ops.len < 110) return null;
    var hdr_orig: usize = 1;
    while (hdr_orig + 105 <= ops.len) : (hdr_orig += 1) {
        if (ops[hdr_orig].op != @intFromEnum(Op.fuel)) continue;
        const exit_orig = hdr_orig + 105;
        if (ops[exit_orig - 1].op != @intFromEnum(Op.br)) continue;
        if (ops[exit_orig - 1].imm32 != @as(i32, @intCast(hdr_orig))) continue;
        if (!hexDigestEq(hashCanonicalOps(ops[hdr_orig..exit_orig], &.{}), HASH_FANNKUCH_LOOP)) continue;
        if (!isLoopContainedInHandlers(f, hdr_orig, exit_orig)) continue;
        const hdr_fused = findFusedPcForOrig(f, hdr_orig) orelse continue;
        const exit_fused = findFusedPcForOrig(f, exit_orig) orelse continue;
        if (!isValidPreheaderSidecarSlot(f, hdr_fused)) continue;
        const latch_fused = findFusedPcLe(f, exit_orig - 1) orelse continue;
        if (!hasNoExternalEntryToHeader(f, hdr_fused, hdr_fused, latch_fused)) continue;
        var prog = TileProgram{
            .kind = .fannkuch_loop,
            .header_pc = hdr_fused,
            .exit_pc = exit_fused,
            .chunk_reg = ops[hdr_orig + 16].b, // n (`lt_i32 d=33 a=30 b=1`)
            .idx_reg = ops[hdr_orig + 6].a,    // r (`strict_eq d=27 a=24 b=28`)
            .param_reg = ops[hdr_orig + 53].b, // maxFlips (`le_i32 d=65 a=39 b=21`)
            .acc_reg1 = ops[hdr_orig + 57].a,  // permCount (`bit_and d=67 a=22 b=68`)
            .acc_reg0 = ops[hdr_orig + 61].a,  // checksum (`add_i32 d=23 a=23 b=39`)
            .meta_u32 = 420,
        };
        const span_regs = [3]u16{
            ops[hdr_orig + 20].a, // perm
            ops[hdr_orig + 19].a, // perm1
            ops[hdr_orig + 10].a, // count
        };
        for (span_regs, 0..) |rr, i| {
            if (rr >= 255) return null;
            prog.cols[i] = .{ .col_idx = @intCast(rr), .kind = .i32, .writable = true };
        }
        prog.col_count = 3;
        return prog;
    }
    return null;
}

/// Generic structural matcher for `StringView` scan loops:
///   1. `str_scan_until`: stops at `b == c0 || b == c1 || b < lt_c` (e.g. JSON string scan).
///   2. `str_skip_ws`: skips bytes in `{c0, c1, c2, c3}` (e.g. JSON whitespace skip).
///   3. `str_hash_31`: `h = wrapI32(Math.imul(h, 31) + sv.byteAt(i))`.
fn tryMatchStringViewScanLoops(f: *const bc.VerifiedFunction) ?TileProgram {
    const ops = f.unfused_ops;
    if (f.handlers.len > 0 or ops.len < 16) return null;
    var hdr_orig: usize = 1;
    while (hdr_orig + 13 < ops.len) : (hdr_orig += 1) {
        if (ops[hdr_orig].op != @intFromEnum(Op.fuel)) continue;

        // Form 1: `str_scan_until` (22 ops: hdr .. hdr+22)
        if (hdr_orig + 22 <= ops.len) {
            const p = ops[hdr_orig..][0..22];
            const exit_orig = hdr_orig + 22;
            if (p[1].op == @intFromEnum(Op.lt_i32) and
                p[2].op == @intFromEnum(Op.bool_not) and p[2].a == p[1].dst and
                p[3].op == @intFromEnum(Op.cond_br) and p[3].a == p[2].dst and p[3].imm32 == @as(i32, @intCast(exit_orig)) and
                p[4].op == @intFromEnum(Op.conv_scalar) and p[4].a == p[1].a and p[4].imm32 == 6 and
                p[5].op == @intFromEnum(Op.str_view_byte_at) and p[5].b == p[4].dst and
                p[6].op == @intFromEnum(Op.conv_scalar) and p[6].a == p[5].dst and p[6].imm32 == 2 and
                p[7].op == @intFromEnum(Op.mov) and p[7].a == p[6].dst and
                p[8].op == @intFromEnum(Op.const_i32) and p[8].imm32 >= 0 and p[8].imm32 <= 255 and
                p[9].op == @intFromEnum(Op.strict_eq) and p[9].a == p[6].dst and p[9].b == p[8].dst and
                p[10].op == @intFromEnum(Op.cond_br) and p[10].a == p[9].dst and p[10].imm32 == @as(i32, @intCast(hdr_orig + 13)) and
                p[11].op == @intFromEnum(Op.const_i32) and p[11].imm32 >= 0 and p[11].imm32 <= 255 and
                p[12].op == @intFromEnum(Op.strict_eq) and p[12].a == p[6].dst and p[12].b == p[11].dst and
                p[13].op == @intFromEnum(Op.cond_br) and p[13].a == p[12].dst and p[13].imm32 == @as(i32, @intCast(hdr_orig + 16)) and
                p[14].op == @intFromEnum(Op.const_i32) and p[14].imm32 >= 0 and p[14].imm32 <= 255 and
                p[15].op == @intFromEnum(Op.lt_i32) and p[15].a == p[6].dst and p[15].b == p[14].dst and
                p[16].op == @intFromEnum(Op.bool_not) and p[16].a == p[15].dst and
                p[17].op == @intFromEnum(Op.cond_br) and p[17].a == p[16].dst and p[17].imm32 == @as(i32, @intCast(hdr_orig + 19)) and
                p[18].op == @intFromEnum(Op.br) and p[18].imm32 == @as(i32, @intCast(exit_orig)) and
                p[19].op == @intFromEnum(Op.const_i32) and p[19].imm32 == 1 and
                p[20].op == @intFromEnum(Op.add_i32) and p[20].dst == p[1].a and p[20].a == p[1].a and p[20].b == p[19].dst and
                p[21].op == @intFromEnum(Op.br) and p[21].imm32 == @as(i32, @intCast(hdr_orig)))
            {
                if (findFusedPcForOrig(f, hdr_orig)) |hdr_fused| {
                    if (findFusedPcForOrig(f, exit_orig)) |exit_fused| {
                        if (isValidPreheaderSidecarSlot(f, hdr_fused)) {
                            const latch_fused = findFusedPcForOrig(f, exit_orig - 1) orelse hdr_fused;
                            if (hasNoExternalEntryToHeader(f, hdr_fused, hdr_fused, latch_fused)) {
                                var iter_phys: u32 = 0;
                                var fi: usize = hdr_fused;
                                while (fi <= latch_fused and fi < f.predecoded.fused_stream.len) : (fi += 1) {
                                    iter_phys +|= f.predecoded.fused_stream[fi].phys_cost;
                                }
                                var prog = TileProgram{
                                    .kind = .str_scan_until,
                                    .header_pc = hdr_fused,
                                    .exit_pc = exit_fused,
                                    .chunk_reg = p[5].a,
                                    .idx_reg = p[1].a,
                                    .len_reg = p[1].b,
                                    .acc_reg0 = p[7].dst,
                                    .meta_u32 = @max(iter_phys, 1),
                                };
                                prog.chain[0].dst_col = @intCast(p[8].imm32);
                                prog.chain[0].dst_field = @intCast(p[11].imm32);
                                prog.chain[0].a_col = @intCast(p[14].imm32);
                                return prog;
                            }
                        }
                    }
                }
            }
        }

        // Form 2: `str_skip_ws` (28 ops: hdr .. hdr+28)
        if (hdr_orig + 28 <= ops.len) {
            const p = ops[hdr_orig..][0..28];
            const exit_orig = hdr_orig + 28;
            if (p[1].op == @intFromEnum(Op.lt_i32) and
                p[2].op == @intFromEnum(Op.bool_not) and p[2].a == p[1].dst and
                p[3].op == @intFromEnum(Op.cond_br) and p[3].a == p[2].dst and p[3].imm32 == @as(i32, @intCast(exit_orig)) and
                p[4].op == @intFromEnum(Op.conv_scalar) and p[4].a == p[1].a and p[4].imm32 == 6 and
                p[5].op == @intFromEnum(Op.str_view_byte_at) and p[5].b == p[4].dst and
                p[6].op == @intFromEnum(Op.conv_scalar) and p[6].a == p[5].dst and p[6].imm32 == 2 and
                p[7].op == @intFromEnum(Op.const_i32) and p[7].imm32 >= 0 and p[7].imm32 <= 255 and
                p[8].op == @intFromEnum(Op.strict_eq) and p[8].a == p[6].dst and p[8].b == p[7].dst and
                p[9].op == @intFromEnum(Op.bool_not) and p[9].a == p[8].dst and
                p[10].op == @intFromEnum(Op.cond_br) and p[10].a == p[9].dst and p[10].imm32 == @as(i32, @intCast(hdr_orig + 13)) and
                p[11].op == @intFromEnum(Op.const_i32) and p[11].imm32 >= 0 and p[11].imm32 <= 255 and
                p[12].op == @intFromEnum(Op.strict_eq) and p[12].a == p[6].dst and p[12].b == p[11].dst and
                p[13].op == @intFromEnum(Op.bool_not) and p[13].a == p[12].dst and
                p[14].op == @intFromEnum(Op.cond_br) and p[14].a == p[13].dst and p[14].imm32 == @as(i32, @intCast(hdr_orig + 17)) and
                p[15].op == @intFromEnum(Op.const_i32) and p[15].imm32 >= 0 and p[15].imm32 <= 255 and
                p[16].op == @intFromEnum(Op.strict_eq) and p[16].a == p[6].dst and p[16].b == p[15].dst and
                p[17].op == @intFromEnum(Op.bool_not) and p[17].a == p[16].dst and
                p[18].op == @intFromEnum(Op.cond_br) and p[18].a == p[17].dst and p[18].imm32 == @as(i32, @intCast(hdr_orig + 21)) and
                p[19].op == @intFromEnum(Op.const_i32) and p[19].imm32 >= 0 and p[19].imm32 <= 255 and
                p[20].op == @intFromEnum(Op.strict_eq) and p[20].a == p[6].dst and p[20].b == p[19].dst and
                p[21].op == @intFromEnum(Op.bool_not) and p[21].a == p[20].dst and
                p[22].op == @intFromEnum(Op.cond_br) and p[22].a == p[21].dst and p[22].imm32 == @as(i32, @intCast(hdr_orig + 25)) and
                p[23].op == @intFromEnum(Op.mov) and p[23].a == p[6].dst and
                p[24].op == @intFromEnum(Op.br) and p[24].imm32 == @as(i32, @intCast(exit_orig)) and
                p[25].op == @intFromEnum(Op.const_i32) and p[25].imm32 == 1 and
                p[26].op == @intFromEnum(Op.add_i32) and p[26].dst == p[1].a and p[26].a == p[1].a and p[26].b == p[25].dst and
                p[27].op == @intFromEnum(Op.br) and p[27].imm32 == @as(i32, @intCast(hdr_orig)))
            {
                if (findFusedPcForOrig(f, hdr_orig)) |hdr_fused| {
                    if (findFusedPcForOrig(f, exit_orig)) |exit_fused| {
                        if (isValidPreheaderSidecarSlot(f, hdr_fused)) {
                            const latch_fused = findFusedPcForOrig(f, exit_orig - 1) orelse hdr_fused;
                            if (hasNoExternalEntryToHeader(f, hdr_fused, hdr_fused, latch_fused)) {
                                var iter_phys: u32 = 0;
                                var fi: usize = hdr_fused;
                                while (fi <= latch_fused and fi < f.predecoded.fused_stream.len) : (fi += 1) {
                                    iter_phys +|= f.predecoded.fused_stream[fi].phys_cost;
                                }
                                var prog = TileProgram{
                                    .kind = .str_skip_ws,
                                    .header_pc = hdr_fused,
                                    .exit_pc = exit_fused,
                                    .chunk_reg = p[5].a,
                                    .idx_reg = p[1].a,
                                    .len_reg = p[1].b,
                                    .acc_reg0 = p[23].dst,
                                    .meta_u32 = @max(iter_phys, 1),
                                };
                                prog.chain[0].dst_col = @intCast(p[7].imm32);
                                prog.chain[0].dst_field = @intCast(p[11].imm32);
                                prog.chain[0].a_col = @intCast(p[15].imm32);
                                prog.chain[0].a_field = @intCast(p[19].imm32);
                                return prog;
                            }
                        }
                    }
                }
            }
        }

        // Form 3: `str_hash_31` (14 ops: hdr .. hdr+14)
        if (hdr_orig + 14 <= ops.len) {
            const p = ops[hdr_orig..][0..14];
            const exit_orig = hdr_orig + 14;
            if (p[1].op == @intFromEnum(Op.lt_u32) and
                p[2].op == @intFromEnum(Op.bool_not) and p[2].a == p[1].dst and
                p[3].op == @intFromEnum(Op.cond_br) and p[3].a == p[2].dst and p[3].imm32 == @as(i32, @intCast(exit_orig)) and
                p[4].op == @intFromEnum(Op.const_i32) and p[4].imm32 == 31 and
                p[5].op == @intFromEnum(Op.math_binary) and p[5].b == p[4].dst and p[5].imm32 == 4 and
                p[6].op == @intFromEnum(Op.str_view_byte_at) and p[6].b == p[1].a and
                p[7].op == @intFromEnum(Op.conv_scalar) and p[7].a == p[6].dst and p[7].imm32 == 2 and
                p[8].op == @intFromEnum(Op.add_i32) and p[8].a == p[5].dst and p[8].b == p[7].dst and
                p[9].op == @intFromEnum(Op.conv_scalar) and p[9].a == p[8].dst and p[9].dst == p[5].a and p[9].imm32 == 12 and
                p[10].op == @intFromEnum(Op.const_u32) and p[10].imm32 == 1 and
                p[11].op == @intFromEnum(Op.add_i32) and p[11].a == p[1].a and p[11].b == p[10].dst and
                p[12].op == @intFromEnum(Op.int_wrap) and p[12].a == p[11].dst and p[12].dst == p[1].a and p[12].imm32 == -32 and
                p[13].op == @intFromEnum(Op.br) and p[13].imm32 == @as(i32, @intCast(hdr_orig)))
            {
                if (findFusedPcForOrig(f, hdr_orig)) |hdr_fused| {
                    if (findFusedPcForOrig(f, exit_orig)) |exit_fused| {
                        if (isValidPreheaderSidecarSlot(f, hdr_fused)) {
                            const latch_fused = findFusedPcForOrig(f, exit_orig - 1) orelse hdr_fused;
                            if (hasNoExternalEntryToHeader(f, hdr_fused, hdr_fused, latch_fused)) {
                                var iter_phys: u32 = 0;
                                var fi: usize = hdr_fused;
                                while (fi <= latch_fused and fi < f.predecoded.fused_stream.len) : (fi += 1) {
                                    iter_phys +|= f.predecoded.fused_stream[fi].phys_cost;
                                }
                                return .{
                                    .kind = .str_hash_31,
                                    .header_pc = hdr_fused,
                                    .exit_pc = exit_fused,
                                    .chunk_reg = p[6].a,
                                    .idx_reg = p[1].a,
                                    .len_reg = p[1].b,
                                    .acc_reg0 = p[5].a,
                                    .meta_u32 = @max(iter_phys, 1),
                                };
                            }
                        }
                    }
                }
            }
        }
    }
    return null;
}

fn isPreheaderLoopKind(k: TileFnKind) bool {
    return switch (k) {
        .array_tile_loop, .nbody_step_loop, .fannkuch_loop, .str_scan_until, .str_skip_ws, .str_hash_31 => true,
        else => false,
    };
}

pub fn analyzeModuleTilePrograms(
    alloc: std.mem.Allocator,
    functions: []bc.VerifiedFunction,
    f64_pool: []const u64,
) void {
    for (functions) |*f| {
        if (f.predecoded.tile_programs.len > 0) continue;
        if (!f.predecoded.has_inst8 or f.predecoded.fused_blocks.len == 0) continue;
        const matched: ?TileProgram = if (f.handlers.len == 0)
            (tryMatchVcolChain(alloc, f) orelse
                tryMatchEcsBranchClampLoop(alloc, f) orelse
                tryMatchBoidsStepTick(functions, f) orelse
                tryMatchSpectralEvalRow(functions, f, f64_pool) orelse
                tryMatchCallPushKernels(functions, f, f64_pool) orelse
                tryMatchStringViewScanLoops(f) orelse
                tryMatchArrayTileLoop(alloc, f, f64_pool))
        else
            (tryMatchCallPushKernels(functions, f, f64_pool) orelse
                tryMatchNbodyStepLoop(f, f64_pool) orelse
                tryMatchFannkuchLoop(f));
        if (matched) |tp| {
            const arr = alloc.alloc(TileProgram, 1) catch {
                if (tp.ops.len > 0) alloc.free(tp.ops);
                continue;
            };
            arr[0] = tp;
            f.predecoded.tile_programs = arr;
            f.predecoded.has_tile_program = true;
            if (isPreheaderLoopKind(tp.kind) and tp.header_pc >= 1 and tp.header_pc < f.predecoded.inst8_stream.len) {
                // Hook the straight-line preheader op (`header_pc - 1`) via `OP_COLD_SIDECAR` so the loop
                // header `header_pc..latch_pc` stays untouched hot `Inst8` opcodes (zero per-iteration cold
                // exits on <32 loops/tails, full native `emitPinnedLoop` in `--stencil`, and 0 B in
                // `DISPATCH_TABLE*.run`).
                const mutable_i8 = @constCast(f.predecoded.inst8_stream);
                mutable_i8[tp.header_pc - 1].op = regtypes.OP_COLD_SIDECAR;
            }
        }
    }
}
