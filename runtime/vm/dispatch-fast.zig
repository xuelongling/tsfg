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
const values = @import("../core/values.zig");
const predecode = @import("predecode.zig");
const regtypes = @import("predecode-regtypes.zig");
const super_mod = @import("superinstructions.zig");
const dispatch_simd = @import("dispatch-simd.zig");
const reg_file_mod = @import("reg-file.zig");
const call_frames_mod = @import("call-frames.zig");
const helpers = @import("dispatch-fast-helpers.zig");
pub const helpersForSuper = helpers;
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
const TAIL_MOD: std.builtin.CallModifier = if (@import("builtin").mode == .Debug) .auto else .always_tail;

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

pub const NanBox64 = reg_file_mod.NanBox64;

pub const LoopFrameState = struct {
    entry_fctx: *FrameExecCtx,
    entry_cf_sp: usize,
    entry_cs_len: usize,
    depth_limit: u32,
    cur_mod: *const bc.VerifiedModule,
    cur_func: *const bc.VerifiedFunction,
    cur_fn_idx: u32,
    const_f64: [*]const u64,
    ops_base: [*]align(16) const PredecodedInst,
    blocks: [*]const BlockMeta,
    cur_base_sp: usize,
    cur_frame_idx: usize,
    cur_reg_count: u16,
    scalars: [*]u64,
    refs: [*]?*gc_mod.GcObject,
    tags: [*]ValTag,
    cur_mask: *const RefBitSet,
    cur_pure: bool,
    blk_start: usize,
    blk_cost: u64,
    phys_limit: u64,
    fuel_enabled: bool,
    sc_epoch: u64,
    fuel_snap: u64,
    active_arena: *values.ValueArena,
    callee_mod: *const bc.VerifiedModule,
    env_obj: ?*gc_mod.GcObject = null,
    ret_val: TypedVal = TypedVal.undef(),
    ret_nb64: NanBox64 = NanBox64.undef(),
    deopt_orig_pc: usize = 0,
    callee_idx: u32 = 0,
    hot_slot: u32 = 0xFFFF_FFFF,
    arg_base: u16 = 0,
    argc: u16 = 0,
    dst: u16 = 0,
    overlap: bool = false,
    prepend_env: bool = false,
};

pub const TailDispatchFn = *const fn (
    [*]align(16) const PredecodedInst,
    [*]u64,
    u64,
    u64,
    *LoopFrameState,
    *VmInstance,
) callconv(.auto) void;

/// Register-Pinned 256-Handler `@call(.always_tail)` Direct-Threaded Interpreter (Chapter 9.1 / R9 Item 5).
/// Pins `(ip, scalars, fuel_rem, phys_ops, fs, self)` permanently in System V AMD64 `%rdi..%r9`
/// with 256 independent BTB indirect branch prediction sites and `NanBox64` return encoding.
inline fn execOpcodeArm(
    comptime opc: u8,
    ip_in: [*]align(16) const PredecodedInst,
    scalars_in: [*]u64,
    fuel_in: u64,
    phys_in: u64,
    fs: *LoopFrameState,
    self: *VmInstance,
) void {
    @setRuntimeSafety(false);
    var ip = ip_in;
    var scalars = scalars_in;
    var fuel_rem = fuel_in;
    var phys_ops = phys_in;
    switch (opc) {
        // --- Static-Scalar Specialized Opcodes (Zero Tag Write / Zero Ref Clear / Zero Tag Check) ---
        regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS, regtypes.OP_CONST_F32_SS => { scalars[ip[0].dst] = @as(u32, @bitCast(ip[0].imm32)); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_CONST_BOOL_SS => { scalars[ip[0].dst] = if (ip[0].imm32 != 0) 1 else 0; ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_CONST_F64_SS => { scalars[ip[0].dst] = fs.const_f64[@intCast(ip[0].imm32)]; ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_MOV_SS => { scalars[ip[0].dst] = scalars[ip[0].a]; ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_ADD_I32_SS => { const ins = ip[0]; scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) +% rI32(scalars, ins.b))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_SUB_I32_SS => { const ins = ip[0]; scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) -% rI32(scalars, ins.b))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_MUL_I32_SS => { const ins = ip[0]; scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) *% rI32(scalars, ins.b))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_NEG_I32_SS => { const ins = ip[0]; scalars[ins.dst] = @as(u32, @bitCast(0 -% rI32(scalars, ins.a))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_LT_I32_SS => { const ins = ip[0]; scalars[ins.dst] = if (rI32(scalars, ins.a) < rI32(scalars, ins.b)) 1 else 0; ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_LE_I32_SS => { const ins = ip[0]; scalars[ins.dst] = if (rI32(scalars, ins.a) <= rI32(scalars, ins.b)) 1 else 0; ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_GT_I32_SS => { const ins = ip[0]; scalars[ins.dst] = if (rI32(scalars, ins.a) > rI32(scalars, ins.b)) 1 else 0; ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_GE_I32_SS => { const ins = ip[0]; scalars[ins.dst] = if (rI32(scalars, ins.a) >= rI32(scalars, ins.b)) 1 else 0; ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_ADD_F32_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF32(scalars, ins.dst, rF32(scalars, ins.a) + rF32(scalars, ins.b)); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_SUB_F32_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF32(scalars, ins.dst, rF32(scalars, ins.a) - rF32(scalars, ins.b)); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_MUL_F32_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF32(scalars, ins.dst, rF32(scalars, ins.a) * rF32(scalars, ins.b)); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_DIV_F32_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF32(scalars, ins.dst, rF32(scalars, ins.a) / rF32(scalars, ins.b)); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_ADD_F64_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF64(scalars, ins.dst, @as(f64, @bitCast(scalars[ins.a])) + @as(f64, @bitCast(scalars[ins.b]))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_SUB_F64_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF64(scalars, ins.dst, @as(f64, @bitCast(scalars[ins.a])) - @as(f64, @bitCast(scalars[ins.b]))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_MUL_F64_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF64(scalars, ins.dst, @as(f64, @bitCast(scalars[ins.a])) * @as(f64, @bitCast(scalars[ins.b]))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_DIV_F64_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF64(scalars, ins.dst, @as(f64, @bitCast(scalars[ins.a])) / @as(f64, @bitCast(scalars[ins.b]))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_NEG_F64_SS => { const ins = ip[0]; scalars[ins.dst] = numeric_ops.strictNegF64(@bitCast(scalars[ins.a])); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_LT_F64_SS => { const ins = ip[0]; scalars[ins.dst] = if (@as(f64, @bitCast(scalars[ins.a])) < @as(f64, @bitCast(scalars[ins.b]))) 1 else 0; ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_LE_F64_SS => { const ins = ip[0]; scalars[ins.dst] = if (@as(f64, @bitCast(scalars[ins.a])) <= @as(f64, @bitCast(scalars[ins.b]))) 1 else 0; ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_GT_F64_SS => { const ins = ip[0]; scalars[ins.dst] = if (@as(f64, @bitCast(scalars[ins.a])) > @as(f64, @bitCast(scalars[ins.b]))) 1 else 0; ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_GE_F64_SS => { const ins = ip[0]; scalars[ins.dst] = if (@as(f64, @bitCast(scalars[ins.a])) >= @as(f64, @bitCast(scalars[ins.b]))) 1 else 0; ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_BOOL_NOT_SS => { const ins = ip[0]; scalars[ins.dst] = if (scalars[ins.a] == 0) 1 else 0; ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_BIT_AND_I32_SS => { const ins = ip[0]; scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) & rI32(scalars, ins.b))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_BIT_OR_I32_SS => { const ins = ip[0]; scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) | rI32(scalars, ins.b))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_BIT_XOR_I32_SS => { const ins = ip[0]; scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) ^ rI32(scalars, ins.b))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_SHL_I32_SS => {
            const ins = ip[0];
            const cnt = rI32(scalars, ins.b);
            if (cnt < 0 or cnt >= (if (ins.imm32 > 0) ins.imm32 else 32)) { const __rv = helpers.trapAndUnwindCtx(self, fs, fuel_rem, pcFromIp(ip, fs.ops_base), fs.blk_start, phys_ops, .shift_count); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; }
            scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) << @as(u5, @intCast(cnt))));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        regtypes.OP_SHR_I32_SS => {
            const ins = ip[0];
            const cnt = rI32(scalars, ins.b);
            if (cnt < 0 or cnt >= (if (ins.imm32 > 0) ins.imm32 else 32)) { const __rv = helpers.trapAndUnwindCtx(self, fs, fuel_rem, pcFromIp(ip, fs.ops_base), fs.blk_start, phys_ops, .shift_count); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; }
            scalars[ins.dst] = @as(u32, @bitCast(rI32(scalars, ins.a) >> @as(u5, @intCast(cnt))));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        regtypes.OP_USHR_I32_SS => {
            const ins = ip[0];
            const cnt = rI32(scalars, ins.b);
            if (cnt < 0 or cnt >= (if (ins.imm32 > 0) ins.imm32 else 32)) { const __rv = helpers.trapAndUnwindCtx(self, fs, fuel_rem, pcFromIp(ip, fs.ops_base), fs.blk_start, phys_ops, .shift_count); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; }
            scalars[ins.dst] = @as(u32, @truncate(scalars[ins.a])) >> @as(u5, @intCast(cnt));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        regtypes.OP_SUPER_ADD_I32_IMM_SS => {
            const ins = ip[0];
            const res = rI32(scalars, ins.a) +% ins.imm32;
            if ((ins.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0 and res < 0) {
                const cur_pc = pcFromIp(ip, fs.ops_base);
                phys_ops += predecode.prefixPhysCost(fs.cur_func.predecoded.fused_stream, fs.blk_start, cur_pc, 0);
                fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(cur_pc);
                { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            scalars[ins.dst] = @as(u32, @bitCast(res));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS => {
            const ins = ip[0];
            const av = rI32(scalars, ins.a);
            const res = switch (ins.extra & 3) { 0 => av -% ins.imm32, 1 => ins.imm32 -% av, else => av *% ins.imm32 };
            if ((ins.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0 and res < 0) {
                const cur_pc = pcFromIp(ip, fs.ops_base);
                phys_ops += predecode.prefixPhysCost(fs.cur_func.predecoded.fused_stream, fs.blk_start, cur_pc, 0);
                fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(cur_pc);
                { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            scalars[ins.dst] = @as(u32, @bitCast(res));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        regtypes.OP_SUPER_ARITH2_SS => { const ins = ip[0]; helpers.storeSuperArith2SS(scalars, ins); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS => {
            @setFloatMode(.strict);
            const ins = ip[0];
            const chk_u32 = (ins.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0;
            switch (@as(ArithKind, @enumFromInt(@as(u8, @truncate(ins.extra))))) {
                .add_i32 => {
                    const res = rI32(scalars, ins.a) +% rI32(scalars, ins.b);
                    if (chk_u32 and res < 0) { const cur_pc = pcFromIp(ip, fs.ops_base); phys_ops += predecode.prefixPhysCost(fs.cur_func.predecoded.fused_stream, fs.blk_start, cur_pc, 0); fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(cur_pc); { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
                    scalars[ins.dst] = @as(u32, @bitCast(res));
                },
                .sub_i32 => {
                    const res = rI32(scalars, ins.a) -% rI32(scalars, ins.b);
                    if (chk_u32 and res < 0) { const cur_pc = pcFromIp(ip, fs.ops_base); phys_ops += predecode.prefixPhysCost(fs.cur_func.predecoded.fused_stream, fs.blk_start, cur_pc, 0); fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(cur_pc); { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
                    scalars[ins.dst] = @as(u32, @bitCast(res));
                },
                .mul_i32 => {
                    const res = rI32(scalars, ins.a) *% rI32(scalars, ins.b);
                    if (chk_u32 and res < 0) { const cur_pc = pcFromIp(ip, fs.ops_base); phys_ops += predecode.prefixPhysCost(fs.cur_func.predecoded.fused_stream, fs.blk_start, cur_pc, 0); fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(cur_pc); { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
                    scalars[ins.dst] = @as(u32, @bitCast(res));
                },
                .add_f32 => helpers.storeStrictF32(scalars, ins.dst, rF32(scalars, ins.a) + rF32(scalars, ins.b)),
                .sub_f32 => helpers.storeStrictF32(scalars, ins.dst, rF32(scalars, ins.a) - rF32(scalars, ins.b)),
                .mul_f32 => helpers.storeStrictF32(scalars, ins.dst, rF32(scalars, ins.a) * rF32(scalars, ins.b)),
                .add_f64 => helpers.storeStrictF64(scalars, ins.dst, @as(f64, @bitCast(scalars[ins.a])) + @as(f64, @bitCast(scalars[ins.b]))),
                .sub_f64 => helpers.storeStrictF64(scalars, ins.dst, @as(f64, @bitCast(scalars[ins.a])) - @as(f64, @bitCast(scalars[ins.b]))),
                .mul_f64 => helpers.storeStrictF64(scalars, ins.dst, @as(f64, @bitCast(scalars[ins.a])) * @as(f64, @bitCast(scalars[ins.b]))),
            }
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS => {
            const ins = ip[0];
            const is_u32 = ((ins.extra >> 30) & 1) != 0;
            var cont = false;
            if (is_u32) {
                const next_u = rU32(scalars, ins.dst) +% @as(u32, @intCast(@as(i32, @as(i16, @bitCast(ins.b)))));
                scalars[ins.dst] = next_u;
                const bound_u = rU32(scalars, ins.a);
                cont = if (((ins.extra >> 31) & 1) != 0)
                    (if (((ins.extra >> 14) & 1) != 0) next_u >= bound_u else next_u > bound_u)
                else
                    (if (((ins.extra >> 14) & 1) != 0) next_u <= bound_u else next_u < bound_u);
            } else {
                const next_v = rI32(scalars, ins.dst) +% @as(i32, @as(i16, @bitCast(ins.b)));
                scalars[ins.dst] = @as(u32, @bitCast(next_v));
                const bound_v = rI32(scalars, ins.a);
                cont = if (((ins.extra >> 31) & 1) != 0)
                    (if (((ins.extra >> 14) & 1) != 0) next_v >= bound_v else next_v > bound_v)
                else
                    (if (((ins.extra >> 14) & 1) != 0) next_v <= bound_v else next_v < bound_v);
            }
            if (fs.fuel_enabled and ((ins.extra >> 15) & 1) != 0) {
                if (fuel_rem == 0) { const __rv = helpers.trapAndUnwindCtx(self, fs, fuel_rem, pcFromIp(ip, fs.ops_base), fs.blk_start, phys_ops, .fuel); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; }
                fuel_rem -= 1;
            }
            phys_ops += fs.blk_cost;
            const tgt: usize = if (cont) @intCast(ins.imm32) else @intCast((ins.extra >> 16) & 0x3FFF);
            const next_blk = fs.blocks[tgt];
            if (phys_ops + next_blk.phys_cost > fs.phys_limit) { fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(tgt); { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS => {
            const ins = ip[0];
            const is_u32 = ((ins.extra >> 30) & 1) != 0;
            var cont = false;
            if (is_u32) {
                const next_u = rU32(scalars, ins.dst) +% @as(u32, @intCast(@as(i32, @as(i16, @bitCast(ins.b)))));
                scalars[ins.dst] = next_u;
                const bound_u: u32 = ins.a;
                cont = if (((ins.extra >> 31) & 1) != 0)
                    (if (((ins.extra >> 14) & 1) != 0) next_u >= bound_u else next_u > bound_u)
                else
                    (if (((ins.extra >> 14) & 1) != 0) next_u <= bound_u else next_u < bound_u);
            } else {
                const next_v = rI32(scalars, ins.dst) +% @as(i32, @as(i16, @bitCast(ins.b)));
                scalars[ins.dst] = @as(u32, @bitCast(next_v));
                const bound_v: i32 = @as(i16, @bitCast(ins.a));
                cont = if (((ins.extra >> 31) & 1) != 0)
                    (if (((ins.extra >> 14) & 1) != 0) next_v >= bound_v else next_v > bound_v)
                else
                    (if (((ins.extra >> 14) & 1) != 0) next_v <= bound_v else next_v < bound_v);
            }
            if (fs.fuel_enabled and ((ins.extra >> 15) & 1) != 0) {
                if (fuel_rem == 0) { const __rv = helpers.trapAndUnwindCtx(self, fs, fuel_rem, pcFromIp(ip, fs.ops_base), fs.blk_start, phys_ops, .fuel); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; }
                fuel_rem -= 1;
            }
            phys_ops += fs.blk_cost;
            const tgt: usize = if (cont) @intCast(ins.imm32) else @intCast((ins.extra >> 16) & 0x3FFF);
            const next_blk = fs.blocks[tgt];
            if (phys_ops + next_blk.phys_cost > fs.phys_limit) { fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(tgt); { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        regtypes.OP_MACRO_ARITH_I32_SS => {
            const ins = ip[0];
            const res = helpers.evalMacroArithI32Fast(scalars, ins) orelse { const __rv = helpers.trapAndUnwindCtx(self, fs, fuel_rem, pcFromIp(ip, fs.ops_base), fs.blk_start, phys_ops, .shift_count); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; };
            scalars[ins.dst] = @as(u32, @bitCast(res));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },

        // --- Standard Scalar, Bitwise & Control Flow Opcodes ---
        @intFromEnum(Op.nop) => { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.fuel) => {
            if (fs.fuel_enabled) {
                if (fuel_rem == 0) { const __rv = helpers.trapAndUnwindCtx(self, fs, fuel_rem, pcFromIp(ip, fs.ops_base), fs.blk_start, phys_ops, .fuel); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; }
                fuel_rem -= 1;
            }
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.const_i32) => { writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0].dst, .i32, @as(u32, @bitCast(ip[0].imm32))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.const_u32) => { writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0].dst, .u32, @as(u32, @bitCast(ip[0].imm32))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.const_bool) => { writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0].dst, .bool, if (ip[0].imm32 != 0) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.const_undef) => { writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0].dst, .@"undefined", 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.const_null) => { writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0].dst, .@"null", 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.const_f32) => { writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0].dst, .f32, @as(u32, @bitCast(ip[0].imm32))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.const_f64) => { writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0].dst, .f64, fs.const_f64[@intCast(ip[0].imm32)]); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.mov) => {
            const ins = ip[0];
            scalars[ins.dst] = scalars[ins.a];
            fs.tags[ins.dst] = fs.tags[ins.a];
            if (!fs.cur_pure and fs.cur_mask.isSet(ins.dst)) fs.refs[ins.dst] = if (fs.cur_mask.isSet(ins.a)) fs.refs[ins.a] else null;
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.assert_non_null) => {
            const ins = ip[0];
            const t = fs.tags[ins.a];
            if (t == .@"undefined" or t == .@"null") { const __rv = helpers.trapAndUnwindCtx(self, fs, fuel_rem, pcFromIp(ip, fs.ops_base), fs.blk_start, phys_ops, .narrow); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; }
            scalars[ins.dst] = scalars[ins.a];
            fs.tags[ins.dst] = t;
            if (!fs.cur_pure and fs.cur_mask.isSet(ins.dst)) fs.refs[ins.dst] = if (fs.cur_mask.isSet(ins.a)) fs.refs[ins.a] else null;
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.add_i32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) +% rI32(scalars, ins.b)))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.sub_i32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) -% rI32(scalars, ins.b)))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.mul_i32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) *% rI32(scalars, ins.b)))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.div_i32) => {
            const ins = ip[0];
            const b = rI32(scalars, ins.b);
            if (b == 0) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            const a = rI32(scalars, ins.a);
            const res: i32 = if (a == std.math.minInt(i32) and b == -1) std.math.minInt(i32) else @divTrunc(a, b);
            writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @bitCast(res)));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.rem_i32) => {
            const ins = ip[0];
            const b = rI32(scalars, ins.b);
            if (b == 0) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            const a = rI32(scalars, ins.a);
            const res: i32 = if (a == std.math.minInt(i32) and b == -1) 0 else @rem(a, b);
            writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @bitCast(res)));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.div_u32) => {
            const ins = ip[0];
            const b = rU32(scalars, ins.b);
            if (b == 0) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .u32, rU32(scalars, ins.a) / b);
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.rem_u32) => {
            const ins = ip[0];
            const b = rU32(scalars, ins.b);
            if (b == 0) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .u32, rU32(scalars, ins.a) % b);
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.neg_i32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @bitCast(0 -% rI32(scalars, ins.a)))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.lt_i32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rI32(scalars, ins.a) < rI32(scalars, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.le_i32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rI32(scalars, ins.a) <= rI32(scalars, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.gt_i32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rI32(scalars, ins.a) > rI32(scalars, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.ge_i32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rI32(scalars, ins.a) >= rI32(scalars, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.lt_u32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rU32(scalars, ins.a) < rU32(scalars, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.le_u32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rU32(scalars, ins.a) <= rU32(scalars, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.gt_u32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rU32(scalars, ins.a) > rU32(scalars, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.ge_u32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rU32(scalars, ins.a) >= rU32(scalars, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.bit_and) => { helpers.execBitOpFast(0, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0]); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.bit_or) => { helpers.execBitOpFast(1, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0]); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.bit_xor) => { helpers.execBitOpFast(2, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0]); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.bit_not) => { helpers.execBitNotFast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0]); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.shl_i32) => {
            const ins = ip[0];
            const cnt = rI32(scalars, ins.b);
            if (cnt < 0 or cnt >= (if (ins.imm32 > 0) ins.imm32 else 32)) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) << @as(u5, @intCast(cnt)))));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.shr_i32) => {
            const ins = ip[0];
            const cnt = rI32(scalars, ins.b);
            if (cnt < 0 or cnt >= (if (ins.imm32 > 0) ins.imm32 else 32)) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) >> @as(u5, @intCast(cnt)))));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.ushr_i32) => {
            const ins = ip[0];
            const cnt = rI32(scalars, ins.b);
            if (cnt < 0 or cnt >= (if (ins.imm32 > 0) ins.imm32 else 32)) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @truncate(scalars[ins.a])) >> @as(u5, @intCast(cnt)));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.int_wrap) => {
            const ins = ip[0];
            if (ins.imm32 == -32) {
                writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .u32, @as(u32, @truncate(scalars[ins.a])));
            } else if (ins.imm32 == 32) {
                writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @truncate(scalars[ins.a])));
            } else {
                helpers.execIntWrapFast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins);
            }
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.conv_scalar) => {
            const ins = ip[0];
            if (ins.extra == regtypes.CONV_EXTRA_STATIC_I32_TO_U32) {
                const iv = rI32(scalars, ins.a);
                if (iv >= 0) {
                    scalars[ins.dst] = @as(u32, @bitCast(iv));
                    ip += 1;
                    { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                }
                { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            switch (ins.imm32) {
                @intFromEnum(bc.ConvCode.wrap_to_i32) => {
                    const bits: u32 = @truncate(scalars[ins.a]);
                    if (ins.extra != 0) scalars[ins.dst] = bits else writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, bits);
                    ip += 1;
                    { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                },
                @intFromEnum(bc.ConvCode.wrap_to_u32) => {
                    const bits: u32 = @truncate(scalars[ins.a]);
                    if (ins.extra != 0) scalars[ins.dst] = bits else writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .u32, bits);
                    ip += 1;
                    { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                },
                @intFromEnum(bc.ConvCode.checked_to_u32) => {
                    const st = fs.tags[ins.a];
                    if (st == .i32) {
                        const iv = rI32(scalars, ins.a);
                        if (iv >= 0) {
                            const bits: u32 = @bitCast(iv);
                            if (ins.extra != 0) scalars[ins.dst] = bits else writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .u32, bits);
                            ip += 1;
                            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                        }
                    } else if (st == .u32) {
                        const bits = rU32(scalars, ins.a);
                        if (ins.extra != 0) scalars[ins.dst] = bits else writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .u32, bits);
                        ip += 1;
                        { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                    }
                },
                @intFromEnum(bc.ConvCode.checked_to_i32) => {
                    const st = fs.tags[ins.a];
                    if (st == .i32) {
                        const bits: u32 = @truncate(scalars[ins.a]);
                        if (ins.extra != 0) scalars[ins.dst] = bits else writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, bits);
                        ip += 1;
                        { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                    } else if (st == .u32) {
                        const uv = rU32(scalars, ins.a);
                        if (uv <= 0x7FFF_FFFF) {
                            if (ins.extra != 0) scalars[ins.dst] = uv else writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, uv);
                            ip += 1;
                            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                        }
                    }
                },
                else => {},
            }
            if (helpers.execConvScalarFast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins)) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.f32_round) => {
            @setFloatMode(.strict);
            const ins = ip[0];
            const f: f32 = @floatCast(rF64(scalars, fs.tags, ins.a));
            writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .f32, if (std.math.isNan(f)) types.CANON_NAN_F32 else @as(u32, @bitCast(f)));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.math_binary) => {
            const ins = ip[0];
            if (ins.imm32 == @intFromEnum(bc.MathBinaryOp.imul)) {
                writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) *% rI32(scalars, ins.b))));
                ip += 1;
                { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.math_unary) => { if (helpers.execMathUnaryFast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.add_dyn) => { if (helpers.execDynArithFast(0, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.sub_dyn) => { if (helpers.execDynArithFast(1, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.mul_dyn) => { if (helpers.execDynArithFast(2, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.div_dyn) => { if (helpers.execDynDivRemFast(false, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.rem_dyn) => { if (helpers.execDynDivRemFast(true, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.lt_dyn) => { if (helpers.execDynCmpFast(0, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.le_dyn) => { if (helpers.execDynCmpFast(1, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.gt_dyn) => { if (helpers.execDynCmpFast(2, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.ge_dyn) => { if (helpers.execDynCmpFast(3, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.neg_f32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .f32, numeric_ops.strictNegF32(rF32(scalars, ins.a))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.add_f32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .f32, numeric_ops.strictAddF32(rF32(scalars, ins.a), rF32(scalars, ins.b))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.sub_f32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .f32, numeric_ops.strictSubF32(rF32(scalars, ins.a), rF32(scalars, ins.b))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.mul_f32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .f32, numeric_ops.strictMulF32(rF32(scalars, ins.a), rF32(scalars, ins.b))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.div_f32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .f32, numeric_ops.strictDivF32(rF32(scalars, ins.a), rF32(scalars, ins.b))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.lt_f32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rF32(scalars, ins.a) < rF32(scalars, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.le_f32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rF32(scalars, ins.a) <= rF32(scalars, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.gt_f32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rF32(scalars, ins.a) > rF32(scalars, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.ge_f32) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rF32(scalars, ins.a) >= rF32(scalars, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.add_f64) => { @setFloatMode(.strict); const ins = ip[0]; fs.tags[ins.dst] = .f64; if (!fs.cur_pure and fs.cur_mask.isSet(ins.dst)) fs.refs[ins.dst] = null; helpers.storeStrictF64(scalars, ins.dst, rF64(scalars, fs.tags, ins.a) + rF64(scalars, fs.tags, ins.b)); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.sub_f64) => { @setFloatMode(.strict); const ins = ip[0]; fs.tags[ins.dst] = .f64; if (!fs.cur_pure and fs.cur_mask.isSet(ins.dst)) fs.refs[ins.dst] = null; helpers.storeStrictF64(scalars, ins.dst, rF64(scalars, fs.tags, ins.a) - rF64(scalars, fs.tags, ins.b)); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.mul_f64) => { @setFloatMode(.strict); const ins = ip[0]; fs.tags[ins.dst] = .f64; if (!fs.cur_pure and fs.cur_mask.isSet(ins.dst)) fs.refs[ins.dst] = null; helpers.storeStrictF64(scalars, ins.dst, rF64(scalars, fs.tags, ins.a) * rF64(scalars, fs.tags, ins.b)); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.div_f64) => { @setFloatMode(.strict); const ins = ip[0]; fs.tags[ins.dst] = .f64; if (!fs.cur_pure and fs.cur_mask.isSet(ins.dst)) fs.refs[ins.dst] = null; helpers.storeStrictF64(scalars, ins.dst, rF64(scalars, fs.tags, ins.a) / rF64(scalars, fs.tags, ins.b)); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.neg_f64) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .f64, numeric_ops.strictNegF64(rF64(scalars, fs.tags, ins.a))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.lt_f64) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rF64(scalars, fs.tags, ins.a) < rF64(scalars, fs.tags, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.le_f64) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rF64(scalars, fs.tags, ins.a) <= rF64(scalars, fs.tags, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.gt_f64) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rF64(scalars, fs.tags, ins.a) > rF64(scalars, fs.tags, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.ge_f64) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (rF64(scalars, fs.tags, ins.a) >= rF64(scalars, fs.tags, ins.b)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.bool_not) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (scalars[ins.a] == 0) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.strict_eq) => { const ins = ip[0]; writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (helpers.evalStrictEqFast(scalars, fs.refs, fs.tags, ins)) 1 else 0); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.br) => {
            const tgt: usize = @intCast(ip[0].imm32);
            phys_ops += fs.blk_cost;
            const next_blk = fs.blocks[tgt];
            if (phys_ops + next_blk.phys_cost > fs.phys_limit) { fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(tgt); { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.cond_br) => {
            const ins = ip[0];
            phys_ops += fs.blk_cost;
            const tgt: usize = if (scalars[ins.a] != 0) @intCast(ins.imm32) else pcFromIp(ip, fs.ops_base) + 1;
            const next_blk = fs.blocks[tgt];
            if (phys_ops + next_blk.phys_cost > fs.phys_limit) { fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(tgt); { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.ret) => {
            const ins = ip[0];
            phys_ops += fs.blk_cost;
            fs.ret_val = if (ins.a == 0xFFFF) TypedVal.undef() else toTypedInline(scalars, fs.refs, fs.tags, ins.a);
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_RETURN], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },

        // --- Inlined Object Field, Array, Span & Global Fast Paths ---
        @intFromEnum(Op.field_get) => { if (helpers.execFieldGetFast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.field_set) => { if (helpers.execFieldSetFast(self, scalars, fs.refs, fs.tags, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.new_obj) => { if (helpers.execNewObjFast(self, fs.cur_mod, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.array_new) => { if (helpers.execArrayNewFast(self, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.mark_uninit) => {
            const ins = ip[0];
            if (fs.tags[ins.a].isManagedRef()) if (fs.refs[ins.a]) |obj| if (obj.scalars.len > 0) { obj.scalars[0] |= 1; };
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.mark_init) => {
            const ins = ip[0];
            if (fs.tags[ins.a].isManagedRef()) if (fs.refs[ins.a]) |obj| if (obj.scalars.len > 0) { obj.scalars[0] &= ~@as(u64, 1); };
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.check_init) => {
            const ins = ip[0];
            if (fs.tags[ins.a].isManagedRef()) {
                if (fs.refs[ins.a]) |obj| {
                    if (obj.scalars.len == 0 or (obj.scalars[0] & 1) == 0) {
                        ip += 1;
                        { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                    }
                }
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.get_type_id) => {
            const ins = ip[0];
            if (fs.tags[ins.a].isManagedRef()) {
                if (fs.refs[ins.a]) |obj| { writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @truncate(obj.type_id))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.instanceof_op) => {
            const ins = ip[0];
            const is_inst = if (ins.imm32 == -1)
                (fs.tags[ins.a] == .map and fs.refs[ins.a] != null)
            else if (ins.imm32 == -2)
                (fs.tags[ins.a] == .set and fs.refs[ins.a] != null)
            else
                (fs.tags[ins.a] == .ref and fs.refs[ins.a] != null and fs.refs[ins.a].?.type_id == @as(u32, @bitCast(ins.imm32)));
            writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (is_inst) 1 else 0);
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.array_len) => {
            const ins = ip[0];
            if (fs.tags[ins.a] == .array) {
                if (fs.refs[ins.a]) |obj| if (obj.kind == .array_backing) { writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .u32, obj.aux_u32); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } };
            } else if (fs.tags[ins.a] == .span) {
                if (fs.refs[ins.a]) |sp| if (sp.kind == .span_obj and sp.scalars.len >= 2 and (sp.scalars[1] & 1) != 0) { writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .u32, @as(u32, @truncate(sp.scalars[0] >> 32))); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } };
            } else if (helpers.execScratchSpanLenFast(self, fs.active_arena, fs.sc_epoch, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.a, ins.dst)) {
                ip += 1;
                { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.array_get) => { const ins = ip[0]; if (helpers.execArrayGetFast(self, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.a, rI32(scalars, ins.b), ins.b, ins.dst)) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.array_set) => { if (helpers.execArraySetFast(self, scalars, fs.refs, fs.tags, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.array_push) => { if (helpers.execArrayPushFast(self, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.array_pop) => { if (helpers.execArrayPopFast(self, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.span_set) => { if (helpers.execSpanSetFast(self, scalars, fs.refs, fs.tags, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.scratch_mark) => {
            const gen = fs.active_arena.markGen() catch { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; };
            writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0].dst, .u64, gen);
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.scratch_rewind) => {
            const ins = ip[0];
            const t = fs.tags[ins.a];
            if (t == .u64 or t == .i64 or t == .u32 or t == .i32) {
                const gen: u64 = switch (t) {
                    .u64, .i64 => scalars[ins.a],
                    .u32 => @as(u32, @truncate(scalars[ins.a])),
                    else => @bitCast(@as(i64, rI32(scalars, ins.a))),
                };
                fs.active_arena.rewindToMarkGen(gen) catch { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; };
                fs.sc_epoch = fs.active_arena.rewind_epoch ^ @intFromPtr(fs.active_arena);
                ip += 1;
                { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.scratch_alloc_span) => {
            const ins = ip[0];
            const lt = fs.tags[ins.a];
            if (lt == .u32 or lt == .i32) {
                const li = rI32(scalars, ins.a);
                if (lt == .u32 or li >= 0) {
                    const handle = fs.active_arena.allocScratchHandle(@truncate(ins.b), @bitCast(li), ins.imm32 != 0) catch { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; };
                    writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .scratch_span, handle);
                    ip += 1;
                    { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                }
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.scratch_span_len) => { const ins = ip[0]; if (helpers.execScratchSpanLenFast(self, fs.active_arena, fs.sc_epoch, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.a, ins.dst)) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.scratch_span_get) => {
            const ins = ip[0];
            if (helpers.execScratchSpanGetEpochFast(self, fs.active_arena, fs.sc_epoch, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins)) {
                ip += 1;
                { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            if ((ins.extra & (super_mod.SCRATCH_GET_EXTRA_CONST_IDX | super_mod.SCRATCH_GET_EXTRA_FUSED_IDX)) != 0) {
                const cur_pc = pcFromIp(ip, fs.ops_base);
                phys_ops += predecode.prefixPhysCost(fs.cur_func.predecoded.fused_stream, fs.blk_start, cur_pc, 0);
                fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(cur_pc);
                { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.scratch_span_set) => {
            const ins = ip[0];
            if (helpers.execScratchSpanSetEpochFast(self, fs.active_arena, fs.sc_epoch, scalars, fs.tags, ins)) {
                ip += 1;
                { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            if (ins.extra != 0) {
                const cur_pc = pcFromIp(ip, fs.ops_base);
                phys_ops += predecode.prefixPhysCost(fs.cur_func.predecoded.fused_stream, fs.blk_start, cur_pc, 0);
                fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(cur_pc);
                { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.vec_op) => { if (helpers.execVec2fOpFast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.vec_field_get) => { if (helpers.execVec2fFieldGetFast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.byte_op) => { if (helpers.execByteOpFast(self, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.str_len) => {
            const ins = ip[0];
            if (fs.tags[ins.a] == .string) if (fs.refs[ins.a]) |sobj| if (sobj.kind == .string_obj) { writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, sobj.aux_u32); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } };
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.str_char_code_at) => {
            const ins = ip[0];
            if (fs.tags[ins.a] == .string) if (fs.refs[ins.a]) |sobj| if (sobj.kind == .string_obj and sobj.bytes.len == sobj.aux_u32) {
                const idx_i = rI32(scalars, ins.b);
                if (idx_i >= 0 and @as(usize, @intCast(idx_i)) < sobj.bytes.len) {
                    writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, sobj.bytes[@intCast(idx_i)]);
                    ip += 1;
                    { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                }
            };
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.str_view) => {
            const ins = ip[0];
            if (ins.imm32 == 0 and fs.tags[ins.a] == .string) {
                if (fs.refs[ins.a]) |sobj| {
                    if (sobj.kind == .string_obj and (sobj.bytes.len == sobj.aux_u32 or sobj.aux_u32_2 == 1)) {
                        scalars[ins.dst] = sobj.id;
                        fs.tags[ins.dst] = .string;
                        if (!fs.cur_pure and fs.cur_mask.isSet(ins.dst)) fs.refs[ins.dst] = sobj;
                        ip += 1;
                        { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                    }
                }
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.str_view_len) => {
            const ins = ip[0];
            if (fs.tags[ins.a] == .string) if (fs.refs[ins.a]) |sobj| if (sobj.kind == .string_obj) { writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .u32, @intCast(sobj.bytes.len)); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } };
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.str_view_byte_at) => {
            const ins = ip[0];
            if (fs.tags[ins.a] == .string) if (fs.refs[ins.a]) |sobj| if (sobj.kind == .string_obj) {
                const idx_i = rI32(scalars, ins.b);
                if (idx_i >= 0 and @as(usize, @intCast(idx_i)) < sobj.bytes.len) {
                    writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .u32, sobj.bytes[@intCast(idx_i)]);
                    ip += 1;
                    { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                }
            };
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.env_get) => { if (helpers.execEnvGetFast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.env_set) => { if (helpers.execEnvSetFast(self, scalars, fs.refs, fs.tags, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.map_get) => { if (helpers.execMapGetFast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.map_has) => { if (helpers.execMapHasFast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.map_size) => { const ins = ip[0]; if (fs.tags[ins.a] == .map) if (fs.refs[ins.a]) |m| if (m.kind == .map_obj) { writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, m.aux_u32); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }; { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.set_has) => { if (helpers.execSetHasFast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.set_size) => { const ins = ip[0]; if (fs.tags[ins.a] == .set) if (fs.refs[ins.a]) |s| if (s.kind == .set_obj) { writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, s.aux_u32); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }; { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.super_span_get_const) => { const ins = ip[0]; if (helpers.execArrayGetFast(self, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.a, ins.imm32, null, ins.dst)) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.super_span_get_add) => { if (helpers.execSuperSpanGetAddFast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.super_field_get_ic_arith) => { if (helpers.execSuperFieldGetIcArithFast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.super_field_inc_ic) => { if (helpers.execSuperFieldIncIcFast(self, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } } { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.global_get) => {
            const ins = ip[0];
            if (self.shared_globals == null and self.global_init[@intCast(ins.imm32)]) {
                const gv = self.globals[@intCast(ins.imm32)];
                if (gv.tag.isManagedRef()) {
                    if (gv.obj_ptr) |child| { scalars[ins.dst] = child.id; fs.refs[ins.dst] = child; fs.tags[ins.dst] = gv.tag; } else writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, gv.tag, 0);
                } else writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, gv.tag, gv.payload);
                ip += 1;
                { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.global_set) => {
            const ins = ip[0];
            if (self.shared_globals == null) {
                self.globals[@intCast(ins.imm32)] = toTypedInline(scalars, fs.refs, fs.tags, ins.a);
                self.global_init[@intCast(ins.imm32)] = true;
                ip += 1;
                { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },

        // --- Non-Recursive Calls, Per-Call-Site Vtable IC, and Exceptions ---
        @intFromEnum(Op.call_direct), @intFromEnum(Op.call_method), @intFromEnum(Op.call_hot) => {
            const ins = ip[0];
            if (self.hot_dispatch_hook == null and fs.cur_mod == self.mod and ins.imm32 >= 0) {
                const target_idx: u32 = @intCast(ins.imm32);
                if (target_idx < self.mod.functions.len and self.code_version_epoch == 1) {
                    fs.callee_mod = self.mod;
                    fs.callee_idx = target_idx;
                    fs.hot_slot = 0xFFFF_FFFF;
                    fs.arg_base = ins.a;
                    fs.argc = ins.b;
                    fs.dst = ins.dst;
                    fs.overlap = (ins.extra & regtypes.CALL_FLAG_OVERLAP_OK) != 0;
                    fs.prepend_env = false;
                    fs.env_obj = null;
                    { @call(TAIL_MOD, DISPATCH_TABLE[STATE_CALL_PUSH], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                } else if (target_idx < self.hot_slots.len) {
                    const entry = self.hot_slots[target_idx].current;
                    if (entry.tier == .base_bytecode or entry.tier == .patch_bytecode) {
                        fs.callee_mod = if (entry.tier == .base_bytecode) self.mod else entry.patch_mod.?;
                        fs.callee_idx = if (entry.tier == .base_bytecode) target_idx else entry.patch_fn_idx;
                        fs.hot_slot = target_idx;
                        fs.arg_base = ins.a;
                        fs.argc = ins.b;
                        fs.dst = ins.dst;
                        fs.overlap = (entry.tier == .base_bytecode) and ((ins.extra & regtypes.CALL_FLAG_OVERLAP_OK) != 0);
                        fs.prepend_env = false;
                        fs.env_obj = null;
                        { @call(TAIL_MOD, DISPATCH_TABLE[STATE_CALL_PUSH], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                    }
                }
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.call_vtable) => {
            const ins = ip[0];
            if (self.hot_dispatch_hook == null and fs.cur_mod == self.mod) {
                if (!fs.tags[ins.a].isManagedRef()) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                const recv = fs.refs[ins.a] orelse { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; };
                if (fs.cur_fn_idx >= self.call_frames.fn_ic_base.len) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                const ic_idx = self.call_frames.fn_ic_base[fs.cur_fn_idx] + ins.extra;
                if (ic_idx >= self.call_frames.vtable_ics.len) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                const ic = &self.call_frames.vtable_ics[ic_idx];
                const target_idx: u32 = ic.lookupFast(self.code_version_epoch, recv.type_id) orelse
                    call_frames_mod.tryResolveVtableFast(self, fs.cur_mod, recv, @intCast(ins.imm32), ic) orelse
                    (helpers.resolveVtableMissCold(self, fs, fuel_rem, pcFromIp(ip, fs.ops_base), fs.blk_start, phys_ops, recv, @intCast(ins.imm32), ic) orelse { const __rv = TypedVal.undef(); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; });
                if (self.code_version_epoch == 1) {
                    fs.callee_mod = self.mod;
                    fs.callee_idx = target_idx;
                    fs.hot_slot = 0xFFFF_FFFF;
                    fs.arg_base = ins.a;
                    fs.argc = ins.b;
                    fs.dst = ins.dst;
                    fs.overlap = false;
                    fs.prepend_env = false;
                    fs.env_obj = null;
                    { @call(TAIL_MOD, DISPATCH_TABLE[STATE_CALL_PUSH], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                } else if (target_idx < self.hot_slots.len) {
                    const entry = self.hot_slots[target_idx].current;
                    if (entry.tier == .base_bytecode or entry.tier == .patch_bytecode) {
                        fs.callee_mod = if (entry.tier == .base_bytecode) self.mod else entry.patch_mod.?;
                        fs.callee_idx = if (entry.tier == .base_bytecode) target_idx else entry.patch_fn_idx;
                        fs.hot_slot = target_idx;
                        fs.arg_base = ins.a;
                        fs.argc = ins.b;
                        fs.dst = ins.dst;
                        fs.overlap = false;
                        fs.prepend_env = false;
                        fs.env_obj = null;
                        { @call(TAIL_MOD, DISPATCH_TABLE[STATE_CALL_PUSH], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                    }
                }
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.call_indirect) => {
            const ins = ip[0];
            if (self.hot_dispatch_hook == null and fs.cur_mod == self.mod and self.code_version_epoch == 1 and fs.tags[ins.a] == .closure) {
                if (fs.refs[ins.a]) |cl_obj| if (cl_obj.kind == .closure_obj and cl_obj.scalars.len >= 2 and cl_obj.scalars[1] == @intFromPtr(self.mod) and cl_obj.aux_u32 < self.mod.functions.len) {
                    fs.callee_mod = self.mod;
                    fs.callee_idx = cl_obj.aux_u32;
                    fs.hot_slot = 0xFFFF_FFFF;
                    fs.arg_base = ins.a + 1;
                    fs.argc = ins.b;
                    fs.dst = ins.dst;
                    fs.overlap = false;
                    fs.prepend_env = self.mod.functions[cl_obj.aux_u32].param_count == ins.b + 1;
                    fs.env_obj = if (cl_obj.edges.len > 0) cl_obj.edges[0] else null;
                    { @call(TAIL_MOD, DISPATCH_TABLE[STATE_CALL_PUSH], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                };
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.throw_exc) => {
            phys_ops += fs.blk_cost;
            self.exc_active = true;
            self.exc_val = toTypedInline(scalars, fs.refs, fs.tags, ip[0].a);
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_UNWIND], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.catch_take) => {
            const ins = ip[0];
            const ev = self.exc_val;
            if (ev.tag.isManagedRef()) {
                if (ev.obj_ptr) |child| { scalars[ins.dst] = child.id; fs.refs[ins.dst] = child; fs.tags[ins.dst] = ev.tag; } else writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, ev.tag, 0);
            } else writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, ev.tag, ev.payload);
            self.exc_active = false;
            self.exc_val = TypedVal.undef();
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },

        // --- Superinstructions, Guards & Macros ---
        @intFromEnum(Op.super_add_i32_imm), @intFromEnum(Op.super_inc_local_i32) => {
            const ins = ip[0];
            const res = rI32(scalars, ins.a) +% ins.imm32;
            if ((ins.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0 and res < 0) {
                const cur_pc = pcFromIp(ip, fs.ops_base);
                phys_ops += predecode.prefixPhysCost(fs.cur_func.predecoded.fused_stream, fs.blk_start, cur_pc, 0);
                fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(cur_pc);
                { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            const out_tag: ValTag = if ((ins.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) .u32 else .i32;
            writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, out_tag, @as(u32, @bitCast(res)));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.super_sub_mul_i32_imm) => {
            const ins = ip[0];
            const av = rI32(scalars, ins.a);
            const res = switch (ins.extra & 3) { 0 => av -% ins.imm32, 1 => ins.imm32 -% av, else => av *% ins.imm32 };
            if ((ins.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0 and res < 0) {
                const cur_pc = pcFromIp(ip, fs.ops_base);
                phys_ops += predecode.prefixPhysCost(fs.cur_func.predecoded.fused_stream, fs.blk_start, cur_pc, 0);
                fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(cur_pc);
                { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            const out_tag: ValTag = if ((ins.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) .u32 else .i32;
            writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, out_tag, @as(u32, @bitCast(res)));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.super_arith2) => { helpers.execSuperArith2Dyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0]); ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } },
        @intFromEnum(Op.super_local_arith_mov) => {
            const ins = ip[0];
            if (!helpers.execSuperLocalArithMovDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins)) {
                const cur_pc = pcFromIp(ip, fs.ops_base);
                phys_ops += predecode.prefixPhysCost(fs.cur_func.predecoded.fused_stream, fs.blk_start, cur_pc, 0);
                fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(cur_pc);
                { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.super_br_if_lt_i32) => {
            const ins = ip[0];
            const cond = rI32(scalars, ins.a) < rI32(scalars, ins.b);
            if (ins.dst != 0xFFFF) writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (cond) 1 else 0);
            phys_ops += fs.blk_cost;
            const tgt: usize = if (cond) @intCast(ins.imm32) else pcFromIp(ip, fs.ops_base) + 1;
            const next_blk = fs.blocks[tgt];
            if (phys_ops + next_blk.phys_cost > fs.phys_limit) { fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(tgt); { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp) => {
            const ins = ip[0];
            if (ins.op == @intFromEnum(Op.super_fuel_br_if_cmp) and fs.fuel_enabled) {
                if (fuel_rem == 0) { const __rv = helpers.trapAndUnwindCtx(self, fs, fuel_rem, pcFromIp(ip, fs.ops_base), fs.blk_start, phys_ops, .fuel); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; }
                fuel_rem -= 1;
            }
            const cond = helpers.evalCmpExtra(ins.extra, scalars, fs.refs, fs.tags, ins.a, ins.b);
            if (ins.dst != 0xFFFF) writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .bool, if (cond) 1 else 0);
            const take = if (((ins.extra >> 8) & 1) != 0) !cond else cond;
            phys_ops += fs.blk_cost;
            const tgt: usize = if (take) @intCast(ins.imm32) else pcFromIp(ip, fs.ops_base) + 1;
            const next_blk = fs.blocks[tgt];
            if (phys_ops + next_blk.phys_cost > fs.phys_limit) { fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(tgt); { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.super_br_if_eq_imm) => {
            const ins = ip[0];
            const eq = if ((ins.extra & 1) != 0)
                (fs.tags[ins.a] == .@"null")
            else if ((ins.extra & 4) != 0)
                (fs.tags[ins.a] == .u32 and rU32(scalars, ins.a) == ins.b)
            else
                (fs.tags[ins.a] == .i32 and rI32(scalars, ins.a) == @as(i32, @as(i16, @bitCast(ins.b))));
            const take = if ((ins.extra & 2) != 0) !eq else eq;
            phys_ops += fs.blk_cost;
            const tgt: usize = if (take) @intCast(ins.imm32) else pcFromIp(ip, fs.ops_base) + 1;
            const next_blk = fs.blocks[tgt];
            if (phys_ops + next_blk.phys_cost > fs.phys_limit) { fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(tgt); { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.super_for_inc_imm_backedge) => {
            const ins = ip[0];
            const is_u32 = ((ins.extra >> 30) & 1) != 0;
            var cont: bool = false;
            if (is_u32) {
                const next_u = rU32(scalars, ins.dst) +% @as(u32, @intCast(@as(i32, @as(i16, @bitCast(ins.b)))));
                writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .u32, next_u);
                const bound_u: u32 = ins.a;
                cont = if (((ins.extra >> 31) & 1) != 0)
                    (if (((ins.extra >> 14) & 1) != 0) next_u >= bound_u else next_u > bound_u)
                else
                    (if (((ins.extra >> 14) & 1) != 0) next_u <= bound_u else next_u < bound_u);
            } else {
                const next_v = rI32(scalars, ins.dst) +% @as(i32, @as(i16, @bitCast(ins.b)));
                writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @bitCast(next_v)));
                const bound_v: i32 = @as(i16, @bitCast(ins.a));
                cont = if (((ins.extra >> 31) & 1) != 0)
                    (if (((ins.extra >> 14) & 1) != 0) next_v >= bound_v else next_v > bound_v)
                else
                    (if (((ins.extra >> 14) & 1) != 0) next_v <= bound_v else next_v < bound_v);
            }
            if (fs.fuel_enabled and ((ins.extra >> 15) & 1) != 0) {
                if (fuel_rem == 0) { const __rv = helpers.trapAndUnwindCtx(self, fs, fuel_rem, pcFromIp(ip, fs.ops_base), fs.blk_start, phys_ops, .fuel); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; }
                fuel_rem -= 1;
            }
            phys_ops += fs.blk_cost;
            const tgt: usize = if (cont) @intCast(ins.imm32) else @intCast((ins.extra >> 16) & 0x3FFF);
            const next_blk = fs.blocks[tgt];
            if (phys_ops + next_blk.phys_cost > fs.phys_limit) { fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(tgt); { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.super_for_inc_lt_backedge) => {
            const ins = ip[0];
            const is_u32 = ((ins.extra >> 30) & 1) != 0;
            var cont: bool = false;
            if (is_u32) {
                const tg = fs.tags[ins.dst];
                if (tg != .u32 and tg != .i32) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                const next_u = rU32(scalars, ins.dst) +% @as(u32, @intCast(@as(i32, @as(i16, @bitCast(ins.b)))));
                writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .u32, next_u);
                const bound_u = rU32(scalars, ins.a);
                cont = if (((ins.extra >> 31) & 1) != 0)
                    (if (((ins.extra >> 14) & 1) != 0) next_u >= bound_u else next_u > bound_u)
                else
                    (if (((ins.extra >> 14) & 1) != 0) next_u <= bound_u else next_u < bound_u);
            } else {
                const next_v = rI32(scalars, ins.dst) +% @as(i32, @as(i16, @bitCast(ins.b)));
                writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @bitCast(next_v)));
                const bound_v = rI32(scalars, ins.a);
                cont = if (((ins.extra >> 31) & 1) != 0)
                    (if (((ins.extra >> 14) & 1) != 0) next_v >= bound_v else next_v > bound_v)
                else
                    (if (((ins.extra >> 14) & 1) != 0) next_v <= bound_v else next_v < bound_v);
            }
            if (fs.fuel_enabled and ((ins.extra >> 15) & 1) != 0) {
                if (fuel_rem == 0) { const __rv = helpers.trapAndUnwindCtx(self, fs, fuel_rem, pcFromIp(ip, fs.ops_base), fs.blk_start, phys_ops, .fuel); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; }
                fuel_rem -= 1;
            }
            phys_ops += fs.blk_cost;
            const tgt: usize = if (cont) @intCast(ins.imm32) else @intCast((ins.extra >> 16) & 0x3FFF);
            const next_blk = fs.blocks[tgt];
            if (phys_ops + next_blk.phys_cost > fs.phys_limit) { fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(tgt); { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.guard_fn_id) => {
            const ins = ip[0];
            if (ins.b == @intFromEnum(bc.GuardFnMode.val_tag)) {
                if (@intFromEnum(fs.tags[ins.a]) == @as(u8, @truncate(@as(u32, @bitCast(ins.imm32))))) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            } else if (ins.b == @intFromEnum(bc.GuardFnMode.direct_fn_unpatched)) {
                if (self.hot_dispatch_hook == null) {
                    if (self.code_version_epoch == 1) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
                    if (self.resolveLiveCellId(fs.cur_mod, @bitCast(ins.imm32))) |base_idx| {
                        if (base_idx >= self.hot_slots.len or self.hot_slots[base_idx].current.code_version <= 1) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
                    } else { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
                }
            } else if (ins.b == @intFromEnum(bc.GuardFnMode.vtable_type_id)) {
                if (self.hot_dispatch_hook == null and self.code_version_epoch == 1 and fs.tags[ins.a].isManagedRef()) {
                    if (fs.refs[ins.a]) |obj| if (obj.type_id == @as(u64, @as(u32, @bitCast(ins.imm32)))) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } };
                } else if (self.code_version_epoch > 1) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            } else if (ins.b == @intFromEnum(bc.GuardFnMode.closure_fn_id)) {
                if (self.hot_dispatch_hook == null and self.code_version_epoch == 1 and fs.tags[ins.a] == .closure) {
                    if (fs.refs[ins.a]) |cl| if (cl.kind == .closure_obj and cl.aux_u32 == @as(u32, @bitCast(ins.imm32)) and cl.scalars.len >= 2 and cl.scalars[1] == @intFromPtr(fs.cur_mod)) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } };
                } else if (self.code_version_epoch > 1) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            } else { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            phys_ops += predecode.prefixPhysCost(fs.cur_func.predecoded.fused_stream, fs.blk_start, pcFromIp(ip, fs.ops_base), ins.phys_cost);
            _ = self.pgo_deopt.recordDeopt(fs.cur_mod, self.mod, fs.cur_fn_idx, self.limits.pgo_deopt_threshold);
            fs.deopt_orig_pc = ins.extra;
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.guard_shape) => {
            const ins = ip[0];
            if (fs.tags[ins.a].isManagedRef()) {
                if (fs.refs[ins.a]) |obj| {
                    if (obj.type_id == @as(u64, @as(u32, @bitCast(ins.imm32))) and (ins.b == 0 or (1 + 2 * @as(usize, ins.b) <= obj.scalars.len))) {
                        ip += 1;
                        { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                    }
                }
            }
            phys_ops += predecode.prefixPhysCost(fs.cur_func.predecoded.fused_stream, fs.blk_start, pcFromIp(ip, fs.ops_base), ins.phys_cost);
            _ = self.pgo_deopt.recordDeopt(fs.cur_mod, self.mod, fs.cur_fn_idx, self.limits.pgo_deopt_threshold);
            fs.deopt_orig_pc = ins.extra;
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.macro_arith_i32) => {
            const ins = ip[0];
            const res = helpers.evalMacroArithI32Fast(scalars, ins) orelse { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; };
            writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @bitCast(res)));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.macro_arith_f32) => {
            helpers.execMacroArithF32Fast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0]);
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.macro_arith_f64) => {
            helpers.execMacroArithF64Fast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0]);
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.macro_vec_math) => {
            if (helpers.execMacroVecMathFast(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.macro_field_ic) => {
            if (helpers.execMacroFieldIcFast(self, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.macro_array_span) => {
            if (helpers.execMacroArraySpanFast(self, scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ip[0])) { ip += 1; { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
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
                    if (fs.fuel_enabled) {
                        if (fuel_rem == 0) { const __rv = helpers.trapAndUnwindCtx(self, fs, fuel_rem, pcFromIp(ip, fs.ops_base), fs.blk_start, phys_ops, .fuel); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; }
                        fuel_rem -= 1;
                    }
                    const next_v = rI32(scalars, ins.a) +% bc.unpackMacroImm29(ins.imm32);
                    writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.a, .i32, @as(u32, @bitCast(next_v)));
                    break :blk next_v < rI32(scalars, ins.b);
                },
            };
            phys_ops += fs.blk_cost;
            const tgt: usize = if (take) ins.dst else pcFromIp(ip, fs.ops_base) + 1;
            const next_blk = fs.blocks[tgt];
            if (phys_ops + next_blk.phys_cost > fs.phys_limit) { fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(tgt); { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },

        // --- Internal Shared State: Non-Recursive VmCallFrame Push ---
        STATE_CALL_PUSH => {
            const call_pc = pcFromIp(ip, fs.ops_base);
            const callee_func = &fs.callee_mod.functions[fs.callee_idx];
            if (self.pgo_deopt.isPinnedUnfused(fs.callee_mod, self.mod, fs.callee_idx)) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            if (self.depth >= fs.depth_limit) { const __rv = helpers.handleCallDepthTrapCold(self, fs, fuel_rem, call_pc, phys_ops + fs.blk_cost); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; }

            const callee_reg_count: usize = callee_func.reg_count;
            const aligned_count: usize = (callee_reg_count + 1) & ~@as(usize, 1);
            const sp_before = self.reg_file.sp;
            const can_overlap = fs.overlap and !fs.prepend_env and fs.cur_base_sp != OVERFLOW_SP and
                (fs.cur_pure or fs.cur_reg_count <= 64) and
                fs.argc == callee_func.param_count and (fs.cur_base_sp + fs.arg_base + aligned_count <= self.reg_file.scalars.len);
            const callee_base_sp: usize = if (can_overlap) fs.cur_base_sp + fs.arg_base else sp_before;
            if (self.call_frames.sp >= self.call_frames.frames.len or callee_base_sp + aligned_count > self.reg_file.scalars.len) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }

            phys_ops += fs.blk_cost;
            self.reg_file.sp = if (can_overlap) @max(sp_before, (callee_base_sp + callee_reg_count + 1) & ~@as(usize, 1)) else callee_base_sp + aligned_count;
            const c_scalars: [*]u64 = self.reg_file.scalars.ptr + callee_base_sp;
            const c_refs: [*]?*gc_mod.GcObject = self.reg_file.refs.ptr + callee_base_sp;
            const c_tags: [*]ValTag = self.reg_file.tags.ptr + callee_base_sp;

            var entry_ref_mask: u64 = 0;
            var has_high_ref = false;
            var copied: usize = 0;
            if (can_overlap) {
                copied = fs.argc;
                if (!fs.cur_pure) {
                    const tail_start: usize = @as(usize, fs.arg_base) + @as(usize, fs.argc);
                    if (tail_start < 64) {
                        var tw = fs.cur_mask.masks[0] & ((~@as(u64, 0)) << @intCast(tail_start));
                        while (tw != 0) {
                            const b: usize = @ctz(tw);
                            tw &= tw - 1;
                            if (b >= fs.cur_reg_count) break;
                            fs.refs[b] = null;
                        }
                    }
                    const argc_mask: u64 = if (fs.argc == 0) 0 else if (fs.argc >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(fs.argc)) - 1;
                    const pot_refs: u64 = (fs.cur_mask.masks[0] >> @intCast(fs.arg_base)) & argc_mask;
                    if (pot_refs != 0) {
                        const callee_m0 = callee_func.predecoded.may_hold_ref.masks[0];
                        if ((pot_refs & ~callee_m0) != 0) {
                            var mw = pot_refs;
                            while (mw != 0) {
                                const k: usize = @ctz(mw);
                                mw &= mw - 1;
                                if (c_tags[k].isManagedRef() and c_refs[k] != null) {
                                    entry_ref_mask |= (@as(u64, 1) << @intCast(k));
                                }
                            }
                        }
                    }
                }
            } else {
                const pcnt: usize = callee_func.param_count;
                var off: usize = 0;
                if (fs.prepend_env and off < pcnt) {
                    if (fs.env_obj) |env| { c_scalars[0] = env.id; c_refs[0] = env; c_tags[0] = .ref; entry_ref_mask |= 1; } else { c_scalars[0] = 0; c_refs[0] = null; c_tags[0] = .@"null"; }
                    off = 1;
                }
                const n = @min(@as(usize, fs.argc), pcnt -| off);
                if (n > 0) {
                    const src_off: usize = fs.arg_base;
                    if (fs.cur_pure) {
                        for (0..n) |k| { c_scalars[off + k] = scalars[src_off + k]; c_tags[off + k] = fs.tags[src_off + k]; }
                    } else {
                        for (0..n) |k| {
                            const s_i = src_off + k;
                            const d_i = off + k;
                            const tg = fs.tags[s_i];
                            c_scalars[d_i] = scalars[s_i];
                            c_tags[d_i] = tg;
                            if (tg.isManagedRef() and fs.refs[s_i] != null) {
                                c_refs[d_i] = fs.refs[s_i];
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
                if (has_high_ref or (entry_ref_mask & ~callee_func.predecoded.may_hold_ref.masks[0]) != 0) {
                    c_mask_idx = helpers.buildCalleeInlineMask(self, callee_func, c_tags, c_refs, copied, entry_ref_mask, has_high_ref) catch
                        { const __rv = helpers.handleCallOomCold(self, fs, fuel_rem, call_pc, sp_before, c_refs, copied, 0xFFFF); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; };
                }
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
                self.reg_file.frames.append(self.rt.allocator, new_af) catch
                    { const __rv = helpers.handleCallOomCold(self, fs, fuel_rem, call_pc, sp_before, c_refs, copied, c_mask_idx); fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; };
            }

            self.call_frames.frames[self.call_frames.sp] = .{
                .caller_mod = fs.cur_mod, .caller_func = fs.cur_func, .caller_fn_idx = fs.cur_fn_idx,
                .return_ip = ip + 1, .call_pc = @intCast(call_pc), .dst_reg = fs.dst,
                .caller_base_sp = fs.cur_base_sp, .caller_scalars = scalars, .caller_refs = fs.refs, .caller_tags = fs.tags,
                .caller_reg_count = fs.cur_reg_count, .caller_frame_idx = fs.cur_frame_idx, .caller_is_pure_scalar = fs.cur_pure,
                .callee_sp_restore = sp_before, .callee_borrow_mark = self.active_borrows.items.len,
                .callee_byte_view_mark = self.active_byte_views.items.len, .callee_hot_slot = fs.hot_slot,
            };
            self.call_frames.sp += 1;
            self.depth += 1;
            if (fs.hot_slot != 0xFFFF_FFFF) self.hot_slots[fs.hot_slot].active_frames += 1;

            if (fs.callee_mod != fs.cur_mod) {
                fs.cur_mod = fs.callee_mod;
                fs.const_f64 = fs.cur_mod.const_pool_f64.ptr;
            }
            fs.cur_func = callee_func;
            fs.cur_fn_idx = fs.callee_idx;
            fs.ops_base = callee_func.predecoded.fused_stream.ptr;
            fs.blocks = callee_func.predecoded.fused_blocks.ptr;
            fs.cur_base_sp = callee_base_sp;
            fs.cur_frame_idx = new_frame_idx;
            fs.cur_reg_count = callee_func.reg_count;
            scalars = c_scalars;
            fs.refs = c_refs;
            fs.tags = c_tags;
            fs.cur_mask = if (c_mask_idx != 0xFFFF) &self.reg_file.inline_masks.items[c_mask_idx] else &callee_func.predecoded.may_hold_ref;
            fs.cur_pure = c_pure;
            fs.scalars = scalars;
            fs.refs = fs.refs;
            fs.tags = fs.tags;
            fs.cur_mask = fs.cur_mask;
            fs.cur_pure = fs.cur_pure;

            const entry_blk = fs.blocks[0];
            if (phys_ops + entry_blk.phys_cost > fs.phys_limit) { fs.deopt_orig_pc = 0; { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            fs.blk_start = 0;
            fs.blk_cost = entry_blk.phys_cost;
            ip = fs.ops_base;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },

        // --- Internal Shared State: Non-Recursive Frame Return ---
        STATE_RETURN => {
            if (self.call_frames.sp == fs.entry_cf_sp) {
                syncFuel(self, &fs.fuel_snap, fuel_rem);
                self.phys_ops = phys_ops;
                fs.entry_fctx.frame.may_hold_ref = fs.cur_mask;
                fs.entry_fctx.frame.is_pure_scalar = fs.cur_pure;
                { const __rv = fs.ret_val; fs.ret_val = __rv; fs.ret_nb64 = NanBox64.fromTypedVal(__rv); return; }
            }
            const cf = helpers.popCalleeFrame(self, scalars, fs.refs, fs.tags, fs.cur_reg_count, fs.cur_mask, fs.cur_pure);
            if (cf.caller_mod != fs.cur_mod) {
                fs.cur_mod = cf.caller_mod;
                fs.const_f64 = fs.cur_mod.const_pool_f64.ptr;
            }
            fs.cur_func = cf.caller_func;
            fs.cur_fn_idx = cf.caller_fn_idx;
            fs.ops_base = cf.caller_func.predecoded.fused_stream.ptr;
            fs.blocks = cf.caller_func.predecoded.fused_blocks.ptr;
            fs.cur_base_sp = cf.caller_base_sp;
            fs.cur_frame_idx = cf.caller_frame_idx;
            fs.cur_reg_count = cf.caller_reg_count;
            scalars = cf.caller_scalars;
            fs.refs = cf.caller_refs;
            fs.tags = cf.caller_tags;
            const caller_af = &self.reg_file.frames.items[cf.caller_frame_idx];
            fs.cur_mask = self.reg_file.maskPtrFor(caller_af);
            fs.cur_pure = caller_af.is_pure_scalar_frame;

            const rv = fs.ret_val;
            if (cf.caller_func.predecoded.is_static_scalar.isSet(cf.dst_reg) and !rv.tag.isManagedRef()) {
                scalars[cf.dst_reg] = rv.payload;
            } else if (rv.tag.isManagedRef() and rv.obj_ptr != null) {
                if (fs.cur_pure or !fs.cur_mask.isSet(cf.dst_reg)) {
                    fs.cur_mask = self.reg_file.promoteSlotToRefInline(self.rt.allocator, cf.caller_frame_idx, cf.caller_func, cf.dst_reg);
                    fs.cur_pure = false;
                }
                scalars[cf.dst_reg] = rv.obj_ptr.?.id;
                fs.refs[cf.dst_reg] = rv.obj_ptr;
                fs.tags[cf.dst_reg] = rv.tag;
            } else writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, cf.dst_reg, rv.tag, rv.payload);

            fs.scalars = scalars;
            fs.refs = fs.refs;
            fs.tags = fs.tags;
            fs.cur_mask = fs.cur_mask;
            fs.cur_pure = fs.cur_pure;

            const next_pc: usize = @as(usize, cf.call_pc) + 1;
            const next_blk = fs.blocks[next_pc];
            if (phys_ops + next_blk.phys_cost > fs.phys_limit) { fs.deopt_orig_pc = cf.caller_func.predecoded.cold.origPcAt(next_pc); { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; } }
            fs.blk_start = next_pc;
            fs.blk_cost = next_blk.phys_cost;
            ip = cf.return_ip;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },

        @intFromEnum(Op.const_str) => {
            const ins = ip[0];
            if (self.limits.gc_stress_interval == 0 and !self.rt.gc.gc_stress_mode and !fs.cur_pure and fs.cur_mask.isSet(ins.dst)) {
                const units = fs.cur_mod.const_pool_str[@intCast(ins.imm32)];
                if (self.rt.allocStringU16(units)) |sobj| {
                    self.alloc_counter += 1;
                    scalars[ins.dst] = sobj.id;
                    fs.refs[ins.dst] = sobj;
                    fs.tags[ins.dst] = .string;
                    ip += 1;
                    { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                } else |_| {}
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.map_new) => {
            const ins = ip[0];
            if (self.limits.gc_stress_interval == 0 and !self.rt.gc.gc_stress_mode and !fs.cur_pure and fs.cur_mask.isSet(ins.dst)) {
                if (self.rt.allocMap()) |mobj| {
                    self.alloc_counter += 1;
                    scalars[ins.dst] = mobj.id;
                    fs.refs[ins.dst] = mobj;
                    fs.tags[ins.dst] = .map;
                    ip += 1;
                    { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                } else |_| {}
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.set_new) => {
            const ins = ip[0];
            if (self.limits.gc_stress_interval == 0 and !self.rt.gc.gc_stress_mode and !fs.cur_pure and fs.cur_mask.isSet(ins.dst)) {
                if (self.rt.allocSet()) |sobj| {
                    self.alloc_counter += 1;
                    scalars[ins.dst] = sobj.id;
                    fs.refs[ins.dst] = sobj;
                    fs.tags[ins.dst] = .set;
                    ip += 1;
                    { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                } else |_| {}
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.map_set) => {
            const ins = ip[0];
            if (!fs.cur_pure and fs.tags[ins.a] == .map) {
                if (fs.refs[ins.a]) |m_obj| {
                    if (m_obj.kind == .map_obj) {
                        const rf = RegFrame{ .scalars = scalars, .refs = fs.refs, .tags = fs.tags, .len = fs.cur_reg_count, .may_hold_ref = fs.cur_mask, .is_pure_scalar = fs.cur_pure };
                        var m_slot: ?*gc_mod.GcObject = m_obj;
                        if (self.rt.mapSet(&m_slot, rf.toTsfgVal(ins.b), rf.toTsfgVal(ins.dst))) |_| {
                            rf.updateRefPtr(ins.a, m_slot);
                            ip += 1;
                            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                        } else |_| {}
                    }
                }
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.set_add) => {
            const ins = ip[0];
            if (!fs.cur_pure and fs.tags[ins.a] == .set) {
                if (fs.refs[ins.a]) |s_obj| {
                    if (s_obj.kind == .set_obj) {
                        const rf = RegFrame{ .scalars = scalars, .refs = fs.refs, .tags = fs.tags, .len = fs.cur_reg_count, .may_hold_ref = fs.cur_mask, .is_pure_scalar = fs.cur_pure };
                        var s_slot: ?*gc_mod.GcObject = s_obj;
                        if (self.rt.setAdd(&s_slot, rf.toTsfgVal(ins.b))) |_| {
                            rf.updateRefPtr(ins.a, s_slot);
                            ip += 1;
                            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                        } else |_| {}
                    }
                }
            }
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.clone_obj), @intFromEnum(Op.ecs_col_get) => {
            { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.ecs_chunk_len) => {
            const ins = ip[0];
            const cidx = rI32(scalars, ins.a);
            if (cidx < 0 or @as(usize, @intCast(cidx)) >= self.ecs_chunks.items.len) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            const count = self.ecs_chunks.items[@intCast(cidx)].rowCount();
            if (count > std.math.maxInt(i32)) { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            writeDyn(scalars, fs.refs, fs.tags, fs.cur_pure, fs.cur_mask, ins.dst, .i32, @as(u32, @bitCast(@as(i32, @intCast(count)))));
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },
        @intFromEnum(Op.vcol_add_f32),
        @intFromEnum(Op.vcol_sub_f32),
        @intFromEnum(Op.vcol_mul_f32),
        @intFromEnum(Op.vcol_div_f32),
        @intFromEnum(Op.vcol_mul_add_f32),
        @intFromEnum(Op.vcol_scale_add_f32),
        @intFromEnum(Op.vcol_add_i32),
        @intFromEnum(Op.vcol_sub_i32),
        @intFromEnum(Op.vcol_mul_i32),
        @intFromEnum(Op.vcol_div_i32),
        @intFromEnum(Op.vcol_add_f64),
        => {
            const ins = ip[0];
            const op_e: Op = @enumFromInt(ins.op);
            if (!dispatch_simd.tryExecVcolFast(self, fs.cur_func, scalars, fs.tags, ins, op_e, &fuel_rem)) {
                { @call(TAIL_MOD, DISPATCH_TABLE[STATE_SLOW_OP], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
            }
            ip += 1;
            { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
        },

        // --- Outlined Cold States: Unwind, Deopt & General Fallback ---
        STATE_UNWIND => {
            const act = helpers.handleStateUnwindCold(self, fs, fuel_rem, phys_ops, fs.phys_limit, pcFromIp(ip, fs.ops_base));
            fs.active_arena = self.rt.activeArena();
            fs.sc_epoch = fs.active_arena.rewind_epoch ^ @intFromPtr(fs.active_arena);
            fs.ops_base = fs.cur_func.predecoded.fused_stream.ptr;
            fs.blocks = fs.cur_func.predecoded.fused_blocks.ptr;
            scalars = fs.scalars;
            switch (act) {
                .exit => |rv| {
                    fs.ret_val = rv;
                    fs.ret_nb64 = NanBox64.fromTypedVal(rv);
                    return;
                },
                .jump_tgt => |hpc| {
                    fs.blk_start = hpc;
                    fs.blk_cost = fs.blocks[hpc].phys_cost;
                    ip = fs.ops_base + hpc;
                    { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                },
                .goto_deopt => {
                    { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                },
                else => unreachable,
            }
        },

        STATE_DEOPT => {
            const act = helpers.handleStateDeoptCold(self, fs, &fuel_rem, &phys_ops, pcFromIp(ip, fs.ops_base));
            fs.active_arena = self.rt.activeArena();
            fs.sc_epoch = fs.active_arena.rewind_epoch ^ @intFromPtr(fs.active_arena);
            fs.ops_base = fs.cur_func.predecoded.fused_stream.ptr;
            fs.blocks = fs.cur_func.predecoded.fused_blocks.ptr;
            scalars = fs.scalars;
            switch (act) {
                .exit => |rv| {
                    fs.ret_val = rv;
                    fs.ret_nb64 = NanBox64.fromTypedVal(rv);
                    return;
                },
                .goto_unwind => |upc| {
                    ip = fs.ops_base + upc;
                    { @call(TAIL_MOD, DISPATCH_TABLE[STATE_UNWIND], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                },
                .goto_return => {
                    { @call(TAIL_MOD, DISPATCH_TABLE[STATE_RETURN], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                },
                else => unreachable,
            }
        },

        else => {
            const act = helpers.handleStateSlowOpCold(self, fs, &fuel_rem, &phys_ops, fs.phys_limit, fs.blk_cost, pcFromIp(ip, fs.ops_base), ip[0]);
            fs.active_arena = self.rt.activeArena();
            fs.sc_epoch = fs.active_arena.rewind_epoch ^ @intFromPtr(fs.active_arena);
            switch (act) {
                .exit => |rv| {
                    fs.ret_val = rv;
                    fs.ret_nb64 = NanBox64.fromTypedVal(rv);
                    return;
                },
                .next_ip => {
                    ip += 1;
                    { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                },
                .jump_tgt => |tgt| {
                    fs.blk_start = tgt;
                    fs.blk_cost = fs.blocks[tgt].phys_cost;
                    ip = fs.ops_base + tgt;
                    { @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                },
                .goto_deopt => {
                    { @call(TAIL_MOD, DISPATCH_TABLE[STATE_DEOPT], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                },
                .goto_unwind => |upc| {
                    ip = fs.ops_base + upc;
                    { @call(TAIL_MOD, DISPATCH_TABLE[STATE_UNWIND], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                },
                .goto_return => {
                    { @call(TAIL_MOD, DISPATCH_TABLE[STATE_RETURN], .{ ip, scalars, fuel_rem, phys_ops, fs, self }); return; }
                },
            }
        },
    }
}

pub const DISPATCH_TABLE: [256]TailDispatchFn = blk: {
    @setEvalBranchQuota(500_000);
    var tab: [256]TailDispatchFn = undefined;
    for (0..256) |op_i| {
        const HandlerWrapper = struct {
            fn run(
                ip: [*]align(16) const PredecodedInst,
                scalars: [*]u64,
                fuel_rem: u64,
                phys_ops: u64,
                fs: *LoopFrameState,
                self: *VmInstance,
            ) callconv(.auto) void {
                @setRuntimeSafety(false);
                execOpcodeArm(@intCast(op_i), ip, scalars, fuel_rem, phys_ops, fs, self);
            }
        };
        tab[op_i] = &HandlerWrapper.run;
    }
    break :blk tab;
};

pub fn execFusedThreaded(
    self: *VmInstance,
    entry_mod: *const bc.VerifiedModule,
    entry_func: *const bc.VerifiedFunction,
    entry_fn_idx: u32,
    entry_fctx: *FrameExecCtx,
    start_pc: usize,
) TypedVal {
    @setRuntimeSafety(false);
    const phys_limit: u64 = self.limits.physical_instructions;
    const fuel_enabled: bool = self.limits.enable_fuel_metering;

    if (self.failed or start_pc >= entry_func.predecoded.fused_stream.len) return TypedVal.undef();

    const ops_base: [*]align(16) const PredecodedInst = entry_func.predecoded.fused_stream.ptr;
    const blocks: [*]const BlockMeta = entry_func.predecoded.fused_blocks.ptr;
    const scalars: [*]u64 = entry_fctx.frame.scalars;
    const phys_ops: u64 = self.phys_ops;
    const fuel_rem: u64 = self.fuel;
    const blk_cost: u64 = blocks[start_pc].phys_cost;

    if (phys_ops + blk_cost > phys_limit) {
        self.phys_ops = phys_ops;
        return execUnfusedFrom(self, entry_mod, entry_func, entry_fctx, entry_func.predecoded.cold.origPcAt(start_pc));
    }

    const active_arena = self.rt.activeArena();
    var fstate_storage = LoopFrameState{
        .entry_fctx = entry_fctx,
        .entry_cf_sp = self.call_frames.sp,
        .entry_cs_len = self.call_stack_len,
        .depth_limit = self.limits.call_depth,
        .cur_mod = entry_mod,
        .cur_func = entry_func,
        .cur_fn_idx = entry_fn_idx,
        .const_f64 = entry_mod.const_pool_f64.ptr,
        .ops_base = ops_base,
        .blocks = blocks,
        .cur_base_sp = entry_fctx.base_sp,
        .cur_frame_idx = entry_fctx.frame_idx,
        .cur_reg_count = @intCast(entry_fctx.frame.len),
        .scalars = scalars,
        .refs = entry_fctx.frame.refs,
        .tags = entry_fctx.frame.tags,
        .cur_mask = entry_fctx.frame.may_hold_ref,
        .cur_pure = entry_fctx.frame.is_pure_scalar,
        .blk_start = start_pc,
        .blk_cost = blk_cost,
        .phys_limit = phys_limit,
        .fuel_enabled = fuel_enabled,
        .sc_epoch = active_arena.rewind_epoch ^ @intFromPtr(active_arena),
        .fuel_snap = fuel_rem,
        .active_arena = active_arena,
        .callee_mod = entry_mod,
    };
    const ip: [*]align(16) const PredecodedInst = ops_base + start_pc;
    DISPATCH_TABLE[ip[0].op](ip, scalars, fuel_rem, phys_ops, &fstate_storage, self);
    return fstate_storage.ret_val;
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
