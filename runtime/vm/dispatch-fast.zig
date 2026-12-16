// SPDX-License-Identifier: MIT
//! High-Throughput Threaded 3-Plane SoA VM Dispatch Engine (Phase 2 `P4` + `P5`).
//!
//! Uses Zig 0.16 labeled `switch` (`dispatch: switch (ip[0].op)`) over `u8` (`0..255`) with
//! bounds-free pointer stepping (`ip: [*]align(16) const PredecodedInst`), unified pure-scalar
//! and mixed-frame inline fast paths, zero-tag-write static-scalar specialized opcodes (`213..251`),
//! registerized `fuel_rem`, block-header physical instruction budget hoisting, inlined field/array/
//! super-field/super-span/assert_non_null fast paths, and non-recursive `VmCallFrame` stack.

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const numeric_ops = @import("../core/numeric-ops.zig");
const predecode = @import("predecode.zig");
const regtypes = @import("predecode-regtypes.zig");
const super_mod = @import("superinstructions.zig");
const reg_file_mod = @import("reg-file.zig");
const call_frames_mod = @import("call-frames.zig");
const helpers = @import("dispatch-fast-helpers.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const Op = types.Op;
const ValTag = types.ValTag;
const TypedVal = types.TypedVal;
const RegFrame = reg_file_mod.RegFrame;
const VmRegFile = reg_file_mod.VmRegFile;
const RefBitSet = reg_file_mod.RefBitSet;
const ArithKind = super_mod.ArithKind;
const PredecodedInst = predecode.PredecodedInst;
const BlockMeta = predecode.BlockMeta;
const OVERFLOW_SP = call_frames_mod.OVERFLOW_SP;

const rI32 = helpers.rI32;
const rU32 = helpers.rU32;
const rF32 = helpers.rF32;
const rF64 = helpers.rF64;
const evalCmp = helpers.evalCmp;
const syncFuel = helpers.syncFuel;
const pcFromIp = helpers.pcFromIp;
const writeDyn = helpers.writeDyn;
const toTypedInline = helpers.toTypedInline;

// Internal synthetic dispatch states (never emitted into `fused_stream`)
const STATE_SLOW_OP: u8 = 199;
const STATE_CALL_PUSH: u8 = 252;
const STATE_RETURN: u8 = 253;
const STATE_UNWIND: u8 = 254;
const STATE_DEOPT: u8 = 255;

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

pub const FrameExecCtx = struct {
    frame: RegFrame,
    frame_idx: usize,
    eff_mask: *RefBitSet,
    base_sp: usize = OVERFLOW_SP,
};

pub const StepOutcome = union(enum) {
    next,
    jump: usize,
    deopt_unfused: usize,
    call_continue: usize,
    ret: TypedVal,
};

/// Unified Zig 0.16 labeled-`switch` threaded interpreter for BOTH pure-scalar AND mixed frames.
pub fn execFusedThreaded(
    self: *VmInstance,
    entry_mod: *const bc.VerifiedModule,
    entry_func: *const bc.VerifiedFunction,
    entry_fn_idx: u32,
    entry_fctx: *FrameExecCtx,
    start_pc: usize,
) TypedVal {
    const entry_cf_sp: usize = self.call_frames.sp;
    const entry_cs_len: usize = self.call_stack_len;
    const phys_limit: u64 = self.limits.physical_instructions;
    const depth_limit: u32 = self.limits.call_depth;
    const fuel_enabled: bool = self.limits.enable_fuel_metering;

    var cur_mod: *const bc.VerifiedModule = entry_mod;
    var cur_func: *const bc.VerifiedFunction = entry_func;
    var cur_fn_idx: u32 = entry_fn_idx;
    var ops_base: [*]align(16) const PredecodedInst = cur_func.predecoded.fused_stream.ptr;
    var blocks: [*]const BlockMeta = cur_func.predecoded.fused_blocks.ptr;
    var const_f64: [*]const u64 = cur_mod.const_pool_f64.ptr;
    var cur_ic_base: ?u32 = self.call_frames.icBaseFor(cur_mod, self.mod, cur_fn_idx);

    var cur_base_sp: usize = entry_fctx.base_sp;
    var cur_frame_idx: usize = entry_fctx.frame_idx;
    var cur_reg_count: u16 = @intCast(entry_fctx.frame.len);
    var scalars: [*]align(16) u64 = entry_fctx.frame.scalars;
    var refs: [*]?*gc_mod.GcObject = entry_fctx.frame.refs;
    var tags: [*]ValTag = entry_fctx.frame.tags;
    var cur_mask: *const RefBitSet = entry_fctx.frame.may_hold_ref;
    var cur_pure: bool = entry_fctx.frame.is_pure_scalar;

    var phys_ops: u64 = self.phys_ops;
    var fuel_rem: u64 = self.fuel;
    var fuel_snap: u64 = self.fuel;

    if (self.failed or start_pc >= cur_func.predecoded.fused_stream.len) return TypedVal.undef();

    var blk_start: usize = start_pc;
    var blk_cost: u64 = blocks[start_pc].phys_cost;
    if (phys_ops + blk_cost > phys_limit) {
        self.phys_ops = phys_ops;
        return execUnfusedFrom(self, cur_mod, cur_func, entry_fctx, cur_func.predecoded.cold.origPcAt(start_pc));
    }

    var ip: [*]align(16) const PredecodedInst = ops_base + start_pc;
    var pending_callee_idx: u32 = 0;
    var pending_callee_mod: *const bc.VerifiedModule = entry_mod;
    var pending_hot_slot: u32 = 0xFFFF_FFFF;
    var pending_arg_base: u16 = 0;
    var pending_argc: u16 = 0;
    var pending_dst: u16 = 0;
    var pending_overlap: bool = false;
    var pending_prepend_env: bool = false;
    var pending_env_obj: ?*gc_mod.GcObject = null;
    var pending_ret_val: TypedVal = TypedVal.undef();
    var pending_deopt_orig_pc: usize = 0;

    dispatch: switch (ip[0].op) {
        // --- Static-Scalar Specialized Opcodes (Zero Tag Write / Zero Ref Clear / Zero Tag Check) ---
        regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS, regtypes.OP_CONST_F32_SS => { scalars[ip[0].dst] = @as(u32, @bitCast(ip[0].imm32)); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_CONST_BOOL_SS => { scalars[ip[0].dst] = if (ip[0].imm32 != 0) 1 else 0; ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_CONST_F64_SS => { scalars[ip[0].dst] = const_f64[@intCast(ip[0].imm32)]; ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_MOV_SS => { scalars[ip[0].dst] = scalars[ip[0].a]; ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_ADD_I32_SS => { const ins = ip[0]; scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) +% rI32(scalars, ins.b))); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_SUB_I32_SS => { const ins = ip[0]; scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) -% rI32(scalars, ins.b))); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_MUL_I32_SS => { const ins = ip[0]; scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) *% rI32(scalars, ins.b))); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_NEG_I32_SS => { const ins = ip[0]; scalars[ins.dst] = @as(u32, @bitCast(0 -% rI32(scalars, ins.a))); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_LT_I32_SS => { const ins = ip[0]; scalars[ins.dst] = if (rI32(scalars, ins.a) < rI32(scalars, ins.b)) 1 else 0; ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_LE_I32_SS => { const ins = ip[0]; scalars[ins.dst] = if (rI32(scalars, ins.a) <= rI32(scalars, ins.b)) 1 else 0; ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_GT_I32_SS => { const ins = ip[0]; scalars[ins.dst] = if (rI32(scalars, ins.a) > rI32(scalars, ins.b)) 1 else 0; ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_GE_I32_SS => { const ins = ip[0]; scalars[ins.dst] = if (rI32(scalars, ins.a) >= rI32(scalars, ins.b)) 1 else 0; ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_ADD_F32_SS => { const ins = ip[0]; scalars[ins.dst] = numeric_ops.strictAddF32(rF32(scalars, ins.a), rF32(scalars, ins.b)); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_SUB_F32_SS => { const ins = ip[0]; scalars[ins.dst] = numeric_ops.strictSubF32(rF32(scalars, ins.a), rF32(scalars, ins.b)); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_MUL_F32_SS => { const ins = ip[0]; scalars[ins.dst] = numeric_ops.strictMulF32(rF32(scalars, ins.a), rF32(scalars, ins.b)); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_DIV_F32_SS => { const ins = ip[0]; scalars[ins.dst] = numeric_ops.strictDivF32(rF32(scalars, ins.a), rF32(scalars, ins.b)); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_ADD_F64_SS => { const ins = ip[0]; scalars[ins.dst] = numeric_ops.strictAddF64(@bitCast(scalars[ins.a]), @bitCast(scalars[ins.b])); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_SUB_F64_SS => { const ins = ip[0]; scalars[ins.dst] = numeric_ops.strictSubF64(@bitCast(scalars[ins.a]), @bitCast(scalars[ins.b])); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_MUL_F64_SS => { const ins = ip[0]; scalars[ins.dst] = numeric_ops.strictMulF64(@bitCast(scalars[ins.a]), @bitCast(scalars[ins.b])); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_DIV_F64_SS => { const ins = ip[0]; scalars[ins.dst] = numeric_ops.strictDivF64(@bitCast(scalars[ins.a]), @bitCast(scalars[ins.b])); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_NEG_F64_SS => { const ins = ip[0]; scalars[ins.dst] = numeric_ops.strictNegF64(@bitCast(scalars[ins.a])); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_LT_F64_SS => { const ins = ip[0]; scalars[ins.dst] = if (@as(f64, @bitCast(scalars[ins.a])) < @as(f64, @bitCast(scalars[ins.b]))) 1 else 0; ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_LE_F64_SS => { const ins = ip[0]; scalars[ins.dst] = if (@as(f64, @bitCast(scalars[ins.a])) <= @as(f64, @bitCast(scalars[ins.b]))) 1 else 0; ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_GT_F64_SS => { const ins = ip[0]; scalars[ins.dst] = if (@as(f64, @bitCast(scalars[ins.a])) > @as(f64, @bitCast(scalars[ins.b]))) 1 else 0; ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_GE_F64_SS => { const ins = ip[0]; scalars[ins.dst] = if (@as(f64, @bitCast(scalars[ins.a])) >= @as(f64, @bitCast(scalars[ins.b]))) 1 else 0; ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_BOOL_NOT_SS => { const ins = ip[0]; scalars[ins.dst] = if (scalars[ins.a] == 0) 1 else 0; ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_BIT_AND_I32_SS => { const ins = ip[0]; scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) & rI32(scalars, ins.b))); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_BIT_OR_I32_SS => { const ins = ip[0]; scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) | rI32(scalars, ins.b))); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_BIT_XOR_I32_SS => { const ins = ip[0]; scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) ^ rI32(scalars, ins.b))); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_SHL_I32_SS => {
            const ins = ip[0];
            const cnt = rI32(scalars, ins.b);
            if (cnt < 0 or cnt >= (if (ins.imm32 > 0) ins.imm32 else 32)) return helpers.trapAndUnwind(self, &fuel_snap, fuel_rem, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, pcFromIp(ip, ops_base), blk_start, phys_ops, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure, null, 1, "r01-t-shift-count", "r01-shifts");
            scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) << @as(u5, @intCast(cnt))));
            ip += 1;
            continue :dispatch ip[0].op;
        },
        regtypes.OP_SHR_I32_SS => {
            const ins = ip[0];
            const cnt = rI32(scalars, ins.b);
            if (cnt < 0 or cnt >= (if (ins.imm32 > 0) ins.imm32 else 32)) return helpers.trapAndUnwind(self, &fuel_snap, fuel_rem, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, pcFromIp(ip, ops_base), blk_start, phys_ops, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure, null, 1, "r01-t-shift-count", "r01-shifts");
            scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) >> @as(u5, @intCast(cnt))));
            ip += 1;
            continue :dispatch ip[0].op;
        },
        regtypes.OP_USHR_I32_SS => {
            const ins = ip[0];
            const cnt = rI32(scalars, ins.b);
            if (cnt < 0 or cnt >= (if (ins.imm32 > 0) ins.imm32 else 32)) return helpers.trapAndUnwind(self, &fuel_snap, fuel_rem, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, pcFromIp(ip, ops_base), blk_start, phys_ops, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure, null, 1, "r01-t-shift-count", "r01-shifts");
            scalars[ins.dst] = @as(u32, @truncate(scalars[ins.a])) >> @as(u5, @intCast(cnt));
            ip += 1;
            continue :dispatch ip[0].op;
        },
        regtypes.OP_SUPER_ADD_I32_IMM_SS => { const ins = ip[0]; scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) +% ins.imm32)); ip += 1; continue :dispatch ip[0].op; },
        regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS => {
            const ins = ip[0];
            const av = rI32(scalars, ins.a);
            scalars[ins.dst] = @as(u32, @bitCast(switch (ins.extra) { 0 => av -% ins.imm32, 1 => ins.imm32 -% av, else => av *% ins.imm32 }));
            ip += 1;
            continue :dispatch ip[0].op;
        },
        regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS => {
            const ins = ip[0];
            scalars[ins.dst] = switch (@as(ArithKind, @enumFromInt(@as(u8, @truncate(ins.extra))))) {
                .add_i32 => @as(u32, @bitCast(rI32(scalars, ins.a) +% rI32(scalars, ins.b))),
                .sub_i32 => @as(u32, @bitCast(rI32(scalars, ins.a) -% rI32(scalars, ins.b))),
                .mul_i32 => @as(u32, @bitCast(rI32(scalars, ins.a) *% rI32(scalars, ins.b))),
                .add_f32 => numeric_ops.strictAddF32(rF32(scalars, ins.a), rF32(scalars, ins.b)),
                .sub_f32 => numeric_ops.strictSubF32(rF32(scalars, ins.a), rF32(scalars, ins.b)),
                .mul_f32 => numeric_ops.strictMulF32(rF32(scalars, ins.a), rF32(scalars, ins.b)),
                .add_f64 => numeric_ops.strictAddF64(@bitCast(scalars[ins.a]), @bitCast(scalars[ins.b])),
                .sub_f64 => numeric_ops.strictSubF64(@bitCast(scalars[ins.a]), @bitCast(scalars[ins.b])),
                .mul_f64 => numeric_ops.strictMulF64(@bitCast(scalars[ins.a]), @bitCast(scalars[ins.b])),
            };
            ip += 1;
            continue :dispatch ip[0].op;
        },
        regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS => {
            const ins = ip[0];
            const next_v = rI32(scalars, ins.dst) +% @as(i32, @as(i16, @bitCast(ins.b)));
            scalars[ins.dst] = @as(u32, @bitCast(next_v));
            if (fuel_enabled and ((ins.extra >> 15) & 1) != 0) {
                if (fuel_rem == 0) {
                    const cur_pc = pcFromIp(ip, ops_base);
                    return helpers.trapAndUnwind(self, &fuel_snap, fuel_rem, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, cur_pc, blk_start, phys_ops, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure, ins.extra & 0x3FFF, cur_func.predecoded.cold.trapPhysCostAt(cur_pc, ins.phys_cost), "r01-t-fuel", "r01-fuel");
                }
                fuel_rem -= 1;
            }
            const cont = if (((ins.extra >> 14) & 1) != 0) next_v <= rI32(scalars, ins.a) else next_v < rI32(scalars, ins.a);
            phys_ops += blk_cost;
            const tgt: usize = if (cont) @intCast(ins.imm32) else @intCast((ins.extra >> 16) & 0x3FFF);
            const next_blk = blocks[tgt];
            if (phys_ops + next_blk.phys_cost > phys_limit) { pending_deopt_orig_pc = cur_func.predecoded.cold.origPcAt(tgt); continue :dispatch STATE_DEOPT; }
            blk_start = tgt;
            blk_cost = next_blk.phys_cost;
            ip = ops_base + tgt;
            continue :dispatch ip[0].op;
        },
        regtypes.OP_MACRO_ARITH_I32_SS => {
            const ins = ip[0];
            const res = helpers.evalMacroArithI32Fast(scalars, ins) orelse return helpers.trapAndUnwind(self, &fuel_snap, fuel_rem, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, pcFromIp(ip, ops_base), blk_start, phys_ops, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure, null, 1, "r01-t-shift-count", "r01-shifts");
            scalars[ins.dst] = @as(u32, @bitCast(res));
            ip += 1;
            continue :dispatch ip[0].op;
        },

        // --- Standard Scalar, Bitwise & Control Flow Opcodes ---
        @intFromEnum(Op.nop) => { ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.fuel) => {
            if (fuel_enabled) {
                if (fuel_rem == 0) return helpers.trapAndUnwind(self, &fuel_snap, fuel_rem, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, pcFromIp(ip, ops_base), blk_start, phys_ops, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure, null, 1, "r01-t-fuel", "r01-fuel");
                fuel_rem -= 1;
            }
            ip += 1;
            continue :dispatch ip[0].op;
        },
        @intFromEnum(Op.const_i32) => { writeDyn(scalars, refs, tags, cur_pure, cur_mask, ip[0].dst, .i32, @as(u32, @bitCast(ip[0].imm32))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.const_u32) => { writeDyn(scalars, refs, tags, cur_pure, cur_mask, ip[0].dst, .u32, @as(u32, @bitCast(ip[0].imm32))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.const_bool) => { writeDyn(scalars, refs, tags, cur_pure, cur_mask, ip[0].dst, .bool, if (ip[0].imm32 != 0) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.const_undef) => { writeDyn(scalars, refs, tags, cur_pure, cur_mask, ip[0].dst, .@"undefined", 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.const_null) => { writeDyn(scalars, refs, tags, cur_pure, cur_mask, ip[0].dst, .@"null", 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.const_f32) => { writeDyn(scalars, refs, tags, cur_pure, cur_mask, ip[0].dst, .f32, @as(u32, @bitCast(ip[0].imm32))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.const_f64) => { writeDyn(scalars, refs, tags, cur_pure, cur_mask, ip[0].dst, .f64, const_f64[@intCast(ip[0].imm32)]); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.mov) => {
            const ins = ip[0];
            scalars[ins.dst] = scalars[ins.a];
            tags[ins.dst] = tags[ins.a];
            if (!cur_pure and cur_mask.isSet(ins.dst)) refs[ins.dst] = if (cur_mask.isSet(ins.a)) refs[ins.a] else null;
            ip += 1;
            continue :dispatch ip[0].op;
        },
        @intFromEnum(Op.assert_non_null) => {
            const ins = ip[0];
            const t = tags[ins.a];
            if (t == .@"undefined" or t == .@"null") return helpers.trapAndUnwind(self, &fuel_snap, fuel_rem, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, pcFromIp(ip, ops_base), blk_start, phys_ops, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure, null, 1, "r01-t-narrow", "r01-unions");
            scalars[ins.dst] = scalars[ins.a];
            tags[ins.dst] = t;
            if (!cur_pure and cur_mask.isSet(ins.dst)) refs[ins.dst] = if (cur_mask.isSet(ins.a)) refs[ins.a] else null;
            ip += 1;
            continue :dispatch ip[0].op;
        },
        @intFromEnum(Op.add_i32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) +% rI32(scalars, ins.b)))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.sub_i32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) -% rI32(scalars, ins.b)))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.mul_i32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) *% rI32(scalars, ins.b)))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.neg_i32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(0 -% rI32(scalars, ins.a)))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.lt_i32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rI32(scalars, ins.a) < rI32(scalars, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.le_i32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rI32(scalars, ins.a) <= rI32(scalars, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.gt_i32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rI32(scalars, ins.a) > rI32(scalars, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.ge_i32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rI32(scalars, ins.a) >= rI32(scalars, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.lt_u32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rU32(scalars, ins.a) < rU32(scalars, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.le_u32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rU32(scalars, ins.a) <= rU32(scalars, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.gt_u32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rU32(scalars, ins.a) > rU32(scalars, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.ge_u32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rU32(scalars, ins.a) >= rU32(scalars, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.bit_and) => { helpers.execBitOpFast(0, scalars, refs, tags, cur_pure, cur_mask, ip[0]); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.bit_or) => { helpers.execBitOpFast(1, scalars, refs, tags, cur_pure, cur_mask, ip[0]); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.bit_xor) => { helpers.execBitOpFast(2, scalars, refs, tags, cur_pure, cur_mask, ip[0]); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.bit_not) => { helpers.execBitNotFast(scalars, refs, tags, cur_pure, cur_mask, ip[0]); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.shl_i32) => {
            const ins = ip[0];
            const cnt = rI32(scalars, ins.b);
            if (cnt < 0 or cnt >= (if (ins.imm32 > 0) ins.imm32 else 32)) continue :dispatch STATE_SLOW_OP;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) << @as(u5, @intCast(cnt)))));
            ip += 1;
            continue :dispatch ip[0].op;
        },
        @intFromEnum(Op.shr_i32) => {
            const ins = ip[0];
            const cnt = rI32(scalars, ins.b);
            if (cnt < 0 or cnt >= (if (ins.imm32 > 0) ins.imm32 else 32)) continue :dispatch STATE_SLOW_OP;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) >> @as(u5, @intCast(cnt)))));
            ip += 1;
            continue :dispatch ip[0].op;
        },
        @intFromEnum(Op.ushr_i32) => {
            const ins = ip[0];
            const cnt = rI32(scalars, ins.b);
            if (cnt < 0 or cnt >= (if (ins.imm32 > 0) ins.imm32 else 32)) continue :dispatch STATE_SLOW_OP;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @truncate(scalars[ins.a])) >> @as(u5, @intCast(cnt)));
            ip += 1;
            continue :dispatch ip[0].op;
        },
        @intFromEnum(Op.int_wrap) => { helpers.execIntWrapFast(scalars, refs, tags, cur_pure, cur_mask, ip[0]); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.conv_scalar) => { if (helpers.execConvScalarFast(scalars, refs, tags, cur_pure, cur_mask, ip[0])) { ip += 1; continue :dispatch ip[0].op; } continue :dispatch STATE_SLOW_OP; },
        @intFromEnum(Op.f32_round) => {
            @setFloatMode(.strict);
            const ins = ip[0];
            const f: f32 = @floatCast(rF64(scalars, tags, ins.a));
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, if (std.math.isNan(f)) types.CANON_NAN_F32 else @as(u32, @bitCast(f)));
            ip += 1;
            continue :dispatch ip[0].op;
        },
        @intFromEnum(Op.math_binary) => {
            const ins = ip[0];
            if (ins.imm32 == @intFromEnum(bc.MathBinaryOp.imul)) {
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) *% rI32(scalars, ins.b))));
                ip += 1;
                continue :dispatch ip[0].op;
            }
            continue :dispatch STATE_SLOW_OP;
        },
        @intFromEnum(Op.add_dyn) => { if (helpers.execDynArithFast(0, scalars, refs, tags, cur_pure, cur_mask, ip[0])) { ip += 1; continue :dispatch ip[0].op; } continue :dispatch STATE_SLOW_OP; },
        @intFromEnum(Op.sub_dyn) => { if (helpers.execDynArithFast(1, scalars, refs, tags, cur_pure, cur_mask, ip[0])) { ip += 1; continue :dispatch ip[0].op; } continue :dispatch STATE_SLOW_OP; },
        @intFromEnum(Op.mul_dyn) => { if (helpers.execDynArithFast(2, scalars, refs, tags, cur_pure, cur_mask, ip[0])) { ip += 1; continue :dispatch ip[0].op; } continue :dispatch STATE_SLOW_OP; },
        @intFromEnum(Op.add_f32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictAddF32(rF32(scalars, ins.a), rF32(scalars, ins.b))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.sub_f32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictSubF32(rF32(scalars, ins.a), rF32(scalars, ins.b))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.mul_f32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictMulF32(rF32(scalars, ins.a), rF32(scalars, ins.b))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.div_f32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictDivF32(rF32(scalars, ins.a), rF32(scalars, ins.b))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.lt_f32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rF32(scalars, ins.a) < rF32(scalars, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.le_f32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rF32(scalars, ins.a) <= rF32(scalars, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.gt_f32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rF32(scalars, ins.a) > rF32(scalars, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.ge_f32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rF32(scalars, ins.a) >= rF32(scalars, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.add_f64) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, numeric_ops.strictAddF64(rF64(scalars, tags, ins.a), rF64(scalars, tags, ins.b))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.sub_f64) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, numeric_ops.strictSubF64(rF64(scalars, tags, ins.a), rF64(scalars, tags, ins.b))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.mul_f64) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, numeric_ops.strictMulF64(rF64(scalars, tags, ins.a), rF64(scalars, tags, ins.b))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.div_f64) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, numeric_ops.strictDivF64(rF64(scalars, tags, ins.a), rF64(scalars, tags, ins.b))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.neg_f64) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, numeric_ops.strictNegF64(rF64(scalars, tags, ins.a))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.lt_f64) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rF64(scalars, tags, ins.a) < rF64(scalars, tags, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.le_f64) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rF64(scalars, tags, ins.a) <= rF64(scalars, tags, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.gt_f64) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rF64(scalars, tags, ins.a) > rF64(scalars, tags, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.ge_f64) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (rF64(scalars, tags, ins.a) >= rF64(scalars, tags, ins.b)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.bool_not) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (scalars[ins.a] == 0) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.strict_eq) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (helpers.evalStrictEqFast(scalars, refs, tags, ins)) 1 else 0); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.br) => {
            const tgt: usize = @intCast(ip[0].imm32);
            phys_ops += blk_cost;
            const next_blk = blocks[tgt];
            if (phys_ops + next_blk.phys_cost > phys_limit) { pending_deopt_orig_pc = cur_func.predecoded.cold.origPcAt(tgt); continue :dispatch STATE_DEOPT; }
            blk_start = tgt;
            blk_cost = next_blk.phys_cost;
            ip = ops_base + tgt;
            continue :dispatch ip[0].op;
        },
        @intFromEnum(Op.cond_br) => {
            const ins = ip[0];
            phys_ops += blk_cost;
            const tgt: usize = if (scalars[ins.a] != 0) @intCast(ins.imm32) else pcFromIp(ip, ops_base) + 1;
            const next_blk = blocks[tgt];
            if (phys_ops + next_blk.phys_cost > phys_limit) { pending_deopt_orig_pc = cur_func.predecoded.cold.origPcAt(tgt); continue :dispatch STATE_DEOPT; }
            blk_start = tgt;
            blk_cost = next_blk.phys_cost;
            ip = ops_base + tgt;
            continue :dispatch ip[0].op;
        },
        @intFromEnum(Op.ret) => {
            const ins = ip[0];
            phys_ops += blk_cost;
            pending_ret_val = if (ins.a == 0xFFFF) TypedVal.undef() else toTypedInline(scalars, refs, tags, ins.a);
            continue :dispatch STATE_RETURN;
        },

        // --- Inlined Object Field, Array, Span & Global Fast Paths ---
        @intFromEnum(Op.field_get) => { if (helpers.execFieldGetFast(scalars, refs, tags, cur_pure, cur_mask, ip[0])) { ip += 1; continue :dispatch ip[0].op; } continue :dispatch STATE_SLOW_OP; },
        @intFromEnum(Op.field_set) => { if (helpers.execFieldSetFast(self, scalars, refs, tags, ip[0])) { ip += 1; continue :dispatch ip[0].op; } continue :dispatch STATE_SLOW_OP; },
        @intFromEnum(Op.array_len) => {
            const ins = ip[0];
            if (tags[ins.a] == .array) {
                if (refs[ins.a]) |obj| if (obj.kind == .array_backing) { writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, obj.aux_u32); ip += 1; continue :dispatch ip[0].op; };
            } else if (tags[ins.a] == .span) {
                if (refs[ins.a]) |sp| if (sp.kind == .span_obj and sp.scalars.len >= 2 and (sp.scalars[1] & 1) != 0) { writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, @as(u32, @truncate(sp.scalars[0] >> 32))); ip += 1; continue :dispatch ip[0].op; };
            }
            continue :dispatch STATE_SLOW_OP;
        },
        @intFromEnum(Op.array_get) => { const ins = ip[0]; if (helpers.execArrayGetFast(scalars, refs, tags, cur_pure, cur_mask, ins.a, rI32(scalars, ins.b), ins.dst)) { ip += 1; continue :dispatch ip[0].op; } continue :dispatch STATE_SLOW_OP; },
        @intFromEnum(Op.array_set) => { if (helpers.execArraySetFast(self, scalars, refs, tags, ip[0])) { ip += 1; continue :dispatch ip[0].op; } continue :dispatch STATE_SLOW_OP; },
        @intFromEnum(Op.span_set) => { if (helpers.execSpanSetFast(self, scalars, refs, tags, ip[0])) { ip += 1; continue :dispatch ip[0].op; } continue :dispatch STATE_SLOW_OP; },
        @intFromEnum(Op.super_span_get_const) => { const ins = ip[0]; if (helpers.execArrayGetFast(scalars, refs, tags, cur_pure, cur_mask, ins.a, ins.imm32, ins.dst)) { ip += 1; continue :dispatch ip[0].op; } continue :dispatch STATE_SLOW_OP; },
        @intFromEnum(Op.global_get) => {
            const ins = ip[0];
            if (self.shared_globals == null and self.global_init[@intCast(ins.imm32)]) {
                const gv = self.globals[@intCast(ins.imm32)];
                if (gv.tag.isManagedRef()) {
                    if (gv.obj_ptr) |child| { scalars[ins.dst] = child.id; refs[ins.dst] = child; tags[ins.dst] = gv.tag; } else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, gv.tag, 0);
                } else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, gv.tag, gv.payload);
                ip += 1;
                continue :dispatch ip[0].op;
            }
            continue :dispatch STATE_SLOW_OP;
        },
        @intFromEnum(Op.global_set) => {
            const ins = ip[0];
            if (self.shared_globals == null) {
                self.globals[@intCast(ins.imm32)] = toTypedInline(scalars, refs, tags, ins.a);
                self.global_init[@intCast(ins.imm32)] = true;
                ip += 1;
                continue :dispatch ip[0].op;
            }
            continue :dispatch STATE_SLOW_OP;
        },

        // --- Non-Recursive Calls, Per-Call-Site Vtable IC, and Exceptions ---
        @intFromEnum(Op.call_direct), @intFromEnum(Op.call_method) => {
            const ins = ip[0];
            if (self.hot_dispatch_hook == null and cur_mod == self.mod) {
                const target_idx: u32 = @intCast(ins.imm32);
                if (self.code_version_epoch == 1) {
                    pending_callee_mod = self.mod;
                    pending_callee_idx = target_idx;
                    pending_hot_slot = 0xFFFF_FFFF;
                    pending_arg_base = ins.a;
                    pending_argc = ins.b;
                    pending_dst = ins.dst;
                    pending_overlap = (ins.extra & regtypes.CALL_FLAG_OVERLAP_OK) != 0;
                    pending_prepend_env = false;
                    pending_env_obj = null;
                    continue :dispatch STATE_CALL_PUSH;
                } else if (target_idx < self.hot_slots.len) {
                    const entry = self.hot_slots[target_idx].current;
                    if (entry.tier == .base_bytecode or entry.tier == .patch_bytecode) {
                        pending_callee_mod = if (entry.tier == .base_bytecode) self.mod else entry.patch_mod.?;
                        pending_callee_idx = if (entry.tier == .base_bytecode) target_idx else entry.patch_fn_idx;
                        pending_hot_slot = target_idx;
                        pending_arg_base = ins.a;
                        pending_argc = ins.b;
                        pending_dst = ins.dst;
                        pending_overlap = (entry.tier == .base_bytecode) and ((ins.extra & regtypes.CALL_FLAG_OVERLAP_OK) != 0);
                        pending_prepend_env = false;
                        pending_env_obj = null;
                        continue :dispatch STATE_CALL_PUSH;
                    }
                }
            }
            continue :dispatch STATE_SLOW_OP;
        },
        @intFromEnum(Op.call_vtable) => {
            const ins = ip[0];
            if (self.hot_dispatch_hook == null and cur_mod == self.mod) {
                if (!tags[ins.a].isManagedRef()) continue :dispatch STATE_SLOW_OP;
                const recv = refs[ins.a] orelse continue :dispatch STATE_SLOW_OP;
                const ic = if (cur_ic_base) |base| blk: {
                    const idx = base + ins.extra;
                    break :blk if (idx < self.call_frames.vtable_ics.len) &self.call_frames.vtable_ics[idx] else continue :dispatch STATE_SLOW_OP;
                } else continue :dispatch STATE_SLOW_OP;
                const target_idx: u32 = ic.lookupFast(self.code_version_epoch, recv.type_id) orelse blk: {
                    syncFuel(self, &fuel_snap, fuel_rem);
                    const cur_pc = pcFromIp(ip, ops_base);
                    call_frames_mod.syncVmCallStackForCold(self, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, cur_pc);
                    const tctx = TrapCtx{ .func = cur_func, .use_fused = true, .blk_start = blk_start, .blk_base_phys = phys_ops, .cur_pc = cur_pc };
                    break :blk call_frames_mod.resolveVtableMiss(self, cur_mod, recv, @intCast(ins.imm32), ic, tctx) orelse {
                        call_frames_mod.unwindAllInLoopFrames(self, entry_cf_sp, entry_cs_len, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure);
                        return TypedVal.undef();
                    };
                };
                if (self.code_version_epoch == 1) {
                    pending_callee_mod = self.mod;
                    pending_callee_idx = target_idx;
                    pending_hot_slot = 0xFFFF_FFFF;
                    pending_arg_base = ins.a;
                    pending_argc = ins.b;
                    pending_dst = ins.dst;
                    pending_overlap = false;
                    pending_prepend_env = false;
                    pending_env_obj = null;
                    continue :dispatch STATE_CALL_PUSH;
                } else if (target_idx < self.hot_slots.len) {
                    const entry = self.hot_slots[target_idx].current;
                    if (entry.tier == .base_bytecode or entry.tier == .patch_bytecode) {
                        pending_callee_mod = if (entry.tier == .base_bytecode) self.mod else entry.patch_mod.?;
                        pending_callee_idx = if (entry.tier == .base_bytecode) target_idx else entry.patch_fn_idx;
                        pending_hot_slot = target_idx;
                        pending_arg_base = ins.a;
                        pending_argc = ins.b;
                        pending_dst = ins.dst;
                        pending_overlap = false;
                        pending_prepend_env = false;
                        pending_env_obj = null;
                        continue :dispatch STATE_CALL_PUSH;
                    }
                }
            }
            continue :dispatch STATE_SLOW_OP;
        },
        @intFromEnum(Op.call_indirect) => {
            const ins = ip[0];
            if (self.hot_dispatch_hook == null and cur_mod == self.mod and self.code_version_epoch == 1 and tags[ins.a] == .closure) {
                if (refs[ins.a]) |cl_obj| if (cl_obj.kind == .closure_obj and cl_obj.scalars.len >= 2 and cl_obj.scalars[1] == @intFromPtr(self.mod) and cl_obj.aux_u32 < self.mod.functions.len) {
                    pending_callee_mod = self.mod;
                    pending_callee_idx = cl_obj.aux_u32;
                    pending_hot_slot = 0xFFFF_FFFF;
                    pending_arg_base = ins.a + 1;
                    pending_argc = ins.b;
                    pending_dst = ins.dst;
                    pending_overlap = false;
                    pending_prepend_env = self.mod.functions[cl_obj.aux_u32].param_count == ins.b + 1;
                    pending_env_obj = if (cl_obj.edges.len > 0) cl_obj.edges[0] else null;
                    continue :dispatch STATE_CALL_PUSH;
                };
            }
            continue :dispatch STATE_SLOW_OP;
        },
        @intFromEnum(Op.throw_exc) => {
            phys_ops += blk_cost;
            self.exc_active = true;
            self.exc_val = toTypedInline(scalars, refs, tags, ip[0].a);
            continue :dispatch STATE_UNWIND;
        },
        @intFromEnum(Op.catch_take) => {
            const ins = ip[0];
            const ev = self.exc_val;
            if (ev.tag.isManagedRef()) {
                if (ev.obj_ptr) |child| { scalars[ins.dst] = child.id; refs[ins.dst] = child; tags[ins.dst] = ev.tag; } else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, ev.tag, 0);
            } else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, ev.tag, ev.payload);
            self.exc_active = false;
            self.exc_val = TypedVal.undef();
            ip += 1;
            continue :dispatch ip[0].op;
        },

        // --- Superinstructions, Guards & Macros ---
        @intFromEnum(Op.super_add_i32_imm), @intFromEnum(Op.super_inc_local_i32) => { const ins = ip[0]; writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) +% ins.imm32))); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.super_sub_mul_i32_imm) => {
            const ins = ip[0];
            const av = rI32(scalars, ins.a);
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(switch (ins.extra) { 0 => av -% ins.imm32, 1 => ins.imm32 -% av, else => av *% ins.imm32 })));
            ip += 1;
            continue :dispatch ip[0].op;
        },
        @intFromEnum(Op.super_local_arith_mov) => { helpers.execSuperLocalArithMovDyn(scalars, refs, tags, cur_pure, cur_mask, ip[0]); ip += 1; continue :dispatch ip[0].op; },
        @intFromEnum(Op.super_br_if_lt_i32) => {
            const ins = ip[0];
            const cond = rI32(scalars, ins.a) < rI32(scalars, ins.b);
            if (ins.dst != 0xFFFF) writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (cond) 1 else 0);
            phys_ops += blk_cost;
            const tgt: usize = if (cond) @intCast(ins.imm32) else pcFromIp(ip, ops_base) + 1;
            const next_blk = blocks[tgt];
            if (phys_ops + next_blk.phys_cost > phys_limit) { pending_deopt_orig_pc = cur_func.predecoded.cold.origPcAt(tgt); continue :dispatch STATE_DEOPT; }
            blk_start = tgt;
            blk_cost = next_blk.phys_cost;
            ip = ops_base + tgt;
            continue :dispatch ip[0].op;
        },
        @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp) => {
            const ins = ip[0];
            if (ins.op == @intFromEnum(Op.super_fuel_br_if_cmp) and fuel_enabled) {
                if (fuel_rem == 0) return helpers.trapAndUnwind(self, &fuel_snap, fuel_rem, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, pcFromIp(ip, ops_base), blk_start, phys_ops, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure, null, 1, "r01-t-fuel", "r01-fuel");
                fuel_rem -= 1;
            }
            const cond = evalCmp(@enumFromInt(@as(u8, @truncate(ins.extra & 0xFF))), scalars, ins.a, ins.b);
            if (ins.dst != 0xFFFF) writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (cond) 1 else 0);
            const take = if (((ins.extra >> 8) & 1) != 0) !cond else cond;
            phys_ops += blk_cost;
            const tgt: usize = if (take) @intCast(ins.imm32) else pcFromIp(ip, ops_base) + 1;
            const next_blk = blocks[tgt];
            if (phys_ops + next_blk.phys_cost > phys_limit) { pending_deopt_orig_pc = cur_func.predecoded.cold.origPcAt(tgt); continue :dispatch STATE_DEOPT; }
            blk_start = tgt;
            blk_cost = next_blk.phys_cost;
            ip = ops_base + tgt;
            continue :dispatch ip[0].op;
        },
        @intFromEnum(Op.super_for_inc_lt_backedge) => {
            const ins = ip[0];
            const is_u32 = ((ins.extra >> 30) & 1) != 0;
            var cont: bool = false;
            if (is_u32) {
                const tg = tags[ins.dst];
                if (tg != .u32 and tg != .i32) continue :dispatch STATE_SLOW_OP;
                const next_u = rU32(scalars, ins.dst) +% @as(u32, @intCast(@as(i32, @as(i16, @bitCast(ins.b)))));
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, next_u);
                cont = if (((ins.extra >> 14) & 1) != 0) next_u <= rU32(scalars, ins.a) else next_u < rU32(scalars, ins.a);
            } else {
                const next_v = rI32(scalars, ins.dst) +% @as(i32, @as(i16, @bitCast(ins.b)));
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(next_v)));
                cont = if (((ins.extra >> 14) & 1) != 0) next_v <= rI32(scalars, ins.a) else next_v < rI32(scalars, ins.a);
            }
            if (fuel_enabled and ((ins.extra >> 15) & 1) != 0) {
                if (fuel_rem == 0) {
                    const cur_pc = pcFromIp(ip, ops_base);
                    return helpers.trapAndUnwind(self, &fuel_snap, fuel_rem, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, cur_pc, blk_start, phys_ops, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure, ins.extra & 0x3FFF, cur_func.predecoded.cold.trapPhysCostAt(cur_pc, ins.phys_cost), "r01-t-fuel", "r01-fuel");
                }
                fuel_rem -= 1;
            }
            phys_ops += blk_cost;
            const tgt: usize = if (cont) @intCast(ins.imm32) else @intCast((ins.extra >> 16) & 0x3FFF);
            const next_blk = blocks[tgt];
            if (phys_ops + next_blk.phys_cost > phys_limit) { pending_deopt_orig_pc = cur_func.predecoded.cold.origPcAt(tgt); continue :dispatch STATE_DEOPT; }
            blk_start = tgt;
            blk_cost = next_blk.phys_cost;
            ip = ops_base + tgt;
            continue :dispatch ip[0].op;
        },
        @intFromEnum(Op.guard_fn_id) => {
            const ins = ip[0];
            if (ins.b == @intFromEnum(bc.GuardFnMode.val_tag)) {
                if (@intFromEnum(tags[ins.a]) == @as(u8, @truncate(@as(u32, @bitCast(ins.imm32))))) { ip += 1; continue :dispatch ip[0].op; }
            } else if (ins.b == @intFromEnum(bc.GuardFnMode.direct_fn_unpatched)) {
                if (self.hot_dispatch_hook == null) {
                    if (self.code_version_epoch == 1) { ip += 1; continue :dispatch ip[0].op; }
                    if (self.resolveLiveCellId(cur_mod, @bitCast(ins.imm32))) |base_idx| {
                        if (base_idx >= self.hot_slots.len or self.hot_slots[base_idx].current.code_version <= 1) { ip += 1; continue :dispatch ip[0].op; }
                    } else { ip += 1; continue :dispatch ip[0].op; }
                }
            } else continue :dispatch STATE_SLOW_OP;
            phys_ops += predecode.prefixPhysCost(cur_func.predecoded.fused_stream, blk_start, pcFromIp(ip, ops_base), ins.phys_cost);
            _ = self.pgo_deopt.recordDeopt(cur_mod, self.mod, cur_fn_idx, self.limits.pgo_deopt_threshold);
            pending_deopt_orig_pc = ins.extra;
            continue :dispatch STATE_DEOPT;
        },
        @intFromEnum(Op.macro_arith_i32) => {
            const ins = ip[0];
            const res = helpers.evalMacroArithI32Fast(scalars, ins) orelse continue :dispatch STATE_SLOW_OP;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(res)));
            ip += 1;
            continue :dispatch ip[0].op;
        },
        @intFromEnum(Op.macro_branch_loop) => {
            const ins = ip[0];
            const take = switch (@as(bc.MacroBranchLoop, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
                .br_if_lt_i32 => rI32(scalars, ins.a) < rI32(scalars, ins.b),
                .br_if_le_i32 => rI32(scalars, ins.a) <= rI32(scalars, ins.b),
                .br_if_ge_i32 => rI32(scalars, ins.a) >= rI32(scalars, ins.b),
                .br_if_gt_i32 => rI32(scalars, ins.a) > rI32(scalars, ins.b),
                .br_if_eq_i32 => rI32(scalars, ins.a) == rI32(scalars, ins.b),
                .br_if_ne_i32 => rI32(scalars, ins.a) != rI32(scalars, ins.b),
                .br_if_lt_imm_i32 => rI32(scalars, ins.a) < bc.unpackMacroImm29(ins.imm32),
                .fuel_inc_lt_br_i32 => blk: {
                    if (fuel_enabled) {
                        if (fuel_rem == 0) return helpers.trapAndUnwind(self, &fuel_snap, fuel_rem, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, pcFromIp(ip, ops_base), blk_start, phys_ops, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure, null, 1, "r01-t-fuel", "r01-fuel");
                        fuel_rem -= 1;
                    }
                    const next_v = rI32(scalars, ins.a) +% bc.unpackMacroImm29(ins.imm32);
                    writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.a, .i32, @as(u32, @bitCast(next_v)));
                    break :blk next_v < rI32(scalars, ins.b);
                },
            };
            phys_ops += blk_cost;
            const tgt: usize = if (take) ins.dst else pcFromIp(ip, ops_base) + 1;
            const next_blk = blocks[tgt];
            if (phys_ops + next_blk.phys_cost > phys_limit) { pending_deopt_orig_pc = cur_func.predecoded.cold.origPcAt(tgt); continue :dispatch STATE_DEOPT; }
            blk_start = tgt;
            blk_cost = next_blk.phys_cost;
            ip = ops_base + tgt;
            continue :dispatch ip[0].op;
        },

        // --- Internal Shared State: Non-Recursive VmCallFrame Push ---
        STATE_CALL_PUSH => {
            const call_pc = pcFromIp(ip, ops_base);
            const callee_func = &pending_callee_mod.functions[pending_callee_idx];
            if (self.pgo_deopt.isPinnedUnfused(pending_callee_mod, self.mod, pending_callee_idx)) continue :dispatch STATE_SLOW_OP;
            if (self.depth >= depth_limit) {
                syncFuel(self, &fuel_snap, fuel_rem);
                self.phys_ops = phys_ops + blk_cost;
                call_frames_mod.syncVmCallStackForCold(self, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, call_pc);
                self.cur_fn_idx = pending_callee_idx;
                self.cur_pc = 0;
                self.cur_mod = pending_callee_mod;
                self.cur_frame_pushed = false;
                self.setTrap("r01-t-depth", "r01-depth", callee_func.cold_spans[0]);
                call_frames_mod.unwindAllInLoopFrames(self, entry_cf_sp, entry_cs_len, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure);
                return TypedVal.undef();
            }
            const callee_reg_count: usize = callee_func.reg_count;
            const aligned_count: usize = (callee_reg_count + 1) & ~@as(usize, 1);
            const sp_before = self.reg_file.sp;
            const can_overlap = pending_overlap and !pending_prepend_env and cur_base_sp != OVERFLOW_SP and
                pending_argc == callee_func.param_count and (cur_base_sp + pending_arg_base + aligned_count <= self.reg_file.scalars.len);
            const callee_base_sp: usize = if (can_overlap) cur_base_sp + pending_arg_base else sp_before;
            if (self.call_frames.sp >= self.call_frames.frames.len or callee_base_sp + aligned_count > self.reg_file.scalars.len) continue :dispatch STATE_SLOW_OP;

            phys_ops += blk_cost;
            self.reg_file.sp = if (can_overlap) @max(sp_before, callee_base_sp + aligned_count) else callee_base_sp + aligned_count;
            const c_scalars: [*]align(16) u64 = @alignCast(self.reg_file.scalars.ptr + callee_base_sp);
            const c_refs: [*]?*gc_mod.GcObject = self.reg_file.refs.ptr + callee_base_sp;
            const c_tags: [*]ValTag = self.reg_file.tags.ptr + callee_base_sp;

            var entry_ref_mask: u64 = 0;
            var has_high_ref = false;
            var copied: usize = 0;
            if (can_overlap) {
                copied = pending_argc;
            } else {
                const pcnt: usize = callee_func.param_count;
                var off: usize = 0;
                if (pending_prepend_env and off < pcnt) {
                    if (pending_env_obj) |env| { c_scalars[0] = env.id; c_refs[0] = env; c_tags[0] = .ref; entry_ref_mask |= 1; } else { c_scalars[0] = 0; c_refs[0] = null; c_tags[0] = .@"null"; }
                    off = 1;
                }
                const n = @min(@as(usize, pending_argc), pcnt -| off);
                if (n > 0) {
                    const src_off: usize = pending_arg_base;
                    if (cur_pure) {
                        for (0..n) |k| { c_scalars[off + k] = scalars[src_off + k]; c_tags[off + k] = tags[src_off + k]; }
                    } else {
                        for (0..n) |k| {
                            const s_i = src_off + k;
                            const d_i = off + k;
                            const tg = tags[s_i];
                            c_scalars[d_i] = scalars[s_i];
                            c_tags[d_i] = tg;
                            if (tg.isManagedRef() and refs[s_i] != null) {
                                c_refs[d_i] = refs[s_i];
                                if (d_i < 64) entry_ref_mask |= (@as(u64, 1) << @intCast(d_i)) else has_high_ref = true;
                            } else c_refs[d_i] = null;
                        }
                    }
                }
                copied = off + n;
            }

            VmRegFile.initFusedEntryTags(c_scalars, c_refs, c_tags, copied, callee_reg_count, &callee_func.predecoded, &entry_ref_mask);
            var c_pure = callee_func.predecoded.is_pure_scalar_frame;
            var c_mask_idx: u16 = 0xFFFF;
            if (entry_ref_mask != 0 or has_high_ref) {
                c_pure = false;
                c_mask_idx = helpers.buildCalleeInlineMask(self, callee_func, c_tags, c_refs, copied, entry_ref_mask, has_high_ref) catch {
                    for (0..copied) |k| c_refs[k] = null;
                    self.reg_file.sp = sp_before;
                    syncFuel(self, &fuel_snap, fuel_rem);
                    call_frames_mod.syncVmCallStackForCold(self, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, call_pc);
                    self.setAbort("r05-execution-abort-oom", callee_func.cold_spans[0]);
                    call_frames_mod.unwindAllInLoopFrames(self, entry_cf_sp, entry_cs_len, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure);
                    return TypedVal.undef();
                };
            }

            const new_frame_idx = self.reg_file.frames.items.len;
            const new_af = reg_file_mod.ActiveRegFrame{
                .base = callee_base_sp,
                .may_hold_ref = &callee_func.predecoded.may_hold_ref,
                .overflow = null,
                .reg_count = callee_func.reg_count,
                .inline_mask_idx = c_mask_idx,
                .is_pure_scalar_frame = c_pure,
                .is_overflow = false,
            };
            if (self.reg_file.frames.items.len < self.reg_file.frames.capacity) {
                self.reg_file.frames.appendAssumeCapacity(new_af);
            } else {
                self.reg_file.frames.append(self.rt.allocator, new_af) catch {
                    self.reg_file.popInlineMask(c_mask_idx);
                    for (0..copied) |k| c_refs[k] = null;
                    self.reg_file.sp = sp_before;
                    syncFuel(self, &fuel_snap, fuel_rem);
                    call_frames_mod.syncVmCallStackForCold(self, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, call_pc);
                    self.setAbort("r05-execution-abort-oom", callee_func.cold_spans[0]);
                    call_frames_mod.unwindAllInLoopFrames(self, entry_cf_sp, entry_cs_len, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure);
                    return TypedVal.undef();
                };
            }

            self.call_frames.frames[self.call_frames.sp] = .{
                .caller_mod = cur_mod, .caller_func = cur_func, .caller_fn_idx = cur_fn_idx,
                .return_ip = ip + 1, .call_pc = @intCast(call_pc), .dst_reg = pending_dst,
                .caller_base_sp = cur_base_sp, .caller_scalars = scalars, .caller_refs = refs, .caller_tags = tags,
                .caller_reg_count = cur_reg_count, .caller_frame_idx = cur_frame_idx, .caller_is_pure_scalar = cur_pure,
                .callee_sp_restore = sp_before, .callee_borrow_mark = self.active_borrows.items.len,
                .callee_byte_view_mark = self.active_byte_views.items.len, .callee_hot_slot = pending_hot_slot,
            };
            self.call_frames.sp += 1;
            self.depth += 1;
            if (pending_hot_slot != 0xFFFF_FFFF) self.hot_slots[pending_hot_slot].active_frames += 1;

            cur_mod = pending_callee_mod;
            cur_func = callee_func;
            cur_fn_idx = pending_callee_idx;
            ops_base = cur_func.predecoded.fused_stream.ptr;
            blocks = cur_func.predecoded.fused_blocks.ptr;
            const_f64 = cur_mod.const_pool_f64.ptr;
            cur_ic_base = self.call_frames.icBaseFor(cur_mod, self.mod, cur_fn_idx);
            cur_base_sp = callee_base_sp;
            cur_frame_idx = new_frame_idx;
            cur_reg_count = callee_func.reg_count;
            scalars = c_scalars;
            refs = c_refs;
            tags = c_tags;
            cur_mask = self.reg_file.maskPtrAt(new_frame_idx);
            cur_pure = c_pure;

            const entry_blk = blocks[0];
            if (phys_ops + entry_blk.phys_cost > phys_limit) { pending_deopt_orig_pc = 0; continue :dispatch STATE_DEOPT; }
            blk_start = 0;
            blk_cost = entry_blk.phys_cost;
            ip = ops_base;
            continue :dispatch ip[0].op;
        },

        // --- Internal Shared State: Non-Recursive Frame Return ---
        STATE_RETURN => {
            if (self.call_frames.sp == entry_cf_sp) {
                syncFuel(self, &fuel_snap, fuel_rem);
                self.phys_ops = phys_ops;
                entry_fctx.frame.may_hold_ref = cur_mask;
                entry_fctx.frame.is_pure_scalar = cur_pure;
                return pending_ret_val;
            }
            const cf = helpers.popCalleeFrame(self, scalars, refs, tags, cur_reg_count, cur_mask, cur_pure);
            cur_mod = cf.caller_mod;
            cur_func = cf.caller_func;
            cur_fn_idx = cf.caller_fn_idx;
            ops_base = cur_func.predecoded.fused_stream.ptr;
            blocks = cur_func.predecoded.fused_blocks.ptr;
            const_f64 = cur_mod.const_pool_f64.ptr;
            cur_ic_base = self.call_frames.icBaseFor(cur_mod, self.mod, cur_fn_idx);
            cur_base_sp = cf.caller_base_sp;
            cur_frame_idx = cf.caller_frame_idx;
            cur_reg_count = cf.caller_reg_count;
            scalars = cf.caller_scalars;
            refs = cf.caller_refs;
            tags = cf.caller_tags;
            const caller_af = &self.reg_file.frames.items[cur_frame_idx];
            cur_mask = self.reg_file.maskPtrFor(caller_af);
            cur_pure = caller_af.is_pure_scalar_frame;

            const rv = pending_ret_val;
            if (rv.tag.isManagedRef() and rv.obj_ptr != null) {
                if (cur_pure or !cur_mask.isSet(cf.dst_reg)) {
                    cur_mask = self.reg_file.promoteSlotToRefInline(self.rt.allocator, cur_frame_idx, cur_func, cf.dst_reg);
                    cur_pure = false;
                }
                scalars[cf.dst_reg] = rv.obj_ptr.?.id;
                refs[cf.dst_reg] = rv.obj_ptr;
                tags[cf.dst_reg] = rv.tag;
            } else writeDyn(scalars, refs, tags, cur_pure, cur_mask, cf.dst_reg, rv.tag, rv.payload);

            const next_pc: usize = @as(usize, cf.call_pc) + 1;
            const next_blk = blocks[next_pc];
            if (phys_ops + next_blk.phys_cost > phys_limit) { pending_deopt_orig_pc = cur_func.predecoded.cold.origPcAt(next_pc); continue :dispatch STATE_DEOPT; }
            blk_start = next_pc;
            blk_cost = next_blk.phys_cost;
            ip = cf.return_ip;
            continue :dispatch ip[0].op;
        },

        // --- Internal Shared State: Cross-Frame Managed Exception Unwind ---
        STATE_UNWIND => {
            var unwind_pc: usize = pcFromIp(ip, ops_base);
            while (true) {
                if (VmInstance.findHandlerInSlice(cur_func.predecoded.fused_handlers, unwind_pc)) |hpc| {
                    const next_blk = blocks[hpc];
                    if (phys_ops + next_blk.phys_cost > phys_limit) { pending_deopt_orig_pc = cur_func.predecoded.cold.origPcAt(hpc); continue :dispatch STATE_DEOPT; }
                    blk_start = hpc;
                    blk_cost = next_blk.phys_cost;
                    ip = ops_base + hpc;
                    continue :dispatch ip[0].op;
                }
                if (self.call_frames.sp == entry_cf_sp) {
                    syncFuel(self, &fuel_snap, fuel_rem);
                    self.phys_ops = phys_ops;
                    entry_fctx.frame.may_hold_ref = cur_mask;
                    entry_fctx.frame.is_pure_scalar = cur_pure;
                    return TypedVal.undef();
                }
                const cf = helpers.popCalleeFrame(self, scalars, refs, tags, cur_reg_count, cur_mask, cur_pure);
                cur_mod = cf.caller_mod;
                cur_func = cf.caller_func;
                cur_fn_idx = cf.caller_fn_idx;
                ops_base = cur_func.predecoded.fused_stream.ptr;
                blocks = cur_func.predecoded.fused_blocks.ptr;
                const_f64 = cur_mod.const_pool_f64.ptr;
                cur_ic_base = self.call_frames.icBaseFor(cur_mod, self.mod, cur_fn_idx);
                cur_base_sp = cf.caller_base_sp;
                cur_frame_idx = cf.caller_frame_idx;
                cur_reg_count = cf.caller_reg_count;
                scalars = cf.caller_scalars;
                refs = cf.caller_refs;
                tags = cf.caller_tags;
                const caller_af = &self.reg_file.frames.items[cur_frame_idx];
                cur_mask = self.reg_file.maskPtrFor(caller_af);
                cur_pure = caller_af.is_pure_scalar_frame;
                unwind_pc = cf.call_pc;
            }
        },

        // --- Internal Shared State: Exact Unfused Fallback (Budget / Guard Miss) ---
        STATE_DEOPT => {
            syncFuel(self, &fuel_snap, fuel_rem);
            self.phys_ops = phys_ops;
            const rv = helpers.execDeoptCold(self, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, pcFromIp(ip, ops_base), cur_base_sp, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_mask, cur_pure, pending_deopt_orig_pc);
            phys_ops = self.phys_ops;
            fuel_rem = self.fuel;
            fuel_snap = self.fuel;
            const af = &self.reg_file.frames.items[cur_frame_idx];
            cur_mask = self.reg_file.maskPtrFor(af);
            cur_pure = af.is_pure_scalar_frame;
            if (self.failed) {
                call_frames_mod.unwindAllInLoopFrames(self, entry_cf_sp, entry_cs_len, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure);
                entry_fctx.frame.may_hold_ref = self.reg_file.maskPtrAt(entry_fctx.frame_idx);
                entry_fctx.frame.is_pure_scalar = self.reg_file.frames.items[entry_fctx.frame_idx].is_pure_scalar_frame;
                return TypedVal.undef();
            }
            if (self.exc_active) {
                if (self.call_frames.sp == entry_cf_sp) {
                    entry_fctx.frame.may_hold_ref = cur_mask;
                    entry_fctx.frame.is_pure_scalar = cur_pure;
                    return TypedVal.undef();
                }
                const cf = helpers.popCalleeFrame(self, scalars, refs, tags, cur_reg_count, cur_mask, cur_pure);
                cur_mod = cf.caller_mod;
                cur_func = cf.caller_func;
                cur_fn_idx = cf.caller_fn_idx;
                ops_base = cur_func.predecoded.fused_stream.ptr;
                blocks = cur_func.predecoded.fused_blocks.ptr;
                const_f64 = cur_mod.const_pool_f64.ptr;
                cur_ic_base = self.call_frames.icBaseFor(cur_mod, self.mod, cur_fn_idx);
                cur_base_sp = cf.caller_base_sp;
                cur_frame_idx = cf.caller_frame_idx;
                cur_reg_count = cf.caller_reg_count;
                scalars = cf.caller_scalars;
                refs = cf.caller_refs;
                tags = cf.caller_tags;
                const caller_af = &self.reg_file.frames.items[cur_frame_idx];
                cur_mask = self.reg_file.maskPtrFor(caller_af);
                cur_pure = caller_af.is_pure_scalar_frame;
                ip = ops_base + cf.call_pc;
                continue :dispatch STATE_UNWIND;
            }
            pending_ret_val = rv;
            continue :dispatch STATE_RETURN;
        },

        // --- Cold / General Opcode Fallback (`else`, reached also via `STATE_SLOW_OP`) ---
        else => {
            const ins = ip[0];
            const cur_pc = pcFromIp(ip, ops_base);
            syncFuel(self, &fuel_snap, fuel_rem);
            const step = helpers.execSlowStepCold(self, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, cur_pc, blk_start, blk_cost, phys_ops, cur_base_sp, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_mask, cur_pure, ins);
            fuel_rem = self.fuel;
            fuel_snap = self.fuel;
            const af = &self.reg_file.frames.items[cur_frame_idx];
            cur_mask = self.reg_file.maskPtrFor(af);
            cur_pure = af.is_pure_scalar_frame;
            if (self.failed) {
                call_frames_mod.unwindAllInLoopFrames(self, entry_cf_sp, entry_cs_len, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_pure);
                return TypedVal.undef();
            }
            switch (step) {
                .next => { ip += 1; continue :dispatch ip[0].op; },
                .jump => |tgt| {
                    phys_ops += blk_cost;
                    const next_blk = blocks[tgt];
                    if (phys_ops + next_blk.phys_cost > phys_limit) { pending_deopt_orig_pc = cur_func.predecoded.cold.origPcAt(tgt); continue :dispatch STATE_DEOPT; }
                    blk_start = tgt;
                    blk_cost = next_blk.phys_cost;
                    ip = ops_base + tgt;
                    continue :dispatch ip[0].op;
                },
                .deopt_unfused => |fallback_orig_pc| {
                    phys_ops += predecode.prefixPhysCost(cur_func.predecoded.fused_stream, blk_start, cur_pc, ins.phys_cost);
                    _ = self.pgo_deopt.recordDeopt(cur_mod, self.mod, cur_fn_idx, self.limits.pgo_deopt_threshold);
                    pending_deopt_orig_pc = fallback_orig_pc;
                    continue :dispatch STATE_DEOPT;
                },
                .call_continue => |next_pc| {
                    phys_ops = self.phys_ops;
                    const next_blk = blocks[next_pc];
                    if (phys_ops + next_blk.phys_cost > phys_limit) { pending_deopt_orig_pc = cur_func.predecoded.cold.origPcAt(next_pc); continue :dispatch STATE_DEOPT; }
                    blk_start = next_pc;
                    blk_cost = next_blk.phys_cost;
                    ip = ops_base + next_pc;
                    continue :dispatch ip[0].op;
                },
                .ret => |rv| {
                    if (self.exc_active) { phys_ops = self.phys_ops; continue :dispatch STATE_UNWIND; }
                    phys_ops = self.phys_ops;
                    pending_ret_val = rv;
                    continue :dispatch STATE_RETURN;
                },
            }
        },
    }
}

pub fn execFusedPureScalar(self: *VmInstance, active_mod: *const bc.VerifiedModule, func: *const bc.VerifiedFunction, fctx: *FrameExecCtx) TypedVal {
    return execFusedThreaded(self, active_mod, func, self.cur_fn_idx, fctx, 0);
}

pub fn execFusedGeneralFrom(self: *VmInstance, active_mod: *const bc.VerifiedModule, func: *const bc.VerifiedFunction, fctx: *FrameExecCtx, start_pc: usize) TypedVal {
    return execFusedThreaded(self, active_mod, func, self.cur_fn_idx, fctx, start_pc);
}

/// Exact 1:1 unfused execution loop (used when `use_superinstructions == false` or on mid-block
/// physical budget / guard-miss deoptimization from `execFusedThreaded`).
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
        const tctx = TrapCtx{ .func = func, .use_fused = false, .blk_start = pc, .blk_base_phys = self.phys_ops, .cur_pc = pc };
        switch (self.execBaseOp(active_mod, func, false, active_handlers, fctx, ins, op_e, tctx, 1)) {
            .next => { self.phys_ops += 1; pc += 1; },
            .jump => |tgt| { self.phys_ops += 1; pc = tgt; },
            .deopt_unfused => |tgt| { self.phys_ops += 1; pc = tgt; },
            .call_continue => |next_pc| { pc = next_pc; },
            .ret => |rv| return rv,
        }
    }
    return TypedVal.undef();
}
