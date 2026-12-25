// SPDX-License-Identifier: MIT
//! R05 Typed Register Bytecode (`TSFGR05B` v1/v2/v3), Sound Pre-Load Verifier,
//! Hot/Cold Predecoded Instruction Representation, and Semantics-Preserving
//! Superinstruction Fusion.
//! Implements `docs/interpreter-execution-design.md` §§1-3 and frozen contract §2:
//!   - Backward-compatible v1/v2 + full v3 (`type_table` with vtables, per-function
//!     export/name/signature/effect/capture hashes, opcodes 106–153)
//!   - Unverified modules CANNOT execute (`verifyAndPredecode` produces opaque `VerifiedModule`)
//!   - Compact 16-byte hot `DecodedOp` separated from cold source-span / exception / root side tables
//!   - Sound fuel-stripped CFG 3-color DFS cycle detection (rejects ANY unmetered cycle,
//!     including multi-block, irreducible, jump-over, forward-branch-only, and throw-handler cycles!)
//!   - Proven-dead-register `super_add_i32_imm` fusion (never clobbers live registers,
//!     branch targets, or exception handler boundaries; NEVER FMA float fusion)
const std = @import("std");

pub const MAGIC = "TSFGR05B";
pub const VERSION: u32 = 1;
pub const VERSION_V2: u32 = 2;
pub const VERSION_V3: u32 = 3;
pub const MAX_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_FUNCTIONS: u16 = 512;
pub const MAX_REGS: u16 = 512;
pub const MAX_OPS_PER_FN: u32 = 16384;
pub const MAX_HANDLERS_PER_FN: u16 = 256;
pub const MAX_TYPES: u16 = 4096;
pub const MAX_VTABLE_LEN: u16 = 1024;
pub const MAX_FN_NAME_LEN: u16 = 1024;

pub const VerifyError = error{
    SizeLimit,
    BadMagic,
    VersionMismatch,
    IntegrityMismatch,
    AbiHashMismatch,
    Truncated,
    TrailingBytes,
    InvalidFunctionCount,
    DuplicateFunctionId,
    InvalidRegisterCount,
    InvalidOpCount,
    InvalidOpcode,
    InvalidRegister,
    InvalidJumpTarget,
    UnterminatedFunction,
    MissingEntryFuel,
    UnmeteredLoop,
    InvalidCallTarget,
    InvalidArity,
    InvalidHandler,
    InvalidRootMask,
    InvalidTypeTable,
    OutOfMemory,
};

pub const ValTag = enum(u8) {
    @"undefined" = 0,
    @"null" = 1,
    bool = 2,
    i32 = 3,
    f64 = 4,
    ref = 5,
    closure = 6,
    array = 7,
    span = 8,
    string = 9,
    i64 = 10,
    u32 = 11,
    u64 = 12,
    f32 = 13,
    map = 14,
    set = 15,
    scratch_span = 16,
    vec2f = 17,
    vec3f = 18,
    vec4f = 19,
    quatf = 20,
    mat4f = 21,
    byte_reader = 22,
    byte_writer = 23,

    pub inline fn isManagedRef(self: ValTag) bool {
        return switch (self) {
            .ref, .closure, .array, .span, .string, .map, .set => true,
            else => false,
        };
    }
};

pub const TypeKind = enum(u8) {
    class = 0,
    value = 1,
    component = 2,
    struct_lit = 3,
    tuple = 4,
};

pub const MathUnaryOp = enum(u32) {
    abs = 0,
    floor = 1,
    ceil = 2,
    round = 3,
    trunc = 4,
    sqrt = 5,
    sin = 6,
    cos = 7,
    tan = 8,
    exp = 9,
    log = 10,
    clz32 = 11,
    is_nan = 12,
    is_finite = 13,
    is_integer = 14,
};

pub const MathBinaryOp = enum(u32) {
    min = 0,
    max = 1,
    pow = 2,
    atan2 = 3,
    imul = 4,
};

pub const ConvCode = enum(u32) {
    checked_to_i8 = 0,
    checked_to_i16 = 1,
    checked_to_i32 = 2,
    checked_to_i64 = 3,
    checked_to_u8 = 4,
    checked_to_u16 = 5,
    checked_to_u32 = 6,
    checked_to_u64 = 7,
    checked_to_f32 = 8,
    checked_to_f64 = 9,
    wrap_to_i8 = 10,
    wrap_to_i16 = 11,
    wrap_to_i32 = 12,
    wrap_to_i64 = 13,
    wrap_to_u8 = 14,
    wrap_to_u16 = 15,
    wrap_to_u32 = 16,
    wrap_to_u64 = 17,
    bits_f32_to_u32 = 18,
    bits_u32_to_f32 = 19,
    bits_f64_to_u64 = 20,
    bits_u64_to_f64 = 21,
    bits_f32_to_i32 = 22,
    bits_i32_to_f32 = 23,
    bits_f64_to_i64 = 24,
    bits_i64_to_f64 = 25,
};

pub const Op = enum(u8) {
    nop = 0,
    fuel = 1, // a=event(1=entry,2=loop)
    const_i32 = 2, // dst, imm32
    const_bool = 3, // dst, imm32 (0|1)
    const_undef = 4, // dst
    const_null = 5, // dst
    const_f64 = 6, // dst, imm32=const_pool_idx (u64 bits)
    mov = 7, // dst, a

    // Typed i32 arithmetic & bitwise (wrapping, exact R01 div/rem/shift semantics)
    add_i32 = 10,
    sub_i32 = 11,
    mul_i32 = 12,
    div_i32 = 13,
    rem_i32 = 14,
    neg_i32 = 15,
    bit_and = 16,
    bit_or = 17,
    bit_xor = 18,
    shl_i32 = 19,
    shr_i32 = 20,
    ushr_i32 = 21,
    lt_i32 = 22,
    le_i32 = 23,
    gt_i32 = 24,
    ge_i32 = 25,

    // Strict IEEE f64 (per-step rounding, canonical quiet NaN, NO FMA!)
    add_f64 = 26,
    sub_f64 = 27,
    mul_f64 = 28,
    div_f64 = 29,
    lt_f64 = 30,

    // Equality, bool, narrowing
    strict_eq = 31, // dst, a, b (imm32: 0='===', 1='!==')
    bool_not = 32, // dst, a
    narrow_i32 = 33, // dst, a (traps r01-t-undefined-numeric or r01-t-narrow)

    // Control flow
    br = 34, // imm32=target_pc
    cond_br = 35, // a=cond_reg, imm32=true_pc (falls through to pc+1 when false)
    ret = 36, // a=val_reg (or 0xFFFF for undef)

    // Calls & Closures (by FunctionIndex/FunctionId, NEVER raw code addresses!)
    call_direct = 37, // dst, a=arg_base, b=arg_count, imm32=fn_idx
    make_closure = 38, // dst, a=env_reg(0xFFFF if none), imm32=fn_idx
    call_indirect = 39, // dst, a=closure_reg, b=arg_count (args in closure_reg+1 ..)

    // Globals (module static state block with TDZ)
    global_get = 40, // dst, imm32=slot
    global_set = 41, // a=val_reg, imm32=slot

    // Managed Objects & Sealed Class Field/Method Cache
    new_obj = 42, // dst, a=scalar_fields, b=ref_fields, imm32=type_id
    clone_obj = 43, // dst, a=src_obj (value-type copy)
    field_get = 44, // dst, a=obj_reg, b=field_idx, imm32=cache_slot
    field_set = 45, // a=obj_reg, b=field_idx, dst=val_reg, imm32=cache_slot
    call_method = 46, // dst, a=arg_base(arg0=recv), b=arg_count, imm32=vtable_slot_or_fn

    // Dense Array<T> & ReadSpan<T>
    array_new = 47, // dst, a=elem_base, b=elem_count
    array_len = 48, // dst, a=recv_reg (Array or Span)
    array_get = 49, // dst, a=recv_reg, b=idx_reg
    array_set = 50, // a=arr_reg, b=idx_reg, dst=val_reg
    span_new = 51, // dst, a=arr_reg, b=start_reg, imm32=len_reg
    span_release = 52, // a=span_reg

    // Managed Exceptions (strictly separate from traps!)
    throw_exc = 53, // a=payload_reg
    catch_take = 54, // dst (reads & clears active caught exception payload)

    // Capability-gated Host Call
    host_call = 55, // dst, a=arg0_reg, b=arg1_reg, imm32=capability_id

    // Trigger explicit GC safepoint (for stress testing / safepoint testing)
    gc_safepoint = 56,

    // Full TS Static Core Opcodes (v1/v2 wire compatible)
    bit_not = 57, // dst, a (~i32)
    neg_f64 = 58, // dst, a (-f64)
    le_f64 = 59, // dst, a, b
    gt_f64 = 60, // dst, a, b
    ge_f64 = 61, // dst, a, b
    assert_non_null = 62, // dst, a (traps r01-t-narrow on undef/null)
    array_resize = 63, // a=arr, b=new_len, dst=fill_reg (0xFFFF = no fill)
    get_type_id = 64, // dst = i32(obj.type_id)
    mark_uninit = 65, // a=obj (sets TDZ bit)
    mark_init = 66, // a=obj (clears TDZ bit)
    check_init = 67, // a=obj (traps r01-t-tdz if uninit or null)
    new_obj_dyn = 68, // dst, a=field_count, imm32=type_id_reg
    unreachable_trap = 69, // traps r01-t-invalid-handle

    // Lossless UTF-16 Code-Unit String Operations (canonical WTF-8 under GenGc)
    const_str = 70, // dst, imm32=str_pool_idx
    str_len = 71, // dst, a=str_reg
    str_concat = 72, // dst, a=lhs, b=rhs
    str_slice = 73, // dst, a=str, b=start_reg, imm32=end_reg
    str_char_code_at = 74, // dst, a=str, b=idx_reg

    // Tag-dispatched i32/f64/string arithmetic & comparisons
    add_dyn = 75,
    sub_dyn = 76,
    mul_dyn = 77,
    div_dyn = 78,
    lt_dyn = 79,
    le_dyn = 80,
    gt_dyn = 81,
    ge_dyn = 82,
    neg_dyn = 83,

    // Exact fixed-width numeric opcodes (i64, u32, u64, f32, sub-32 wrap)
    const_i64 = 84, // dst, imm32=const_pool_f64 idx
    const_u32 = 85, // dst, imm32=u32 bits
    const_u64 = 86, // dst, imm32=const_pool_f64 idx
    const_f32 = 87, // dst, imm32=f32 binary32 bits
    add_i64 = 88,
    sub_i64 = 89,
    mul_i64 = 90,
    div_i64 = 91,
    rem_i64 = 92,
    lt_i64 = 93,
    le_i64 = 94,
    gt_i64 = 95,
    ge_i64 = 96,
    div_u32 = 97,
    rem_u32 = 98,
    lt_u32 = 99,
    le_u32 = 100,
    gt_u32 = 101,
    ge_u32 = 102,
    f32_round = 103, // dst, a (strict IEEE binary32 rounding)
    int_wrap = 104, // dst, a, imm32 (8=i8, -8=u8, 16=i16, -16=u16, 32=i32, -32=u32)
    rem_dyn = 105, // dst, a, b (f64/f32/u32/i64/i32 remainder)

    // --- TSFGR05B v3 Opcodes (106–153) ---
    call_hot = 106, // dst, a=arg_base, b=arg_count, imm32=function_cell_id
    call_vtable = 107, // dst, a=arg_base (arg0=recv), b=arg_count, imm32=vtable_slot
    env_new = 108, // dst, a=slot_count, b=parent_env_reg (0xFFFF=none)
    env_get = 109, // dst, a=env_reg, b=depth, imm32=slot_idx
    env_set = 110, // a=env_reg, b=depth, dst=val_reg, imm32=slot_idx
    map_new = 111, // dst
    map_get = 112, // dst, a=map_reg, b=key_reg
    map_set = 113, // a=map_reg, b=key_reg, dst=val_reg
    map_has = 114, // dst, a=map_reg, b=key_reg
    map_delete = 115, // dst, a=map_reg, b=key_reg
    map_size = 116, // dst, a=map_reg
    set_new = 117, // dst
    set_add = 118, // a=set_reg, b=val_reg
    set_has = 119, // dst, a=set_reg, b=val_reg
    set_delete = 120, // dst, a=set_reg, b=val_reg
    set_size = 121, // dst, a=set_reg
    array_push = 122, // dst=new_len, a=arr_reg, b=val_reg
    array_pop = 123, // dst, a=arr_reg
    span_mut_new = 124, // dst, a=arr_reg, b=start_reg, imm32=len_reg
    span_set = 125, // a=span_reg, b=idx_reg, dst=val_reg
    shl_i64 = 126, // dst, a, b
    shr_i64 = 127, // dst, a, b
    ushr_i64 = 128, // dst, a, b
    div_u64 = 129, // dst, a, b
    rem_u64 = 130, // dst, a, b
    lt_u64 = 131, // dst, a, b
    le_u64 = 132, // dst, a, b
    gt_u64 = 133, // dst, a, b
    ge_u64 = 134, // dst, a, b
    add_f32 = 135, // dst, a, b
    sub_f32 = 136, // dst, a, b
    mul_f32 = 137, // dst, a, b
    div_f32 = 138, // dst, a, b
    rem_f32 = 139, // dst, a, b
    neg_f32 = 140, // dst, a
    lt_f32 = 141, // dst, a, b
    le_f32 = 142, // dst, a, b
    gt_f32 = 143, // dst, a, b
    ge_f32 = 144, // dst, a, b
    math_unary = 145, // dst, a, imm32=MathUnaryOp (0..11)
    math_binary = 146, // dst, a, b, imm32=MathBinaryOp (0..4)
    conv_scalar = 147, // dst, a, imm32=ConvCode (0..25)
    str_view = 148, // dst, a=str_reg (strict UTF-8 validation; traps r01-t-invalid-utf8)
    str_to_string = 149, // dst, a=val_reg
    typeof_op = 150, // dst, a=val_reg
    instanceof_op = 151, // dst, a=obj_reg, imm32=target_type_id
    ecs_col_get = 152, // dst, a=chunk_ctx_reg, b=row_reg, imm32=col_idx_and_field
    ecs_col_set = 153, // a=chunk_ctx_reg, b=row_reg, dst=val_reg, imm32=col_idx_and_field
    str_to_case = 154, // dst, a=str_reg, imm32=0(lower)|1(upper)
    console_log = 155, // a=str_reg, imm32=0(log/stdout)|1(warn/stderr)|2(error/stderr)
    str_view_len = 156, // dst, a=str_view_reg (UTF-8 byte length)
    str_view_byte_at = 157, // dst, a=str_view_reg, b=idx_reg (u8 byte; traps r01-t-bounds)
    collection_entries = 158, // dst, a=coll_reg, imm32=0(map entries)|1(set values)
    f16_round = 159, // dst, a=val_reg, imm32=0(round->f32)|1(f16->u16 bits)|2(u16 bits->f16)
    scratch_mark = 160, // dst=mark_gen(u64)
    scratch_rewind = 161, // a=mark_gen_reg
    scratch_alloc_span = 162, // dst=scratch_span, a=len_reg, b=elem_kind(0..13), imm32=is_mut(0|1)
    scratch_alloc_read_span = 163, // dst=scratch_span, a=src_reg, b=elem_kind(0..13)
    scratch_span_len = 164, // dst=u32, a=scratch_span_reg
    scratch_span_get = 165, // dst, a=scratch_span_reg, b=idx_reg
    scratch_span_set = 166, // a=scratch_span_reg, b=idx_reg, dst=val_reg
    vec_op = 167, // dst, a=arg_base, b=argc(0..8), imm32=(vec_kind<<8)|base_op
    vec_field_get = 168, // dst, a=vec_reg, b=field_idx(0..3), imm32=vec_kind(0..4)
    byte_view_new = 169, // dst=byte_reader|byte_writer, a=view_reg, b=is_writer(0|1)
    byte_view_release = 170, // a=cursor_reg
    byte_op = 171, // dst(or 0xFFFF), a=cursor_reg, b=arg_reg(or 0xFFFF), imm32=byte_op_code(0..40)
    call_host = 172, // dst=ret_reg, a=arg_base, b=argc, imm32=const_pool_str idx (host fn name)
    scratch_write = 173, // dst=ret_u32_reg, a=arg_base([span, offset, val]), b=3, imm32=scratch_write_op(0..6)

    // --- Phase 5 S9: Bytecode PGO Guards & Pre-Baked W^X Macro Bank (174..183) ---
    guard_fn_id = 174, // dst=deopt_pc, a=reg|0xFFFF, b=GuardFnMode(0=closure_fn_id,1=val_tag,2=vtable_type_id,3=direct_fn_unpatched), imm32=expected
    guard_shape = 175, // dst=deopt_pc, a=obj_reg, b=min_fields(0=any), imm32=expected_type_id
    macro_arith_i32 = 176, // 8 pre-baked i32 compound arith/bit ops (sub = imm32 & 7)
    macro_arith_f32 = 177, // 8 pre-baked strict non-FMA f32 game-math ops (sub = imm32 & 7)
    macro_arith_f64 = 178, // 8 pre-baked strict non-FMA f64 + i64 ops (sub = imm32 & 7)
    macro_vec_math = 179, // 8 pre-baked strict non-FMA Vec2f/Vec3f dot/madd/dist_sq ops (sub = imm32 & 7)
    macro_branch_loop = 180, // 8 pre-baked cmp+branch & metered loop-inc backedge ops (dst=target_pc, sub = imm32 & 7)
    macro_field_ic = 181, // 8 pre-baked monomorphic object field load/arith/store ops (sub = imm32 & 7)
    macro_array_span = 182, // 8 pre-baked Array/Span/ScratchSpan load-arith-store ops (sub = imm32 & 7)
    macro_soa_ecs = 183, // 8 pre-baked ECS DynamicChunk SoA load2-arith-store ops (sub = imm32 & 7)

    // --- Phase 5 S10: DynamicChunk `ecs_chunk_len` & Dual-ISA Zero-FMA `vcol_*` SIMD Opcodes (184..195) ---
    ecs_chunk_len = 184, // dst=out_len_i32_reg, a=chunk_ctx_reg, b=0, imm32=0
    vcol_add_f32 = 185, // dst=packed(dst_col,dst_field,defer_fuel), a=chunk_ctx_reg, b=scalar_reg|0xFFFF, imm32=packed(a,b)
    vcol_sub_f32 = 186,
    vcol_mul_f32 = 187,
    vcol_div_f32 = 188,
    vcol_mul_add_f32 = 189, // dst_col[i] = strictAddF32(dst_col[i], strictMulF32(a_col[i], b_col[i])) (zero-FMA)
    vcol_scale_add_f32 = 190, // dst_col[i] = strictAddF32(a_col[i], strictMulF32(b_col[i], f32(reg[b]))) (zero-FMA)
    vcol_add_i32 = 191,
    vcol_sub_i32 = 192,
    vcol_mul_i32 = 193,
    vcol_div_i32 = 194, // checked i32 div with exact first-trap lane stepping (b == 0 traps; INT32_MIN / -1 == INT32_MIN)
    vcol_add_f64 = 195, // strictAddF64 with canonical quiet NaN 0x7ff8000000000000

    // --- Internal-only predecoded superinstructions (NEVER serialized on disk!) ---
    super_br_if_eq_imm = 9, // fused: (const_null|const_i32) + strict_eq [+ bool_not] + cond_br
    super_for_inc_imm_backedge = 196, // fused: inc + br/cond_br loop backedge with immediate bound & fuel
    super_arith2 = 198, // fused: (add|sub|mul)_{i32|f32|f64} + (add|sub|mul)_{i32|f32|f64} [+ mov]
    super_add_i32_imm = 200, // fused: const_i32 + add_i32 [+ mov] (dst = a +% imm32)
    super_br_if_lt_i32 = 201, // fused: lt_i32 + cond_br (if reg[a] < reg[b] jump imm32)
    super_inc_local_i32 = 202, // fused: const_i32 + add_i32 (dst = a +% imm32)
    super_sub_mul_i32_imm = 203, // fused: const_i32 + (sub_i32 | mul_i32) [+ mov]
    super_local_arith_mov = 204, // fused: (add|sub|mul)_{i32|f32|f64} + mov
    super_br_if_cmp_i32 = 205, // fused: (lt|le|gt|ge)_{i32|u32} [+ bool_not] + cond_br
    super_fuel_br_if_cmp = 206, // fused: fuel(2) + (lt|le|gt|ge)_{i32|u32} [+ bool_not] + cond_br
    super_for_inc_lt_backedge = 207, // fused: inc + br/cond_br loop backedge with exact Semantic Fuel
    super_span_get_const = 208, // fused: const_i32(>=0) + array_get (local Span or Array)
    super_span_get_add = 209, // fused: array_get (local Span or Array) + add_{i32|f32|f64} [+ mov]
    super_field_get_ic_arith = 210, // fused: field_get IC + (add|sub|mul)_{i32|f32|f64} [+ mov]
    super_field_inc_ic = 211, // fused: field_get IC + (add|sub|mul)_{i32|f32|f64} + field_set IC
    super_ecs_col_get_arith = 212, // fused: ecs_col_get + (add|sub|mul)_{i32|f32|f64} [+ mov]
};

pub const GuardFnMode = enum(u16) {
    closure_fn_id = 0, // guard closure object target fn_idx == imm32
    val_tag = 1, // guard register ValTag == imm32 (monomorphic type-tag guard)
    vtable_type_id = 2, // guard receiver GcObject.type_id == imm32 (with no active hot override)
    direct_fn_unpatched = 3, // guard direct callee fn_idx == imm32 has no hot-patch / cross-tier override
};

pub const MacroArithI32 = enum(u3) {
    madd_i32 = 0, // dst = (a *% b) +% c
    msub_i32 = 1, // dst = (a *% b) -% c
    add_mul_imm_i32 = 2, // dst = (a +% b) *% imm29
    mul_add_imm_i32 = 3, // dst = (a *% b) +% imm29
    scale_add_i32 = 4, // dst = (a *% imm29) +% b
    scale_sub_i32 = 5, // dst = (a *% imm29) -% b
    shl_add_i32 = 6, // dst = (a << (b & 31)) +% c
    clamp_i32 = 7, // dst = min(max(a, b), c)
};

pub const MacroArithF32 = enum(u3) {
    madd_f32 = 0, // dst = strictAdd(strictMul(a, b), c) (NO FMA)
    msub_f32 = 1, // dst = strictSub(strictMul(a, b), c)
    nmadd_f32 = 2, // dst = strictSub(c, strictMul(a, b))
    lerp_f32 = 3, // dst = strictAdd(a, strictMul(strictSub(b, a), c))
    clamp_f32 = 4, // dst = clamp(a, lo=b, hi=c)
    clamp_lerp_f32 = 5, // t = clamp01(c); dst = a + (b - a) * t
    step_damp_f32 = 6, // dst = strictMul(strictAdd(a, strictMul(b, c)), d)
    square_add_f32 = 7, // dst = strictAdd(strictMul(a, a), strictMul(b, b))
};

pub const MacroArithF64 = enum(u3) {
    madd_f64 = 0, // dst = strictAdd(strictMul(a, b), c) (NO FMA)
    msub_f64 = 1, // dst = strictSub(strictMul(a, b), c)
    nmadd_f64 = 2, // dst = strictSub(c, strictMul(a, b))
    lerp_f64 = 3, // dst = strictAdd(a, strictMul(strictSub(b, a), c))
    clamp_f64 = 4, // dst = clamp(a, lo=b, hi=c)
    square_add_f64 = 5, // dst = strictAdd(strictMul(a, a), strictMul(b, b))
    madd_i64 = 6, // dst = (a *% b) +% c
    add_imm_i64 = 7, // dst = a +% imm29
};

pub const MacroVecMath = enum(u3) {
    vec2_dot_regs = 0, // dst = a0*b0 + a1*b1 (strict non-FMA)
    vec3_dot_regs = 1, // dst = (a0*b0 + a1*b1) + a2*b2 (strict non-FMA)
    vec2_madd_regs = 2, // dst[0..2] = a[0..2] + b[0..2] * c
    vec3_madd_regs = 3, // dst[0..3] = a[0..3] + b[0..3] * c
    vec2_dist_sq_regs = 4, // dst = (a0-b0)^2 + (a1-b1)^2
    vec3_dist_sq_regs = 5, // dst = ((a0-b0)^2 + (a1-b1)^2) + (a2-b2)^2
    vec2_val_dot = 6, // dst = dot(Vec2f(a), Vec2f(b))
    vec2_val_madd = 7, // dst = Vec2f(a) + Vec2f(b) * f32(c)
};

pub const MacroBranchLoop = enum(u3) {
    br_if_lt_i32 = 0, // if i32(a) < i32(b) jump dst
    br_if_le_i32 = 1, // if i32(a) <= i32(b) jump dst
    br_if_ge_i32 = 2, // if i32(a) >= i32(b) jump dst
    br_if_gt_i32 = 3, // if i32(a) > i32(b) jump dst
    br_if_eq_i32 = 4, // if i32(a) == i32(b) jump dst
    br_if_ne_i32 = 5, // if i32(a) != i32(b) jump dst
    br_if_lt_imm_i32 = 6, // if i32(a) < imm29 jump dst
    fuel_inc_lt_br_i32 = 7, // fuel(2); a += imm29; if i32(a) < i32(b) jump dst
};

pub const MacroFieldIc = enum(u3) {
    field_get_i32_add = 0, // dst = obj.field[f0].i32 +% b
    field_get_f32_add = 1, // dst = strictAddF32(obj.field[f0].f32, b)
    field_get_f64_add = 2, // dst = strictAddF64(obj.field[f0].f64, b)
    field_add_i32_store = 3, // obj.field[f0] = obj.field[f0].i32 +% b; if dst!=0xFFFF dst=res
    field_add_f32_store = 4, // obj.field[f0] = strictAddF32(obj.field[f0].f32, b); if dst!=0xFFFF dst=res
    field_get2_add_i32 = 5, // dst = obj.field[b].i32 +% obj.field[f0].i32
    field_get2_madd_f32 = 6, // dst = strictAddF32(strictMulF32(obj.field[b].f32, c), obj.field[f0].f32)
    field_get_mul_add_i32 = 7, // dst = (obj.field[f0].i32 *% b) +% obj.field[f1].i32
};

pub const MacroArraySpan = enum(u3) {
    arr_get_add_i32 = 0, // dst = c +% a[b]
    arr_get_add_f32 = 1, // dst = strictAddF32(c, a[b])
    arr_get_add_f64 = 2, // dst = strictAddF64(c, a[b])
    arr_get_madd_f32 = 3, // dst = strictAddF32(c, strictMulF32(a[b], d))
    arr_get_madd_i32 = 4, // dst = c +% (a[b] *% d)
    arr_add_store_i32 = 5, // a[b] = a[b] +% c; if dst!=0xFFFF dst=res
    arr_get_const_add_i32 = 6, // dst = b +% a[imm29]
    arr_get_const_add_f32 = 7, // dst = strictAddF32(b, a[imm29])
};

pub const MacroSoaEcs = enum(u3) {
    soa_load_add_store_f32 = 0, // col0[row] = strictAddF32(col0[row], dst)
    soa_load2_add_store_f32 = 1, // col0[row] = strictAddF32(col0[row], col1[row])
    soa_load2_madd_store_f32 = 2, // col0[row] = strictAddF32(col0[row], strictMulF32(col1[row], dst))
    soa_load2_sub_store_f32 = 3, // col0[row] = strictSubF32(col0[row], col1[row])
    soa_load_mul_store_f32 = 4, // col0[row] = strictMulF32(col0[row], dst)
    soa_load_add_store_i32 = 5, // col0[row] = col0[row] +% dst
    soa_load2_add_i32 = 6, // dst = col0[row] +% col1[row]
    soa_load2_madd_f32 = 7, // dst = strictAddF32(col0[row], strictMulF32(col1[row], dst))
};

pub const MACRO_IMM29_MIN: i32 = -(1 << 28);
pub const MACRO_IMM29_MAX: i32 = (1 << 28) - 1;

pub inline fn unpackMacroSub(imm32: i32) u3 {
    return @truncate(@as(u32, @bitCast(imm32)) & 0x7);
}

pub inline fn unpackMacroImm29(imm32: i32) i32 {
    return imm32 >> 3;
}

pub inline fn packMacroImm29(sub: u3, imm29: i32) i32 {
    const shifted: u32 = @as(u32, @bitCast(imm29)) << 3;
    return @bitCast(shifted | @as(u32, sub));
}

pub inline fn packMacroRegs(sub: u3, c: u16, d: u16, aux9: u16) i32 {
    const bits: u32 = @as(u32, sub) |
        ((@as(u32, c) & 0x3FF) << 3) |
        ((@as(u32, d) & 0x3FF) << 13) |
        ((@as(u32, aux9) & 0x1FF) << 23);
    return @bitCast(bits);
}

pub inline fn unpackMacroRegC(imm32: i32) u16 {
    return @truncate((@as(u32, @bitCast(imm32)) >> 3) & 0x3FF);
}

pub inline fn unpackMacroRegD(imm32: i32) u16 {
    return @truncate((@as(u32, @bitCast(imm32)) >> 13) & 0x3FF);
}

pub inline fn unpackMacroAux9(imm32: i32) u16 {
    return @truncate((@as(u32, @bitCast(imm32)) >> 23) & 0x1FF);
}

pub inline fn packSoaMacro(sub: u3, col0: u6, field0: u6, col1: u6, field1: u6) i32 {
    const bits: u32 = @as(u32, sub) |
        (@as(u32, col0) << 3) |
        (@as(u32, field0) << 9) |
        (@as(u32, col1) << 15) |
        (@as(u32, field1) << 21);
    return @bitCast(bits);
}

pub inline fn unpackSoaCol0(imm32: i32) usize {
    return (@as(u32, @bitCast(imm32)) >> 3) & 0x3F;
}

pub inline fn unpackSoaField0(imm32: i32) usize {
    return (@as(u32, @bitCast(imm32)) >> 9) & 0x3F;
}

pub inline fn unpackSoaCol1(imm32: i32) usize {
    return (@as(u32, @bitCast(imm32)) >> 15) & 0x3F;
}

pub inline fn unpackSoaField1(imm32: i32) usize {
    return (@as(u32, @bitCast(imm32)) >> 21) & 0x3F;
}

pub const VCOL_DST_RESERVED_MASK: u16 = 0xE000;
pub const VCOL_IMM_RESERVED_MASK: u32 = 0xF000_F000;

pub inline fn packVcolDst(col: u6, field: u6, defer_fuel: bool) u16 {
    return @as(u16, col) | (@as(u16, field) << 6) | (if (defer_fuel) @as(u16, 1 << 12) else 0);
}

pub inline fn unpackVcolDstCol(dst: u16) usize {
    return dst & 0x3F;
}

pub inline fn unpackVcolDstField(dst: u16) usize {
    return (dst >> 6) & 0x3F;
}

pub inline fn unpackVcolDeferFuel(dst: u16) bool {
    return ((dst >> 12) & 1) != 0;
}

pub inline fn packVcolSrc(a_col: u6, a_field: u6, b_col: u6, b_field: u6) i32 {
    const bits: u32 = @as(u32, a_col) |
        (@as(u32, a_field) << 6) |
        (@as(u32, b_col) << 16) |
        (@as(u32, b_field) << 22);
    return @bitCast(bits);
}

pub inline fn unpackVcolACol(imm32: i32) usize {
    return @as(u32, @bitCast(imm32)) & 0x3F;
}

pub inline fn unpackVcolAField(imm32: i32) usize {
    return (@as(u32, @bitCast(imm32)) >> 6) & 0x3F;
}

pub inline fn unpackVcolBCol(imm32: i32) usize {
    return (@as(u32, @bitCast(imm32)) >> 16) & 0x3F;
}

pub inline fn unpackVcolBField(imm32: i32) usize {
    return (@as(u32, @bitCast(imm32)) >> 22) & 0x3F;
}

pub inline fn isVcolOp(op: Op) bool {
    const raw = @intFromEnum(op);
    return raw >= @intFromEnum(Op.vcol_add_f32) and raw <= @intFromEnum(Op.vcol_add_f64);
}

/// Compact 16-byte hot decoded instruction (separated from cold source spans & metadata).
pub const DecodedOp = extern struct {
    op: u8,
    flags: u8 = 0,
    dst: u16 = 0,
    a: u16 = 0,
    b: u16 = 0,
    imm32: i32 = 0,
    aux: u32 = 0, // original_pc for cold-table source anchor lookup!
};

comptime {
    if (@sizeOf(DecodedOp) != 16) @compileError("DecodedOp must be compact 16 bytes");
}

pub const DEBUG_MAGIC = "TSFGDBG1";

pub const DebugLineEntry = struct {
    pc: u32,
    file_id: u16,
    line: u32,
    column: u32,
};

pub const DebugLoc = struct {
    file: []const u8,
    line: u32,
    column: u32,
};

pub const SourceSpan = struct {
    start: u32,
    end: u32,
};

pub const ExceptionHandler = struct {
    try_start: u32, // inclusive PC
    try_end: u32, // exclusive PC
    handler_pc: u32,
    is_finally: bool,
};

pub const TypeEntry = struct {
    numeric_type_id: u32,
    kind: TypeKind,
    scalar_fields: u16,
    ref_fields: u16,
    vtable_fn_indices: []u32,
};

pub const VerifiedFunction = struct {
    function_id: [32]u8,
    param_count: u16,
    reg_count: u16,
    /// Bitmask of registers holding GC-traceable values (first 64 regs; extended via runtime value tags)
    ref_reg_mask: u64,
    /// v3 function metadata
    is_exported: bool = false,
    name: []u8 = &.{},
    sig_hash: [32]u8 = [_]u8{0} ** 32,
    effect_hash: [32]u8 = [_]u8{0} ** 32,
    capture_layout_hash: [32]u8 = [_]u8{0} ** 32,
    /// Original unfused decoded instructions (retained for verification/arity checks)
    unfused_ops: []DecodedOp,
    /// Post-verification immutable 16-byte aligned predecoded hot/cold streams & superinstructions
    predecoded: predecode.PredecodedFunction = .{},
    /// Cold side table: original UTF-16 source anchors indexed by original PC
    cold_spans: []SourceSpan,
    /// Cold side table: exception handlers (catch/finally ranges in unfused PC space)
    handlers: []ExceptionHandler,
    /// Optional trailing v3 debug line table entries sorted by strictly ascending `pc`
    debug_lines: []DebugLineEntry = &.{},
    /// Count of superinstructions fused in this function
    fused_count: u32 = 0,
};

pub const VerifiedModule = struct {
    allocator: std.mem.Allocator,
    version: u32 = VERSION,
    module_id: [32]u8,
    abi_hash: [32]u8,
    static_schema_hash: [32]u8,
    code_version: u64,
    global_count: u16,
    required_capabilities: []u32,
    const_pool_f64: []u64,
    const_pool_str: [][]u16,
    type_table: []TypeEntry = &.{},
    compact_descs: []predecode.VmCompactClassDesc = &.{},
    compact_desc_idx_by_tid: []u32 = &.{},
    debug_files: [][]u8 = &.{},
    functions: []VerifiedFunction,
    raw_bytes: []u8,
    predecode_stats: predecode.PredecodeMemoryStats = .{},

    pub fn deinit(self: *VerifiedModule) void {
        for (self.functions) |*f| {
            if (f.name.len > 0) self.allocator.free(f.name);
            f.predecoded.deinit(self.allocator);
            self.allocator.free(f.unfused_ops);
            self.allocator.free(f.cold_spans);
            self.allocator.free(f.handlers);
            if (f.debug_lines.len > 0) self.allocator.free(f.debug_lines);
        }
        self.allocator.free(self.functions);
        for (self.debug_files) |df| {
            if (df.len > 0) self.allocator.free(df);
        }
        if (self.debug_files.len > 0) self.allocator.free(self.debug_files);
        for (self.type_table) |t| {
            if (t.vtable_fn_indices.len > 0) self.allocator.free(t.vtable_fn_indices);
        }
        if (self.type_table.len > 0) self.allocator.free(self.type_table);
        for (self.compact_descs) |d| {
            if (d.fields.len > 0) self.allocator.free(d.fields);
        }
        if (self.compact_descs.len > 0) self.allocator.free(self.compact_descs);
        if (self.compact_desc_idx_by_tid.len > 0) self.allocator.free(self.compact_desc_idx_by_tid);
        self.allocator.free(self.required_capabilities);
        self.allocator.free(self.const_pool_f64);
        for (self.const_pool_str) |s| self.allocator.free(s);
        self.allocator.free(self.const_pool_str);
        self.allocator.free(self.raw_bytes);
        self.* = undefined;
    }

    pub fn lookupDebugLoc(self: *const VerifiedModule, fn_idx: u32, pc: u32) ?DebugLoc {
        if (fn_idx >= self.functions.len) return null;
        const lines = self.functions[fn_idx].debug_lines;
        if (lines.len == 0) return null;
        var lo: usize = 0;
        var hi: usize = lines.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (lines[mid].pc <= pc) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo == 0) return null;
        const e = lines[lo - 1];
        const file_slice: []const u8 = if (e.file_id < self.debug_files.len) self.debug_files[e.file_id] else "";
        return .{
            .file = file_slice,
            .line = e.line,
            .column = e.column,
        };
    }

    pub fn findFunctionIndex(self: *const VerifiedModule, function_id: [32]u8) ?u32 {
        for (self.functions, 0..) |f, i| {
            if (std.mem.eql(u8, &f.function_id, &function_id)) return @intCast(i);
        }
        return null;
    }

    pub fn findFunctionByName(self: *const VerifiedModule, name: []const u8) ?u32 {
        for (self.functions, 0..) |f, i| {
            if (f.name.len > 0 and std.mem.eql(u8, f.name, name)) return @intCast(i);
        }
        return null;
    }

    pub fn findExportByName(self: *const VerifiedModule, name: []const u8) ?u32 {
        for (self.functions, 0..) |f, i| {
            if (f.is_exported and f.name.len > 0 and std.mem.eql(u8, f.name, name)) return @intCast(i);
        }
        return null;
    }

    pub inline fn findTypeEntry(self: *const VerifiedModule, numeric_type_id: u32) ?*const TypeEntry {
        const len = self.type_table.len;
        if (numeric_type_id > 0 and numeric_type_id <= len) {
            const cand = &self.type_table[numeric_type_id - 1];
            if (cand.numeric_type_id == numeric_type_id) return cand;
        }
        if (numeric_type_id < len) {
            const cand = &self.type_table[numeric_type_id];
            if (cand.numeric_type_id == numeric_type_id) return cand;
        }
        return self.findTypeEntrySlow(numeric_type_id);
    }

    pub inline fn findCompactClassDesc(self: *const VerifiedModule, numeric_type_id: u64) ?*const predecode.VmCompactClassDesc {
        if (numeric_type_id < self.compact_desc_idx_by_tid.len) {
            const idx = self.compact_desc_idx_by_tid[@intCast(numeric_type_id)];
            if (idx != predecode.NO_COMPACT_DESC and idx < self.compact_descs.len) {
                return &self.compact_descs[idx];
            }
        }
        return null;
    }

    fn findTypeEntrySlow(self: *const VerifiedModule, numeric_type_id: u32) ?*const TypeEntry {
        for (self.type_table) |*t| {
            if (t.numeric_type_id == numeric_type_id) return t;
        }
        return null;
    }
};

// ============================================================================
// Binary Wire Encoder (v1 / v2 / v3 for tests & compiler lowering)
// ============================================================================
pub const RawOpSpec = struct {
    op: Op,
    dst: u16 = 0,
    a: u16 = 0,
    b: u16 = 0,
    imm32: i32 = 0,
    start: u32 = 0,
    end: u32 = 1,
};

pub const RawTypeSpec = struct {
    numeric_type_id: u32,
    kind: TypeKind = .class,
    scalar_fields: u16 = 0,
    ref_fields: u16 = 0,
    vtable_fn_indices: []const u32 = &.{},
};

pub const RawFnSpec = struct {
    function_id: [32]u8,
    param_count: u16,
    reg_count: u16,
    ref_reg_mask: u64 = 0,
    is_exported: bool = false,
    name: []const u8 = "",
    sig_hash: [32]u8 = [_]u8{0} ** 32,
    effect_hash: [32]u8 = [_]u8{0} ** 32,
    capture_layout_hash: [32]u8 = [_]u8{0} ** 32,
    ops: []const RawOpSpec,
    handlers: []const ExceptionHandler = &.{},
    debug_lines: []const DebugLineEntry = &.{},
};

pub const RawModuleSpec = struct {
    module_id: [32]u8,
    abi_hash: [32]u8,
    static_schema_hash: [32]u8,
    code_version: u64 = 1,
    global_count: u16 = 0,
    required_capabilities: []const u32 = &.{},
    const_pool_f64: []const u64 = &.{},
    const_pool_str: []const []const u16 = &.{},
    type_table: []const RawTypeSpec = &.{},
    debug_files: []const []const u8 = &.{},
    functions: []const RawFnSpec,
    force_v3: bool = false,
};

const encoder = @import("bytecode/encoder.zig");
const verifier = @import("bytecode/verifier.zig");
pub const predecode = @import("vm/predecode.zig");

pub const encodeModule = encoder.encodeModule;
pub const verifyAndPredecode = verifier.verifyAndPredecode;
