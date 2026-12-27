// SPDX-License-Identifier: MIT
//! x86-64 Stencil 2.0 non-loop instruction emitter (`stencilEmitInst`).

const std = @import("std");
const builtin = @import("builtin");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const values = @import("../core/values.zig");
const predecode = @import("predecode.zig");
const regtypes = @import("predecode-regtypes.zig");
const super_mod = @import("superinstructions.zig");
const reg_file_mod = @import("reg-file.zig");
const call_frames_mod = @import("call-frames.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const sx = @import("stencil-x64.zig");
const oop_mod = @import("stencil-x64-oop.zig");
const loop_emit = @import("stencil-x64-loop-emit.zig");

const VmInstance = interp.VmInstance;
const Op = types.Op;
const ValTag = types.ValTag;
const TypedVal = types.TypedVal;
const VmRegFile = reg_file_mod.VmRegFile;
const ArithKind = super_mod.ArithKind;
const Inst8 = predecode.Inst8;
const NO_REG8 = predecode.NO_REG8;
const BlockMeta = predecode.BlockMeta;
const LoopFrameState = dispatch_fast.LoopFrameState;
const TailDispatchFn = dispatch_fast.TailDispatchFn;
const TAIL_CC = dispatch_fast.TAIL_CC;
const StencilCodeBuf = sx.StencilCodeBuf;
const BlockCache = sx.BlockCache;
const HotHookCheckInfo = sx.HotHookCheckInfo;
const probeHostHookLayout = sx.probeHostHookLayout;
const R_RAX = sx.R_RAX;
const R_CL_SCRATCH = sx.R_CL_SCRATCH;
const R_FS = sx.R_FS;
const R_R9 = sx.R_R9;
const R_R10 = sx.R_R10;
const R_R11 = sx.R_R11;
const R_VALS = sx.R_VALS;
const R_TAGS = sx.R_TAGS;
const CC_E = sx.CC_E;
const CC_NE = sx.CC_NE;
const CC_B = sx.CC_B;
const CC_AE = sx.CC_AE;
const CC_BE = sx.CC_BE;
const CC_A = sx.CC_A;
const CC_L = sx.CC_L;
const CC_GE = sx.CC_GE;
const CC_LE = sx.CC_LE;
const CC_G = sx.CC_G;
const OFF_FS_PHYS_OPS = sx.OFF_FS_PHYS_OPS;
const OFF_FS_PHYS_LIMIT = sx.OFF_FS_PHYS_LIMIT;
const OFF_FS_VM = sx.OFF_FS_VM;
const OFF_FS_CUR_PURE = sx.OFF_FS_CUR_PURE;
const OFF_FS_SC_EPOCH = sx.OFF_FS_SC_EPOCH;
const OFF_FS_NURSERY_CUR = sx.OFF_FS_NURSERY_CUR;
const OFF_FS_EFF_NURSERY_LIMIT = sx.OFF_FS_EFF_NURSERY_LIMIT;
const OFF_FS_YOUNG_PTR = sx.OFF_FS_YOUNG_PTR;
const OFF_FS_YOUNG_LEN = sx.OFF_FS_YOUNG_LEN;
const OFF_FS_FAST_ALLOC_COUNT = sx.OFF_FS_FAST_ALLOC_COUNT;
const OFF_FS_MAJOR_MARKING = sx.OFF_FS_MAJOR_MARKING;
const OFF_VM_RT = sx.OFF_VM_RT;
const OFF_VM_SCRATCH_CACHE = sx.OFF_VM_SCRATCH_CACHE;
const OFF_RT_GC_NEXT_ID = sx.OFF_RT_GC_NEXT_ID;
const OFF_RT_BC_SLOTS_PTR = sx.OFF_RT_BC_SLOTS_PTR;
const OFF_RT_BC_SLOTS_LEN = sx.OFF_RT_BC_SLOTS_LEN;
const OFF_BCS_GEN = sx.OFF_BCS_GEN;
const OFF_BCS_BACKING = sx.OFF_BCS_BACKING;
const OFF_BCS_IS_WRITER = sx.OFF_BCS_IS_WRITER;
const OFF_BCS_OFFSET = sx.OFF_BCS_OFFSET;
const OFF_BCS_SCRATCH_HANDLE = sx.OFF_BCS_SCRATCH_HANDLE;
const OFF_SCE_HANDLE = sx.OFF_SCE_HANDLE;
const OFF_SCE_EPOCH = sx.OFF_SCE_EPOCH;
const OFF_SCE_VIEW_PTR = sx.OFF_SCE_VIEW_PTR;
const OFF_SCE_VIEW_LEN = sx.OFF_SCE_VIEW_LEN;
const OFF_SCE_VIEW_KIND = sx.OFF_SCE_VIEW_KIND;
const OFF_SCE_VIEW_MUT = sx.OFF_SCE_VIEW_MUT;
const OFF_OBJ_ID = sx.OFF_OBJ_ID;
const OFF_OBJ_KIND = sx.OFF_OBJ_KIND;
const OFF_OBJ_GEN = sx.OFF_OBJ_GEN;
const OFF_OBJ_COLOR = sx.OFF_OBJ_COLOR;
const OFF_OBJ_ALLOC_MODE = sx.OFF_OBJ_ALLOC_MODE;
const OFF_OBJ_AUX_U32 = sx.OFF_OBJ_AUX_U32;
const OFF_OBJ_AUX_U32_2 = sx.OFF_OBJ_AUX_U32_2;
const OFF_OBJ_BYTES_PTR = sx.OFF_OBJ_BYTES_PTR;
const OFF_OBJ_BYTES_LEN = sx.OFF_OBJ_BYTES_LEN;
const OFF_OBJ_SCALARS_PTR = sx.OFF_OBJ_SCALARS_PTR;
const OFF_OBJ_EDGES_PTR = sx.OFF_OBJ_EDGES_PTR;
const OFF_OBJ_APPROX_BYTES = sx.OFF_OBJ_APPROX_BYTES;
const emitCallIntraSite = oop_mod.emitCallIntraSite;

pub fn stencilEmitInst(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    epoch: u64,
    hook_info: HotHookCheckInfo,
    fn_idx: u32,
    func: *const bc.VerifiedFunction,
    pc: usize,
    bs: u16,
    bc_cost: u16,
    ins: Inst8,
    all_pc_offsets: []const []u64,
    fn_eligible: []const bool,
    bcache: *BlockCache,
) !bool {
    _ = all_pc_offsets;
    // Invalidate cached CompactObj8 guard on destination register before emitting (except stores that read dst).
    defer {
        switch (ins.op) {
            regtypes.OP_FIELD_SET_COMPACT_SCALAR,
            regtypes.OP_FIELD_SET_COMPACT_REF,
            regtypes.OP_ARRAY_SET_I32_IC_SS,
            regtypes.OP_ARRAY_SET_F64_IC_SS,
            regtypes.OP_ARRAY_SET_BOOL_IC_SS,
            regtypes.OP_ARRAY_SET_IC,
            regtypes.OP_SCRATCH_SET_SS,
            @intFromEnum(Op.scratch_span_set),
            regtypes.OP_ARRAY_SWAP_I32_IC,
            @intFromEnum(Op.br),
            @intFromEnum(Op.cond_br),
            @intFromEnum(Op.ret),
            @intFromEnum(Op.nop),
            @intFromEnum(Op.fuel),
            @intFromEnum(Op.mark_init),
            @intFromEnum(Op.assert_non_null),
            @intFromEnum(Op.guard_fn_id),
            @intFromEnum(Op.super_br_if_eq_imm),
            @intFromEnum(Op.super_br_if_cmp_i32),
            @intFromEnum(Op.super_fuel_br_if_cmp),
            @intFromEnum(Op.macro_branch_loop),
            => {},
            @intFromEnum(Op.super_field_inc_ic) => {
                const s16_d = func.predecoded.fused_stream[pc].dst;
                if (s16_d < 256) bcache.obj_tid_shape[s16_d] = 0;
            },
            @intFromEnum(Op.super_field_get_ic_arith) => {
                const s16_d = func.predecoded.fused_stream[pc].dst;
                if (s16_d < 256) bcache.obj_tid_shape[s16_d] = 0;
            },
            regtypes.OP_NEW_COMPACT8_FAST,
            @intFromEnum(Op.array_new),
            @intFromEnum(Op.array_push),
            @intFromEnum(Op.gc_safepoint),
            regtypes.OP_CALL_INTRA_SCALAR_FAST,
            @intFromEnum(Op.call_direct),
            @intFromEnum(Op.call_method),
            @intFromEnum(Op.call_hot),
            @intFromEnum(Op.call_vtable),
            @intFromEnum(Op.call_host),
            => bcache.clear(),
            else => {
                if (ins.dst != NO_REG8) bcache.obj_tid_shape[ins.dst] = 0;
            },
        }
    }
    const blocks = func.predecoded.fused_blocks;
    const da: i32 = @as(i32, ins.a) * 8;
    const db: i32 = @as(i32, ins.b) * 8;
    const ddst: i32 = @as(i32, ins.dst) * 8;
    const opc = ins.op;

    switch (opc) {
        @intFromEnum(Op.nop) => return false,
        @intFromEnum(Op.fuel) => {
            try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            return false;
        },
        regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS, regtypes.OP_CONST_F32_SS => {
            const u: u32 = @bitCast(ins.imm32);
            if (u == 0) {
                cb.xorR32R32(R_RAX, R_RAX);
                cb.storeR64(R_VALS, ddst, R_RAX);
            } else {
                cb.movImm32z(R_RAX, u);
                cb.storeR64(R_VALS, ddst, R_RAX);
            }
            return false;
        },
        regtypes.OP_CONST_BOOL_SS => {
            cb.storeImm32_64(R_VALS, ddst, if (ins.imm32 != 0) 1 else 0);
            return false;
        },
        regtypes.OP_CONST_F64_SS => {
            const bits = mod.const_pool_f64[@intCast(ins.imm32)];
            cb.movImm64(R_RAX, bits);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_MOV_SS => {
            if (ins.dst != ins.a) {
                cb.loadR64(R_RAX, R_VALS, da);
                cb.storeR64(R_VALS, ddst, R_RAX);
            }
            return false;
        },
        @intFromEnum(Op.const_i32) => {
            cb.movImm32z(R_RAX, @bitCast(ins.imm32));
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
            return false;
        },
        @intFromEnum(Op.const_u32) => {
            cb.movImm32z(R_RAX, @bitCast(ins.imm32));
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
            return false;
        },
        @intFromEnum(Op.const_bool) => {
            cb.storeImm32_64(R_VALS, ddst, if (ins.imm32 != 0) 1 else 0);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
            return false;
        },
        @intFromEnum(Op.const_undef) => {
            cb.storeImm32_64(R_VALS, ddst, 0);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.@"undefined"));
            return false;
        },
        @intFromEnum(Op.const_null) => {
            cb.storeImm32_64(R_VALS, ddst, 0);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.@"null"));
            return false;
        },
        @intFromEnum(Op.const_f64) => {
            const bits = mod.const_pool_f64[@intCast(ins.imm32)];
            cb.movImm64(R_RAX, bits);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
            return false;
        },
        @intFromEnum(Op.mov) => {
            if (ins.dst != ins.a) {
                cb.loadR64(R_RAX, R_VALS, da);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
            }
            return false;
        },
        @intFromEnum(Op.assert_non_null) => {
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
            cb.aluR32Imm(7, R_RAX, 1); // undefined(0) or null(1)
            try cb.emitColdJcc(alloc, CC_BE, pc, bs, bc_cost, .trap_narrow);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f));
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            if (ins.dst != ins.a) {
                cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
                cb.loadR64(R_RAX, R_VALS, da);
                cb.storeR64(R_VALS, ddst, R_RAX);
            }
            return false;
        },
        regtypes.OP_ADD_I32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.aluR32Mem(0x03, R_RAX, R_VALS, db);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_SUB_I32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.aluR32Mem(0x2B, R_RAX, R_VALS, db);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_MUL_I32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.imulR32Mem(R_RAX, R_VALS, db);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_NEG_I32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.negR32(R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_ADD_I32_IMM_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.aluR32Imm(0, R_RAX, ins.imm32);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_SUB_I32_IMM_SS => {
            if (ins.b == 0) {
                cb.loadR32(R_RAX, R_VALS, da);
                cb.aluR32Imm(5, R_RAX, ins.imm32);
            } else {
                cb.movImm32z(R_RAX, @bitCast(ins.imm32));
                cb.aluR32Mem(0x2B, R_RAX, R_VALS, da);
            }
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_MUL_I32_IMM_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.imulR32Imm(R_RAX, ins.imm32);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_BIT_AND_I32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.aluR32Mem(0x23, R_RAX, R_VALS, db);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_BIT_OR_I32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.aluR32Mem(0x0B, R_RAX, R_VALS, db);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_BIT_XOR_I32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.aluR32Mem(0x33, R_RAX, R_VALS, db);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_SHL_I32_SS, regtypes.OP_SHR_I32_SS, regtypes.OP_USHR_I32_SS => {
            const lim: i32 = if (ins.imm32 > 0) ins.imm32 else 32;
            cb.loadR32(R_R9, R_VALS, db);
            cb.aluR32Imm(7, R_R9, lim);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .trap_shift);
            cb.loadR32(R_RAX, R_VALS, da);
            cb.movR32R32(R_CL_SCRATCH, R_R9);
            const ext: u8 = if (opc == regtypes.OP_SHL_I32_SS) 4 else if (opc == regtypes.OP_SHR_I32_SS) 7 else 5;
            cb.shiftR32Cl(ext, R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_CONV_I32_TO_U32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.testR32R32(R_RAX, R_RAX);
            try cb.emitColdJcc(alloc, CC_L, pc, bs, bc_cost, .cold_pure);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_BOOL_NOT_SS => {
            cb.loadR64(R_R9, R_VALS, da);
            cb.xorR32R32(R_RAX, R_RAX);
            cb.testR64R64(R_R9, R_R9);
            cb.setccR8(0x94, R_RAX); // sete
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS, regtypes.OP_GT_I32_SS, regtypes.OP_GE_I32_SS => {
            cb.xorR32R32(R_RAX, R_RAX);
            cb.loadR32(R_R9, R_VALS, da);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
            const scc: u8 = switch (opc) {
                regtypes.OP_LT_I32_SS => 0x9C,
                regtypes.OP_LE_I32_SS => 0x9E,
                regtypes.OP_GT_I32_SS => 0x9F,
                else => 0x9D,
            };
            cb.setccR8(scc, R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        @intFromEnum(Op.add_i32), @intFromEnum(Op.sub_i32), @intFromEnum(Op.mul_i32) => {
            cb.loadR32(R_RAX, R_VALS, da);
            if (opc == @intFromEnum(Op.add_i32)) {
                cb.aluR32Mem(0x03, R_RAX, R_VALS, db);
            } else if (opc == @intFromEnum(Op.sub_i32)) {
                cb.aluR32Mem(0x2B, R_RAX, R_VALS, db);
            } else {
                cb.imulR32Mem(R_RAX, R_VALS, db);
            }
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
            return false;
        },
        @intFromEnum(Op.lt_i32), @intFromEnum(Op.le_i32), @intFromEnum(Op.gt_i32), @intFromEnum(Op.ge_i32) => {
            cb.xorR32R32(R_RAX, R_RAX);
            cb.loadR32(R_R9, R_VALS, da);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
            const scc: u8 = switch (opc) {
                @intFromEnum(Op.lt_i32) => 0x9C,
                @intFromEnum(Op.le_i32) => 0x9E,
                @intFromEnum(Op.gt_i32) => 0x9F,
                else => 0x9D,
            };
            cb.setccR8(scc, R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
            return false;
        },
        @intFromEnum(Op.bool_not) => {
            cb.loadR64(R_R9, R_VALS, da);
            cb.xorR32R32(R_RAX, R_RAX);
            cb.testR64R64(R_R9, R_R9);
            cb.setccR8(0x94, R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
            return false;
        },
        // Strict Zero-FMA IEEE-754 Float `_SS` (SSE2 + inline +qNaN canonicalization)
        regtypes.OP_ADD_F64_SS, regtypes.OP_SUB_F64_SS, regtypes.OP_MUL_F64_SS, regtypes.OP_DIV_F64_SS => {
            const opb: u8 = switch (opc) {
                regtypes.OP_ADD_F64_SS => 0x58,
                regtypes.OP_SUB_F64_SS => 0x5C,
                regtypes.OP_MUL_F64_SS => 0x59,
                else => 0x5E,
            };
            cb.sseSdMem(0x10, 0, R_VALS, da);
            cb.sseSdMem(opb, 0, R_VALS, db);
            cb.canonF64Xmm0AndStore(ddst);
            return false;
        },
        regtypes.OP_ADD_F32_SS, regtypes.OP_SUB_F32_SS, regtypes.OP_MUL_F32_SS, regtypes.OP_DIV_F32_SS => {
            const opb: u8 = switch (opc) {
                regtypes.OP_ADD_F32_SS => 0x58,
                regtypes.OP_SUB_F32_SS => 0x5C,
                regtypes.OP_MUL_F32_SS => 0x59,
                else => 0x5E,
            };
            cb.sseSsMem(0x10, 0, R_VALS, da);
            cb.sseSsMem(opb, 0, R_VALS, db);
            cb.canonF32Xmm0AndStore(ddst);
            return false;
        },
        regtypes.OP_NEG_F64_SS => {
            cb.loadR64(R_RAX, R_VALS, da);
            cb.movImm64(R_R9, 0x8000_0000_0000_0000);
            cb.xorR64R64(R_RAX, R_R9);
            cb.b(0x66);
            cb.b(0x48);
            cb.b(0x0F);
            cb.b(0x6E);
            cb.b(0xC0); // movq %rax, %xmm0
            cb.canonF64Xmm0AndStore(ddst);
            return false;
        },
        regtypes.OP_FMUL_FADD_F64_SS, regtypes.OP_FMUL_FSUB_F64_SS => {
            const z_u: u32 = @bitCast(ins.imm32);
            const z_disp: i32 = @as(i32, @intCast(z_u & 0xFF)) * 8;
            const is_add = opc == regtypes.OP_FMUL_FADD_F64_SS;
            cb.sseSdMem(0x10, 0, R_VALS, da);
            cb.sseSdMem(0x59, 0, R_VALS, db); // mulsd -> xmm0 (strictly rounded!)
            if ((z_u & 0x200) != 0) {
                cb.sseSdRR(if (is_add) 0x58 else 0x5C, 0, 0);
            } else if ((z_u & 0x100) != 0) {
                cb.sseSdMem(if (is_add) 0x58 else 0x5C, 0, R_VALS, z_disp);
            } else {
                cb.sseSdMem(0x10, 1, R_VALS, z_disp);
                cb.sseSdRR(if (is_add) 0x58 else 0x5C, 1, 0);
                cb.sseSdRR(0x10, 0, 1); // movsd %xmm1, %xmm0
            }
            cb.canonF64Xmm0AndStore(ddst);
            return false;
        },
        regtypes.OP_FMUL_FADD_F32_SS, regtypes.OP_FMUL_FSUB_F32_SS => {
            const z_u: u32 = @bitCast(ins.imm32);
            const z_disp: i32 = @as(i32, @intCast(z_u & 0xFF)) * 8;
            const is_add = opc == regtypes.OP_FMUL_FADD_F32_SS;
            cb.sseSsMem(0x10, 0, R_VALS, da);
            cb.sseSsMem(0x59, 0, R_VALS, db); // mulss -> xmm0
            if ((z_u & 0x200) != 0) {
                cb.sseSsRR(if (is_add) 0x58 else 0x5C, 0, 0);
            } else if ((z_u & 0x100) != 0) {
                cb.sseSsMem(if (is_add) 0x58 else 0x5C, 0, R_VALS, z_disp);
            } else {
                cb.sseSsMem(0x10, 1, R_VALS, z_disp);
                cb.sseSsRR(if (is_add) 0x58 else 0x5C, 1, 0);
                cb.sseSsRR(0x10, 0, 1);
            }
            cb.canonF32Xmm0AndStore(ddst);
            return false;
        },
        regtypes.OP_LT_F64_SS, regtypes.OP_LE_F64_SS, regtypes.OP_GT_F64_SS, regtypes.OP_GE_F64_SS => {
            // NaN-safe: load reversed operand for `<`/`<=` so seta/setae return false on unordered!
            const is_lt_le = (opc == regtypes.OP_LT_F64_SS or opc == regtypes.OP_LE_F64_SS);
            const is_strict = (opc == regtypes.OP_LT_F64_SS or opc == regtypes.OP_GT_F64_SS);
            cb.xorR32R32(R_RAX, R_RAX);
            cb.sseSdMem(0x10, 0, R_VALS, if (is_lt_le) db else da);
            cb.ucomisdMem(0, R_VALS, if (is_lt_le) da else db);
            cb.setccR8(if (is_strict) 0x97 else 0x93, R_RAX); // seta / setae
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        // Control flow & fuel metering (zero block-table loads, direct E9 rel32!)
        @intFromEnum(Op.br) => {
            try cb.emitBranchEnd(alloc, fn_idx, blocks, pc, bs, bc_cost, @intCast(ins.imm32));
            return true;
        },
        @intFromEnum(Op.cond_br) => {
            cb.cmpMem64Imm32(R_VALS, da, 0);
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, CC_NE, @intCast(ins.imm32));
            return true;
        },
        regtypes.OP_BR_IF_NULL_FAST, regtypes.OP_BR_IF_NOT_NULL_FAST => {
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
            const cc = if (opc == regtypes.OP_BR_IF_NULL_FAST) CC_E else CC_NE;
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, @intCast(ins.imm32));
            return true;
        },
        regtypes.OP_BR_IF_LT_I32_FAST,
        regtypes.OP_BR_IF_LE_I32_FAST,
        regtypes.OP_BR_IF_EQ_I32_FAST,
        regtypes.OP_BR_IF_NE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_EQ_I32_FAST,
        regtypes.OP_FUEL_BR_IF_NE_I32_FAST,
        => {
            if (opc >= regtypes.OP_FUEL_BR_IF_LT_I32_FAST) {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            }
            cb.loadR32(R_R9, R_VALS, da);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
            const cc: u8 = switch (opc) {
                regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_FUEL_BR_IF_LT_I32_FAST => CC_L,
                regtypes.OP_BR_IF_LE_I32_FAST, regtypes.OP_FUEL_BR_IF_LE_I32_FAST => CC_LE,
                regtypes.OP_BR_IF_EQ_I32_FAST, regtypes.OP_FUEL_BR_IF_EQ_I32_FAST => CC_E,
                else => CC_NE,
            };
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, @intCast(ins.imm32));
            return true;
        },
        regtypes.OP_BR_IF_LT_U32_FAST,
        regtypes.OP_BR_IF_LE_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_U32_FAST,
        => {
            if (opc == regtypes.OP_FUEL_BR_IF_LT_U32_FAST or opc == regtypes.OP_FUEL_BR_IF_LE_U32_FAST) {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            }
            cb.loadR32(R_R9, R_VALS, da);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
            const cc: u8 = if (opc == regtypes.OP_BR_IF_LE_U32_FAST or opc == regtypes.OP_FUEL_BR_IF_LE_U32_FAST) CC_BE else CC_B;
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, @intCast(ins.imm32));
            return true;
        },
        regtypes.OP_BR_IF_LT_F64_SS,
        regtypes.OP_BR_IF_NLT_F64_SS,
        regtypes.OP_FUEL_BR_IF_LT_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F64_SS,
        regtypes.OP_BR_IF_LE_F64_SS,
        regtypes.OP_BR_IF_NLE_F64_SS,
        regtypes.OP_FUEL_BR_IF_LE_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F64_SS,
        => {
            if (opc == regtypes.OP_FUEL_BR_IF_LT_F64_SS or opc == regtypes.OP_FUEL_BR_IF_NLT_F64_SS or
                opc == regtypes.OP_FUEL_BR_IF_LE_F64_SS or opc == regtypes.OP_FUEL_BR_IF_NLE_F64_SS)
            {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            }
            const is_le = (opc == regtypes.OP_BR_IF_LE_F64_SS or opc == regtypes.OP_BR_IF_NLE_F64_SS or
                opc == regtypes.OP_FUEL_BR_IF_LE_F64_SS or opc == regtypes.OP_FUEL_BR_IF_NLE_F64_SS);
            const is_inv = (opc == regtypes.OP_BR_IF_NLT_F64_SS or opc == regtypes.OP_FUEL_BR_IF_NLT_F64_SS or
                opc == regtypes.OP_BR_IF_NLE_F64_SS or opc == regtypes.OP_FUEL_BR_IF_NLE_F64_SS);
            cb.sseSdMem(0x10, 0, R_VALS, db);
            cb.ucomisdMem(0, R_VALS, da);
            const cc: u8 = if (is_le) (if (is_inv) CC_B else CC_AE) else (if (is_inv) CC_BE else CC_A);
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, @intCast(ins.imm32));
            return true;
        },
        regtypes.OP_BR_IF_LT_F32_SS,
        regtypes.OP_BR_IF_NLT_F32_SS,
        regtypes.OP_FUEL_BR_IF_LT_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F32_SS,
        regtypes.OP_BR_IF_LE_F32_SS,
        regtypes.OP_BR_IF_NLE_F32_SS,
        regtypes.OP_FUEL_BR_IF_LE_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F32_SS,
        => {
            if (opc == regtypes.OP_FUEL_BR_IF_LT_F32_SS or opc == regtypes.OP_FUEL_BR_IF_NLT_F32_SS or
                opc == regtypes.OP_FUEL_BR_IF_LE_F32_SS or opc == regtypes.OP_FUEL_BR_IF_NLE_F32_SS)
            {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            }
            const is_le = (opc == regtypes.OP_BR_IF_LE_F32_SS or opc == regtypes.OP_BR_IF_NLE_F32_SS or
                opc == regtypes.OP_FUEL_BR_IF_LE_F32_SS or opc == regtypes.OP_FUEL_BR_IF_NLE_F32_SS);
            const is_inv = (opc == regtypes.OP_BR_IF_NLT_F32_SS or opc == regtypes.OP_FUEL_BR_IF_NLT_F32_SS or
                opc == regtypes.OP_BR_IF_NLE_F32_SS or opc == regtypes.OP_FUEL_BR_IF_NLE_F32_SS);
            cb.sseSsMem(0x10, 0, R_VALS, db);
            cb.ucomissMem(0, R_VALS, da);
            const cc: u8 = if (is_le) (if (is_inv) CC_B else CC_AE) else (if (is_inv) CC_BE else CC_A);
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, @intCast(ins.imm32));
            return true;
        },
        regtypes.OP_SUPER_FOR_INC1_LT_I32_SS => {
            cb.loadR32(R_R9, R_VALS, ddst);
            cb.aluR32Imm(0, R_R9, 1);
            cb.storeR64(R_VALS, ddst, R_R9);
            try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, da);
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, CC_L, @intCast(ins.imm32));
            return true;
        },
        regtypes.OP_FOR_INC_STRIDE_LT_I32_SS, regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS => {
            const s16 = func.predecoded.fused_stream[pc];
            cb.loadR32(R_R9, R_VALS, ddst);
            cb.aluR32Mem(0x03, R_R9, R_VALS, db);
            cb.storeR64(R_VALS, ddst, R_R9);
            if (opc == regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS) {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            }
            cb.aluR32Mem(0x3B, R_R9, R_VALS, da);
            const is_gt = ((s16.extra >> 31) & 1) != 0;
            const is_eq = ((s16.extra >> 14) & 1) != 0;
            const cc: u8 = if (is_gt) (if (is_eq) CC_GE else CC_G) else (if (is_eq) CC_LE else CC_L);
            const exit_pc: usize = @intCast((s16.extra >> 16) & 0x3FFF);
            if (exit_pc == pc + 1) {
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, @intCast(ins.imm32));
            } else {
                const take_off = cb.jccRel32(cc);
                try cb.emitBranchEnd(alloc, fn_idx, blocks, pc, bs, bc_cost, exit_pc);
                cb.patchRel32Here(take_off);
                try cb.emitBranchEnd(alloc, fn_idx, blocks, pc, bs, bc_cost, @intCast(ins.imm32));
            }
            return true;
        },
        regtypes.OP_SCRATCH_GET_SS => {
            try cb.emitScratchLookup(alloc, ins.a, pc, bs, bc_cost);
            if (ins.imm32 == 0) {
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const ok_i = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(ok_i);
            }
            cb.loadR32(R_R9, R_VALS, db);
            cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
            cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
            // 4B: I32(6), U32(7), F32(8)
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
            const is_4b_a = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
            const is_4b_b = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
            const is_4b_c = cb.jccRel32(CC_E);
            // 8B: F64(13), I64(9), U64(10)
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
            const is_8b_a = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I64);
            const is_8b_b = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U64);
            const is_8b_c = cb.jccRel32(CC_E);
            // 1B: U8(2), BOOL(0)
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
            const is_u8 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            // BOOL
            cb.loadIdxU8z(R_R9, R_R10, R_R9);
            cb.xorR32R32(R_RAX, R_RAX);
            cb.testR32R32(R_R9, R_R9);
            cb.setccR8(0x95, R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            const end_bool = cb.jmpRel32();
            cb.patchRel32Here(is_u8);
            cb.loadIdxU8z(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            const end_u8 = cb.jmpRel32();
            cb.patchRel32Here(is_8b_a);
            cb.patchRel32Here(is_8b_b);
            cb.patchRel32Here(is_8b_c);
            cb.loadIdxR64(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            const end_8b = cb.jmpRel32();
            cb.patchRel32Here(is_4b_a);
            cb.patchRel32Here(is_4b_b);
            cb.patchRel32Here(is_4b_c);
            cb.loadIdxR32(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.patchRel32Here(end_bool);
            cb.patchRel32Here(end_u8);
            cb.patchRel32Here(end_8b);
            return false;
        },
        regtypes.OP_SCRATCH_SET_SS => {
            try cb.emitScratchLookup(alloc, ins.a, pc, bs, bc_cost);
            cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
            cb.loadR32(R_R9, R_VALS, db);
            cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
            cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
            const vt_b: u8 = @intCast(ins.imm32);
            if (vt_b == @intFromEnum(ValTag.i32) or vt_b == @intFromEnum(ValTag.u32)) {
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
                const k4a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
                const k4b = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
                const k1a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(k1a);
                cb.loadR32(R_RAX, R_VALS, ddst);
                cb.storeIdxU8(R_R10, R_R9, R_RAX);
                const k_end = cb.jmpRel32();
                cb.patchRel32Here(k4a);
                cb.patchRel32Here(k4b);
                cb.loadR32(R_RAX, R_VALS, ddst);
                cb.storeIdxR32(R_R10, R_R9, R_RAX);
                cb.patchRel32Here(k_end);
                return false;
            } else if (vt_b == @intFromEnum(ValTag.f32)) {
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.loadR32(R_RAX, R_VALS, ddst);
                cb.canonF32EaxToMem(R_R10, R_R9);
                return false;
            } else if (vt_b == @intFromEnum(ValTag.f64)) {
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.loadR64(R_RAX, R_VALS, ddst);
                cb.canonF64RaxToMem(R_R10, R_R9);
                return false;
            } else if (vt_b == @intFromEnum(ValTag.bool)) {
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.loadR64(R_R11, R_VALS, ddst);
                cb.xorR32R32(R_RAX, R_RAX);
                cb.testR64R64(R_R11, R_R11);
                cb.setccR8(0x95, R_RAX);
                cb.storeIdxU8(R_R10, R_R9, R_RAX);
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
            return true;
        },
        regtypes.OP_SUPER_ADD_I32_IMM_SS, @intFromEnum(Op.super_add_i32_imm), @intFromEnum(Op.super_inc_local_i32) => {
            const s16 = func.predecoded.fused_stream[pc];
            const chk_u32 = (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0;
            cb.loadR32(R_RAX, R_VALS, da);
            cb.aluR32Imm(0, R_RAX, ins.imm32);
            if (chk_u32) {
                cb.testR32R32(R_RAX, R_RAX);
                try cb.emitColdJcc(alloc, CC_L, pc, bs, bc_cost, .deopt_mid);
            }
            cb.storeR64(R_VALS, ddst, R_RAX);
            if (opc != regtypes.OP_SUPER_ADD_I32_IMM_SS) {
                const out_tag: ValTag = if ((s16.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) .u32 else .i32;
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(out_tag));
            }
            return false;
        },
        regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS, @intFromEnum(Op.super_sub_mul_i32_imm) => {
            const s16 = func.predecoded.fused_stream[pc];
            const chk_u32 = (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0;
            const kind = s16.extra & 3;
            if (kind == 0) {
                cb.loadR32(R_RAX, R_VALS, da);
                cb.aluR32Imm(5, R_RAX, ins.imm32);
            } else if (kind == 1) {
                cb.movImm32z(R_RAX, @bitCast(ins.imm32));
                cb.aluR32Mem(0x2B, R_RAX, R_VALS, da);
            } else {
                cb.loadR32(R_RAX, R_VALS, da);
                cb.imulR32Imm(R_RAX, ins.imm32);
            }
            if (chk_u32) {
                cb.testR32R32(R_RAX, R_RAX);
                try cb.emitColdJcc(alloc, CC_L, pc, bs, bc_cost, .deopt_mid);
            }
            cb.storeR64(R_VALS, ddst, R_RAX);
            if (opc != regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS) {
                const out_tag: ValTag = if ((s16.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) .u32 else .i32;
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(out_tag));
            }
            return false;
        },
        regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS => {
            const s16 = func.predecoded.fused_stream[pc];
            const chk_u32 = (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0;
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra)));
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const sdst: i32 = @as(i32, s16.dst) * 8;
            switch (ak) {
                .add_i32, .sub_i32, .mul_i32 => {
                    cb.loadR32(R_RAX, R_VALS, sa);
                    if (ak == .add_i32) {
                        cb.aluR32Mem(0x03, R_RAX, R_VALS, sb);
                    } else if (ak == .sub_i32) {
                        cb.aluR32Mem(0x2B, R_RAX, R_VALS, sb);
                    } else {
                        cb.imulR32Mem(R_RAX, R_VALS, sb);
                    }
                    if (chk_u32) {
                        cb.testR32R32(R_RAX, R_RAX);
                        try cb.emitColdJcc(alloc, CC_L, pc, bs, bc_cost, .deopt_mid);
                    }
                    cb.storeR64(R_VALS, sdst, R_RAX);
                },
                .add_f32, .sub_f32, .mul_f32 => {
                    cb.sseSsMem(0x10, 0, R_VALS, sa);
                    cb.emitSseArithStepF32(ak, 0, sb);
                    cb.canonF32Xmm0AndStore(sdst);
                },
                .add_f64, .sub_f64, .mul_f64 => {
                    cb.sseSdMem(0x10, 0, R_VALS, sa);
                    cb.emitSseArithStepF64(ak, 0, sb);
                    cb.canonF64Xmm0AndStore(sdst);
                },
            }
            return false;
        },
        regtypes.OP_SUPER_ARITH2_SS => {
            const s16 = func.predecoded.fused_stream[pc];
            const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xF)));
            const ak1: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 4) & 0xF)));
            const lhs_is_t0 = ((s16.extra >> 8) & 1) != 0;
            const both_t0 = ((s16.extra >> 9) & 1) != 0;
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const sz: i32 = @as(i32, @intCast(s16.imm32)) * 8;
            const sdst: i32 = @as(i32, s16.dst) * 8;
            switch (ak0) {
                .add_i32, .sub_i32, .mul_i32 => {
                    cb.loadR32(R_RAX, R_VALS, sa);
                    if (ak0 == .add_i32) {
                        cb.aluR32Mem(0x03, R_RAX, R_VALS, sb);
                    } else if (ak0 == .sub_i32) {
                        cb.aluR32Mem(0x2B, R_RAX, R_VALS, sb);
                    } else {
                        cb.imulR32Mem(R_RAX, R_VALS, sb);
                    }
                    if (both_t0) {
                        if (ak1 == .add_i32) {
                            cb.b(0x01);
                            cb.b(0xC0); // addl %eax, %eax
                        } else if (ak1 == .sub_i32) {
                            cb.xorR32R32(R_RAX, R_RAX);
                        } else {
                            cb.b(0x0F);
                            cb.b(0xAF);
                            cb.b(0xC0); // imull %eax, %eax
                        }
                    } else if (lhs_is_t0) {
                        if (ak1 == .add_i32) {
                            cb.aluR32Mem(0x03, R_RAX, R_VALS, sz);
                        } else if (ak1 == .sub_i32) {
                            cb.aluR32Mem(0x2B, R_RAX, R_VALS, sz);
                        } else {
                            cb.imulR32Mem(R_RAX, R_VALS, sz);
                        }
                    } else {
                        cb.loadR32(R_R9, R_VALS, sz);
                        if (ak1 == .add_i32) {
                            cb.b(0x41);
                            cb.b(0x01);
                            cb.b(0xC1); // addl %eax, %r9d
                        } else if (ak1 == .sub_i32) {
                            cb.b(0x41);
                            cb.b(0x29);
                            cb.b(0xC1); // subl %eax, %r9d
                        } else {
                            cb.b(0x44);
                            cb.b(0x0F);
                            cb.b(0xAF);
                            cb.b(0xC8); // imull %eax, %r9d
                        }
                        cb.movR32R32(R_RAX, R_R9);
                    }
                    cb.storeR64(R_VALS, sdst, R_RAX);
                },
                .add_f32, .sub_f32, .mul_f32 => {
                    cb.sseSsMem(0x10, 0, R_VALS, sa);
                    cb.emitSseArithStepF32(ak0, 0, sb);
                    if (both_t0) {
                        cb.emitSseArithStepF32RR(ak1, 0, 0);
                    } else if (lhs_is_t0) {
                        cb.emitSseArithStepF32(ak1, 0, sz);
                    } else {
                        cb.sseSsMem(0x10, 1, R_VALS, sz);
                        cb.emitSseArithStepF32RR(ak1, 1, 0);
                        cb.sseSsRR(0x10, 0, 1);
                    }
                    cb.canonF32Xmm0AndStore(sdst);
                },
                .add_f64, .sub_f64, .mul_f64 => {
                    cb.sseSdMem(0x10, 0, R_VALS, sa);
                    cb.emitSseArithStepF64(ak0, 0, sb);
                    if (both_t0) {
                        cb.emitSseArithStepF64RR(ak1, 0, 0);
                    } else if (lhs_is_t0) {
                        cb.emitSseArithStepF64(ak1, 0, sz);
                    } else {
                        cb.sseSdMem(0x10, 1, R_VALS, sz);
                        cb.emitSseArithStepF64RR(ak1, 1, 0);
                        cb.sseSdRR(0x10, 0, 1);
                    }
                    cb.canonF64Xmm0AndStore(sdst);
                },
            }
            return false;
        },
        regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS, regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS => {
            const s16 = func.predecoded.fused_stream[pc];
            const is_imm = opc == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS;
            const is_u32 = ((s16.extra >> 30) & 1) != 0;
            const is_gt = ((s16.extra >> 31) & 1) != 0;
            const is_eq = ((s16.extra >> 14) & 1) != 0;
            const has_fuel = ((s16.extra >> 15) & 1) != 0;
            const step_i32: i32 = @as(i16, @bitCast(s16.b));
            const sdst: i32 = @as(i32, s16.dst) * 8;
            cb.loadR32(R_R9, R_VALS, sdst);
            cb.aluR32Imm(0, R_R9, step_i32);
            cb.storeR64(R_VALS, sdst, R_R9);
            if (has_fuel) {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            }
            if (is_imm) {
                const bound_imm: i32 = if (is_u32) @bitCast(@as(u32, s16.a)) else @as(i32, @as(i16, @bitCast(s16.a)));
                cb.aluR32Imm(7, R_R9, bound_imm);
            } else {
                cb.aluR32Mem(0x3B, R_R9, R_VALS, @as(i32, s16.a) * 8);
            }
            const cc: u8 = if (is_u32)
                (if (is_gt) (if (is_eq) CC_AE else CC_A) else (if (is_eq) CC_BE else CC_B))
            else
                (if (is_gt) (if (is_eq) CC_GE else CC_G) else (if (is_eq) CC_LE else CC_L));
            const exit_pc: usize = @intCast((s16.extra >> 16) & 0x3FFF);
            const tgt_pc: usize = @intCast(s16.imm32);
            if (exit_pc == pc + 1) {
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, tgt_pc);
            } else {
                const take_off = cb.jccRel32(cc);
                try cb.emitBranchEnd(alloc, fn_idx, blocks, pc, bs, bc_cost, exit_pc);
                cb.patchRel32Here(take_off);
                try cb.emitBranchEnd(alloc, fn_idx, blocks, pc, bs, bc_cost, tgt_pc);
            }
            return true;
        },
        @intFromEnum(Op.super_br_if_lt_i32) => {
            cb.xorR32R32(R_RAX, R_RAX);
            cb.loadR32(R_R9, R_VALS, da);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
            if (ins.dst != NO_REG8) {
                cb.setccR8(0x9C, R_RAX);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
                cb.testR32R32(R_RAX, R_RAX);
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, CC_NE, @intCast(ins.imm32));
            } else {
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, CC_L, @intCast(ins.imm32));
            }
            return true;
        },
        @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp) => {
            const s16 = func.predecoded.fused_stream[pc];
            const kind: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xFF)));
            const invert = ((s16.extra >> 8) & 1) != 0;
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const is_simple_cmp = switch (kind) {
                .lt_i32, .le_i32, .gt_i32, .ge_i32, .lt_u32, .le_u32, .gt_u32, .ge_u32, .lt_f64, .le_f64, .gt_f64, .ge_f64, .lt_f32, .le_f32, .gt_f32, .ge_f32 => true,
                else => false,
            };
            const is_f64_or_f32 = (kind == .lt_f64 or kind == .le_f64 or kind == .gt_f64 or kind == .ge_f64 or
                kind == .lt_f32 or kind == .le_f32 or kind == .gt_f32 or kind == .ge_f32);
            if (!is_simple_cmp or (is_f64_or_f32 and (kind == .lt_f64 or kind == .le_f64 or kind == .gt_f64 or kind == .ge_f64) and (s16.extra & regtypes.CMP_EXTRA_STATIC_F64) == 0)) {
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                return true;
            }
            if (opc == @intFromEnum(Op.super_fuel_br_if_cmp)) {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            }
            if (s16.dst != 0xFFFF) cb.xorR32R32(R_RAX, R_RAX);
            var take_cc: u8 = CC_L;
            var set_cc: u8 = 0x9C;
            switch (kind) {
                .lt_i32, .le_i32, .gt_i32, .ge_i32, .lt_u32, .le_u32, .gt_u32, .ge_u32 => {
                    cb.loadR32(R_R9, R_VALS, sa);
                    cb.aluR32Mem(0x3B, R_R9, R_VALS, sb);
                    take_cc = switch (kind) {
                        .lt_i32 => if (invert) CC_GE else CC_L,
                        .le_i32 => if (invert) CC_G else CC_LE,
                        .gt_i32 => if (invert) CC_LE else CC_G,
                        .ge_i32 => if (invert) CC_L else CC_GE,
                        .lt_u32 => if (invert) CC_AE else CC_B,
                        .le_u32 => if (invert) CC_A else CC_BE,
                        .gt_u32 => if (invert) CC_BE else CC_A,
                        else => if (invert) CC_B else CC_AE,
                    };
                    set_cc = switch (kind) {
                        .lt_i32 => 0x9C,
                        .le_i32 => 0x9E,
                        .gt_i32 => 0x9F,
                        .ge_i32 => 0x9D,
                        .lt_u32 => 0x92,
                        .le_u32 => 0x96,
                        .gt_u32 => 0x97,
                        else => 0x93,
                    };
                },
                .lt_f64, .le_f64, .gt_f64, .ge_f64 => {
                    const rev = (kind == .lt_f64 or kind == .le_f64);
                    const strict = (kind == .lt_f64 or kind == .gt_f64);
                    cb.sseSdMem(0x10, 0, R_VALS, if (rev) sb else sa);
                    cb.ucomisdMem(0, R_VALS, if (rev) sa else sb);
                    set_cc = if (strict) 0x97 else 0x93; // seta / setae (false on NaN!)
                    take_cc = if (strict) (if (invert) CC_BE else CC_A) else (if (invert) CC_B else CC_AE);
                },
                .lt_f32, .le_f32, .gt_f32, .ge_f32 => {
                    const rev = (kind == .lt_f32 or kind == .le_f32);
                    const strict = (kind == .lt_f32 or kind == .gt_f32);
                    cb.sseSsMem(0x10, 0, R_VALS, if (rev) sb else sa);
                    cb.ucomissMem(0, R_VALS, if (rev) sa else sb);
                    set_cc = if (strict) 0x97 else 0x93;
                    take_cc = if (strict) (if (invert) CC_BE else CC_A) else (if (invert) CC_B else CC_AE);
                },
                else => unreachable,
            }
            if (s16.dst != 0xFFFF) {
                cb.setccR8(set_cc, R_RAX);
                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                cb.testR32R32(R_RAX, R_RAX);
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, if (invert) CC_E else CC_NE, @intCast(s16.imm32));
            } else {
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, take_cc, @intCast(s16.imm32));
            }
            return true;
        },
        @intFromEnum(Op.math_unary) => {
            const s16 = func.predecoded.fused_stream[pc];
            const mop: u32 = @bitCast(s16.imm32);
            if (mop == @intFromEnum(bc.MathUnaryOp.sqrt)) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f64));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .math_unary_slow);
                cb.sseSdMem(0x10, 0, R_VALS, @as(i32, s16.a) * 8);
                cb.sqrtsdRR(0, 0);
                cb.canonF64Xmm0AndStore(@as(i32, s16.dst) * 8);
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                return false;
            }
            if (mop == @intFromEnum(bc.MathUnaryOp.abs)) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f64));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .math_unary_slow);
                cb.loadR64(R_RAX, R_VALS, @as(i32, s16.a) * 8);
                cb.movImm64(R_R9, 0x7FFF_FFFF_FFFF_FFFF);
                cb.rexOpt(1, R_R9, 0, R_RAX, true);
                cb.b(0x21);
                cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7)); // and rax, r9
                cb.movqXmmFromGpr(0, R_RAX);
                cb.canonF64Xmm0AndStore(@as(i32, s16.dst) * 8);
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                return false;
            }
            if (mop == @intFromEnum(bc.MathUnaryOp.clz32)) {
                cb.loadR32(R_R9, R_VALS, @as(i32, s16.a) * 8);
                cb.testR32R32(R_R9, R_R9);
                const nz = cb.jccRel32(CC_NE);
                cb.movImm32z(R_RAX, 32);
                const clz_done = cb.jmpRel32();
                cb.patchRel32Here(nz);
                cb.bsrR32R32(R_RAX, R_R9);
                cb.aluR32Imm(6, R_RAX, 31); // xor eax, 31
                cb.patchRel32Here(clz_done);
                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .math_unary_slow);
            return true;
        },
        @intFromEnum(Op.math_binary) => {
            if (ins.imm32 == @intFromEnum(bc.MathBinaryOp.imul)) {
                cb.loadR32(R_RAX, R_VALS, da);
                cb.imulR32Mem(R_RAX, R_VALS, db);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .math_binary_slow);
            return true;
        },
        @intFromEnum(Op.array_len) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_RAX, R_R10, OFF_OBJ_AUX_U32);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
            return false;
        },
        regtypes.OP_MACRO_ARITH_I32_SS => {
            const sub: bc.MacroArithI32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            const reg_c_disp: i32 = @as(i32, bc.unpackMacroRegC(ins.imm32)) * 8;
            const imm29: i32 = bc.unpackMacroImm29(ins.imm32);
            switch (sub) {
                .madd_i32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.imulR32Mem(R_RAX, R_VALS, db);
                    cb.aluR32Mem(0x03, R_RAX, R_VALS, reg_c_disp);
                },
                .msub_i32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.imulR32Mem(R_RAX, R_VALS, db);
                    cb.aluR32Mem(0x2B, R_RAX, R_VALS, reg_c_disp);
                },
                .add_mul_imm_i32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.aluR32Mem(0x03, R_RAX, R_VALS, db);
                    cb.imulR32Imm(R_RAX, imm29);
                },
                .mul_add_imm_i32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.imulR32Mem(R_RAX, R_VALS, db);
                    cb.aluR32Imm(0, R_RAX, imm29);
                },
                .scale_add_i32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.imulR32Imm(R_RAX, imm29);
                    cb.aluR32Mem(0x03, R_RAX, R_VALS, db);
                },
                .scale_sub_i32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.imulR32Imm(R_RAX, imm29);
                    cb.aluR32Mem(0x2B, R_RAX, R_VALS, db);
                },
                .shl_add_i32 => {
                    cb.loadR32(R_R9, R_VALS, db);
                    cb.aluR32Imm(7, R_R9, 32);
                    try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .trap_shift);
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.movR32R32(R_CL_SCRATCH, R_R9);
                    cb.shiftR32Cl(4, R_RAX);
                    cb.aluR32Mem(0x03, R_RAX, R_VALS, reg_c_disp);
                },
                .clamp_i32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.loadR32(R_R9, R_VALS, db);
                    cb.cmpR32R32(R_RAX, R_R9);
                    cb.cmovccR32R32(0x4C, R_RAX, R_R9); // cmovl
                    cb.loadR32(R_R9, R_VALS, reg_c_disp);
                    cb.cmpR32R32(R_RAX, R_R9);
                    cb.cmovccR32R32(0x4F, R_RAX, R_R9); // cmovg
                },
            }
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        @intFromEnum(Op.conv_scalar) => {
            const s16 = func.predecoded.fused_stream[pc];
            const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(s16.imm32)));
            const static_dst = (s16.extra != 0);
            if (conv == .checked_to_f64) {
                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const is_i32 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                const is_u32 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
                const is_f64 = cb.jccRel32(CC_E);
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(is_u32);
                cb.loadR32(R_RAX, R_VALS, da); // zero-extends u32 -> 64-bit %rax!
                cb.b(0xF2);
                cb.b(0x48);
                cb.b(0x0F);
                cb.b(0x2A);
                cb.b(0xC0); // cvtsi2sd %rax, %xmm0
                const cvt_done1 = cb.jmpRel32();
                cb.patchRel32Here(is_f64);
                cb.sseSdMem(0x10, 0, R_VALS, da);
                const cvt_done2 = cb.jmpRel32();
                cb.patchRel32Here(is_i32);
                cb.loadR32(R_R9, R_VALS, da);
                cb.b(0xF2);
                cb.b(0x41);
                cb.b(0x0F);
                cb.b(0x2A);
                cb.b(0xC1); // cvtsi2sd %r9d, %xmm0
                cb.patchRel32Here(cvt_done1);
                cb.patchRel32Here(cvt_done2);
                cb.canonF64Xmm0AndStore(ddst);
                if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                return false;
            }
            if (conv == .checked_to_f32) {
                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const is_i32 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
                const is_f64 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.sseSsMem(0x10, 0, R_VALS, da);
                const cvt_d1 = cb.jmpRel32();
                cb.patchRel32Here(is_f64);
                cb.b(0xF2);
                cb.rexOpt(0, 0, 0, R_VALS, false);
                cb.b(0x0F);
                cb.b(0x5A);
                cb.modrmDisp(0, R_VALS, da); // cvtsd2ss [r13 + da], %xmm0
                // Bail to cold_pure on NaN/Inf/f32-overflow so r01-t-narrow and NaN canon stay exact.
                cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0); // movd %xmm0, %eax
                cb.b(0x25); cb.u32le(0x7F80_0000); // and $0x7F800000, %eax
                cb.b(0x3D); cb.u32le(0x7F80_0000); // cmp $0x7F800000, %eax
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
                const cvt_d2 = cb.jmpRel32();
                cb.patchRel32Here(is_i32);
                cb.loadR32(R_R9, R_VALS, da);
                cb.b(0xF3);
                cb.b(0x41);
                cb.b(0x0F);
                cb.b(0x2A);
                cb.b(0xC1); // cvtsi2ss %r9d, %xmm0
                cb.patchRel32Here(cvt_d1);
                cb.patchRel32Here(cvt_d2);
                cb.canonF32Xmm0AndStore(ddst);
                if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
            return true;
        },
        @intFromEnum(Op.super_br_if_eq_imm) => {
            const s16 = func.predecoded.fused_stream[pc];
            const is_null = (s16.extra & 1) != 0;
            const invert = (s16.extra & 2) != 0;
            const is_u32 = (s16.extra & 4) != 0;
            const sa: i32 = @as(i32, s16.a) * 8;
            if (is_null) {
                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, if (invert) CC_NE else CC_E, @intCast(s16.imm32));
            } else {
                const want_tag: u8 = if (is_u32) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32);
                const imm_cmp: i32 = if (is_u32) @bitCast(@as(u32, s16.b)) else @as(i32, @as(i16, @bitCast(s16.b)));
                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                cb.aluR32Imm(7, R_RAX, want_tag);
                const tag_miss = cb.jccRel32(CC_NE);
                cb.loadR32(R_R9, R_VALS, sa);
                cb.aluR32Imm(7, R_R9, imm_cmp);
                const take_off = cb.jccRel32(if (invert) CC_NE else CC_E);
                const no_take_off = cb.jmpRel32();
                cb.patchRel32Here(tag_miss);
                const tag_miss_jmp = if (invert) cb.jmpRel32() else 0;
                cb.patchRel32Here(no_take_off);
                // Fallthrough -> pc + 1
                const next_pc = pc + 1;
                cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
                cb.aluR64Imm(0, R_RAX, @intCast(bc_cost));
                cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
                cb.aluR64Imm(0, R_RAX, @intCast(blocks[next_pc].phys_cost));
                cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
                try cb.emitDeoptTgtJcc(alloc, CC_A, pc, bs, bc_cost, next_pc);
                const ft_end = cb.jmpRel32();
                cb.patchRel32Here(take_off);
                if (invert) cb.patchRel32Here(tag_miss_jmp);
                try cb.emitBranchEnd(alloc, fn_idx, blocks, pc, bs, bc_cost, @intCast(s16.imm32));
                cb.patchRel32Here(ft_end);
            }
            return true;
        },
        @intFromEnum(Op.macro_branch_loop) => {
            const s16 = func.predecoded.fused_stream[pc];
            const sub: bc.MacroBranchLoop = @enumFromInt(bc.unpackMacroSub(s16.imm32));
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const tgt_pc: usize = s16.dst;
            if (sub == .fuel_inc_lt_br_i32) {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
                cb.loadR32(R_R9, R_VALS, sa);
                cb.aluR32Imm(0, R_R9, bc.unpackMacroImm29(s16.imm32));
                cb.storeR64(R_VALS, sa, R_R9);
                cb.aluR32Mem(0x3B, R_R9, R_VALS, sb);
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, CC_L, tgt_pc);
                return true;
            }
            cb.loadR32(R_R9, R_VALS, sa);
            if (sub == .br_if_lt_imm_i32) {
                cb.aluR32Imm(7, R_R9, bc.unpackMacroImm29(s16.imm32));
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, CC_L, tgt_pc);
                return true;
            }
            cb.aluR32Mem(0x3B, R_R9, R_VALS, sb);
            const cc: u8 = switch (sub) {
                .br_if_lt_i32 => CC_L,
                .br_if_le_i32 => CC_LE,
                .br_if_ge_i32 => CC_GE,
                .br_if_gt_i32 => CC_G,
                .br_if_eq_i32 => CC_E,
                .br_if_ne_i32 => CC_NE,
                else => unreachable,
            };
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, tgt_pc);
            return true;
        },
        @intFromEnum(Op.scratch_span_get) => {
            const s16 = func.predecoded.fused_stream[pc];
            const const_idx = (s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0;
            const static_dst = (s16.extra & 1) != 0;
            if ((s16.extra & super_mod.SCRATCH_GET_EXTRA_FUSED_IDX) != 0) {
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
                return true;
            }
            try cb.emitScratchLookup(alloc, @intCast(s16.a), pc, bs, bc_cost);
            if (const_idx) {
                if (s16.imm32 < 0) {
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
                    return true;
                }
                cb.movImm32z(R_R9, @bitCast(s16.imm32));
            } else {
                const idx_is_static_int = s16.b >= func.param_count and
                    s16.b < func.predecoded.entry_tags.len and
                    func.predecoded.is_static_scalar.isSet(s16.b) and
                    (func.predecoded.entry_tags[s16.b] == .i32 or func.predecoded.entry_tags[s16.b] == .u32);
                if (!idx_is_static_int) {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const oi = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                    cb.patchRel32Here(oi);
                }
                cb.loadR32(R_R9, R_VALS, @as(i32, s16.b) * 8);
            }
            cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
            cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
            const sdst: i32 = @as(i32, s16.dst) * 8;
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
            const k_f64 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
            const k_i32 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
            const k_u32 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
            const k_f32 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
            const k_u8 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
            const k_i8 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
            const k_bool = cb.jccRel32(CC_E);
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
            cb.patchRel32Here(k_bool);
            cb.loadIdxU8z(R_R9, R_R10, R_R9);
            cb.xorR32R32(R_RAX, R_RAX);
            cb.testR32R32(R_R9, R_R9);
            cb.setccR8(0x95, R_RAX);
            cb.storeR64(R_VALS, sdst, R_RAX);
            if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
            const ke_bool = cb.jmpRel32();
            cb.patchRel32Here(k_i8);
            cb.loadIdxI8Scale(R_RAX, R_R10, R_R9, 0);
            cb.storeR64(R_VALS, sdst, R_RAX);
            if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
            const ke_i8 = cb.jmpRel32();
            cb.patchRel32Here(k_u8);
            cb.loadIdxU8z(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, sdst, R_RAX);
            if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32));
            const ke_u8 = cb.jmpRel32();
            cb.patchRel32Here(k_f64);
            cb.loadIdxR64(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, sdst, R_RAX);
            if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
            const ke_f64 = cb.jmpRel32();
            cb.patchRel32Here(k_i32);
            cb.loadIdxR32(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, sdst, R_RAX);
            if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
            const ke_i32 = cb.jmpRel32();
            cb.patchRel32Here(k_u32);
            cb.loadIdxR32(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, sdst, R_RAX);
            if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32));
            const ke_u32 = cb.jmpRel32();
            cb.patchRel32Here(k_f32);
            cb.loadIdxR32(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, sdst, R_RAX);
            if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
            cb.patchRel32Here(ke_bool);
            cb.patchRel32Here(ke_i8);
            cb.patchRel32Here(ke_u8);
            cb.patchRel32Here(ke_f64);
            cb.patchRel32Here(ke_i32);
            cb.patchRel32Here(ke_u32);
            return false;
        },
        @intFromEnum(Op.const_f32) => {
            cb.movImm32z(R_RAX, @bitCast(ins.imm32));
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
            return false;
        },
        @intFromEnum(Op.int_wrap) => {
            // Fast tag check for i32/u32; floats, undef/null, refs, and handles route to tag-safe cold_pure.
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const iw_ok = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.patchRel32Here(iw_ok);
            switch (ins.imm32) {
                8 => {
                    cb.rexOpt(0, R_RAX, 0, R_VALS, false);
                    cb.b(0x0F);
                    cb.b(0xBE);
                    cb.modrmDisp(R_RAX, R_VALS, da); // movsbl
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                },
                -8 => {
                    cb.loadU8z(R_RAX, R_VALS, da);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
                },
                16 => {
                    cb.rexOpt(0, R_RAX, 0, R_VALS, false);
                    cb.b(0x0F);
                    cb.b(0xBF);
                    cb.modrmDisp(R_RAX, R_VALS, da); // movswl
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                },
                -16 => {
                    cb.loadU16z(R_RAX, R_VALS, da);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
                },
                -32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
                },
                64 => {
                    cb.loadR64(R_RAX, R_VALS, da);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i64));
                },
                -64 => {
                    cb.loadR64(R_RAX, R_VALS, da);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u64));
                },
                else => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                },
            }
            return false;
        },
        @intFromEnum(Op.lt_u32) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.xorR32R32(R_RAX, R_RAX);
            cb.loadR32(R_R9, R_VALS, da);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
            cb.setccR8(0x92, R_RAX); // setb
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
            return false;
        },
        @intFromEnum(Op.add_f64), @intFromEnum(Op.sub_f64), @intFromEnum(Op.mul_f64), @intFromEnum(Op.div_f64) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            const opb: u8 = switch (opc) {
                @intFromEnum(Op.add_f64) => 0x58,
                @intFromEnum(Op.sub_f64) => 0x5C,
                @intFromEnum(Op.mul_f64) => 0x59,
                else => 0x5E,
            };
            cb.sseSdMem(0x10, 0, R_VALS, da);
            cb.sseSdMem(opb, 0, R_VALS, db);
            cb.canonF64Xmm0AndStore(ddst);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
            return false;
        },
        @intFromEnum(Op.neg_f64) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_RAX, R_VALS, da);
            cb.movImm64(R_R9, 0x8000_0000_0000_0000);
            cb.xorR64R64(R_RAX, R_R9);
            cb.b(0x66);
            cb.b(0x48);
            cb.b(0x0F);
            cb.b(0x6E);
            cb.b(0xC0); // movq %rax, %xmm0
            cb.canonF64Xmm0AndStore(ddst);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
            return false;
        },
        @intFromEnum(Op.lt_f64), @intFromEnum(Op.le_f64), @intFromEnum(Op.gt_f64), @intFromEnum(Op.ge_f64) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            const is_lt_le = (opc == @intFromEnum(Op.lt_f64) or opc == @intFromEnum(Op.le_f64));
            const is_strict = (opc == @intFromEnum(Op.lt_f64) or opc == @intFromEnum(Op.gt_f64));
            cb.xorR32R32(R_RAX, R_RAX);
            cb.sseSdMem(0x10, 0, R_VALS, if (is_lt_le) db else da);
            cb.ucomisdMem(0, R_VALS, if (is_lt_le) da else db);
            cb.setccR8(if (is_strict) 0x97 else 0x93, R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
            return false;
        },
        @intFromEnum(Op.add_f32), @intFromEnum(Op.sub_f32), @intFromEnum(Op.mul_f32), @intFromEnum(Op.div_f32) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.f32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            const opb: u8 = switch (opc) {
                @intFromEnum(Op.add_f32) => 0x58,
                @intFromEnum(Op.sub_f32) => 0x5C,
                @intFromEnum(Op.mul_f32) => 0x59,
                else => 0x5E,
            };
            cb.sseSsMem(0x10, 0, R_VALS, da);
            cb.sseSsMem(opb, 0, R_VALS, db);
            cb.canonF32Xmm0AndStore(ddst);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
            return false;
        },
        @intFromEnum(Op.strict_eq) => {
            const invert = ins.imm32 != 0;
            cb.xorR32R32(R_RAX, R_RAX);
            cb.loadU8z(R_R10, R_TAGS, @intCast(ins.a));
            cb.loadU8z(R_R11, R_TAGS, @intCast(ins.b));
            cb.cmpR32R32(R_R10, R_R11);
            const tag_ne = cb.jccRel32(CC_NE);
            // undefined(0), null(1)
            cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.@"null"));
            const eq_const = cb.jccRel32(CC_BE);
            // f64(4)
            cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.f64));
            const is_f64 = cb.jccRel32(CC_E);
            // bool(2), i32(3), u32(11)
            cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.bool));
            const is_i32_a = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.i32));
            const is_i32_b = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.patchRel32Here(is_i32_a);
            cb.patchRel32Here(is_i32_b);
            cb.loadR32(R_R9, R_VALS, da);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
            cb.setccR8(if (invert) 0x95 else 0x94, R_RAX);
            const eq_done_i = cb.jmpRel32();
            cb.patchRel32Here(is_f64);
            cb.sseSdMem(0x10, 0, R_VALS, da);
            cb.ucomisdMem(0, R_VALS, db);
            const f64_nan = cb.jccRel32(0x8A); // jp (unordered / NaN)
            cb.setccR8(if (invert) 0x95 else 0x94, R_RAX);
            const eq_done_f = cb.jmpRel32();
            cb.patchRel32Here(tag_ne);
            cb.patchRel32Here(f64_nan);
            cb.movImm32z(R_RAX, if (invert) 1 else 0);
            const eq_done_n = cb.jmpRel32();
            cb.patchRel32Here(eq_const);
            cb.movImm32z(R_RAX, if (invert) 0 else 1);
            cb.patchRel32Here(eq_done_i);
            cb.patchRel32Here(eq_done_f);
            cb.patchRel32Here(eq_done_n);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
            return false;
        },
        @intFromEnum(Op.scratch_span_set) => {
            const s16 = func.predecoded.fused_stream[pc];
            const is_imm = s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT;
            const is_copy = s16.extra == super_mod.SCRATCH_SET_EXTRA_COPY_SPAN;
            if (!is_imm and !is_copy and s16.extra != 0 and s16.extra != super_mod.SCRATCH_SET_EXTRA_FUSED_IDX) {
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
                return true;
            }
            if (is_copy) {
                const src_span_reg: u8 = @intCast(s16.dst);
                const src_idx_reg: u16 = @intCast(s16.imm32);
                try cb.emitScratchLookup(alloc, src_span_reg, pc, bs, bc_cost);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(src_idx_reg));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const osi = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(osi);
                cb.loadR32(R_R9, R_VALS, @as(i32, src_idx_reg) * 8);
                cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
                cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
                // Save src elem_kind in %xmm1
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x6E);
                cb.b(0xC8); // movd %eax, %xmm1
                cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
                // Load src element into %xmm0 (4B / 8B / 1B)
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
                const s4a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
                const s4b = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
                const s4c = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
                const s8a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I64);
                const s8b = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U64);
                const s8c = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
                const s1a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
                const s1b = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(s1a);
                cb.patchRel32Here(s1b);
                cb.loadIdxU8z(R_RAX, R_R10, R_R9);
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x6E);
                cb.b(0xC0); // movd %eax, %xmm0
                const sld1 = cb.jmpRel32();
                cb.patchRel32Here(s8a);
                cb.patchRel32Here(s8b);
                cb.patchRel32Here(s8c);
                cb.loadIdxR64(R_RAX, R_R10, R_R9);
                cb.b(0x66);
                cb.b(0x48);
                cb.b(0x0F);
                cb.b(0x6E);
                cb.b(0xC0); // movq %rax, %xmm0
                const sld8 = cb.jmpRel32();
                cb.patchRel32Here(s4a);
                cb.patchRel32Here(s4b);
                cb.patchRel32Here(s4c);
                cb.loadIdxR32(R_RAX, R_R10, R_R9);
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x6E);
                cb.b(0xC0); // movd %eax, %xmm0
                cb.patchRel32Here(sld1);
                cb.patchRel32Here(sld8);
                // Lookup dst span and verify mutability, bounds, and matching elem_kind
                try cb.emitScratchLookup(alloc, @intCast(s16.a), pc, bs, bc_cost);
                cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const odi = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(odi);
                cb.loadR32(R_R9, R_VALS, @as(i32, s16.b) * 8);
                cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
                cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
                cb.b(0x66);
                cb.b(0x41);
                cb.b(0x0F);
                cb.b(0x7E);
                cb.b(0xCB); // movd %xmm1, %r11d
                cb.cmpR32R32(R_RAX, R_R11);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
                const d4a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
                const d4b = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
                const d4c = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
                const d8a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I64);
                const d8b = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U64);
                const d8c = cb.jccRel32(CC_E);
                // 1B store
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x7E);
                cb.b(0xC0); // movd %xmm0, %eax
                cb.storeIdxU8(R_R10, R_R9, R_RAX);
                const dce1 = cb.jmpRel32();
                cb.patchRel32Here(d8a);
                cb.patchRel32Here(d8b);
                cb.patchRel32Here(d8c);
                cb.b(0x66);
                cb.b(0x48);
                cb.b(0x0F);
                cb.b(0x7E);
                cb.b(0xC0); // movq %xmm0, %rax
                cb.storeIdxR64(R_R10, R_R9, R_RAX);
                const dce8 = cb.jmpRel32();
                cb.patchRel32Here(d4a);
                cb.patchRel32Here(d4b);
                cb.patchRel32Here(d4c);
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x7E);
                cb.b(0xC0); // movd %xmm0, %eax
                cb.storeIdxR32(R_R10, R_R9, R_RAX);
                cb.patchRel32Here(dce1);
                cb.patchRel32Here(dce8);
                return false;
            }
            try cb.emitScratchLookup(alloc, @intCast(s16.a), pc, bs, bc_cost);
            cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
            // Index tag must be i32 or u32 (skip check when static scalar proves it).
            const set_idx_static_int = s16.b >= func.param_count and
                s16.b < func.predecoded.entry_tags.len and
                func.predecoded.is_static_scalar.isSet(s16.b) and
                (func.predecoded.entry_tags[s16.b] == .i32 or func.predecoded.entry_tags[s16.b] == .u32);
            if (!set_idx_static_int) {
                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const oi = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(oi);
            }
            cb.loadR32(R_R9, R_VALS, @as(i32, s16.b) * 8);
            cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
            cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
            if (is_imm) {
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
                const k4a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
                const k4b = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
                const k1a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(k1a);
                cb.movImm32z(R_RAX, @bitCast(s16.imm32));
                cb.storeIdxU8(R_R10, R_R9, R_RAX);
                const k_end = cb.jmpRel32();
                cb.patchRel32Here(k4a);
                cb.patchRel32Here(k4b);
                cb.movImm32z(R_RAX, @bitCast(s16.imm32));
                cb.storeIdxR32(R_R10, R_R9, R_RAX);
                cb.patchRel32Here(k_end);
                return false;
            }
            const sdst: i32 = @as(i32, s16.dst) * 8;
            // I32 / U32
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
            const k4a = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
            const k4b = cb.jccRel32(CC_E);
            // F64
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
            const k8f = cb.jccRel32(CC_E);
            // F32
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
            const k4f = cb.jccRel32(CC_E);
            // U8 / I8
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
            const k1a = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            // 1B int
            cb.patchRel32Here(k1a);
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.dst));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const ti1 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.patchRel32Here(ti1);
            cb.loadR32(R_RAX, R_VALS, sdst);
            cb.storeIdxU8(R_R10, R_R9, R_RAX);
            const ke1 = cb.jmpRel32();
            // 4B int
            cb.patchRel32Here(k4a);
            cb.patchRel32Here(k4b);
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.dst));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const ti4 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.patchRel32Here(ti4);
            cb.loadR32(R_RAX, R_VALS, sdst);
            cb.storeIdxR32(R_R10, R_R9, R_RAX);
            const ke4 = cb.jmpRel32();
            // F32 (+qNaN canon)
            cb.patchRel32Here(k4f);
            cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR32(R_RAX, R_VALS, sdst);
            cb.canonF32EaxToMem(R_R10, R_R9);
            const ke4f = cb.jmpRel32();
            // F64 (+qNaN canon)
            cb.patchRel32Here(k8f);
            cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR64(R_RAX, R_VALS, sdst);
            cb.canonF64RaxToMem(R_R10, R_R9);
            cb.patchRel32Here(ke1);
            cb.patchRel32Here(ke4);
            cb.patchRel32Here(ke4f);
            return false;
        },
        @intFromEnum(Op.str_len) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.string));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.string_obj));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_RAX, R_R10, OFF_OBJ_AUX_U32);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
            return false;
        },
        @intFromEnum(Op.str_char_code_at), @intFromEnum(Op.str_view_byte_at) => {
            const is_char = (opc == @intFromEnum(Op.str_char_code_at));
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.string));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.string_obj));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            if (is_char) {
                cb.loadR32(R_RAX, R_R10, OFF_OBJ_AUX_U32);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_OBJ_BYTES_LEN);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            }
            cb.loadR32(R_R9, R_VALS, db);
            cb.cmpR64Mem(R_R9, R_R10, OFF_OBJ_BYTES_LEN);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadIdxU8z(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), if (is_char) @intFromEnum(ValTag.i32) else @intFromEnum(ValTag.u32));
            return false;
        },
        @intFromEnum(Op.map_get) => {
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .map_get_slow);
            return true;
        },
        @intFromEnum(Op.set_has) => {
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .set_has_slow);
            return true;
        },
        @intFromEnum(Op.const_str) => {
            const s_idx: usize = @intCast(ins.imm32);
            if (s_idx < mod.const_pool_str.len and !func.predecoded.is_pure_scalar_frame and func.predecoded.may_hold_ref.isSet(ins.dst)) {
                const units = mod.const_pool_str[s_idx];
                const is_ascii = blk: {
                    if (units.len < 2 or units.len > 64) break :blk false;
                    for (units) |u| {
                        if (u >= 128) break :blk false;
                    }
                    break :blk true;
                };
                if (is_ascii) {
                    const hdr_size: usize = comptime std.mem.alignForward(usize, @sizeOf(gc_mod.GcObject), 8);
                    const layout_total: usize = comptime std.mem.alignForward(usize, hdr_size + 64, 8);
                    _ = layout_total;
                    const total_bytes: usize = std.mem.alignForward(usize, hdr_size + units.len, 8);
                    cb.cmpMem8Imm8(R_FS, OFF_FS_CUR_PURE, 0);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.cmpMem8Imm8(R_FS, OFF_FS_MAJOR_MARKING, 0);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.loadR64(R_RAX, R_FS, OFF_FS_NURSERY_CUR);
                    cb.leaR64(R_R9, R_RAX, @intCast(total_bytes));
                    cb.cmpR64Mem(R_R9, R_FS, OFF_FS_EFF_NURSERY_LIMIT);
                    try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
                    // Zero-fill header.
                    cb.xorR32R32(R_R10, R_R10);
                    cb.movR64R64(R_R11, R_RAX);
                    const z_top = cb.pos;
                    cb.storeR64(R_R11, 0, R_R10);
                    cb.aluR64Imm(0, R_R11, 8);
                    cb.cmpR64R64(R_R11, R_R9);
                    cb.b(0x72);
                    const z_rel8: i8 = @intCast(@as(isize, @intCast(z_top)) - @as(isize, @intCast(cb.pos + 1)));
                    cb.b(@bitCast(z_rel8));
                    // Copy ASCII payload bytes in 8-byte chunks.
                    var off_b: usize = 0;
                    while (off_b < units.len) : (off_b += 8) {
                        var word: u64 = 0;
                        const end_b = @min(off_b + 8, units.len);
                        for (off_b..end_b) |bi| {
                            word |= @as(u64, @truncate(units[bi])) << @intCast((bi - off_b) * 8);
                        }
                        cb.movImm64(R_R10, word);
                        cb.storeR64(R_RAX, @intCast(hdr_size + off_b), R_R10);
                    }
                    // Assign unique id from `vm.rt.gc.next_id`.
                    cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                    cb.loadR64(R_R10, R_R10, OFF_VM_RT);
                    cb.loadR64(R_R11, R_R10, OFF_RT_GC_NEXT_ID);
                    cb.storeR64(R_RAX, OFF_OBJ_ID, R_R11);
                    cb.aluR64Imm(0, R_R11, 1);
                    cb.storeR64(R_R10, OFF_RT_GC_NEXT_ID, R_R11);
                    // Populate GcObject fields matching `allocStringU16`.
                    cb.storeImm8(R_RAX, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.string_obj));
                    cb.storeImm8(R_RAX, OFF_OBJ_GEN, @intFromEnum(gc_mod.Generation.young));
                    cb.storeImm8(R_RAX, OFF_OBJ_COLOR, @intFromEnum(gc_mod.MarkColor.white));
                    cb.storeImm8(R_RAX, OFF_OBJ_ALLOC_MODE, @intFromEnum(gc_mod.AllocMode.nursery));
                    cb.storeImm32_64(R_RAX, OFF_OBJ_SCALARS_PTR, 8);
                    cb.storeImm32_64(R_RAX, OFF_OBJ_EDGES_PTR, 8);
                    cb.leaR64(R_R10, R_RAX, @intCast(hdr_size));
                    cb.storeR64(R_RAX, OFF_OBJ_BYTES_PTR, R_R10);
                    cb.storeImm32_64(R_RAX, OFF_OBJ_BYTES_LEN, @intCast(units.len));
                    cb.storeImm32_32(R_RAX, OFF_OBJ_AUX_U32, @intCast(units.len));
                    cb.storeImm32_32(R_RAX, OFF_OBJ_AUX_U32_2, 1);
                    cb.storeImm32_64(R_RAX, OFF_OBJ_APPROX_BYTES, @intCast(total_bytes));
                    // Commit nursery bump + young list append + fast_alloc_count.
                    cb.storeR64(R_FS, OFF_FS_NURSERY_CUR, R_R9);
                    cb.loadR64(R_R9, R_FS, OFF_FS_YOUNG_PTR);
                    cb.loadR64(R_R10, R_FS, OFF_FS_YOUNG_LEN);
                    cb.storeIdxR64(R_R9, R_R10, R_RAX);
                    cb.aluR64Imm(0, R_R10, 1);
                    cb.storeR64(R_FS, OFF_FS_YOUNG_LEN, R_R10);
                    cb.loadR32(R_R10, R_FS, OFF_FS_FAST_ALLOC_COUNT);
                    cb.aluR32Imm(0, R_R10, 1);
                    cb.storeR32(R_FS, OFF_FS_FAST_ALLOC_COUNT, R_R10);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.string));
                    bcache.clear();
                    return false;
                }
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.vec_op) => {
            const op_u: u32 = @bitCast(ins.imm32);
            const base_op: u8 = @truncate(op_u & 0xFF);
            const vkind: u8 = @truncate((op_u >> 8) & 0xFF);
            if ((op_u & regtypes.VEC_IMM_VREG_PACKED) == 0 and vkind == rt_mod.vec_math.VEC_KIND_VEC2F) {
                if (base_op == rt_mod.vec_math.VEC_OP_SCALE and ins.b >= 2) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    loop_emit.emitLoadVec2Low(cb, 0, R_VALS, da);
                    cb.sseSsMem(0x10, 1, R_VALS, da + 8);
                    cb.shufPsRR(1, 1, 0x00);
                    cb.ssePsRR(0x59, 0, 1);
                    cb.canonVec4XmmInPlace(0);
                    loop_emit.emitStoreVec2Low(cb, R_VALS, ddst, 0);
                    if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    return false;
                }
                if (base_op == rt_mod.vec_math.VEC_OP_CLAMP and ins.b >= 3) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec2f));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.vec2f));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    loop_emit.emitVec2fClampRegs(cb, R_R9, da, da + 8, da + 16, ddst);
                    if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    return false;
                }
            }
            return oop_mod.emitOopOrHeapInst(cb, alloc, mod, epoch, hook_info, fn_idx, func, pc, bs, bc_cost, ins, fn_eligible, bcache);
        },
        @intFromEnum(Op.byte_op) => {
            const bc_mod = rt_mod.binary_codec;
            const s16 = func.predecoded.fused_stream[pc];
            const bop: u16 = @truncate(@as(u32, @bitCast(s16.imm32)));
            const is_write = switch (bop) {
                bc_mod.BYTE_OP_WRITE_U8, bc_mod.BYTE_OP_WRITE_I8,
                bc_mod.BYTE_OP_WRITE_U16_LE, bc_mod.BYTE_OP_WRITE_U16_BE,
                bc_mod.BYTE_OP_WRITE_I16_LE, bc_mod.BYTE_OP_WRITE_I16_BE,
                bc_mod.BYTE_OP_WRITE_I32_LE, bc_mod.BYTE_OP_WRITE_I32_BE,
                bc_mod.BYTE_OP_WRITE_U32_LE, bc_mod.BYTE_OP_WRITE_U32_BE,
                bc_mod.BYTE_OP_WRITE_F32_LE, bc_mod.BYTE_OP_WRITE_F32_BE,
                => true,
                else => false,
            };
            const width: u32 = switch (bop) {
                bc_mod.BYTE_OP_READ_U8, bc_mod.BYTE_OP_READ_I8, bc_mod.BYTE_OP_WRITE_U8, bc_mod.BYTE_OP_WRITE_I8 => 1,
                bc_mod.BYTE_OP_READ_U16_LE, bc_mod.BYTE_OP_READ_U16_BE, bc_mod.BYTE_OP_READ_I16_LE, bc_mod.BYTE_OP_READ_I16_BE,
                bc_mod.BYTE_OP_WRITE_U16_LE, bc_mod.BYTE_OP_WRITE_U16_BE, bc_mod.BYTE_OP_WRITE_I16_LE, bc_mod.BYTE_OP_WRITE_I16_BE,
                => 2,
                bc_mod.BYTE_OP_READ_I32_LE, bc_mod.BYTE_OP_READ_I32_BE, bc_mod.BYTE_OP_READ_U32_LE, bc_mod.BYTE_OP_READ_U32_BE,
                bc_mod.BYTE_OP_READ_F32_LE, bc_mod.BYTE_OP_READ_F32_BE,
                bc_mod.BYTE_OP_WRITE_I32_LE, bc_mod.BYTE_OP_WRITE_I32_BE, bc_mod.BYTE_OP_WRITE_U32_LE, bc_mod.BYTE_OP_WRITE_U32_BE,
                bc_mod.BYTE_OP_WRITE_F32_LE, bc_mod.BYTE_OP_WRITE_F32_BE,
                => 4,
                else => 0,
            };
            const is_be = switch (bop) {
                bc_mod.BYTE_OP_READ_U16_BE, bc_mod.BYTE_OP_READ_I16_BE,
                bc_mod.BYTE_OP_READ_I32_BE, bc_mod.BYTE_OP_READ_U32_BE, bc_mod.BYTE_OP_READ_F32_BE,
                bc_mod.BYTE_OP_WRITE_U16_BE, bc_mod.BYTE_OP_WRITE_I16_BE,
                bc_mod.BYTE_OP_WRITE_I32_BE, bc_mod.BYTE_OP_WRITE_U32_BE, bc_mod.BYTE_OP_WRITE_F32_BE,
                => true,
                else => false,
            };
            const is_f32 = (bop == bc_mod.BYTE_OP_READ_F32_LE or bop == bc_mod.BYTE_OP_READ_F32_BE or
                bop == bc_mod.BYTE_OP_WRITE_F32_LE or bop == bc_mod.BYTE_OP_WRITE_F32_BE);
            const is_signed = (bop == bc_mod.BYTE_OP_READ_I8 or bop == bc_mod.BYTE_OP_READ_I16_LE or
                bop == bc_mod.BYTE_OP_READ_I16_BE or bop == bc_mod.BYTE_OP_READ_I32_LE or bop == bc_mod.BYTE_OP_READ_I32_BE);
            if (width != 0 and (!is_write or s16.b != 0xFFFF)) {
                // Validate cursor tag (`byte_reader` or `byte_writer`) and resolve `ByteCursorSlot` in `vm.rt.byte_cursors`.
                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.byte_reader));
                const ok_br = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.byte_writer));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                cb.patchRel32Here(ok_br);
                cb.loadR64(R_RAX, R_VALS, @as(i32, s16.a) * 8);
                cb.movR64R64(R_R9, R_RAX);
                cb.shrR64Imm8(R_R9, 32); // gen
                cb.testR32R32(R_R9, R_R9);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .byte_op_slow);
                cb.b(0x89); cb.b(0xC0); // mov %eax, %eax (zero-ext handle idx)
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.loadR64(R_R11, R_R10, OFF_VM_RT);
                cb.cmpR64Mem(R_RAX, R_R11, OFF_RT_BC_SLOTS_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .byte_op_slow);
                cb.loadR64(R_R11, R_R11, OFF_RT_BC_SLOTS_PTR);
                cb.imulR64Imm(R_RAX, R_RAX, @sizeOf(bc_mod.ByteCursorSlot));
                cb.addR64R64(R_R11, R_RAX); // %r11 = *ByteCursorSlot
                cb.cmpR32Mem(R_R9, R_R11, OFF_BCS_GEN);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                cb.cmpMem8Imm8(R_R11, OFF_BCS_BACKING, @intFromEnum(bc_mod.BackingKind.scratch_span));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                if (is_write) {
                    cb.cmpMem8Imm8(R_R11, OFF_BCS_IS_WRITER, 0);
                    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .byte_op_slow);
                }
                // Resolve `slot.scratch_handle` in `vm.scratch_cache[hash]`. (%r10 = vm, %r11 = slot)
                cb.loadR64(R_RAX, R_R11, OFF_BCS_SCRATCH_HANDLE);
                cb.testR64R64(R_RAX, R_RAX);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .byte_op_slow);
                cb.movR64R64(R_R9, R_RAX);
                cb.shrR64Imm8(R_R9, 5);
                cb.xorR64R64(R_R9, R_RAX);
                cb.andR32Imm32(R_R9, 31);
                cb.imulR64Imm(R_R9, R_R9, @sizeOf(interp.ScratchCacheEntry));
                cb.leaR64(R_R10, R_R10, OFF_VM_SCRATCH_CACHE);
                cb.addR64R64(R_R10, R_R9); // %r10 = *ScratchCacheEntry
                cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_HANDLE);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                cb.loadR64(R_RAX, R_FS, OFF_FS_SC_EPOCH);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_EPOCH);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_KIND, values.SCRATCH_ELEM_U8);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                if (is_write) {
                    cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .byte_op_slow);
                    // Validate argument tag BEFORE mutating bytes or cursor offset.
                    if (is_f32) {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.f32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                    } else {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        const ok_u = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                        cb.patchRel32Here(ok_u);
                    }
                }
                // Check `u64(slot.offset) + width <= u64(view.len)`.
                cb.loadR32(R_R9, R_R11, OFF_BCS_OFFSET); // zero-ext u32 -> u64
                cb.leaR64(R_RAX, R_R9, @intCast(width));
                cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_VIEW_LEN);
                // Note: OFF_SCE_VIEW_LEN is u32, compare 32-bit after 64-bit overflow check!
                cb.loadR32(R_RAX, R_R10, OFF_SCE_VIEW_LEN);
                cb.movqXmmFromGpr(0, R_RAX);
                cb.leaR64(R_RAX, R_R9, @intCast(width));
                cb.movqXmmFromGpr(1, R_R11); // save slot ptr in xmm1
                cb.movqGprFromXmm(R_R11, 0); // r11 = view.len (zero-ext u64)
                cb.cmpR64R64(R_RAX, R_R11);
                try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .byte_op_slow);
                cb.movqGprFromXmm(R_R11, 1); // restore slot ptr
                cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR); // r10 = view.ptr, r9 = offset
                if (is_write) {
                    cb.loadR32(R_RAX, R_VALS, @as(i32, s16.b) * 8);
                    if (is_f32) {
                        cb.movdXmmFromGpr(0, R_RAX);
                        cb.ucomissRR(0, 0);
                        const nf_ok = cb.jccRel32(0x8B); // jnp
                        cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                        cb.patchRel32Here(nf_ok);
                    }
                    switch (width) {
                        1 => cb.storeIdxU8Scale(R_R10, R_R9, 0, R_RAX),
                        2 => {
                            if (is_be) cb.rolR16Imm8(R_RAX, 8);
                            cb.storeIdxU16Scale(R_R10, R_R9, 0, R_RAX);
                        },
                        4 => {
                            if (is_be) cb.bswapR32(R_RAX);
                            cb.storeIdxR32Scale(R_R10, R_R9, 0, R_RAX);
                        },
                        else => unreachable,
                    }
                    cb.aluR32Imm(0, R_R9, @intCast(width));
                    cb.storeR32(R_R11, OFF_BCS_OFFSET, R_R9);
                    return false;
                }
                switch (width) {
                    1 => {
                        if (is_signed) cb.loadIdxI8Scale(R_RAX, R_R10, R_R9, 0) else cb.loadIdxU8Scale(R_RAX, R_R10, R_R9, 0);
                    },
                    2 => {
                        cb.loadIdxU16Scale(R_RAX, R_R10, R_R9, 0);
                        if (is_be) cb.rolR16Imm8(R_RAX, 8);
                        if (is_signed) cb.movsxI16R32(R_RAX, R_RAX);
                    },
                    4 => {
                        cb.loadIdxR32Scale(R_RAX, R_R10, R_R9, 0);
                        if (is_be) cb.bswapR32(R_RAX);
                        if (is_f32) {
                            cb.movdXmmFromGpr(0, R_RAX);
                            cb.ucomissRR(0, 0);
                            const rf_ok = cb.jccRel32(0x8B); // jnp
                            cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                            cb.patchRel32Here(rf_ok);
                        }
                    },
                    else => unreachable,
                }
                cb.aluR32Imm(0, R_R9, @intCast(width));
                cb.storeR32(R_R11, OFF_BCS_OFFSET, R_R9);
                if (s16.dst != 0xFFFF) {
                    const out_tag: ValTag = if (is_f32) .f32 else if (is_signed) .i32 else .u32;
                    cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(out_tag));
                }
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .byte_op_slow);
            return true;
        },
        regtypes.OP_FASTCALL_BUILTIN => {
            const fc_id: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
            const host_info = probeHostHookLayout();
            const emitHostCheck = struct {
                fn go(c: *StencilCodeBuf, al: std.mem.Allocator, hi: HotHookCheckInfo, bpc: usize, b_s: u16, b_c: u16) !void {
                    c.loadR64(R_R10, R_FS, OFF_FS_VM);
                    c.cmpMem8Imm8(R_R10, hi.off, hi.null_val);
                    try c.emitColdJcc(al, CC_NE, bpc, b_s, b_c, .fastcall_builtin);
                }
            }.go;
            switch (fc_id) {
                @intFromEnum(regtypes.FastCallId.math_sqrt) => if (ins.b >= 1) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.sseSdMem(0x10, 0, R_VALS, da);
                    cb.sqrtsdRR(0, 0);
                    cb.canonF64Xmm0AndStore(ddst);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    return false;
                },
                @intFromEnum(regtypes.FastCallId.math_abs) => if (ins.b >= 1) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.loadR64(R_RAX, R_VALS, da);
                    cb.movImm64(R_R9, 0x7FFF_FFFF_FFFF_FFFF);
                    cb.andR64R64(R_RAX, R_R9);
                    cb.movqXmmFromGpr(0, R_RAX);
                    cb.canonF64Xmm0AndStore(ddst);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    return false;
                },
                @intFromEnum(regtypes.FastCallId.math_imul) => if (ins.b >= 2) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const a_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.patchRel32Here(a_i);
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a + 1));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const b_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.patchRel32Here(b_i);
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.imulR32Mem(R_RAX, R_VALS, da + 8);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(regtypes.FastCallId.math_clz32) => if (ins.b >= 1) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const a_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.patchRel32Here(a_i);
                    cb.loadR32(R_R9, R_VALS, da);
                    cb.testR32R32(R_R9, R_R9);
                    const nz = cb.jccRel32(CC_NE);
                    cb.movImm32z(R_RAX, 32);
                    const done = cb.jmpRel32();
                    cb.patchRel32Here(nz);
                    cb.bsrR32R32(R_RAX, R_R9);
                    cb.aluR32Imm(6, R_RAX, 31);
                    cb.patchRel32Here(done);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(regtypes.FastCallId.math_fround) => if (ins.b >= 1) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
                    const is_f64 = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32));
                    const is_f32 = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.loadR32(R_R9, R_VALS, da);
                    cb.cvtsi2ssR32(0, R_R9);
                    const d_i = cb.jmpRel32();
                    cb.patchRel32Here(is_f32);
                    cb.sseSsMem(0x10, 0, R_VALS, da);
                    const d_f32 = cb.jmpRel32();
                    cb.patchRel32Here(is_f64);
                    cb.sseSdMem(0x10, 0, R_VALS, da);
                    cb.cvtsd2ssRR(0, 0);
                    cb.patchRel32Here(d_i);
                    cb.patchRel32Here(d_f32);
                    cb.canonF32Xmm0AndStore(ddst);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                    return false;
                },
                @intFromEnum(regtypes.FastCallId.vec2f) => if (ins.b >= 2) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.movdXmmFromGpr(0, R_RAX);
                    cb.ucomissRR(0, 0);
                    const ok0 = cb.jccRel32(0x8B);
                    cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                    cb.patchRel32Here(ok0);
                    cb.movR32R32(R_R9, R_RAX);
                    cb.loadR32(R_RAX, R_VALS, da + 8);
                    cb.movdXmmFromGpr(0, R_RAX);
                    cb.ucomissRR(0, 0);
                    const ok1 = cb.jccRel32(0x8B);
                    cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                    cb.patchRel32Here(ok1);
                    cb.storeR32(R_VALS, ddst, R_R9);
                    cb.storeR32(R_VALS, ddst + 4, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    return false;
                },
                @intFromEnum(regtypes.FastCallId.vec_add),
                @intFromEnum(regtypes.FastCallId.vec_sub),
                @intFromEnum(regtypes.FastCallId.vec_mul),
                => if (ins.b >= 2) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec2f));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.b(0xF3); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(0, R_VALS, da);
                    cb.b(0xF3); cb.rexOpt(0, 1, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(1, R_VALS, da + 8);
                    const ps_op: u8 = if (fc_id == @intFromEnum(regtypes.FastCallId.vec_add)) 0x58 else if (fc_id == @intFromEnum(regtypes.FastCallId.vec_sub)) 0x5C else 0x59;
                    cb.ssePsRR(ps_op, 0, 1);
                    cb.canonVec4XmmInPlace(0);
                    cb.b(0x66); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0xD6); cb.modrmDisp(0, R_VALS, ddst);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    return false;
                },
                @intFromEnum(regtypes.FastCallId.math_min),
                @intFromEnum(regtypes.FastCallId.math_max),
                => if (ins.b >= 2) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f64));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.sseSdMem(0x10, 0, R_VALS, da);
                    cb.sseSdMem(0x10, 1, R_VALS, da + 8);
                    loop_emit.emitJsMinMaxF64Xmm01(cb, fc_id == @intFromEnum(regtypes.FastCallId.math_max));
                    cb.sseSdStore(R_VALS, ddst, 0);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    return false;
                },
                @intFromEnum(regtypes.FastCallId.vec_scale) => if (ins.b >= 2) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    loop_emit.emitLoadVec2Low(cb, 0, R_VALS, da);
                    cb.sseSsMem(0x10, 1, R_VALS, da + 8);
                    cb.shufPsRR(1, 1, 0x00);
                    cb.ssePsRR(0x59, 0, 1);
                    cb.canonVec4XmmInPlace(0);
                    loop_emit.emitStoreVec2Low(cb, R_VALS, ddst, 0);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    return false;
                },
                @intFromEnum(regtypes.FastCallId.vec_clamp) => if (ins.b >= 3) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec2f));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.vec2f));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    loop_emit.emitVec2fClampRegs(cb, R_R9, da, da + 8, da + 16, ddst);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    return false;
                },
                else => {},
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .fastcall_builtin);
            return true;
        },
        @intFromEnum(Op.macro_arith_f32),
        @intFromEnum(Op.macro_arith_f64),
        @intFromEnum(Op.macro_vec_math),
        => {
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
            return true;
        },
        else => return oop_mod.emitOopOrHeapInst(cb, alloc, mod, epoch, hook_info, fn_idx, func, pc, bs, bc_cost, ins, fn_eligible, bcache),
    }
}

test "Track A: strict Math.min/max NaN and -0.0 parity in Stencil" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");
    const ops_min = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .math_binary, .dst = 2, .a = 0, .b = 1, .imm32 = @intFromEnum(bc.MathBinaryOp.min) },
        .{ .op = .ret, .a = 2 },
    };
    const ops_max = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .math_binary, .dst = 2, .a = 0, .b = 1, .imm32 = @intFromEnum(bc.MathBinaryOp.max) },
        .{ .op = .ret, .a = 2 },
    };
    var fid_min: [32]u8 = @splat(0); fid_min[0] = 205;
    var fid_max: [32]u8 = @splat(0); fid_max[0] = 206;
    const bytes = try bc.encodeModule(alloc, .{ .module_id = @splat(0xA1), .abi_hash = @splat(0xA2), .static_schema_hash = @splat(0xA3), .functions = &.{ .{ .function_id = fid_min, .param_count = 2, .reg_count = 3, .ops = &ops_min }, .{ .function_id = fid_max, .param_count = 2, .reg_count = 3, .ops = &ops_max } } });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xA2)));
    defer mod.deinit();
    const neg_z = TypedVal{ .tag = .f64, .payload = 0x8000_0000_0000_0000 };
    const pos_z = TypedVal{ .tag = .f64, .payload = 0 };
    const one = TypedVal{ .tag = .f64, .payload = @bitCast(@as(f64, 1.0)) };
    const qnan = TypedVal{ .tag = .f64, .payload = 0x7FF8_0000_0000_0000 };
    for ([_][2]TypedVal{ .{ neg_z, pos_z }, .{ pos_z, neg_z }, .{ qnan, one }, .{ one, qnan } }) |args| {
        for ([_][32]u8{ fid_min, fid_max }) |fid| {
            const r_ref = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = false });
            const r_st = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = sx.STENCIL_ENABLED_PLATFORM });
            try std.testing.expectEqual(r_ref.value.payload, r_st.value.payload);
        }
    }
}

test "Track A: #795 bulk-loop hdr_const_reg, ctl overwrite, markArr conflict, and cursor alias" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");
    const lplan = @import("stencil-x64-loop-plan.zig");
    const bm = rt_mod.binary_codec;
    const sp = try rt.arena.allocScratchHandle(values.SCRATCH_ELEM_I32, 4, true);
    const sp_raw = try rt.arena.scratchHandleRawBytesMut(sp);
    inline for (.{ 10, 20, 30, 40 }, 0..) |v, i| std.mem.writeInt(i32, sp_raw[i * 4 ..][0..4], v, .little);
    const ops_hc = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, .{ .op = .const_i32, .dst = 6, .imm32 = 1 },
        .{ .op = .fuel, .a = 2 }, .{ .op = .const_i32, .dst = 3, .imm32 = 4 },
        .{ .op = .lt_i32, .dst = 4, .a = 1, .b = 3 }, .{ .op = .cond_br, .a = 4, .imm32 = 9 }, .{ .op = .br, .imm32 = 13 },
        .{ .op = .scratch_span_get, .dst = 5, .a = 0, .b = 1 }, .{ .op = .add_i32, .dst = 2, .a = 2, .b = 5 },
        .{ .op = .add_i32, .dst = 1, .a = 1, .b = 6 }, .{ .op = .br, .imm32 = 4 },
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 3 }, .{ .op = .ret, .a = 2 },
    };
    const ops_ov = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, .{ .op = .const_i32, .dst = 5, .imm32 = 1 },
        .{ .op = .fuel, .a = 2 }, .{ .op = .const_i32, .dst = 3, .imm32 = 4 },
        .{ .op = .lt_i32, .dst = 4, .a = 1, .b = 3 }, .{ .op = .cond_br, .a = 4, .imm32 = 9 }, .{ .op = .br, .imm32 = 12 },
        .{ .op = .scratch_span_get, .dst = 1, .a = 0, .b = 1 }, .{ .op = .add_i32, .dst = 2, .a = 2, .b = 5 }, .{ .op = .br, .imm32 = 4 },
        .{ .op = .ret, .a = 2 },
    };
    const ops_mc = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, .{ .op = .const_i32, .dst = 7, .imm32 = 1 }, .{ .op = .fuel, .a = 2 },
        .{ .op = .scratch_span_get, .dst = 2, .a = 0, .b = 1 }, .{ .op = .array_get, .dst = 3, .a = 0, .b = 1 },
        .{ .op = .scratch_span_get, .dst = 4, .a = 0, .b = 1 }, .{ .op = .add_i32, .dst = 1, .a = 1, .b = 7 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 2 }, .{ .op = .lt_i32, .dst = 6, .a = 1, .b = 5 },
        .{ .op = .cond_br, .a = 6, .imm32 = 3 }, .{ .op = .ret, .a = 2 },
    };
    const ops_ca = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .byte_view_new, .dst = 1, .a = 0, .b = 0 }, .{ .op = .mov, .dst = 2, .a = 1 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 }, .{ .op = .const_i32, .dst = 4, .imm32 = 0 }, .{ .op = .const_i32, .dst = 9, .imm32 = 1 },
        .{ .op = .fuel, .a = 2 }, .{ .op = .const_i32, .dst = 5, .imm32 = 4 },
        .{ .op = .lt_i32, .dst = 6, .a = 3, .b = 5 }, .{ .op = .cond_br, .a = 6, .imm32 = 11 }, .{ .op = .br, .imm32 = 17 },
        .{ .op = .byte_op, .dst = 7, .a = 1, .b = 0xFFFF, .imm32 = bm.BYTE_OP_READ_U8 },
        .{ .op = .byte_op, .dst = 8, .a = 2, .b = 0xFFFF, .imm32 = bm.BYTE_OP_READ_U8 },
        .{ .op = .add_i32, .dst = 4, .a = 4, .b = 7 }, .{ .op = .add_i32, .dst = 4, .a = 4, .b = 8 },
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 9 }, .{ .op = .br, .imm32 = 6 },
        .{ .op = .byte_view_release, .a = 1 }, .{ .op = .ret, .a = 4 },
    };
    var f0: [32]u8 = @splat(0); f0[0] = 211; var f1: [32]u8 = @splat(0); f1[0] = 212;
    var f2: [32]u8 = @splat(0); f2[0] = 213; var f3: [32]u8 = @splat(0); f3[0] = 214;
    const bytes = try bc.encodeModule(alloc, .{ .module_id = @splat(0xB1), .abi_hash = @splat(0xB2), .static_schema_hash = @splat(0xB3), .functions = &.{
        .{ .function_id = f0, .param_count = 1, .reg_count = 7, .ops = &ops_hc }, .{ .function_id = f1, .param_count = 1, .reg_count = 6, .ops = &ops_ov },
        .{ .function_id = f2, .param_count = 1, .reg_count = 8, .ops = &ops_mc }, .{ .function_id = f3, .param_count = 1, .reg_count = 10, .ops = &ops_ca },
    } });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xB2)));
    defer mod.deinit();
    const sarg = [_]TypedVal{.{ .tag = .scratch_span, .payload = sp }};
    const r0_ref = vm_eval.eval_bytecode(rt, &mod, f0, &sarg, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = false });
    const r0_st = vm_eval.eval_bytecode(rt, &mod, f0, &sarg, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = sx.STENCIL_ENABLED_PLATFORM });
    try std.testing.expectEqual(@as(i32, 104), r0_st.value.asI32());
    try std.testing.expectEqual(r0_ref.fuel_consumed, r0_st.fuel_consumed);
    const r1_ref = vm_eval.eval_bytecode(rt, &mod, f1, &sarg, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = false });
    const r1_st = vm_eval.eval_bytecode(rt, &mod, f1, &sarg, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = sx.STENCIL_ENABLED_PLATFORM });
    try std.testing.expectEqual(r1_ref.value.payload, r1_st.value.payload);
    try std.testing.expectEqual(r1_ref.fuel_consumed, r1_st.fuel_consumed);
    const mc_fn = &mod.functions[2];
    const loops = try lplan.findInnermostLoops(alloc, mc_fn); defer alloc.free(loops);
    if (loops.len > 0) { if (lplan.buildLoopPinPlan(mc_fn, loops[0], &.{})) |p| try std.testing.expect(p.findHoist(0) == null); }
    const bsp = try rt.arena.allocScratchHandle(values.SCRATCH_ELEM_U8, 6, true);
    @memcpy((try rt.arena.scratchHandleRawBytesMut(bsp))[0..6], &[_]u8{ 1, 2, 3, 4, 5, 6 });
    const barg = [_]TypedVal{.{ .tag = .scratch_span, .payload = bsp }};
    const r3_ref = vm_eval.eval_bytecode(rt, &mod, f3, &barg, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = false });
    const r3_st = vm_eval.eval_bytecode(rt, &mod, f3, &barg, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = sx.STENCIL_ENABLED_PLATFORM });
    try std.testing.expectEqual(r3_ref.status, r3_st.status);
    try std.testing.expectEqual(types.OutcomeStatus.trap, r3_st.status);
}

test "Track A: #795 conv_scalar bits_u32_to_f32 raw NaN and fastcall sqrt propagation" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");
    const ops_nan = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, .{ .op = .const_i32, .dst = 2, .imm32 = 2 }, .{ .op = .const_f32, .dst = 3, .imm32 = 0 }, .{ .op = .const_i32, .dst = 6, .imm32 = 1 },
        .{ .op = .fuel, .a = 2 }, .{ .op = .conv_scalar, .dst = 3, .a = 0, .imm32 = @intFromEnum(bc.ConvCode.bits_u32_to_f32) },
        .{ .op = .mov, .dst = 4, .a = 3 }, .{ .op = .add_i32, .dst = 1, .a = 1, .b = 6 },
        .{ .op = .lt_i32, .dst = 5, .a = 1, .b = 2 }, .{ .op = .cond_br, .a = 5, .imm32 = 5 }, .{ .op = .ret, .a = 4 },
    };
    const ops_sq = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, .{ .op = .const_i32, .dst = 2, .imm32 = 2 }, .{ .op = .const_i32, .dst = 6, .imm32 = 1 },
        .{ .op = .fuel, .a = 2 }, .{ .op = .math_unary, .dst = 3, .a = 0, .imm32 = @intFromEnum(bc.MathUnaryOp.sqrt) },
        .{ .op = .mov, .dst = 4, .a = 3 }, .{ .op = .add_i32, .dst = 1, .a = 1, .b = 6 },
        .{ .op = .lt_i32, .dst = 5, .a = 1, .b = 2 }, .{ .op = .cond_br, .a = 5, .imm32 = 4 }, .{ .op = .ret, .a = 4 },
    };
    var f0: [32]u8 = @splat(0); f0[0] = 215; var f1: [32]u8 = @splat(0); f1[0] = 216;
    const bytes = try bc.encodeModule(alloc, .{ .module_id = @splat(0xC1), .abi_hash = @splat(0xC2), .static_schema_hash = @splat(0xC3), .functions = &.{
        .{ .function_id = f0, .param_count = 1, .reg_count = 7, .ops = &ops_nan }, .{ .function_id = f1, .param_count = 1, .reg_count = 7, .ops = &ops_sq },
    } });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xC2)));
    defer mod.deinit();
    const raw_nan = [_]TypedVal{.{ .tag = .u32, .payload = 0x7FC0_0042 }};
    const r0_st = vm_eval.eval_bytecode(rt, &mod, f0, &raw_nan, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = sx.STENCIL_ENABLED_PLATFORM });
    try std.testing.expectEqual(@as(u64, 0x7FC0_0042), r0_st.value.payload);
    const neg_one = [_]TypedVal{.{ .tag = .f64, .payload = @bitCast(@as(f64, -1.0)) }};
    const r1_ref = vm_eval.eval_bytecode(rt, &mod, f1, &neg_one, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = false });
    const r1_st = vm_eval.eval_bytecode(rt, &mod, f1, &neg_one, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = sx.STENCIL_ENABLED_PLATFORM });
    try std.testing.expectEqual(r1_ref.value.payload, r1_st.value.payload);
}
