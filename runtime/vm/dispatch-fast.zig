// SPDX-License-Identifier: MIT
//! High-Throughput 3-Plane SoA VM Execution Loops with Basic-Block Budget Hoisting & Lazy PC.
//!
//! Provides three cleanly separated execution loops sharing exact R01/R05 semantics:
//!   1. `execFusedPureScalar`: Hot loop for pure-scalar frames (`is_pure_scalar == true`) —
//!      operates directly on `scalars: [*]align(16) u64` and `tags: [*]ValTag`, never touches
//!      `refs` or `ColdSideTable`, hoists `physical_instructions` checks to block headers,
//!      and transitions seamlessly to `execFusedGeneralFrom` if a call returns a managed ref.
//!   2. `execFusedGeneralFrom`: Block-hoisted fused loop for mixed/ref frames using 3-plane
//!      `RegFrame` with UAF-safe ref nulling and zero `ColdSideTable` traffic on fast paths.
//!   3. `execUnfusedFrom`: Exact 1:1 unfused fallback loop entered on `--unfused` or whenever
//!      `remaining_physical_instructions < block_phys_cost`, preserving bit-exact
//!      `instructions_executed`, `r01-t-fuel`, and `r05-execution-abort-budget` ordering.

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const numeric_ops = @import("../core/numeric-ops.zig");
const predecode = @import("predecode.zig");
const super_mod = @import("superinstructions.zig");
const reg_file_mod = @import("reg-file.zig");
const dispatch_simd = @import("dispatch-simd.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const Op = types.Op;
const ValTag = types.ValTag;
const TypedVal = types.TypedVal;
const RegFrame = reg_file_mod.RegFrame;
const RefBitSet = reg_file_mod.RefBitSet;
const ArithKind = super_mod.ArithKind;
const CmpKind = super_mod.CmpKind;

/// Cold diagnostic & accounting context passed to trap/abort handlers; zero hot-path writes.
pub const TrapCtx = struct {
    func: *const bc.VerifiedFunction,
    use_fused: bool,
    blk_start: usize,
    blk_base_phys: u64,
    cur_pc: usize,

    pub inline fn span(self: TrapCtx, sub_offset: usize) bc.SourceSpan {
        return self.func.predecoded.spanAt(self.use_fused, self.cur_pc, sub_offset);
    }
};

/// Mutable per-frame execution state enabling dynamic ref-slot promotion on polymorphic call returns.
pub const FrameExecCtx = struct {
    frame: RegFrame,
    frame_idx: usize,
    eff_mask: *RefBitSet,
};

/// Unified step result shared across pure-scalar, general fused, unfused, and debug loops.
pub const StepOutcome = union(enum) {
    next,
    jump: usize,
    deopt_unfused: usize,
    call_continue: usize,
    ret: TypedVal,
};

inline fn readI32Scalar(scalars: [*]align(16) u64, r: u16) i32 {
    return @bitCast(@as(u32, @truncate(scalars[r])));
}

inline fn readU32Scalar(scalars: [*]align(16) u64, r: u16) u32 {
    return @truncate(scalars[r]);
}

inline fn readF32Scalar(scalars: [*]align(16) u64, r: u16) f32 {
    return @bitCast(@as(u32, @truncate(scalars[r])));
}

inline fn readF64Scalar(scalars: [*]align(16) u64, tags: [*]ValTag, r: u16) f64 {
    const raw = scalars[r];
    if (tags[r] == .f64) return @bitCast(raw);
    return switch (tags[r]) {
        .f32 => @floatCast(@as(f32, @bitCast(@as(u32, @truncate(raw))))),
        .i64 => @floatFromInt(@as(i64, @bitCast(raw))),
        .u64 => @floatFromInt(raw),
        .u32 => @floatFromInt(@as(u32, @truncate(raw))),
        else => @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(raw))))),
    };
}

inline fn evalCmpScalar(kind: CmpKind, scalars: [*]align(16) u64, a: u16, b: u16) bool {
    return switch (kind) {
        .lt_i32 => readI32Scalar(scalars, a) < readI32Scalar(scalars, b),
        .le_i32 => readI32Scalar(scalars, a) <= readI32Scalar(scalars, b),
        .gt_i32 => readI32Scalar(scalars, a) > readI32Scalar(scalars, b),
        .ge_i32 => readI32Scalar(scalars, a) >= readI32Scalar(scalars, b),
        .lt_u32 => readU32Scalar(scalars, a) < readU32Scalar(scalars, b),
        .le_u32 => readU32Scalar(scalars, a) <= readU32Scalar(scalars, b),
        .gt_u32 => readU32Scalar(scalars, a) > readU32Scalar(scalars, b),
        .ge_u32 => readU32Scalar(scalars, a) >= readU32Scalar(scalars, b),
    };
}

/// Ultra-fast block-hoisted loop for pure-scalar frames (`fctx.frame.is_pure_scalar == true`).
/// Never touches `refs` or `ColdSideTable` on non-trapping paths.
pub fn execFusedPureScalar(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    func: *const bc.VerifiedFunction,
    fctx: *FrameExecCtx,
) TypedVal {
    const ops = func.predecoded.fused_stream;
    const blocks = func.predecoded.fused_blocks;
    const active_handlers = func.predecoded.fused_handlers;
    const scalars = fctx.frame.scalars;
    const tags = fctx.frame.tags;
    const phys_limit: u64 = self.limits.physical_instructions;

    var phys_ops: u64 = self.phys_ops;
    var pc: usize = 0;

    block_loop: while (pc < ops.len) {
        if (self.failed) return TypedVal.undef();
        const blk = blocks[pc];
        if (phys_ops + blk.phys_cost > phys_limit) {
            self.phys_ops = phys_ops;
            return execUnfusedFrom(self, active_mod, func, fctx, func.predecoded.cold.origPcAt(pc));
        }
        const blk_start = pc;
        const blk_end: usize = blk.end_pc;
        const blk_cost: u64 = blk.phys_cost;

        while (pc < blk_end) {
            const ins = ops[pc];
            const op_e: Op = @enumFromInt(ins.op);
            switch (op_e) {
                .nop => pc += 1,
                .const_i32 => {
                    scalars[ins.dst] = @as(u32, @bitCast(ins.imm32));
                    tags[ins.dst] = .i32;
                    pc += 1;
                },
                .const_u32 => {
                    scalars[ins.dst] = @as(u32, @bitCast(ins.imm32));
                    tags[ins.dst] = .u32;
                    pc += 1;
                },
                .const_bool => {
                    scalars[ins.dst] = if (ins.imm32 != 0) 1 else 0;
                    tags[ins.dst] = .bool;
                    pc += 1;
                },
                .const_f32 => {
                    scalars[ins.dst] = @as(u32, @bitCast(ins.imm32));
                    tags[ins.dst] = .f32;
                    pc += 1;
                },
                .const_f64 => {
                    scalars[ins.dst] = active_mod.const_pool_f64[@intCast(ins.imm32)];
                    tags[ins.dst] = .f64;
                    pc += 1;
                },
                .mov => {
                    scalars[ins.dst] = scalars[ins.a];
                    tags[ins.dst] = tags[ins.a];
                    pc += 1;
                },
                .add_i32 => {
                    scalars[ins.dst] = @as(u32, @bitCast(readI32Scalar(scalars, ins.a) +% readI32Scalar(scalars, ins.b)));
                    tags[ins.dst] = .i32;
                    pc += 1;
                },
                .sub_i32 => {
                    scalars[ins.dst] = @as(u32, @bitCast(readI32Scalar(scalars, ins.a) -% readI32Scalar(scalars, ins.b)));
                    tags[ins.dst] = .i32;
                    pc += 1;
                },
                .mul_i32 => {
                    scalars[ins.dst] = @as(u32, @bitCast(readI32Scalar(scalars, ins.a) *% readI32Scalar(scalars, ins.b)));
                    tags[ins.dst] = .i32;
                    pc += 1;
                },
                .lt_i32 => {
                    scalars[ins.dst] = if (readI32Scalar(scalars, ins.a) < readI32Scalar(scalars, ins.b)) 1 else 0;
                    tags[ins.dst] = .bool;
                    pc += 1;
                },
                .le_i32 => {
                    scalars[ins.dst] = if (readI32Scalar(scalars, ins.a) <= readI32Scalar(scalars, ins.b)) 1 else 0;
                    tags[ins.dst] = .bool;
                    pc += 1;
                },
                .gt_i32 => {
                    scalars[ins.dst] = if (readI32Scalar(scalars, ins.a) > readI32Scalar(scalars, ins.b)) 1 else 0;
                    tags[ins.dst] = .bool;
                    pc += 1;
                },
                .ge_i32 => {
                    scalars[ins.dst] = if (readI32Scalar(scalars, ins.a) >= readI32Scalar(scalars, ins.b)) 1 else 0;
                    tags[ins.dst] = .bool;
                    pc += 1;
                },
                .add_f32 => {
                    scalars[ins.dst] = numeric_ops.strictAddF32(readF32Scalar(scalars, ins.a), readF32Scalar(scalars, ins.b));
                    tags[ins.dst] = .f32;
                    pc += 1;
                },
                .sub_f32 => {
                    scalars[ins.dst] = numeric_ops.strictSubF32(readF32Scalar(scalars, ins.a), readF32Scalar(scalars, ins.b));
                    tags[ins.dst] = .f32;
                    pc += 1;
                },
                .mul_f32 => {
                    scalars[ins.dst] = numeric_ops.strictMulF32(readF32Scalar(scalars, ins.a), readF32Scalar(scalars, ins.b));
                    tags[ins.dst] = .f32;
                    pc += 1;
                },
                .add_f64 => {
                    scalars[ins.dst] = numeric_ops.strictAddF64(readF64Scalar(scalars, tags, ins.a), readF64Scalar(scalars, tags, ins.b));
                    tags[ins.dst] = .f64;
                    pc += 1;
                },
                .sub_f64 => {
                    scalars[ins.dst] = numeric_ops.strictSubF64(readF64Scalar(scalars, tags, ins.a), readF64Scalar(scalars, tags, ins.b));
                    tags[ins.dst] = .f64;
                    pc += 1;
                },
                .mul_f64 => {
                    scalars[ins.dst] = numeric_ops.strictMulF64(readF64Scalar(scalars, tags, ins.a), readF64Scalar(scalars, tags, ins.b));
                    tags[ins.dst] = .f64;
                    pc += 1;
                },
                .bool_not => {
                    scalars[ins.dst] = if (scalars[ins.a] == 0) 1 else 0;
                    tags[ins.dst] = .bool;
                    pc += 1;
                },
                .fuel => {
                    if (self.fuel == 0) {
                        const tctx = TrapCtx{ .func = func, .use_fused = true, .blk_start = blk_start, .blk_base_phys = phys_ops, .cur_pc = pc };
                        self.trapAt(tctx, 0, 1, "r01-t-fuel", "r01-fuel");
                        return TypedVal.undef();
                    }
                    self.fuel -= 1;
                    self.fuel_consumed += 1;
                    self.rt.total_fuel_consumed +|= 1;
                    pc += 1;
                },
                .br => {
                    phys_ops += blk_cost;
                    pc = @intCast(ins.imm32);
                    continue :block_loop;
                },
                .cond_br => {
                    phys_ops += blk_cost;
                    pc = if (scalars[ins.a] != 0) @intCast(ins.imm32) else pc + 1;
                    continue :block_loop;
                },
                .ret => {
                    self.phys_ops = phys_ops + blk_cost;
                    if (ins.a == 0xFFFF) return TypedVal.undef();
                    return .{ .tag = tags[ins.a], .payload = scalars[ins.a], .obj_ptr = null };
                },
                .super_add_i32_imm, .super_inc_local_i32 => {
                    scalars[ins.dst] = @as(u32, @bitCast(readI32Scalar(scalars, ins.a) +% ins.imm32));
                    tags[ins.dst] = .i32;
                    pc += 1;
                },
                .super_sub_mul_i32_imm => {
                    const av = readI32Scalar(scalars, ins.a);
                    const res: i32 = switch (ins.extra) {
                        0 => av -% ins.imm32,
                        1 => ins.imm32 -% av,
                        else => av *% ins.imm32,
                    };
                    scalars[ins.dst] = @as(u32, @bitCast(res));
                    tags[ins.dst] = .i32;
                    pc += 1;
                },
                .super_local_arith_mov => {
                    const ak: ArithKind = @enumFromInt(@as(u8, @truncate(ins.extra)));
                    switch (ak) {
                        .add_i32 => {
                            scalars[ins.dst] = @as(u32, @bitCast(readI32Scalar(scalars, ins.a) +% readI32Scalar(scalars, ins.b)));
                            tags[ins.dst] = .i32;
                        },
                        .sub_i32 => {
                            scalars[ins.dst] = @as(u32, @bitCast(readI32Scalar(scalars, ins.a) -% readI32Scalar(scalars, ins.b)));
                            tags[ins.dst] = .i32;
                        },
                        .mul_i32 => {
                            scalars[ins.dst] = @as(u32, @bitCast(readI32Scalar(scalars, ins.a) *% readI32Scalar(scalars, ins.b)));
                            tags[ins.dst] = .i32;
                        },
                        .add_f32 => {
                            scalars[ins.dst] = numeric_ops.strictAddF32(readF32Scalar(scalars, ins.a), readF32Scalar(scalars, ins.b));
                            tags[ins.dst] = .f32;
                        },
                        .sub_f32 => {
                            scalars[ins.dst] = numeric_ops.strictSubF32(readF32Scalar(scalars, ins.a), readF32Scalar(scalars, ins.b));
                            tags[ins.dst] = .f32;
                        },
                        .mul_f32 => {
                            scalars[ins.dst] = numeric_ops.strictMulF32(readF32Scalar(scalars, ins.a), readF32Scalar(scalars, ins.b));
                            tags[ins.dst] = .f32;
                        },
                        .add_f64 => {
                            scalars[ins.dst] = numeric_ops.strictAddF64(readF64Scalar(scalars, tags, ins.a), readF64Scalar(scalars, tags, ins.b));
                            tags[ins.dst] = .f64;
                        },
                        .sub_f64 => {
                            scalars[ins.dst] = numeric_ops.strictSubF64(readF64Scalar(scalars, tags, ins.a), readF64Scalar(scalars, tags, ins.b));
                            tags[ins.dst] = .f64;
                        },
                        .mul_f64 => {
                            scalars[ins.dst] = numeric_ops.strictMulF64(readF64Scalar(scalars, tags, ins.a), readF64Scalar(scalars, tags, ins.b));
                            tags[ins.dst] = .f64;
                        },
                    }
                    pc += 1;
                },
                .super_br_if_lt_i32 => {
                    const cond = readI32Scalar(scalars, ins.a) < readI32Scalar(scalars, ins.b);
                    if (ins.dst != 0xFFFF) {
                        scalars[ins.dst] = if (cond) 1 else 0;
                        tags[ins.dst] = .bool;
                    }
                    phys_ops += blk_cost;
                    pc = if (cond) @intCast(ins.imm32) else pc + 1;
                    continue :block_loop;
                },
                .super_br_if_cmp_i32 => {
                    const ck: CmpKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xFF)));
                    const cond = evalCmpScalar(ck, scalars, ins.a, ins.b);
                    if (ins.dst != 0xFFFF) {
                        scalars[ins.dst] = if (cond) 1 else 0;
                        tags[ins.dst] = .bool;
                    }
                    const invert = ((ins.extra >> 8) & 1) != 0;
                    const take = if (invert) !cond else cond;
                    phys_ops += blk_cost;
                    pc = if (take) @intCast(ins.imm32) else pc + 1;
                    continue :block_loop;
                },
                .super_fuel_br_if_cmp => {
                    if (self.fuel == 0) {
                        const tctx = TrapCtx{ .func = func, .use_fused = true, .blk_start = blk_start, .blk_base_phys = phys_ops, .cur_pc = pc };
                        self.trapAt(tctx, 0, 1, "r01-t-fuel", "r01-fuel");
                        return TypedVal.undef();
                    }
                    self.fuel -= 1;
                    self.fuel_consumed += 1;
                    self.rt.total_fuel_consumed +|= 1;
                    const ck: CmpKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xFF)));
                    const cond = evalCmpScalar(ck, scalars, ins.a, ins.b);
                    if (ins.dst != 0xFFFF) {
                        scalars[ins.dst] = if (cond) 1 else 0;
                        tags[ins.dst] = .bool;
                    }
                    const invert = ((ins.extra >> 8) & 1) != 0;
                    const take = if (invert) !cond else cond;
                    phys_ops += blk_cost;
                    pc = if (take) @intCast(ins.imm32) else pc + 1;
                    continue :block_loop;
                },
                .super_for_inc_lt_backedge => {
                    const step_i32: i32 = @as(i16, @bitCast(ins.b));
                    const is_u32 = ((ins.extra >> 30) & 1) != 0;
                    const has_fuel = ((ins.extra >> 15) & 1) != 0;
                    const is_le = ((ins.extra >> 14) & 1) != 0;
                    const exit_pc: usize = (ins.extra >> 16) & 0x3FFF;

                    if (!is_u32) {
                        const next = readI32Scalar(scalars, ins.dst) +% step_i32;
                        scalars[ins.dst] = @as(u32, @bitCast(next));
                        tags[ins.dst] = .i32;
                    } else {
                        const tctx = TrapCtx{ .func = func, .use_fused = true, .blk_start = blk_start, .blk_base_phys = phys_ops, .cur_pc = pc };
                        switch (super_mod.execSuperOp(self, active_mod, func, fctx.frame, ins, op_e, tctx)) {
                            .next => pc += 1,
                            .jump => |tgt| {
                                phys_ops += blk_cost;
                                pc = tgt;
                                continue :block_loop;
                            },
                            .deopt_unfused => |fallback_orig_pc| {
                                self.phys_ops = phys_ops + predecode.prefixPhysCost(ops, blk_start, pc, ins.phys_cost);
                                _ = self.pgo_deopt.recordDeopt(active_mod, self.mod, self.cur_fn_idx, self.limits.pgo_deopt_threshold);
                                return execUnfusedFrom(self, active_mod, func, fctx, fallback_orig_pc);
                            },
                            .call_continue => |next_pc| {
                                phys_ops = self.phys_ops;
                                pc = next_pc;
                                continue :block_loop;
                            },
                            .ret => |rv| return rv,
                        }
                        continue;
                    }

                    if (has_fuel) {
                        if (self.fuel == 0) {
                            const hdr_orig_pc: usize = ins.extra & 0x3FFF;
                            const trap_cost = func.predecoded.cold.trapPhysCostAt(pc, ins.phys_cost);
                            const tctx = TrapCtx{ .func = func, .use_fused = true, .blk_start = blk_start, .blk_base_phys = phys_ops, .cur_pc = pc };
                            self.trapAtOrigPc(tctx, hdr_orig_pc, trap_cost, "r01-t-fuel", "r01-fuel");
                            return TypedVal.undef();
                        }
                        self.fuel -= 1;
                        self.fuel_consumed += 1;
                        self.rt.total_fuel_consumed +|= 1;
                    }

                    const cur_v = readI32Scalar(scalars, ins.dst);
                    const lim_v = readI32Scalar(scalars, ins.a);
                    const cont = if (is_le) cur_v <= lim_v else cur_v < lim_v;
                    phys_ops += blk_cost;
                    pc = if (cont) @intCast(ins.imm32) else exit_pc;
                    continue :block_loop;
                },
                .guard_fn_id => {
                    if (ins.b == @intFromEnum(bc.GuardFnMode.val_tag)) {
                        const exp_tag: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
                        if (@intFromEnum(tags[ins.a]) == exp_tag) {
                            pc += 1;
                            continue;
                        }
                    } else if (ins.b == @intFromEnum(bc.GuardFnMode.direct_fn_unpatched)) {
                        const expected_fn: u32 = @bitCast(ins.imm32);
                        if (self.hot_dispatch_hook == null) {
                            if (self.code_version_epoch == 1) {
                                pc += 1;
                                continue;
                            }
                            if (self.resolveLiveCellId(active_mod, expected_fn)) |base_idx| {
                                if (base_idx >= self.hot_slots.len or self.hot_slots[base_idx].current.code_version <= 1) {
                                    pc += 1;
                                    continue;
                                }
                            } else {
                                pc += 1;
                                continue;
                            }
                        }
                    }
                    self.phys_ops = phys_ops + predecode.prefixPhysCost(ops, blk_start, pc, ins.phys_cost);
                    _ = self.pgo_deopt.recordDeopt(active_mod, self.mod, self.cur_fn_idx, self.limits.pgo_deopt_threshold);
                    return execUnfusedFrom(self, active_mod, func, fctx, ins.extra);
                },
                .macro_arith_i32 => {
                    const sub: bc.MacroArithI32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                    const av = readI32Scalar(scalars, ins.a);
                    const bv = readI32Scalar(scalars, ins.b);
                    const res: i32 = switch (sub) {
                        .madd_i32 => (av *% bv) +% readI32Scalar(scalars, bc.unpackMacroRegC(ins.imm32)),
                        .msub_i32 => (av *% bv) -% readI32Scalar(scalars, bc.unpackMacroRegC(ins.imm32)),
                        .add_mul_imm_i32 => (av +% bv) *% bc.unpackMacroImm29(ins.imm32),
                        .mul_add_imm_i32 => (av *% bv) +% bc.unpackMacroImm29(ins.imm32),
                        .scale_add_i32 => (av *% bc.unpackMacroImm29(ins.imm32)) +% bv,
                        .scale_sub_i32 => (av *% bc.unpackMacroImm29(ins.imm32)) -% bv,
                        .shl_add_i32 => blk: {
                            if (bv < 0 or bv >= 32) {
                                const tctx = TrapCtx{ .func = func, .use_fused = true, .blk_start = blk_start, .blk_base_phys = phys_ops, .cur_pc = pc };
                                self.trapAt(tctx, 0, 1, "r01-t-shift-count", "r01-shifts");
                                return TypedVal.undef();
                            }
                            break :blk (av << @as(u5, @intCast(bv))) +% readI32Scalar(scalars, bc.unpackMacroRegC(ins.imm32));
                        },
                        .clamp_i32 => blk: {
                            const hi = readI32Scalar(scalars, bc.unpackMacroRegC(ins.imm32));
                            const lo_c = if (av < bv) bv else av;
                            break :blk if (lo_c > hi) hi else lo_c;
                        },
                    };
                    scalars[ins.dst] = @as(u32, @bitCast(res));
                    tags[ins.dst] = .i32;
                    pc += 1;
                },
                .macro_branch_loop => {
                    const sub: bc.MacroBranchLoop = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                    const take = switch (sub) {
                        .br_if_lt_i32 => readI32Scalar(scalars, ins.a) < readI32Scalar(scalars, ins.b),
                        .br_if_le_i32 => readI32Scalar(scalars, ins.a) <= readI32Scalar(scalars, ins.b),
                        .br_if_ge_i32 => readI32Scalar(scalars, ins.a) >= readI32Scalar(scalars, ins.b),
                        .br_if_gt_i32 => readI32Scalar(scalars, ins.a) > readI32Scalar(scalars, ins.b),
                        .br_if_eq_i32 => readI32Scalar(scalars, ins.a) == readI32Scalar(scalars, ins.b),
                        .br_if_ne_i32 => readI32Scalar(scalars, ins.a) != readI32Scalar(scalars, ins.b),
                        .br_if_lt_imm_i32 => readI32Scalar(scalars, ins.a) < bc.unpackMacroImm29(ins.imm32),
                        .fuel_inc_lt_br_i32 => blk: {
                            if (self.fuel == 0) {
                                const tctx = TrapCtx{ .func = func, .use_fused = true, .blk_start = blk_start, .blk_base_phys = phys_ops, .cur_pc = pc };
                                self.trapAt(tctx, 0, 1, "r01-t-fuel", "r01-fuel");
                                return TypedVal.undef();
                            }
                            self.fuel -= 1;
                            self.fuel_consumed += 1;
                            self.rt.total_fuel_consumed +|= 1;
                            const next_v = readI32Scalar(scalars, ins.a) +% bc.unpackMacroImm29(ins.imm32);
                            scalars[ins.a] = @as(u32, @bitCast(next_v));
                            tags[ins.a] = .i32;
                            break :blk next_v < readI32Scalar(scalars, ins.b);
                        },
                    };
                    phys_ops += blk_cost;
                    pc = if (take) ins.dst else pc + 1;
                    continue :block_loop;
                },
                .ecs_chunk_len,
                .vcol_add_f32,
                .vcol_sub_f32,
                .vcol_mul_f32,
                .vcol_div_f32,
                .vcol_mul_add_f32,
                .vcol_scale_add_f32,
                .vcol_add_i32,
                .vcol_sub_i32,
                .vcol_mul_i32,
                .vcol_div_i32,
                .vcol_add_f64,
                => {
                    const tctx = TrapCtx{ .func = func, .use_fused = true, .blk_start = blk_start, .blk_base_phys = phys_ops, .cur_pc = pc };
                    switch (dispatch_simd.execSimdOp(self, fctx.frame, ins, op_e, tctx)) {
                        .next => pc += 1,
                        .ret => |rv| return rv,
                        else => unreachable,
                    }
                },
                else => {
                    const tctx = TrapCtx{ .func = func, .use_fused = true, .blk_start = blk_start, .blk_base_phys = phys_ops, .cur_pc = pc };
                    const step: StepOutcome = if (ins.op >= 200)
                        super_mod.execSuperOp(self, active_mod, func, fctx.frame, ins, op_e, tctx)
                    else
                        self.execBaseOp(active_mod, func, true, active_handlers, fctx, ins, op_e, tctx, blk_cost);
                    switch (step) {
                        .next => pc += 1,
                        .jump => |tgt| {
                            phys_ops += blk_cost;
                            pc = tgt;
                            continue :block_loop;
                        },
                        .deopt_unfused => |fallback_orig_pc| {
                            self.phys_ops = phys_ops + predecode.prefixPhysCost(ops, blk_start, pc, ins.phys_cost);
                            _ = self.pgo_deopt.recordDeopt(active_mod, self.mod, self.cur_fn_idx, self.limits.pgo_deopt_threshold);
                            return execUnfusedFrom(self, active_mod, func, fctx, fallback_orig_pc);
                        },
                        .call_continue => |next_pc| {
                            phys_ops = self.phys_ops;
                            pc = next_pc;
                            if (!fctx.frame.is_pure_scalar) {
                                return execFusedGeneralFrom(self, active_mod, func, fctx, pc);
                            }
                            continue :block_loop;
                        },
                        .ret => |rv| return rv,
                    }
                },
            }
        }
        phys_ops += blk_cost;
    }

    self.phys_ops = phys_ops;
    return TypedVal.undef();
}

/// Block-hoisted fused execution loop for mixed/reference frames (`is_pure_scalar == false`).
/// Zero `ColdSideTable` reads on fast paths; enforces zero-UAF ref clearing on every scalar write.
pub fn execFusedGeneralFrom(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    func: *const bc.VerifiedFunction,
    fctx: *FrameExecCtx,
    start_pc: usize,
) TypedVal {
    const ops = func.predecoded.fused_stream;
    const blocks = func.predecoded.fused_blocks;
    const active_handlers = func.predecoded.fused_handlers;
    const phys_limit: u64 = self.limits.physical_instructions;

    var phys_ops: u64 = self.phys_ops;
    var pc: usize = start_pc;

    block_loop: while (pc < ops.len) {
        if (self.failed) return TypedVal.undef();
        const blk = blocks[pc];
        if (phys_ops + blk.phys_cost > phys_limit) {
            self.phys_ops = phys_ops;
            return execUnfusedFrom(self, active_mod, func, fctx, func.predecoded.cold.origPcAt(pc));
        }
        const blk_start = pc;
        const blk_end: usize = blk.end_pc;
        const blk_cost: u64 = blk.phys_cost;

        while (pc < blk_end) {
            const ins = ops[pc];
            const op_e: Op = @enumFromInt(ins.op);
            const tctx = TrapCtx{ .func = func, .use_fused = true, .blk_start = blk_start, .blk_base_phys = phys_ops, .cur_pc = pc };
            const step: StepOutcome = if (ins.op >= 200)
                super_mod.execSuperOp(self, active_mod, func, fctx.frame, ins, op_e, tctx)
            else
                self.execBaseOp(active_mod, func, true, active_handlers, fctx, ins, op_e, tctx, blk_cost);
            switch (step) {
                .next => pc += 1,
                .jump => |tgt| {
                    phys_ops += blk_cost;
                    pc = tgt;
                    continue :block_loop;
                },
                .deopt_unfused => |fallback_orig_pc| {
                    self.phys_ops = phys_ops + predecode.prefixPhysCost(ops, blk_start, pc, ins.phys_cost);
                    _ = self.pgo_deopt.recordDeopt(active_mod, self.mod, self.cur_fn_idx, self.limits.pgo_deopt_threshold);
                    return execUnfusedFrom(self, active_mod, func, fctx, fallback_orig_pc);
                },
                .call_continue => |next_pc| {
                    phys_ops = self.phys_ops;
                    pc = next_pc;
                    continue :block_loop;
                },
                .ret => |rv| return rv,
            }
        }
        phys_ops += blk_cost;
    }

    self.phys_ops = phys_ops;
    return TypedVal.undef();
}

/// Exact 1:1 unfused execution loop (used when `use_superinstructions == false` or on mid-block
/// physical budget / guard-miss deoptimization from `execFusedPureScalar` / `execFusedGeneralFrom`).
pub fn execUnfusedFrom(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    func: *const bc.VerifiedFunction,
    fctx: *FrameExecCtx,
    start_orig_pc: usize,
) TypedVal {
    const ops = func.predecoded.unfused_stream;
    const active_handlers = func.handlers;
    const phys_limit: u64 = self.limits.physical_instructions;
    var pc: usize = start_orig_pc;

    while (pc < ops.len) {
        if (self.failed) return TypedVal.undef();
        if (self.phys_ops + 1 > phys_limit) {
            self.cur_pc = @intCast(pc);
            self.setAbort("r05-execution-abort-budget", func.predecoded.spanAt(false, pc, 0));
            return TypedVal.undef();
        }
        const ins = ops[pc];
        const op_e: Op = @enumFromInt(ins.op);
        const tctx = TrapCtx{
            .func = func,
            .use_fused = false,
            .blk_start = pc,
            .blk_base_phys = self.phys_ops,
            .cur_pc = pc,
        };
        switch (self.execBaseOp(active_mod, func, false, active_handlers, fctx, ins, op_e, tctx, 1)) {
            .next => {
                self.phys_ops += 1;
                pc += 1;
            },
            .jump => |tgt| {
                self.phys_ops += 1;
                pc = tgt;
            },
            .deopt_unfused => |tgt| {
                self.phys_ops += 1;
                pc = tgt;
            },
            .call_continue => |next_pc| {
                pc = next_pc;
            },
            .ret => |rv| return rv,
        }
    }

    return TypedVal.undef();
}
