// SPDX-License-Identifier: MIT
//! Runtime Superinstruction Execution Engine (Strict IEEE-754, Exact Fuel & First Trap).
//! Executes fused internal superinstructions (opcodes 200..212) emitted at load time
//! by `superinstructions.zig` with zero FMA, zero fast-math reassociation, exact
//! Semantic Fuel accounting, and exact cold-table source-span lookup on trap paths.
const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const numeric_ops = @import("../core/numeric-ops.zig");
const predecode = @import("predecode.zig");
const super_mod = @import("superinstructions.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const Op = bc.Op;
const ValTag = bc.ValTag;
const PredecodedInst = predecode.PredecodedInst;
const ArithKind = super_mod.ArithKind;
const CmpKind = super_mod.CmpKind;
const VmInstance = interp.VmInstance;
const TypedVal = types.TypedVal;
const EcsColKind = types.EcsColKind;

inline fn evalArithVal(kind: ArithKind, lhs: TypedVal, rhs: TypedVal) TypedVal {
    return switch (kind) {
        .add_i32 => TypedVal.fromI32(lhs.asI32() +% rhs.asI32()),
        .sub_i32 => TypedVal.fromI32(lhs.asI32() -% rhs.asI32()),
        .mul_i32 => TypedVal.fromI32(lhs.asI32() *% rhs.asI32()),
        .add_f32 => TypedVal.fromF32Bits(numeric_ops.strictAddF32(lhs.asF32(), rhs.asF32())),
        .sub_f32 => TypedVal.fromF32Bits(numeric_ops.strictSubF32(lhs.asF32(), rhs.asF32())),
        .mul_f32 => TypedVal.fromF32Bits(numeric_ops.strictMulF32(lhs.asF32(), rhs.asF32())),
        .add_f64 => TypedVal.fromF64Bits(numeric_ops.strictAddF64(lhs.asF64(), rhs.asF64())),
        .sub_f64 => TypedVal.fromF64Bits(numeric_ops.strictSubF64(lhs.asF64(), rhs.asF64())),
        .mul_f64 => TypedVal.fromF64Bits(numeric_ops.strictMulF64(lhs.asF64(), rhs.asF64())),
    };
}

inline fn evalCmpVal(kind: CmpKind, lhs: TypedVal, rhs: TypedVal) bool {
    return switch (kind) {
        .lt_i32 => lhs.asI32() < rhs.asI32(),
        .le_i32 => lhs.asI32() <= rhs.asI32(),
        .gt_i32 => lhs.asI32() > rhs.asI32(),
        .ge_i32 => lhs.asI32() >= rhs.asI32(),
        .lt_u32 => lhs.asU32() < rhs.asU32(),
        .le_u32 => lhs.asU32() <= rhs.asU32(),
        .gt_u32 => lhs.asU32() > rhs.asU32(),
        .ge_u32 => lhs.asU32() >= rhs.asU32(),
    };
}

inline fn loadArrayOrSpanElem(
    self: *VmInstance,
    recv: TypedVal,
    idx_i: i32,
    trap_span: bc.SourceSpan,
    trap_phys: u64,
) ?TypedVal {
    const obj = recv.obj_ptr orelse {
        self.phys_ops += trap_phys;
        self.setTrap("r01-t-invalid-handle", "r01-vector", trap_span);
        return null;
    };
    if (idx_i < 0) {
        self.phys_ops += trap_phys;
        self.setTrap("r01-t-bounds", "r01-vector", trap_span);
        return null;
    }
    const idx: u32 = @intCast(idx_i);
    if (recv.tag == .array and obj.kind == .array_backing) {
        const elem = rt_mod.R06Runtime.arrayGet(obj, idx) catch {
            self.phys_ops += trap_phys;
            self.setTrap("r01-t-bounds", "r01-vector", trap_span);
            return null;
        };
        return TypedVal.fromTsfgVal(elem);
    }
    if (recv.tag == .span and obj.kind == .span_obj) {
        const elem = rt_mod.R06Runtime.spanGet(obj, idx) catch |err| {
            self.phys_ops += trap_phys;
            if (err == error.SpanExpired) {
                self.setTrap("r01-t-span-expired", "r01-span", trap_span);
            } else {
                self.setTrap("r01-t-bounds", "r01-span", trap_span);
            }
            return null;
        };
        return TypedVal.fromTsfgVal(elem);
    }
    self.phys_ops += trap_phys;
    self.setTrap("r01-t-invalid-handle", "r01-vector", trap_span);
    return null;
}

inline fn loadFieldVal(obj: *gc_mod.GcObject, fidx: usize) TypedVal {
    if (fidx >= obj.edges.len or 1 + 2 * fidx + 1 >= obj.scalars.len) {
        return TypedVal.undef();
    }
    const raw_tag: u8 = @truncate(obj.scalars[1 + 2 * fidx]);
    const tag: ValTag = std.enums.fromInt(ValTag, raw_tag) orelse .@"undefined";
    const payload = obj.scalars[1 + 2 * fidx + 1];
    if (tag.isManagedRef()) {
        return if (obj.edges[fidx]) |child| TypedVal.fromManaged(tag, child) else TypedVal.nullVal();
    }
    return .{ .tag = tag, .payload = payload };
}

pub fn execSuperOp(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    func: *const bc.VerifiedFunction,
    regs: []TypedVal,
    ins: PredecodedInst,
    op_e: Op,
    pc: *usize,
) ?TypedVal {
    const cur_pc = pc.*;
    switch (op_e) {
        .super_add_i32_imm, .super_inc_local_i32 => {
            regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() +% ins.imm32);
            self.phys_ops += ins.phys_cost;
            pc.* = cur_pc + 1;
        },
        .super_sub_mul_i32_imm => {
            const av = regs[ins.a].asI32();
            const res: i32 = switch (ins.extra) {
                0 => av -% ins.imm32,
                1 => ins.imm32 -% av,
                else => av *% ins.imm32,
            };
            regs[ins.dst] = TypedVal.fromI32(res);
            self.phys_ops += ins.phys_cost;
            pc.* = cur_pc + 1;
        },
        .super_local_arith_mov => {
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate(ins.extra)));
            regs[ins.dst] = evalArithVal(ak, regs[ins.a], regs[ins.b]);
            self.phys_ops += ins.phys_cost;
            pc.* = cur_pc + 1;
        },
        .super_br_if_lt_i32 => {
            const cond = regs[ins.a].asI32() < regs[ins.b].asI32();
            if (ins.dst != 0xFFFF) regs[ins.dst] = TypedVal.fromBool(cond);
            self.phys_ops += ins.phys_cost;
            pc.* = if (cond) @intCast(ins.imm32) else cur_pc + 1;
        },
        .super_br_if_cmp_i32 => {
            const ck: CmpKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xFF)));
            const cond = evalCmpVal(ck, regs[ins.a], regs[ins.b]);
            if (ins.dst != 0xFFFF) regs[ins.dst] = TypedVal.fromBool(cond);
            const invert = ((ins.extra >> 8) & 1) != 0;
            const take = if (invert) !cond else cond;
            self.phys_ops += ins.phys_cost;
            pc.* = if (take) @intCast(ins.imm32) else cur_pc + 1;
        },
        .super_fuel_br_if_cmp => {
            if (self.fuel == 0) {
                self.phys_ops += 1;
                self.setTrap("r01-t-fuel", "r01-fuel", func.predecoded.cold.spanAtFused(cur_pc, 0));
                return TypedVal.undef();
            }
            self.fuel -= 1;
            self.fuel_consumed += 1;
            self.rt.total_fuel_consumed +|= 1;
            const ck: CmpKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xFF)));
            const cond = evalCmpVal(ck, regs[ins.a], regs[ins.b]);
            if (ins.dst != 0xFFFF) regs[ins.dst] = TypedVal.fromBool(cond);
            const invert = ((ins.extra >> 8) & 1) != 0;
            const take = if (invert) !cond else cond;
            self.phys_ops += ins.phys_cost;
            pc.* = if (take) @intCast(ins.imm32) else cur_pc + 1;
        },
        .super_for_inc_lt_backedge => {
            const step_i32: i32 = @as(i16, @bitCast(ins.b));
            const is_u32 = ((ins.extra >> 30) & 1) != 0;
            const has_fuel = ((ins.extra >> 15) & 1) != 0;
            const is_le = ((ins.extra >> 14) & 1) != 0;
            const exit_pc: usize = (ins.extra >> 16) & 0x3FFF;

            if (is_u32) {
                const cur = regs[ins.dst];
                const step_u32: u32 = @intCast(step_i32);
                if (cur.tag == .u32 or cur.tag == .i32) {
                    regs[ins.dst] = TypedVal.fromU32(cur.asU32() +% step_u32);
                } else if (cur.tag == .f64) {
                    regs[ins.dst] = TypedVal.fromF64Bits(numeric_ops.strictAddF64(cur.asF64(), @floatFromInt(step_u32)));
                } else if (cur.tag == .f32) {
                    regs[ins.dst] = TypedVal.fromF32Bits(numeric_ops.strictAddF32(cur.asF32(), @floatFromInt(step_u32)));
                } else if (cur.tag == .u64) {
                    regs[ins.dst] = TypedVal.fromU64(cur.asU64() +% step_u32);
                } else if (cur.tag == .i64) {
                    regs[ins.dst] = TypedVal.fromI64(cur.asI64() +% step_u32);
                } else {
                    regs[ins.dst] = TypedVal.fromU32(cur.asU32() +% step_u32);
                }
            } else {
                regs[ins.dst] = TypedVal.fromI32(regs[ins.dst].asI32() +% step_i32);
            }

            if (has_fuel) {
                if (self.fuel == 0) {
                    const hdr_orig_pc: usize = ins.extra & 0x3FFF;
                    const trap_cost = func.predecoded.cold.trapPhysCostAt(cur_pc, ins.phys_cost);
                    self.phys_ops += trap_cost;
                    self.setTrap("r01-t-fuel", "r01-fuel", func.predecoded.cold.spanAtOrig(hdr_orig_pc));
                    return TypedVal.undef();
                }
                self.fuel -= 1;
                self.fuel_consumed += 1;
                self.rt.total_fuel_consumed +|= 1;
            }

            const cont = if (is_u32)
                (if (is_le) regs[ins.dst].asU32() <= regs[ins.a].asU32() else regs[ins.dst].asU32() < regs[ins.a].asU32())
            else
                (if (is_le) regs[ins.dst].asI32() <= regs[ins.a].asI32() else regs[ins.dst].asI32() < regs[ins.a].asI32());
            self.phys_ops += ins.phys_cost;
            pc.* = if (cont) @intCast(ins.imm32) else exit_pc;
        },
        .super_span_get_const => {
            const elem = loadArrayOrSpanElem(
                self,
                regs[ins.a],
                ins.imm32,
                func.predecoded.cold.spanAtFused(cur_pc, 1),
                2,
            ) orelse return TypedVal.undef();
            regs[ins.dst] = elem;
            self.phys_ops += ins.phys_cost;
            pc.* = cur_pc + 1;
        },
        .super_span_get_add => {
            const elem = loadArrayOrSpanElem(
                self,
                regs[ins.a],
                regs[ins.b].asI32(),
                func.predecoded.cold.spanAtFused(cur_pc, 0),
                1,
            ) orelse return TypedVal.undef();
            const other = regs[@intCast(ins.imm32)];
            const lhs_is_elem = ((ins.extra >> 8) & 1) != 0;
            const lhs = if (lhs_is_elem) elem else other;
            const rhs = if (lhs_is_elem) other else elem;
            regs[ins.dst] = switch (ins.extra & 0xFF) {
                0 => TypedVal.fromI32(lhs.asI32() +% rhs.asI32()),
                1 => TypedVal.fromF32Bits(numeric_ops.strictAddF32(lhs.asF32(), rhs.asF32())),
                else => TypedVal.fromF64Bits(numeric_ops.strictAddF64(lhs.asF64(), rhs.asF64())),
            };
            self.phys_ops += ins.phys_cost;
            pc.* = cur_pc + 1;
        },
        .super_field_get_ic_arith => {
            const obj = regs[ins.a].obj_ptr orelse {
                self.phys_ops += 1;
                self.setTrap("r01-t-invalid-handle", "r01-references", func.predecoded.cold.spanAtFused(cur_pc, 0));
                return TypedVal.undef();
            };
            const cslot: usize = ins.extra & 0x3F;
            const fidx_u16: u16 = @intCast(ins.imm32);
            _ = self.field_caches[cslot].lookup(self.effectiveCodeVersion(active_mod), obj.type_id, fidx_u16);
            const fval = loadFieldVal(obj, fidx_u16);
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 8) & 0xFF)));
            const lhs_is_field = ((ins.extra >> 16) & 1) != 0;
            const other = regs[ins.b];
            regs[ins.dst] = if (lhs_is_field) evalArithVal(ak, fval, other) else evalArithVal(ak, other, fval);
            self.phys_ops += ins.phys_cost;
            pc.* = cur_pc + 1;
        },
        .super_field_inc_ic => {
            const obj = regs[ins.a].obj_ptr orelse {
                self.phys_ops += 1;
                self.setTrap("r01-t-invalid-handle", "r01-references", func.predecoded.cold.spanAtFused(cur_pc, 0));
                return TypedVal.undef();
            };
            const eff_ver = self.effectiveCodeVersion(active_mod);
            const cslot1: usize = ins.extra & 0x3F;
            const cslot2: usize = (ins.extra >> 8) & 0x3F;
            const fidx_u16: u16 = @intCast(ins.imm32);
            const fidx: usize = fidx_u16;
            _ = self.field_caches[cslot1].lookup(eff_ver, obj.type_id, fidx_u16);
            const old_val = loadFieldVal(obj, fidx);
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 16) & 0xFF)));
            const new_val = evalArithVal(ak, old_val, regs[ins.b]);
            if (ins.dst != 0xFFFF) regs[ins.dst] = new_val;
            _ = self.field_caches[cslot2].lookup(eff_ver, obj.type_id, fidx_u16);
            if (fidx >= obj.edges.len or 1 + 2 * fidx + 1 >= obj.scalars.len) {
                self.phys_ops += 3;
                self.setTrap("r01-t-bounds", "r01-references", func.predecoded.cold.spanAtFused(cur_pc, 2));
                return TypedVal.undef();
            }
            obj.scalars[1 + 2 * fidx] = @intFromEnum(new_val.tag);
            obj.scalars[1 + 2 * fidx + 1] = new_val.payload;
            self.rt.gc.writeEdge(obj, fidx, null) catch {
                self.phys_ops += 3;
                self.setAbort("r05-execution-abort-oom", func.predecoded.cold.spanAtFused(cur_pc, 2));
                return TypedVal.undef();
            };
            self.phys_ops += ins.phys_cost;
            pc.* = cur_pc + 1;
        },
        .super_ecs_col_get_arith => {
            const trap_span = func.predecoded.cold.spanAtFused(cur_pc, 0);
            const chunk_idx_i = regs[ins.a].asI32();
            const row_i = regs[ins.b].asI32();
            if (chunk_idx_i < 0 or @as(usize, @intCast(chunk_idx_i)) >= self.ecs_chunks.items.len) {
                self.phys_ops += 1;
                self.setTrap("r01-t-invalid-handle", "r10-ecs", trap_span);
                return TypedVal.undef();
            }
            const chunk = self.ecs_chunks.items[@intCast(chunk_idx_i)];
            const packed_u: u32 = @bitCast(ins.imm32);
            const col_idx: usize = (packed_u >> 16) & 0xFFFF;
            const field_idx: usize = packed_u & 0xFFFF;
            if (col_idx >= chunk.cols.len) {
                self.phys_ops += 1;
                self.setTrap("r01-t-bounds", "r10-ecs", trap_span);
                return TypedVal.undef();
            }
            const col = chunk.cols[col_idx];
            if (row_i < 0 or @as(usize, @intCast(row_i)) >= col.row_count) {
                self.phys_ops += 1;
                self.setTrap("r01-t-bounds", "r10-ecs", trap_span);
                return TypedVal.undef();
            }
            const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * 4;
            const kind: EcsColKind = if (field_idx < col.field_kinds.len) col.field_kinds[field_idx] else .f32;
            const elem_size: usize = switch (kind) {
                .f32, .i32, .u32 => 4,
                .f64, .i64, .u64 => 8,
            };
            if (field_off + elem_size > col.stride) {
                self.phys_ops += 1;
                self.setTrap("r01-t-bounds", "r10-ecs", trap_span);
                return TypedVal.undef();
            }
            const byte_pos = @as(usize, @intCast(row_i)) * col.stride + field_off;
            const col_val: TypedVal = switch (kind) {
                .f32 => TypedVal.fromF32Bits(std.mem.readInt(u32, col.ptr[byte_pos..][0..4], .little)),
                .i32 => TypedVal.fromI32(std.mem.readInt(i32, col.ptr[byte_pos..][0..4], .little)),
                .u32 => TypedVal.fromU32(std.mem.readInt(u32, col.ptr[byte_pos..][0..4], .little)),
                .f64 => TypedVal.fromF64Bits(std.mem.readInt(u64, col.ptr[byte_pos..][0..8], .little)),
                .i64 => TypedVal.fromI64(std.mem.readInt(i64, col.ptr[byte_pos..][0..8], .little)),
                .u64 => TypedVal.fromU64(std.mem.readInt(u64, col.ptr[byte_pos..][0..8], .little)),
            };
            const other_reg: u16 = @truncate(ins.extra & 0xFFFF);
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 16) & 0xFF)));
            const lhs_is_col = ((ins.extra >> 24) & 1) != 0;
            const other = regs[other_reg];
            regs[ins.dst] = if (lhs_is_col) evalArithVal(ak, col_val, other) else evalArithVal(ak, other, col_val);
            self.phys_ops += ins.phys_cost;
            pc.* = cur_pc + 1;
        },
        else => unreachable,
    }
    return null;
}

// ============================================================================
// Unit Tests: Branch-Target Refusal, Mid-Sequence Traps, Fuel, Strict IEEE, DebugHook
// ============================================================================
const vm_eval = @import("eval-bridge.zig");

fn testFnId(tag: u8) [32]u8 {
    var out = [_]u8{0} ** 32;
    out[0] = tag;
    return out;
}

test "E4 Superinstructions: branch-target refusal blocks cross-label fusion with exact parity" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .cond_br, .a = 0, .imm32 = 3, .start = 5, .end = 10 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 10, .start = 10, .end = 15 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1, .start = 15, .end = 20 },
        .{ .op = .ret, .a = 2, .start = 20, .end = 25 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = [_]u8{0xA1} ** 32,
        .abi_hash = [_]u8{0xA2} ** 32,
        .static_schema_hash = [_]u8{0xA3} ** 32,
        .functions = &.{.{ .function_id = testFnId(1), .param_count = 2, .reg_count = 4, .ops = &ops }},
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, [_]u8{0xA2} ** 32);
    defer mod.deinit();

    try std.testing.expectEqual(@as(u32, 0), mod.functions[0].fused_count);
    try std.testing.expect(mod.predecode_stats.fusion_skipped_by_target >= 1);

    const u_jmp = vm_eval.eval_bytecode(rt, &mod, testFnId(1), &.{ TypedVal.fromI32(5), TypedVal.fromI32(99) }, &rt.capabilities, .{ .use_superinstructions = false });
    const f_jmp = vm_eval.eval_bytecode(rt, &mod, testFnId(1), &.{ TypedVal.fromI32(5), TypedVal.fromI32(99) }, &rt.capabilities, .{ .use_superinstructions = true });
    try std.testing.expectEqual(@as(i32, 104), u_jmp.value.asI32());
    try std.testing.expectEqual(u_jmp.value.asI32(), f_jmp.value.asI32());
    try std.testing.expectEqual(u_jmp.instructions_executed, f_jmp.instructions_executed);
}

test "E4 Superinstructions: >=6 families fused, mid-sequence traps, fuel boundaries, and DebugHook seamless unfused fallback" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const loop_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 0, .start = 8, .end = 12 },
        .{ .op = .fuel, .a = 2, .start = 12, .end = 16 },
        .{ .op = .lt_i32, .dst = 3, .a = 2, .b = 0, .start = 16, .end = 20 },
        .{ .op = .bool_not, .dst = 4, .a = 3, .start = 16, .end = 20 },
        .{ .op = .cond_br, .a = 4, .imm32 = 16, .start = 16, .end = 20 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 3, .start = 20, .end = 24 },
        .{ .op = .mul_i32, .dst = 6, .a = 2, .b = 5, .start = 24, .end = 28 },
        .{ .op = .const_i32, .dst = 7, .imm32 = 1, .start = 28, .end = 32 },
        .{ .op = .sub_i32, .dst = 8, .a = 6, .b = 7, .start = 32, .end = 36 },
        .{ .op = .add_i32, .dst = 9, .a = 1, .b = 8, .start = 36, .end = 40 },
        .{ .op = .mov, .dst = 1, .a = 9, .start = 40, .end = 44 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 1, .start = 44, .end = 48 },
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 5, .start = 48, .end = 52 },
        .{ .op = .br, .imm32 = 3, .start = 52, .end = 56 },
        .{ .op = .ret, .a = 1, .start = 56, .end = 60 },
    };

    const span_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 100, .end = 104 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 10, .start = 104, .end = 108 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 20, .start = 108, .end = 112 },
        .{ .op = .array_new, .dst = 3, .a = 1, .b = 2, .start = 112, .end = 116 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 0, .start = 116, .end = 120 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 2, .start = 120, .end = 124 },
        .{ .op = .span_new, .dst = 6, .a = 3, .b = 4, .imm32 = 5, .start = 124, .end = 128 },
        .{ .op = .const_u32, .dst = 7, .imm32 = 1, .start = 128, .end = 132 },
        .{ .op = .array_get, .dst = 8, .a = 6, .b = 7, .start = 132, .end = 136 },
        .{ .op = .array_get, .dst = 9, .a = 6, .b = 0, .start = 136, .end = 142 },
        .{ .op = .add_i32, .dst = 8, .a = 8, .b = 9, .start = 142, .end = 148 },
        .{ .op = .ret, .a = 8, .start = 148, .end = 152 },
    };

    const f32_two: i32 = @bitCast(@as(f32, 2.5));
    const field_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 200, .end = 204 },
        .{ .op = .const_f32, .dst = 1, .imm32 = f32_two, .start = 204, .end = 208 },
        .{ .op = .const_null, .dst = 2, .start = 208, .end = 210 },
        .{ .op = .cond_br, .a = 0, .imm32 = 5, .start = 210, .end = 212 },
        .{ .op = .br, .imm32 = 7, .start = 212, .end = 214 },
        .{ .op = .new_obj, .dst = 2, .a = 2, .b = 0, .imm32 = 77, .start = 214, .end = 216 },
        .{ .op = .field_set, .a = 2, .b = 0, .dst = 1, .imm32 = 0, .start = 216, .end = 218 },
        .{ .op = .field_get, .dst = 3, .a = 2, .b = 0, .imm32 = 1, .start = 220, .end = 226 },
        .{ .op = .add_f32, .dst = 4, .a = 3, .b = 1, .start = 226, .end = 230 },
        .{ .op = .field_set, .a = 2, .b = 0, .dst = 4, .imm32 = 2, .start = 230, .end = 234 },
        .{ .op = .field_get, .dst = 5, .a = 2, .b = 0, .imm32 = 3, .start = 234, .end = 238 },
        .{ .op = .add_f32, .dst = 6, .a = 5, .b = 1, .start = 238, .end = 242 },
        .{ .op = .ret, .a = 6, .start = 242, .end = 246 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .module_id = [_]u8{0xB1} ** 32,
        .abi_hash = [_]u8{0xB2} ** 32,
        .static_schema_hash = [_]u8{0xB3} ** 32,
        .functions = &.{
            .{ .function_id = testFnId(10), .param_count = 1, .reg_count = 12, .ops = &loop_ops },
            .{ .function_id = testFnId(11), .param_count = 1, .reg_count = 12, .ops = &span_ops },
            .{ .function_id = testFnId(12), .param_count = 1, .reg_count = 8, .ops = &field_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, [_]u8{0xB2} ** 32);
    defer mod.deinit();

    const h = mod.predecode_stats.fusion_counts;
    try std.testing.expect(h.fuel_br_if_cmp >= 1);
    try std.testing.expect(h.for_inc_lt_backedge >= 1);
    try std.testing.expect(h.sub_mul_i32_imm >= 2);
    try std.testing.expect(h.local_arith_mov >= 1);
    try std.testing.expect(h.span_get_const >= 1);
    try std.testing.expect(h.span_get_add >= 1);
    try std.testing.expect(h.field_inc_ic >= 1);
    try std.testing.expect(h.field_get_ic_arith >= 1);
    try std.testing.expect(mod.predecode_stats.hot_fused_bytes < mod.predecode_stats.hot_unfused_bytes);

    const u_loop = vm_eval.eval_bytecode(rt, &mod, testFnId(10), &.{TypedVal.fromI32(20)}, &rt.capabilities, .{ .use_superinstructions = false });
    const f_loop = vm_eval.eval_bytecode(rt, &mod, testFnId(10), &.{TypedVal.fromI32(20)}, &rt.capabilities, .{ .use_superinstructions = true });
    try std.testing.expectEqual(u_loop.status, f_loop.status);
    try std.testing.expectEqual(u_loop.value.asI32(), f_loop.value.asI32());
    try std.testing.expectEqual(u_loop.fuel_consumed, f_loop.fuel_consumed);
    try std.testing.expectEqual(u_loop.instructions_executed, f_loop.instructions_executed);

    const u_fuel = vm_eval.eval_bytecode(rt, &mod, testFnId(10), &.{TypedVal.fromI32(20)}, &rt.capabilities, .{ .semantic_fuel = 5, .use_superinstructions = false });
    const f_fuel = vm_eval.eval_bytecode(rt, &mod, testFnId(10), &.{TypedVal.fromI32(20)}, &rt.capabilities, .{ .semantic_fuel = 5, .use_superinstructions = true });
    try std.testing.expectEqual(types.OutcomeStatus.trap, f_fuel.status);
    try std.testing.expectEqualStrings("r01-t-fuel", f_fuel.code);
    try std.testing.expectEqual(u_fuel.source_start, f_fuel.source_start);
    try std.testing.expectEqual(u_fuel.source_end, f_fuel.source_end);
    try std.testing.expectEqual(u_fuel.fuel_consumed, f_fuel.fuel_consumed);
    try std.testing.expectEqual(u_fuel.instructions_executed, f_fuel.instructions_executed);

    const u_phys = vm_eval.eval_bytecode(rt, &mod, testFnId(10), &.{TypedVal.fromI32(20)}, &rt.capabilities, .{ .physical_instructions = 17, .use_superinstructions = false });
    const f_phys = vm_eval.eval_bytecode(rt, &mod, testFnId(10), &.{TypedVal.fromI32(20)}, &rt.capabilities, .{ .physical_instructions = 17, .use_superinstructions = true });
    try std.testing.expectEqual(types.OutcomeStatus.execution_abort, f_phys.status);
    try std.testing.expectEqualStrings(u_phys.code, f_phys.code);
    try std.testing.expectEqual(u_phys.source_start, f_phys.source_start);
    try std.testing.expectEqual(u_phys.source_end, f_phys.source_end);
    try std.testing.expectEqual(u_phys.instructions_executed, f_phys.instructions_executed);

    const u_sp_ok = vm_eval.eval_bytecode(rt, &mod, testFnId(11), &.{TypedVal.fromI32(0)}, &rt.capabilities, .{ .use_superinstructions = false });
    const f_sp_ok = vm_eval.eval_bytecode(rt, &mod, testFnId(11), &.{TypedVal.fromI32(0)}, &rt.capabilities, .{ .use_superinstructions = true });
    try std.testing.expectEqual(@as(i32, 30), f_sp_ok.value.asI32());
    try std.testing.expectEqual(u_sp_ok.value.asI32(), f_sp_ok.value.asI32());

    const u_sp_tr = vm_eval.eval_bytecode(rt, &mod, testFnId(11), &.{TypedVal.fromI32(5)}, &rt.capabilities, .{ .use_superinstructions = false });
    const f_sp_tr = vm_eval.eval_bytecode(rt, &mod, testFnId(11), &.{TypedVal.fromI32(5)}, &rt.capabilities, .{ .use_superinstructions = true });
    try std.testing.expectEqual(types.OutcomeStatus.trap, f_sp_tr.status);
    try std.testing.expectEqualStrings("r01-t-bounds", f_sp_tr.code);
    try std.testing.expectEqual(@as(u32, 136), f_sp_tr.source_start);
    try std.testing.expectEqual(@as(u32, 142), f_sp_tr.source_end);
    try std.testing.expectEqual(u_sp_tr.instructions_executed, f_sp_tr.instructions_executed);

    const u_fd_ok = vm_eval.eval_bytecode(rt, &mod, testFnId(12), &.{TypedVal.fromI32(1)}, &rt.capabilities, .{ .use_superinstructions = false });
    const f_fd_ok = vm_eval.eval_bytecode(rt, &mod, testFnId(12), &.{TypedVal.fromI32(1)}, &rt.capabilities, .{ .use_superinstructions = true });
    try std.testing.expectEqual(@as(f32, 7.5), f_fd_ok.value.asF32());
    try std.testing.expectEqual(u_fd_ok.value.payload, f_fd_ok.value.payload);

    const u_fd_tr = vm_eval.eval_bytecode(rt, &mod, testFnId(12), &.{TypedVal.fromI32(0)}, &rt.capabilities, .{ .use_superinstructions = false });
    const f_fd_tr = vm_eval.eval_bytecode(rt, &mod, testFnId(12), &.{TypedVal.fromI32(0)}, &rt.capabilities, .{ .use_superinstructions = true });
    try std.testing.expectEqual(types.OutcomeStatus.trap, f_fd_tr.status);
    try std.testing.expectEqualStrings("r01-t-invalid-handle", f_fd_tr.code);
    try std.testing.expectEqual(@as(u32, 220), f_fd_tr.source_start);
    try std.testing.expectEqual(@as(u32, 226), f_fd_tr.source_end);
    try std.testing.expectEqual(u_fd_tr.instructions_executed, f_fd_tr.instructions_executed);

    const bps = [_]types.DebugBreakpoint{.{ .fn_idx = 0, .pc = 8 }};
    var dbg_fused_flag = types.DebugHook{ .breakpoints = &bps, .max_events = 32 };
    defer dbg_fused_flag.deinit(alloc);
    var dbg_unfused_flag = types.DebugHook{ .breakpoints = &bps, .max_events = 32 };
    defer dbg_unfused_flag.deinit(alloc);

    const r_dbg1 = vm_eval.eval_bytecode(rt, &mod, testFnId(10), &.{TypedVal.fromI32(3)}, &rt.capabilities, .{ .use_superinstructions = true, .debug_hook = &dbg_fused_flag });
    const r_dbg2 = vm_eval.eval_bytecode(rt, &mod, testFnId(10), &.{TypedVal.fromI32(3)}, &rt.capabilities, .{ .use_superinstructions = false, .debug_hook = &dbg_unfused_flag });
    try std.testing.expectEqual(r_dbg2.value.asI32(), r_dbg1.value.asI32());
    try std.testing.expectEqual(@as(usize, 3), dbg_fused_flag.events.items.len);
    try std.testing.expectEqual(dbg_unfused_flag.events.items.len, dbg_fused_flag.events.items.len);
    for (dbg_unfused_flag.events.items, dbg_fused_flag.events.items) |e_u, e_f| {
        try std.testing.expectEqual(e_u.pc, e_f.pc);
        try std.testing.expectEqual(e_u.source_start, e_f.source_start);
        try std.testing.expectEqual(e_u.local_count, e_f.local_count);
    }
}
