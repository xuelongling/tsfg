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
const reg_file_mod = @import("reg-file.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const dispatch_objects = @import("dispatch-objects.zig");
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
const RegFrame = reg_file_mod.RegFrame;
const TrapCtx = dispatch_fast.TrapCtx;
const StepOutcome = dispatch_fast.StepOutcome;

inline fn writeArithRegs(frame: RegFrame, kind: ArithKind, dst: u16, a: u16, b: u16) void {
    switch (kind) {
        .add_i32 => frame.writeI32(dst, frame.readI32(a) +% frame.readI32(b)),
        .sub_i32 => frame.writeI32(dst, frame.readI32(a) -% frame.readI32(b)),
        .mul_i32 => frame.writeI32(dst, frame.readI32(a) *% frame.readI32(b)),
        .add_f32 => frame.writeF32Bits(dst, numeric_ops.strictAddF32(frame.readF32(a), frame.readF32(b))),
        .sub_f32 => frame.writeF32Bits(dst, numeric_ops.strictSubF32(frame.readF32(a), frame.readF32(b))),
        .mul_f32 => frame.writeF32Bits(dst, numeric_ops.strictMulF32(frame.readF32(a), frame.readF32(b))),
        .add_f64 => frame.writeF64Bits(dst, numeric_ops.strictAddF64(frame.readF64(a), frame.readF64(b))),
        .sub_f64 => frame.writeF64Bits(dst, numeric_ops.strictSubF64(frame.readF64(a), frame.readF64(b))),
        .mul_f64 => frame.writeF64Bits(dst, numeric_ops.strictMulF64(frame.readF64(a), frame.readF64(b))),
    }
}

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

inline fn evalCmpRegs(kind: CmpKind, frame: RegFrame, a: u16, b: u16) bool {
    return switch (kind) {
        .lt_i32 => frame.readI32(a) < frame.readI32(b),
        .le_i32 => frame.readI32(a) <= frame.readI32(b),
        .gt_i32 => frame.readI32(a) > frame.readI32(b),
        .ge_i32 => frame.readI32(a) >= frame.readI32(b),
        .lt_u32 => frame.readU32(a) < frame.readU32(b),
        .le_u32 => frame.readU32(a) <= frame.readU32(b),
        .gt_u32 => frame.readU32(a) > frame.readU32(b),
        .ge_u32 => frame.readU32(a) >= frame.readU32(b),
        .lt_f64 => frame.readF64(a) < frame.readF64(b),
        .le_f64 => frame.readF64(a) <= frame.readF64(b),
        .gt_f64 => frame.readF64(a) > frame.readF64(b),
        .ge_f64 => frame.readF64(a) >= frame.readF64(b),
        .lt_f32 => frame.readF32(a) < frame.readF32(b),
        .le_f32 => frame.readF32(a) <= frame.readF32(b),
        .gt_f32 => frame.readF32(a) > frame.readF32(b),
        .ge_f32 => frame.readF32(a) >= frame.readF32(b),
        .eq_strict => dispatch_fast.helpersForSuper.evalStrictEqRegs(frame.scalars, frame.tags, a, b, false),
        .ne_strict => dispatch_fast.helpersForSuper.evalStrictEqRegs(frame.scalars, frame.tags, a, b, true),
    };
}

inline fn loadArrayOrSpanElem(
    self: *VmInstance,
    frame: RegFrame,
    recv_reg: u16,
    idx_i: i32,
    tctx: TrapCtx,
    sub_offset: usize,
    trap_phys: u64,
) ?TypedVal {
    const tag = frame.readTag(recv_reg);
    const obj = frame.getManagedObj(recv_reg) orelse {
        self.trapAt(tctx, sub_offset, trap_phys, "r01-t-invalid-handle", "r01-vector");
        return null;
    };
    if (idx_i < 0) {
        self.trapAt(tctx, sub_offset, trap_phys, "r01-t-bounds", "r01-vector");
        return null;
    }
    const idx: u32 = @intCast(idx_i);
    if (!obj.isCompact() and tag == .array and obj.kind == .array_backing) {
        const elem = rt_mod.R06Runtime.arrayGet(obj, idx) catch {
            self.trapAt(tctx, sub_offset, trap_phys, "r01-t-bounds", "r01-vector");
            return null;
        };
        return TypedVal.fromTsfgVal(elem);
    }
    if (!obj.isCompact() and tag == .span and obj.kind == .span_obj) {
        const elem = rt_mod.R06Runtime.spanGet(obj, idx) catch |err| {
            if (err == error.SpanExpired) {
                self.trapAt(tctx, sub_offset, trap_phys, "r01-t-span-expired", "r01-span");
            } else {
                self.trapAt(tctx, sub_offset, trap_phys, "r01-t-bounds", "r01-span");
            }
            return null;
        };
        return TypedVal.fromTsfgVal(elem);
    }
    self.trapAt(tctx, sub_offset, trap_phys, "r01-t-invalid-handle", "r01-vector");
    return null;
}

inline fn loadFieldVal(active_mod: *const bc.VerifiedModule, base_mod: *const bc.VerifiedModule, obj: *gc_mod.GcObject, fidx: usize) TypedVal {
    if (obj.isCompact8()) return dispatch_objects.readCompact8Field(active_mod, base_mod, obj, fidx);
    if (obj.isCompact()) return TypedVal.undef();
    if (1 + 2 * fidx + 1 >= obj.scalars.len) {
        return TypedVal.undef();
    }
    const raw_tag: u8 = @truncate(obj.scalars[1 + 2 * fidx]);
    const tag: ValTag = std.enums.fromInt(ValTag, raw_tag) orelse .@"undefined";
    const payload = obj.scalars[1 + 2 * fidx + 1];
    if (tag.isManagedRef()) {
        if (fidx < obj.edges.len) {
            return if (obj.edges[fidx]) |child| TypedVal.fromManaged(tag, child) else TypedVal.nullVal();
        }
        return TypedVal.nullVal();
    }
    return .{ .tag = tag, .payload = payload };
}

pub fn execSuperOp(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    func: *const bc.VerifiedFunction,
    frame: RegFrame,
    ins: PredecodedInst,
    op_e: Op,
    tctx: TrapCtx,
) StepOutcome {
    const cur_pc = tctx.cur_pc;
    switch (op_e) {
        .super_add_i32_imm, .super_inc_local_i32 => {
            const res = frame.readI32(ins.a) +% ins.imm32;
            if ((ins.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0 and res < 0) return .{ .deopt_unfused = func.predecoded.cold.origPcAt(cur_pc) };
            if ((ins.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) frame.writeU32(ins.dst, @bitCast(res)) else frame.writeI32(ins.dst, res);
            return .next;
        },
        .super_sub_mul_i32_imm => {
            const av = frame.readI32(ins.a);
            const res: i32 = switch (ins.extra & 3) {
                0 => av -% ins.imm32,
                1 => ins.imm32 -% av,
                else => av *% ins.imm32,
            };
            if ((ins.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0 and res < 0) return .{ .deopt_unfused = func.predecoded.cold.origPcAt(cur_pc) };
            if ((ins.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) frame.writeU32(ins.dst, @bitCast(res)) else frame.writeI32(ins.dst, res);
            return .next;
        },
        .super_arith2 => {
            const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xF)));
            const ak1: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 4) & 0xF)));
            const lhs_is_t0 = ((ins.extra >> 8) & 1) != 0;
            const both_t0 = ((ins.extra >> 9) & 1) != 0;
            const v0 = evalArithVal(ak0, frame.toTypedVal(ins.a), frame.toTypedVal(ins.b));
            const res = if (both_t0)
                evalArithVal(ak1, v0, v0)
            else blk: {
                const vz = frame.toTypedVal(@intCast(ins.imm32));
                break :blk if (lhs_is_t0) evalArithVal(ak1, v0, vz) else evalArithVal(ak1, vz, v0);
            };
            frame.fromTypedVal(ins.dst, res);
            return .next;
        },
        .super_local_arith_mov => {
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate(ins.extra)));
            if ((ins.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0) {
                const res: i32 = switch (ak) {
                    .add_i32 => frame.readI32(ins.a) +% frame.readI32(ins.b),
                    .sub_i32 => frame.readI32(ins.a) -% frame.readI32(ins.b),
                    .mul_i32 => frame.readI32(ins.a) *% frame.readI32(ins.b),
                    else => 0,
                };
                if (res < 0) return .{ .deopt_unfused = func.predecoded.cold.origPcAt(cur_pc) };
            }
            writeArithRegs(frame, ak, ins.dst, ins.a, ins.b);
            if ((ins.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) {
                frame.tags[ins.dst] = .u32;
            }
            return .next;
        },
        .super_br_if_eq_imm => {
            const eq = if ((ins.extra & 1) != 0)
                (frame.readTag(ins.a) == .@"null")
            else if ((ins.extra & 4) != 0)
                (frame.readTag(ins.a) == .u32 and frame.readU32(ins.a) == ins.b)
            else
                (frame.readTag(ins.a) == .i32 and frame.readI32(ins.a) == @as(i32, @as(i16, @bitCast(ins.b))));
            const take = if ((ins.extra & 2) != 0) !eq else eq;
            return .{ .jump = if (take) @intCast(ins.imm32) else cur_pc + 1 };
        },
        .super_for_inc_imm_backedge => {
            const step_i32: i32 = @as(i16, @bitCast(ins.b));
            const is_u32 = ((ins.extra >> 30) & 1) != 0;
            const has_fuel = ((ins.extra >> 15) & 1) != 0;
            const is_le = ((ins.extra >> 14) & 1) != 0;
            const exit_pc: usize = (ins.extra >> 16) & 0x3FFF;
            if (is_u32) {
                const step_u32: u32 = @intCast(step_i32);
                frame.writeU32(ins.dst, frame.readU32(ins.dst) +% step_u32);
            } else {
                frame.writeI32(ins.dst, frame.readI32(ins.dst) +% step_i32);
            }
            if (has_fuel and self.limits.enable_fuel_metering) {
                if (self.fuel == 0) {
                    const hdr_orig_pc: usize = ins.extra & 0x3FFF;
                    const trap_cost = func.predecoded.cold.trapPhysCostAt(cur_pc, ins.phys_cost);
                    self.trapAtOrigPc(tctx, hdr_orig_pc, trap_cost, "r01-t-fuel", "r01-fuel");
                    return .{ .ret = TypedVal.undef() };
                }
                self.fuel -= 1;
                self.fuel_consumed += 1;
                self.rt.total_fuel_consumed +|= 1;
            }
            const is_gt = ((ins.extra >> 31) & 1) != 0;
            const cont = if (is_u32) blk: {
                const cur_u = frame.readU32(ins.dst);
                const bnd_u: u32 = ins.a;
                break :blk if (is_gt) (if (is_le) cur_u >= bnd_u else cur_u > bnd_u) else (if (is_le) cur_u <= bnd_u else cur_u < bnd_u);
            } else blk: {
                const cur_i = frame.readI32(ins.dst);
                const bnd_i: i32 = @as(i16, @bitCast(ins.a));
                break :blk if (is_gt) (if (is_le) cur_i >= bnd_i else cur_i > bnd_i) else (if (is_le) cur_i <= bnd_i else cur_i < bnd_i);
            };
            return .{ .jump = if (cont) @intCast(ins.imm32) else exit_pc };
        },
        .super_br_if_lt_i32 => {
            const cond = frame.readI32(ins.a) < frame.readI32(ins.b);
            if (ins.dst != 0xFFFF) frame.writeBool(ins.dst, cond);
            return .{ .jump = if (cond) @intCast(ins.imm32) else cur_pc + 1 };
        },
        .super_br_if_cmp_i32 => {
            const ck: CmpKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xFF)));
            const cond = evalCmpRegs(ck, frame, ins.a, ins.b);
            if (ins.dst != 0xFFFF) frame.writeBool(ins.dst, cond);
            const invert = ((ins.extra >> 8) & 1) != 0;
            const take = if (invert) !cond else cond;
            return .{ .jump = if (take) @intCast(ins.imm32) else cur_pc + 1 };
        },
        .super_fuel_br_if_cmp => {
            if (self.limits.enable_fuel_metering) {
                if (self.fuel == 0) {
                    self.trapAt(tctx, 0, 1, "r01-t-fuel", "r01-fuel");
                    return .{ .ret = TypedVal.undef() };
                }
                self.fuel -= 1;
                self.fuel_consumed += 1;
                self.rt.total_fuel_consumed +|= 1;
            }
            const ck: CmpKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xFF)));
            const cond = evalCmpRegs(ck, frame, ins.a, ins.b);
            if (ins.dst != 0xFFFF) frame.writeBool(ins.dst, cond);
            const invert = ((ins.extra >> 8) & 1) != 0;
            const take = if (invert) !cond else cond;
            return .{ .jump = if (take) @intCast(ins.imm32) else cur_pc + 1 };
        },
        .super_for_inc_lt_backedge => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const is_stride_reg = (imm_u & super_mod.STRIDE_REG_BIT) != 0;
            const body_pc: usize = @intCast(imm_u & 0x3FFF);
            const step_i32: i32 = if (is_stride_reg) frame.readI32(ins.b) else @as(i16, @bitCast(ins.b));
            const is_u32 = ((ins.extra >> 30) & 1) != 0;
            const has_fuel = ((ins.extra >> 15) & 1) != 0;
            const is_le = ((ins.extra >> 14) & 1) != 0;
            const exit_pc: usize = (ins.extra >> 16) & 0x3FFF;

            if (is_u32) {
                const tag = frame.readTag(ins.dst);
                const step_u32: u32 = @intCast(step_i32);
                if (tag == .u32 or tag == .i32) {
                    frame.writeU32(ins.dst, frame.readU32(ins.dst) +% step_u32);
                } else if (tag == .f64) {
                    frame.writeF64Bits(ins.dst, numeric_ops.strictAddF64(frame.readF64(ins.dst), @floatFromInt(step_u32)));
                } else if (tag == .f32) {
                    frame.writeF32Bits(ins.dst, numeric_ops.strictAddF32(frame.readF32(ins.dst), @floatFromInt(step_u32)));
                } else if (tag == .u64) {
                    frame.writeU64(ins.dst, frame.readU64(ins.dst) +% step_u32);
                } else if (tag == .i64) {
                    frame.writeI64(ins.dst, frame.readI64(ins.dst) +% step_u32);
                } else {
                    frame.writeU32(ins.dst, frame.readU32(ins.dst) +% step_u32);
                }
            } else {
                frame.writeI32(ins.dst, frame.readI32(ins.dst) +% step_i32);
            }

            if (has_fuel and self.limits.enable_fuel_metering) {
                if (self.fuel == 0) {
                    const hdr_orig_pc: usize = ins.extra & 0x3FFF;
                    const trap_cost = func.predecoded.cold.trapPhysCostAt(cur_pc, ins.phys_cost);
                    self.trapAtOrigPc(tctx, hdr_orig_pc, trap_cost, "r01-t-fuel", "r01-fuel");
                    return .{ .ret = TypedVal.undef() };
                }
                self.fuel -= 1;
                self.fuel_consumed += 1;
                self.rt.total_fuel_consumed +|= 1;
            }

            const is_gt = ((ins.extra >> 31) & 1) != 0;
            const cont = if (is_u32)
                (if (is_gt)
                    (if (is_le) frame.readU32(ins.dst) >= frame.readU32(ins.a) else frame.readU32(ins.dst) > frame.readU32(ins.a))
                else
                    (if (is_le) frame.readU32(ins.dst) <= frame.readU32(ins.a) else frame.readU32(ins.dst) < frame.readU32(ins.a)))
            else
                (if (is_gt)
                    (if (is_le) frame.readI32(ins.dst) >= frame.readI32(ins.a) else frame.readI32(ins.dst) > frame.readI32(ins.a))
                else
                    (if (is_le) frame.readI32(ins.dst) <= frame.readI32(ins.a) else frame.readI32(ins.dst) < frame.readI32(ins.a)));
            return .{ .jump = if (cont) body_pc else exit_pc };
        },
        .super_span_get_const => {
            const elem = loadArrayOrSpanElem(self, frame, ins.a, ins.imm32, tctx, 1, 2) orelse return .{ .ret = TypedVal.undef() };
            frame.fromTypedVal(ins.dst, elem);
            return .next;
        },
        .super_span_get_add => {
            const elem = loadArrayOrSpanElem(self, frame, ins.a, frame.readI32(ins.b), tctx, 0, 1) orelse return .{ .ret = TypedVal.undef() };
            const other = frame.toTypedVal(@intCast(ins.imm32));
            const lhs_is_elem = ((ins.extra >> 8) & 1) != 0;
            const lhs = if (lhs_is_elem) elem else other;
            const rhs = if (lhs_is_elem) other else elem;
            switch (ins.extra & 0xFF) {
                0 => frame.writeI32(ins.dst, lhs.asI32() +% rhs.asI32()),
                1 => frame.writeF32Bits(ins.dst, numeric_ops.strictAddF32(lhs.asF32(), rhs.asF32())),
                else => frame.writeF64Bits(ins.dst, numeric_ops.strictAddF64(lhs.asF64(), rhs.asF64())),
            }
            return .next;
        },
        .super_field_get_ic_arith => {
            const obj = frame.getManagedObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-references");
                return .{ .ret = TypedVal.undef() };
            };
            const fidx_u16: u16 = @intCast(ins.imm32);
            const fval = loadFieldVal(active_mod, self.mod, obj, fidx_u16);
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 8) & 0xFF)));
            const lhs_is_field = ((ins.extra >> 16) & 1) != 0;
            const has_imm = ((ins.extra >> 24) & 1) != 0;
            const other = if (has_imm) TypedVal.fromI32(@as(i16, @bitCast(ins.b))) else frame.toTypedVal(ins.b);
            const res = if (lhs_is_field) evalArithVal(ak, fval, other) else evalArithVal(ak, other, fval);
            frame.fromTypedVal(ins.dst, res);
            return .next;
        },
        .super_field_inc_ic => {
            const obj = frame.getManagedObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-references");
                return .{ .ret = TypedVal.undef() };
            };
            const fidx_u16: u16 = @intCast(ins.imm32);
            const fidx: usize = fidx_u16;
            const old_val = loadFieldVal(active_mod, self.mod, obj, fidx);
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 16) & 0xFF)));
            const has_imm = ((ins.extra >> 24) & 1) != 0;
            const rhs_val = if (has_imm) TypedVal.fromI32(@as(i16, @bitCast(ins.b))) else frame.toTypedVal(ins.b);
            const new_val = evalArithVal(ak, old_val, rhs_val);
            if (ins.dst != 0xFFFF) frame.fromTypedVal(ins.dst, new_val);
            const fs_sub: usize = if (has_imm) 3 else 2;
            const fs_cost: u64 = if (has_imm) 4 else 3;
            if (obj.isCompact8()) {
                const ok = dispatch_objects.writeCompact8Field(&self.rt.gc, active_mod, self.mod, obj, fidx, new_val.tag, new_val.payload) catch {
                    self.abortAt(tctx, fs_sub, fs_cost, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
                if (!ok) {
                    self.trapAt(tctx, fs_sub, fs_cost, "r01-t-bounds", "r01-references");
                    return .{ .ret = TypedVal.undef() };
                }
                return .next;
            }
            if (obj.isCompact() or 1 + 2 * fidx + 1 >= obj.scalars.len) {
                self.trapAt(tctx, fs_sub, fs_cost, "r01-t-bounds", "r01-references");
                return .{ .ret = TypedVal.undef() };
            }
            obj.scalars[1 + 2 * fidx] = @intFromEnum(new_val.tag);
            obj.scalars[1 + 2 * fidx + 1] = new_val.payload;
            if (fidx < obj.edges.len and obj.edges[fidx] != null) {
                self.rt.gc.writeEdge(obj, fidx, null) catch {
                    self.abortAt(tctx, fs_sub, fs_cost, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
            }
            return .next;
        },
        .super_ecs_col_get_arith => {
            const chunk_idx_i = frame.readI32(ins.a);
            const row_i = frame.readI32(ins.b);
            if (chunk_idx_i < 0 or @as(usize, @intCast(chunk_idx_i)) >= self.ecs_chunks.items.len) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r10-ecs");
                return .{ .ret = TypedVal.undef() };
            }
            const chunk = self.ecs_chunks.items[@intCast(chunk_idx_i)];
            const packed_u: u32 = @bitCast(ins.imm32);
            const col_idx: usize = (packed_u >> 16) & 0xFFFF;
            const field_idx: usize = packed_u & 0xFFFF;
            if (col_idx >= chunk.cols.len) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
                return .{ .ret = TypedVal.undef() };
            }
            const col = chunk.cols[col_idx];
            if (row_i < 0 or @as(usize, @intCast(row_i)) >= col.row_count) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
                return .{ .ret = TypedVal.undef() };
            }
            const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * 4;
            if (col.field_kinds.len > 0 and field_idx >= col.field_kinds.len) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
                return .{ .ret = TypedVal.undef() };
            }
            const kind: EcsColKind = if (field_idx < col.field_kinds.len) col.field_kinds[field_idx] else .f32;
            const elem_size: usize = switch (kind) {
                .bool, .i8, .u8 => 1,
                .i16, .u16 => 2,
                .f32, .i32, .u32 => 4,
                .f64, .i64, .u64 => 8,
            };
            const row_u: usize = @intCast(row_i);
            const src_ptr: [*]const u8 = if (field_idx < col.soa_field_buffers.len) blk: {
                const fb = col.soa_field_buffers[field_idx];
                const off = row_u * elem_size;
                if (off + elem_size > fb.len) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
                    return .{ .ret = TypedVal.undef() };
                }
                break :blk fb.ptr + off;
            } else blk: {
                if (field_off + elem_size > col.stride) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
                    return .{ .ret = TypedVal.undef() };
                }
                break :blk col.ptr + row_u * col.stride + field_off;
            };
            const col_val: TypedVal = switch (kind) {
                .bool => TypedVal.fromBool(src_ptr[0] != 0),
                .i8 => TypedVal.fromI32(@as(i32, @as(i8, @bitCast(src_ptr[0])))),
                .u8 => TypedVal.fromU32(src_ptr[0]),
                .i16 => TypedVal.fromI32(@as(i32, std.mem.readInt(i16, src_ptr[0..2], .little))),
                .u16 => TypedVal.fromU32(std.mem.readInt(u16, src_ptr[0..2], .little)),
                .f32 => TypedVal.fromF32Bits(std.mem.readInt(u32, src_ptr[0..4], .little)),
                .i32 => TypedVal.fromI32(std.mem.readInt(i32, src_ptr[0..4], .little)),
                .u32 => TypedVal.fromU32(std.mem.readInt(u32, src_ptr[0..4], .little)),
                .f64 => TypedVal.fromF64Bits(std.mem.readInt(u64, src_ptr[0..8], .little)),
                .i64 => TypedVal.fromI64(std.mem.readInt(i64, src_ptr[0..8], .little)),
                .u64 => TypedVal.fromU64(std.mem.readInt(u64, src_ptr[0..8], .little)),
            };
            const other_reg: u16 = @truncate(ins.extra & 0xFFFF);
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 16) & 0xFF)));
            const lhs_is_col = ((ins.extra >> 24) & 1) != 0;
            const other = frame.toTypedVal(other_reg);
            const res = if (lhs_is_col) evalArithVal(ak, col_val, other) else evalArithVal(ak, other, col_val);
            frame.fromTypedVal(ins.dst, res);
            return .next;
        },
        else => unreachable,
    }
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

test {
    std.testing.refAllDecls(@import("reg-file.zig"));
    std.testing.refAllDecls(@import("predecode-regtypes.zig"));
    std.testing.refAllDecls(@import("call-frames.zig"));
    std.testing.refAllDecls(@import("tests-unboxing.zig"));
    std.testing.refAllDecls(@import("profiler-pgo.zig"));
    std.testing.refAllDecls(@import("dispatch-macro.zig"));
    std.testing.refAllDecls(@import("tests-pgo.zig"));
    std.testing.refAllDecls(@import("dispatch-simd.zig"));
    std.testing.refAllDecls(@import("tests-simd.zig"));
}

