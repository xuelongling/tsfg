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

    // --- Internal-only predecoded superinstructions (NEVER serialized on disk!) ---
    super_add_i32_imm = 200, // fused: const_i32 + add_i32 (dst = a + imm32; const_i32.dst provably dead!)
    super_br_if_lt_i32 = 201, // fused: lt_i32 + cond_br (if reg[a] < reg[b] jump imm32)
    super_inc_local_i32 = 202, // fused: const_i32(1) + add_i32(r, r, tmp) -> reg[dst] = reg[a] + imm32
};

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
    /// Original unfused predecoded instructions (for debug mode & exact differential baseline)
    unfused_ops: []DecodedOp,
    /// Superinstruction-fused hot instruction stream
    fused_ops: []DecodedOp,
    /// Cold side table: original UTF-16 source anchors indexed by `aux` (original_pc)
    cold_spans: []SourceSpan,
    /// Cold side table: exception handlers (catch/finally ranges)
    handlers: []ExceptionHandler,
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
    functions: []VerifiedFunction,
    raw_bytes: []u8,

    pub fn deinit(self: *VerifiedModule) void {
        for (self.functions) |f| {
            if (f.name.len > 0) self.allocator.free(f.name);
            self.allocator.free(f.unfused_ops);
            self.allocator.free(f.fused_ops);
            self.allocator.free(f.cold_spans);
            self.allocator.free(f.handlers);
        }
        self.allocator.free(self.functions);
        for (self.type_table) |t| {
            if (t.vtable_fn_indices.len > 0) self.allocator.free(t.vtable_fn_indices);
        }
        if (self.type_table.len > 0) self.allocator.free(self.type_table);
        self.allocator.free(self.required_capabilities);
        self.allocator.free(self.const_pool_f64);
        for (self.const_pool_str) |s| self.allocator.free(s);
        self.allocator.free(self.const_pool_str);
        self.allocator.free(self.raw_bytes);
        self.* = undefined;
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

    pub fn findTypeEntry(self: *const VerifiedModule, numeric_type_id: u32) ?*const TypeEntry {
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
    functions: []const RawFnSpec,
    force_v3: bool = false,
};

fn appendInt(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), comptime T: type, v: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    try out.appendSlice(allocator, &buf);
}

fn isZero32(buf: [32]u8) bool {
    for (buf) |b| if (b != 0) return false;
    return true;
}

fn needsVersionV3(spec: RawModuleSpec) bool {
    if (spec.force_v3 or spec.type_table.len > 0) return true;
    for (spec.functions) |f| {
        if (f.is_exported or f.name.len > 0 or !isZero32(f.sig_hash) or !isZero32(f.effect_hash) or !isZero32(f.capture_layout_hash)) {
            return true;
        }
        for (f.ops) |o| {
            if (@intFromEnum(o.op) >= 106) return true;
        }
    }
    return false;
}

/// Encode a `RawModuleSpec` into canonical `TSFGR05B` binary wire format (v1, v2, or v3)
/// with SHA-256 integrity header.
pub fn encodeModule(allocator: std.mem.Allocator, spec: RawModuleSpec) ![]u8 {
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(allocator);

    const wire_ver: u32 = if (needsVersionV3(spec))
        VERSION_V3
    else if (spec.const_pool_str.len > 0)
        VERSION_V2
    else
        VERSION;

    try payload.appendSlice(allocator, &spec.module_id);
    try payload.appendSlice(allocator, &spec.abi_hash);
    try payload.appendSlice(allocator, &spec.static_schema_hash);
    try appendInt(allocator, &payload, u64, spec.code_version);
    try appendInt(allocator, &payload, u16, spec.global_count);
    try appendInt(allocator, &payload, u16, @intCast(spec.required_capabilities.len));
    for (spec.required_capabilities) |c| try appendInt(allocator, &payload, u32, c);
    try appendInt(allocator, &payload, u16, @intCast(spec.const_pool_f64.len));
    for (spec.const_pool_f64) |bits| try appendInt(allocator, &payload, u64, bits);
    if (wire_ver >= VERSION_V2) {
        try appendInt(allocator, &payload, u16, @intCast(spec.const_pool_str.len));
        for (spec.const_pool_str) |s| {
            try appendInt(allocator, &payload, u32, @intCast(s.len));
            for (s) |cu| try appendInt(allocator, &payload, u16, cu);
        }
    }
    if (wire_ver >= VERSION_V3) {
        try appendInt(allocator, &payload, u16, @intCast(spec.type_table.len));
        for (spec.type_table) |t| {
            try appendInt(allocator, &payload, u32, t.numeric_type_id);
            try appendInt(allocator, &payload, u8, @intFromEnum(t.kind));
            try appendInt(allocator, &payload, u16, t.scalar_fields);
            try appendInt(allocator, &payload, u16, t.ref_fields);
            try appendInt(allocator, &payload, u16, @intCast(t.vtable_fn_indices.len));
            for (t.vtable_fn_indices) |vfn| try appendInt(allocator, &payload, u32, vfn);
        }
    }
    try appendInt(allocator, &payload, u16, @intCast(spec.functions.len));

    for (spec.functions) |f| {
        try payload.appendSlice(allocator, &f.function_id);
        try appendInt(allocator, &payload, u16, f.param_count);
        try appendInt(allocator, &payload, u16, f.reg_count);
        try appendInt(allocator, &payload, u64, f.ref_reg_mask);
        if (wire_ver >= VERSION_V3) {
            try appendInt(allocator, &payload, u8, if (f.is_exported) 1 else 0);
            try appendInt(allocator, &payload, u16, @intCast(f.name.len));
            try payload.appendSlice(allocator, f.name);
            try payload.appendSlice(allocator, &f.sig_hash);
            try payload.appendSlice(allocator, &f.effect_hash);
            try payload.appendSlice(allocator, &f.capture_layout_hash);
        }
        try appendInt(allocator, &payload, u16, @intCast(f.handlers.len));
        for (f.handlers) |h| {
            try appendInt(allocator, &payload, u32, h.try_start);
            try appendInt(allocator, &payload, u32, h.try_end);
            try appendInt(allocator, &payload, u32, h.handler_pc);
            try appendInt(allocator, &payload, u8, if (h.is_finally) 1 else 0);
        }
        try appendInt(allocator, &payload, u32, @intCast(f.ops.len));
        for (f.ops) |op| {
            try appendInt(allocator, &payload, u8, @intFromEnum(op.op));
            try appendInt(allocator, &payload, u8, 0);
            try appendInt(allocator, &payload, u16, op.dst);
            try appendInt(allocator, &payload, u16, op.a);
            try appendInt(allocator, &payload, u16, op.b);
            try appendInt(allocator, &payload, i32, op.imm32);
            try appendInt(allocator, &payload, u32, op.start);
            try appendInt(allocator, &payload, u32, op.end);
        }
    }

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload.items, &digest, .{});

    const total_len: u32 = @intCast(48 + payload.items.len);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, MAGIC); // 8
    try appendInt(allocator, &out, u32, wire_ver); // 4
    try appendInt(allocator, &out, u32, total_len); // 4
    try out.appendSlice(allocator, &digest); // 32 (header = 48 bytes)
    try out.appendSlice(allocator, payload.items);
    return out.toOwnedSlice(allocator);
}

// ============================================================================
// Pre-Load Verifier + Sound Fuel-Stripped CFG Cycle Check + Liveness-Proved Fusion
// ============================================================================
const Cursor = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(self: *Cursor, n: usize) VerifyError![]const u8 {
        if (n > self.bytes.len - self.pos) return error.Truncated;
        const s = self.bytes[self.pos..][0..n];
        self.pos += n;
        return s;
    }

    fn readInt(self: *Cursor, comptime T: type) VerifyError!T {
        const s = try self.take(@sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }

    fn readBytes32(self: *Cursor) VerifyError![32]u8 {
        const s = try self.take(32);
        return s[0..32].*;
    }
};

fn isDiskOpcode(raw: u8, ver: u32) bool {
    if (ver >= VERSION_V3) {
        return switch (raw) {
            0...7, 10...159 => true,
            else => false,
        };
    }
    return switch (raw) {
        0...7, 10...105 => true,
        else => false,
    };
}

fn findHandlerForPc(handlers: []const ExceptionHandler, pc: usize) ?usize {
    const pc32: u32 = @intCast(pc);
    for (handlers) |h| {
        if (pc32 >= h.try_start and pc32 < h.try_end) return @intCast(h.handler_pc);
    }
    return null;
}

fn opCanThrow(op_e: Op) bool {
    return switch (op_e) {
        .throw_exc, .call_direct, .call_indirect, .call_method, .call_hot, .call_vtable => true,
        else => false,
    };
}

/// Sound Fuel-Stripped CFG 3-Color Iterative DFS Cycle Detection.
/// Removes ALL outgoing edges from loop-fuel instructions (`Op.fuel` with `a == 2`),
/// keeps ALL normal branch/fallthrough edges AND exception handler edges, and verifies
/// the resulting graph is a DAG. Returns `error.UnmeteredLoop` on ANY cycle (including
/// multi-block, irreducible, jump-over-fuel, forward-branch-only, or throw-handler cycles!).
fn verifyFuelStrippedCfgAcyclic(
    allocator: std.mem.Allocator,
    ops: []const DecodedOp,
    handlers: []const ExceptionHandler,
) VerifyError!void {
    const n = ops.len;
    const color = allocator.alloc(u8, n) catch return error.OutOfMemory;
    defer allocator.free(color);
    @memset(color, 0); // 0=white, 1=gray(on stack), 2=black(done)

    const Frame = struct {
        node: usize,
        edge_idx: u8,
    };
    var stack: std.ArrayListUnmanaged(Frame) = .empty;
    defer stack.deinit(allocator);

    for (0..n) |start| {
        if (color[start] != 0) continue;
        color[start] = 1;
        stack.append(allocator, .{ .node = start, .edge_idx = 0 }) catch return error.OutOfMemory;

        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            const u = top.node;
            const ins = ops[u];
            const op_e: Op = @enumFromInt(ins.op);

            // Strip ALL outgoing edges from loop fuel metering instructions (a == 2)
            if (op_e == .fuel and ins.a == 2) {
                color[u] = 2;
                _ = stack.pop();
                continue;
            }

            // Collect up to 3 outgoing CFG edges for node `u`
            var edges: [3]usize = undefined;
            var edge_len: u8 = 0;
            switch (op_e) {
                .br => {
                    edges[edge_len] = @intCast(ins.imm32);
                    edge_len += 1;
                },
                .cond_br => {
                    edges[edge_len] = @intCast(ins.imm32);
                    edge_len += 1;
                    if (u + 1 < n) {
                        edges[edge_len] = u + 1;
                        edge_len += 1;
                    }
                },
                .ret, .unreachable_trap => {},
                .throw_exc => {
                    if (findHandlerForPc(handlers, u)) |hpc| {
                        edges[edge_len] = hpc;
                        edge_len += 1;
                    }
                },
                else => {
                    if (u + 1 < n) {
                        edges[edge_len] = u + 1;
                        edge_len += 1;
                    }
                    if (opCanThrow(op_e)) {
                        if (findHandlerForPc(handlers, u)) |hpc| {
                            edges[edge_len] = hpc;
                            edge_len += 1;
                        }
                    }
                },
            }

            if (top.edge_idx < edge_len) {
                const v = edges[top.edge_idx];
                top.edge_idx += 1;
                if (color[v] == 1) return error.UnmeteredLoop; // Back-edge to gray node => UNMETERED CYCLE!
                if (color[v] == 0) {
                    color[v] = 1;
                    stack.append(allocator, .{ .node = v, .edge_idx = 0 }) catch return error.OutOfMemory;
                }
            } else {
                color[u] = 2;
                _ = stack.pop();
            }
        }
    }
}

/// Exact exhaustive register-read predicate over every `Op` for sound liveness analysis.
fn opReadsReg(ins: DecodedOp, reg: u16) bool {
    const op_e: Op = @enumFromInt(ins.op);
    return switch (op_e) {
        .nop,
        .fuel,
        .br,
        .gc_safepoint,
        .unreachable_trap,
        .const_i32,
        .const_bool,
        .const_undef,
        .const_null,
        .const_f64,
        .const_str,
        .const_i64,
        .const_u32,
        .const_u64,
        .const_f32,
        .global_get,
        .new_obj,
        .catch_take,
        .map_new,
        .set_new,
        => false,

        .ret => ins.a != 0xFFFF and ins.a == reg,
        .make_closure => ins.a != 0xFFFF and ins.a == reg,
        .env_new => ins.b != 0xFFFF and ins.b == reg,
        .new_obj_dyn => ins.imm32 >= 0 and @as(u32, @intCast(ins.imm32)) == reg,

        .mov,
        .neg_i32,
        .bit_not,
        .neg_f64,
        .neg_f32,
        .neg_dyn,
        .bool_not,
        .narrow_i32,
        .assert_non_null,
        .clone_obj,
        .field_get,
        .array_len,
        .get_type_id,
        .str_len,
        .f32_round,
        .int_wrap,
        .env_get,
        .map_size,
        .set_size,
        .array_pop,
        .math_unary,
        .conv_scalar,
        .str_view,
        .str_to_string,
        .str_to_case,
        .str_view_len,
        .collection_entries,
        .f16_round,
        .typeof_op,
        .instanceof_op,
        .cond_br,
        .global_set,
        .span_release,
        .throw_exc,
        .mark_uninit,
        .mark_init,
        .check_init,
        .console_log,
        => ins.a == reg,

        .field_set, .env_set => ins.a == reg or ins.dst == reg,

        .array_set,
        .span_set,
        .map_set,
        .ecs_col_set,
        => ins.a == reg or ins.b == reg or ins.dst == reg,

        .array_resize => ins.a == reg or ins.b == reg or (ins.dst != 0xFFFF and ins.dst == reg),

        .span_new, .span_mut_new, .str_slice => ins.a == reg or ins.b == reg or (ins.imm32 >= 0 and @as(u32, @intCast(ins.imm32)) == reg),

        .array_new, .call_direct, .call_method, .call_hot, .call_vtable => reg >= ins.a and @as(u32, reg) < @as(u32, ins.a) + @as(u32, ins.b),

        .call_indirect => reg >= ins.a and @as(u32, reg) < @as(u32, ins.a) + 1 + @as(u32, ins.b),

        .add_i32,
        .sub_i32,
        .mul_i32,
        .div_i32,
        .rem_i32,
        .bit_and,
        .bit_or,
        .bit_xor,
        .shl_i32,
        .shr_i32,
        .ushr_i32,
        .lt_i32,
        .le_i32,
        .gt_i32,
        .ge_i32,
        .add_f64,
        .sub_f64,
        .mul_f64,
        .div_f64,
        .lt_f64,
        .le_f64,
        .gt_f64,
        .ge_f64,
        .strict_eq,
        .array_get,
        .host_call,
        .str_concat,
        .str_char_code_at,
        .str_view_byte_at,
        .add_dyn,
        .sub_dyn,
        .mul_dyn,
        .div_dyn,
        .rem_dyn,
        .lt_dyn,
        .le_dyn,
        .gt_dyn,
        .ge_dyn,
        .add_i64,
        .sub_i64,
        .mul_i64,
        .div_i64,
        .rem_i64,
        .lt_i64,
        .le_i64,
        .gt_i64,
        .ge_i64,
        .div_u32,
        .rem_u32,
        .lt_u32,
        .le_u32,
        .gt_u32,
        .ge_u32,
        .map_get,
        .map_has,
        .map_delete,
        .set_add,
        .set_has,
        .set_delete,
        .array_push,
        .shl_i64,
        .shr_i64,
        .ushr_i64,
        .div_u64,
        .rem_u64,
        .lt_u64,
        .le_u64,
        .gt_u64,
        .ge_u64,
        .add_f32,
        .sub_f32,
        .mul_f32,
        .div_f32,
        .rem_f32,
        .lt_f32,
        .le_f32,
        .gt_f32,
        .ge_f32,
        .math_binary,
        .ecs_col_get,
        => ins.a == reg or ins.b == reg,

        .super_add_i32_imm, .super_inc_local_i32 => ins.a == reg,
        .super_br_if_lt_i32 => ins.a == reg or ins.b == reg,
    };
}

/// True iff `ins` unconditionally overwrites `reg` (and does NOT fail/branch away before writing).
fn opKillsRegOnNormalFlow(ins: DecodedOp, reg: u16) bool {
    const op_e: Op = @enumFromInt(ins.op);
    return switch (op_e) {
        .nop,
        .fuel,
        .br,
        .cond_br,
        .ret,
        .global_set,
        .field_set,
        .array_set,
        .span_release,
        .throw_exc,
        .gc_safepoint,
        .array_resize,
        .mark_uninit,
        .mark_init,
        .check_init,
        .unreachable_trap,
        .env_set,
        .map_set,
        .set_add,
        .span_set,
        .ecs_col_set,
        .console_log,
        => false,
        else => ins.dst == reg,
    };
}

/// Sound CFG forward-reachability proof that `reg` is NEVER read along ANY reachable execution
/// path (including exception handler edges) starting at `start_pc` before being redefined.
fn isRegDeadAfter(
    allocator: std.mem.Allocator,
    ops: []const DecodedOp,
    handlers: []const ExceptionHandler,
    start_pc: usize,
    reg: u16,
) VerifyError!bool {
    if (start_pc >= ops.len) return true;
    const visited = allocator.alloc(bool, ops.len) catch return error.OutOfMemory;
    defer allocator.free(visited);
    @memset(visited, false);

    var work: std.ArrayListUnmanaged(usize) = .empty;
    defer work.deinit(allocator);
    visited[start_pc] = true;
    work.append(allocator, start_pc) catch return error.OutOfMemory;

    while (work.pop()) |u| {
        const ins = ops[u];
        const op_e: Op = @enumFromInt(ins.op);

        // If `ins` reads `reg`, `reg` is LIVE -> NOT dead!
        if (opReadsReg(ins, reg)) return false;

        // If `ins` can throw to a handler BEFORE writing `dst`, explore handler even if `ins` kills `reg` on normal path!
        if (opCanThrow(op_e)) {
            if (findHandlerForPc(handlers, u)) |hpc| {
                if (!visited[hpc]) {
                    visited[hpc] = true;
                    work.append(allocator, hpc) catch return error.OutOfMemory;
                }
            }
        }

        // If `ins` unconditionally overwrites `reg`, stop tracing normal flow past `u`!
        if (opKillsRegOnNormalFlow(ins, reg)) continue;

        switch (op_e) {
            .br => {
                const tgt: usize = @intCast(ins.imm32);
                if (!visited[tgt]) {
                    visited[tgt] = true;
                    work.append(allocator, tgt) catch return error.OutOfMemory;
                }
            },
            .cond_br => {
                const tgt: usize = @intCast(ins.imm32);
                if (!visited[tgt]) {
                    visited[tgt] = true;
                    work.append(allocator, tgt) catch return error.OutOfMemory;
                }
                if (u + 1 < ops.len and !visited[u + 1]) {
                    visited[u + 1] = true;
                    work.append(allocator, u + 1) catch return error.OutOfMemory;
                }
            },
            .ret, .throw_exc, .unreachable_trap => {},
            else => {
                if (u + 1 < ops.len and !visited[u + 1]) {
                    visited[u + 1] = true;
                    work.append(allocator, u + 1) catch return error.OutOfMemory;
                }
            },
        }
    }
    return true;
}

/// Strictly verify `bytes`, reject ANY malformed/unverified module, then predecode
/// into compact 16-byte hot instructions + cold side tables + liveness-proved fused superinstructions.
pub fn verifyAndPredecode(allocator: std.mem.Allocator, bytes: []const u8, expected_abi_hash: ?[32]u8) VerifyError!VerifiedModule {
    if (bytes.len < 48 or bytes.len > MAX_BYTES) return error.SizeLimit;
    var cur = Cursor{ .bytes = bytes };

    const magic = try cur.take(8);
    if (!std.mem.eql(u8, magic, MAGIC)) return error.BadMagic;
    const ver = try cur.readInt(u32);
    if (ver != VERSION and ver != VERSION_V2 and ver != VERSION_V3) return error.VersionMismatch;
    const total_len = try cur.readInt(u32);
    if (total_len != bytes.len) return error.SizeLimit;
    const expected_digest = try cur.readBytes32();
    var actual_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes[48..], &actual_digest, .{});
    if (!std.mem.eql(u8, &expected_digest, &actual_digest)) return error.IntegrityMismatch;

    const module_id = try cur.readBytes32();
    const abi_hash = try cur.readBytes32();
    if (expected_abi_hash) |exp| {
        if (!std.mem.eql(u8, &abi_hash, &exp)) return error.AbiHashMismatch;
    }
    const static_schema_hash = try cur.readBytes32();
    const code_version = try cur.readInt(u64);
    const global_count = try cur.readInt(u16);

    const cap_count = try cur.readInt(u16);
    if (cap_count > 128) return error.SizeLimit;
    const caps = allocator.alloc(u32, cap_count) catch return error.OutOfMemory;
    errdefer allocator.free(caps);
    for (caps) |*c| c.* = try cur.readInt(u32);

    const f64_count = try cur.readInt(u16);
    if (f64_count > 4096) return error.SizeLimit;
    const f64_pool = allocator.alloc(u64, f64_count) catch return error.OutOfMemory;
    errdefer allocator.free(f64_pool);
    for (f64_pool) |*bits| bits.* = try cur.readInt(u64);

    const str_count: usize = if (ver >= VERSION_V2) try cur.readInt(u16) else 0;
    if (str_count > 4096) return error.SizeLimit;
    const str_pool = allocator.alloc([]u16, str_count) catch return error.OutOfMemory;
    var parsed_strs: usize = 0;
    errdefer {
        for (str_pool[0..parsed_strs]) |s| allocator.free(s);
        allocator.free(str_pool);
    }
    for (0..str_count) |si| {
        const slen = try cur.readInt(u32);
        if (slen > 65536) return error.SizeLimit;
        const buf = allocator.alloc(u16, slen) catch return error.OutOfMemory;
        errdefer allocator.free(buf);
        for (buf) |*cu| cu.* = try cur.readInt(u16);
        str_pool[si] = buf;
        parsed_strs += 1;
    }

    // v3 Type Table (classes, @value, @component, struct_lit, tuple + vtables)
    const type_count: usize = if (ver >= VERSION_V3) try cur.readInt(u16) else 0;
    if (type_count > MAX_TYPES) return error.InvalidTypeTable;
    const type_table: []TypeEntry = if (type_count > 0)
        allocator.alloc(TypeEntry, type_count) catch return error.OutOfMemory
    else
        &.{};
    var parsed_types: usize = 0;
    errdefer {
        for (type_table[0..parsed_types]) |t| {
            if (t.vtable_fn_indices.len > 0) allocator.free(t.vtable_fn_indices);
        }
        if (type_table.len > 0) allocator.free(type_table);
    }
    for (0..type_count) |ti| {
        const numeric_type_id = try cur.readInt(u32);
        const raw_kind = try cur.readInt(u8);
        if (raw_kind > 4) return error.InvalidTypeTable;
        const scalar_fields = try cur.readInt(u16);
        const ref_fields = try cur.readInt(u16);
        const vtable_len = try cur.readInt(u16);
        if (vtable_len > MAX_VTABLE_LEN) return error.InvalidTypeTable;
        const vtable: []u32 = if (vtable_len > 0)
            allocator.alloc(u32, vtable_len) catch return error.OutOfMemory
        else
            &.{};
        errdefer if (vtable.len > 0) allocator.free(vtable);
        for (vtable) |*vfn| vfn.* = try cur.readInt(u32);
        type_table[ti] = .{
            .numeric_type_id = numeric_type_id,
            .kind = @enumFromInt(raw_kind),
            .scalar_fields = scalar_fields,
            .ref_fields = ref_fields,
            .vtable_fn_indices = vtable,
        };
        parsed_types += 1;
    }

    const fn_count = try cur.readInt(u16);
    if (fn_count == 0 or fn_count > MAX_FUNCTIONS) return error.InvalidFunctionCount;

    // Validate all vtable function indices against `fn_count`
    for (type_table) |t| {
        for (t.vtable_fn_indices) |vfn| {
            if (vfn != 0xFFFFFFFF and vfn >= fn_count) return error.InvalidCallTarget;
        }
    }

    var functions = allocator.alloc(VerifiedFunction, fn_count) catch return error.OutOfMemory;
    var parsed_fns: usize = 0;
    errdefer {
        for (functions[0..parsed_fns]) |f| {
            if (f.name.len > 0) allocator.free(f.name);
            allocator.free(f.unfused_ops);
            allocator.free(f.fused_ops);
            allocator.free(f.cold_spans);
            allocator.free(f.handlers);
        }
        allocator.free(functions);
    }

    for (0..fn_count) |fi| {
        const fid = try cur.readBytes32();
        for (functions[0..fi]) |prev| {
            if (std.mem.eql(u8, &prev.function_id, &fid)) return error.DuplicateFunctionId;
        }
        const param_count = try cur.readInt(u16);
        const reg_count = try cur.readInt(u16);
        if (reg_count == 0 or reg_count > MAX_REGS or param_count > reg_count) return error.InvalidRegisterCount;
        const ref_reg_mask = try cur.readInt(u64);
        if (reg_count < 64) {
            const high_mask = (~@as(u64, 0)) << @intCast(reg_count);
            if ((ref_reg_mask & high_mask) != 0) return error.InvalidRootMask;
        }

        // Per-function v3 metadata
        var is_exported = false;
        var fn_name: []u8 = &.{};
        var sig_hash: [32]u8 = [_]u8{0} ** 32;
        var effect_hash: [32]u8 = [_]u8{0} ** 32;
        var capture_layout_hash: [32]u8 = [_]u8{0} ** 32;
        if (ver >= VERSION_V3) {
            const exp_b = try cur.readInt(u8);
            if (exp_b > 1) return error.InvalidOpcode;
            is_exported = (exp_b == 1);
            const name_len = try cur.readInt(u16);
            if (name_len > MAX_FN_NAME_LEN) return error.SizeLimit;
            if (name_len > 0) {
                const raw_name = try cur.take(name_len);
                fn_name = allocator.dupe(u8, raw_name) catch return error.OutOfMemory;
            }
            sig_hash = try cur.readBytes32();
            effect_hash = try cur.readBytes32();
            capture_layout_hash = try cur.readBytes32();
        }
        errdefer if (fn_name.len > 0) allocator.free(fn_name);

        const handler_count = try cur.readInt(u16);
        if (handler_count > MAX_HANDLERS_PER_FN) return error.InvalidHandler;
        const handlers = allocator.alloc(ExceptionHandler, handler_count) catch return error.OutOfMemory;
        errdefer allocator.free(handlers);
        for (handlers) |*h| {
            h.try_start = try cur.readInt(u32);
            h.try_end = try cur.readInt(u32);
            h.handler_pc = try cur.readInt(u32);
            const fin = try cur.readInt(u8);
            if (fin > 1) return error.InvalidHandler;
            h.is_finally = fin == 1;
        }

        const op_count = try cur.readInt(u32);
        if (op_count == 0 or op_count > MAX_OPS_PER_FN) return error.InvalidOpCount;
        const unfused = allocator.alloc(DecodedOp, op_count) catch return error.OutOfMemory;
        errdefer allocator.free(unfused);
        const spans = allocator.alloc(SourceSpan, op_count) catch return error.OutOfMemory;
        errdefer allocator.free(spans);

        for (0..op_count) |pc| {
            const raw_op = try cur.readInt(u8);
            const flags = try cur.readInt(u8);
            if (flags != 0 or !isDiskOpcode(raw_op, ver)) return error.InvalidOpcode;
            const dst = try cur.readInt(u16);
            const a = try cur.readInt(u16);
            const b = try cur.readInt(u16);
            const imm32 = try cur.readInt(i32);
            const start = try cur.readInt(u32);
            const end = try cur.readInt(u32);
            if (end < start) return error.InvalidOpcode;

            unfused[pc] = .{
                .op = raw_op,
                .flags = 0,
                .dst = dst,
                .a = a,
                .b = b,
                .imm32 = imm32,
                .aux = @intCast(pc),
            };
            spans[pc] = .{ .start = start, .end = end };
        }

        // Verify exception handlers in bounds
        for (handlers) |h| {
            if (h.try_start >= h.try_end or h.try_end > op_count or h.handler_pc >= op_count) {
                return error.InvalidHandler;
            }
        }

        // Verify entry fuel & function termination
        if (unfused[0].op != @intFromEnum(Op.fuel) or unfused[0].a != 1) {
            return error.MissingEntryFuel;
        }
        const last_op: Op = @enumFromInt(unfused[op_count - 1].op);
        if (last_op != .ret and last_op != .br and last_op != .throw_exc and last_op != .unreachable_trap) {
            return error.UnterminatedFunction;
        }

        // Track jump & handler boundaries for superinstruction safety
        const is_target = allocator.alloc(bool, op_count) catch return error.OutOfMemory;
        defer allocator.free(is_target);
        @memset(is_target, false);
        is_target[0] = true;
        for (handlers) |h| {
            is_target[h.try_start] = true;
            if (h.try_end < op_count) is_target[h.try_end] = true;
            is_target[h.handler_pc] = true;
        }

        // Verify all instruction operands, registers, jump targets, and immediate ranges
        for (unfused) |ins| {
            const op_e: Op = @enumFromInt(ins.op);
            switch (op_e) {
                .fuel => {
                    if (ins.a != 1 and ins.a != 2) return error.InvalidOpcode;
                },
                .br => {
                    if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= op_count) return error.InvalidJumpTarget;
                    is_target[@intCast(ins.imm32)] = true;
                },
                .cond_br => {
                    if (ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= op_count) return error.InvalidJumpTarget;
                    is_target[@intCast(ins.imm32)] = true;
                },
                .ret => {
                    if (ins.a != 0xFFFF and ins.a >= reg_count) return error.InvalidRegister;
                },
                .const_f64, .const_i64, .const_u64 => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(usize, @intCast(ins.imm32)) >= f64_pool.len) return error.InvalidOpcode;
                },
                .const_str => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(usize, @intCast(ins.imm32)) >= str_pool.len) return error.InvalidOpcode;
                },
                .str_slice, .span_new, .span_mut_new => {
                    if (ins.dst >= reg_count or ins.a >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= reg_count) return error.InvalidRegister;
                },
                .array_resize => {
                    if (ins.a >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                    if (ins.dst != 0xFFFF and ins.dst >= reg_count) return error.InvalidRegister;
                },
                .new_obj_dyn => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= reg_count) return error.InvalidRegister;
                },
                .global_get => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(usize, @intCast(ins.imm32)) >= global_count) return error.InvalidRegister;
                },
                .global_set => {
                    if (ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(usize, @intCast(ins.imm32)) >= global_count) return error.InvalidRegister;
                },
                .call_direct => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= fn_count) return error.InvalidCallTarget;
                    if (@as(u32, ins.a) + @as(u32, ins.b) > reg_count) return error.InvalidRegister;
                },
                .call_hot => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0) return error.InvalidCallTarget;
                    if (@as(u32, ins.a) + @as(u32, ins.b) > reg_count) return error.InvalidRegister;
                },
                .call_vtable => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0) return error.InvalidCallTarget;
                    if (ins.b == 0 or @as(u32, ins.a) + @as(u32, ins.b) > reg_count) return error.InvalidRegister;
                },
                .make_closure => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.a != 0xFFFF and ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= fn_count) return error.InvalidCallTarget;
                },
                .call_indirect => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (@as(u32, ins.a) + 1 + @as(u32, ins.b) > reg_count) return error.InvalidRegister;
                },
                .call_method => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= fn_count) return error.InvalidCallTarget;
                    if (ins.b == 0 or @as(u32, ins.a) + @as(u32, ins.b) > reg_count) return error.InvalidRegister;
                },
                .array_new => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (@as(u32, ins.a) + @as(u32, ins.b) > reg_count) return error.InvalidRegister;
                },
                .env_new => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.a > 4096) return error.SizeLimit;
                    if (ins.b != 0xFFFF and ins.b >= reg_count) return error.InvalidRegister;
                },
                .env_get => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < -1) return error.InvalidRegister;
                },
                .env_set => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0) return error.InvalidRegister;
                },
                .math_unary => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or ins.imm32 > 14) return error.InvalidOpcode;
                },
                .math_binary => {
                    if (ins.dst >= reg_count or ins.a >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or ins.imm32 > 4) return error.InvalidOpcode;
                },
                .conv_scalar => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or ins.imm32 > 25) return error.InvalidOpcode;
                },
                .set_add => {
                    if (ins.a >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                },
                .nop, .gc_safepoint, .unreachable_trap => {},
                .const_i32, .const_u32, .const_f32, .const_bool, .const_undef, .const_null, .catch_take, .map_new, .set_new => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                },
                .mov,
                .neg_i32,
                .bit_not,
                .neg_f64,
                .neg_f32,
                .neg_dyn,
                .bool_not,
                .narrow_i32,
                .assert_non_null,
                .clone_obj,
                .array_len,
                .get_type_id,
                .str_len,
                .f32_round,
                .int_wrap,
                .array_pop,
                .str_view,
                .str_to_string,
                .str_to_case,
                .str_view_len,
                .collection_entries,
                .f16_round,
                .typeof_op,
                .instanceof_op,
                => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                },
                .map_size,
                .set_size,
                => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 != 0 and ins.imm32 != 1) return error.InvalidOpcode;
                },
                .throw_exc, .span_release, .mark_uninit, .mark_init, .check_init, .console_log => {
                    if (ins.a >= reg_count) return error.InvalidRegister;
                },
                .new_obj => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                },
                .field_get, .field_set => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                },
                else => {
                    if (ins.dst >= reg_count or ins.a >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                },
            }
        }

        // Sound fuel-stripped CFG cycle check (rejects ANY cycle without loop fuel!)
        try verifyFuelStrippedCfgAcyclic(allocator, unfused, handlers);

        // Build semantics-preserving superinstruction-fused hot stream
        const fused = allocator.dupe(DecodedOp, unfused) catch return error.OutOfMemory;
        errdefer allocator.free(fused);
        var fused_count: u32 = 0;

        var pc: usize = 0;
        while (pc + 1 < fused.len) : (pc += 1) {
            if (is_target[pc + 1]) continue; // NEVER fuse into a branch or exception boundary!
            const c0 = fused[pc];
            const c1 = fused[pc + 1];

            // Pattern 1: const_i32(tmp, imm) + add_i32(dst, x, tmp) [or add_i32(dst, tmp, x)]
            // Soundness: fuse ONLY when `c0.dst` is provably dead after `pc + 1`!
            if (c0.op == @intFromEnum(Op.const_i32) and c1.op == @intFromEnum(Op.add_i32)) {
                const rhs_match = (c1.b == c0.dst and c1.a != c0.dst);
                const lhs_match = (c1.a == c0.dst and c1.b != c0.dst);
                if (rhs_match or lhs_match) {
                    const other_reg = if (rhs_match) c1.a else c1.b;
                    const dead_after = (c1.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst);
                    if (dead_after) {
                        fused[pc] = .{
                            .op = @intFromEnum(Op.super_add_i32_imm),
                            .flags = 1, // charge 2 physical ops
                            .dst = c1.dst,
                            .a = other_reg,
                            .b = c0.dst,
                            .imm32 = c0.imm32,
                            .aux = c1.aux,
                        };
                        fused[pc + 1] = .{ .op = @intFromEnum(Op.nop), .aux = c1.aux };
                        fused_count += 1;
                        pc += 1;
                        continue;
                    }
                }
            }

            // Pattern 2: lt_i32(cond, a, b) + cond_br(cond, tgt) -> super_br_if_lt_i32(a, b, tgt)
            // Always updates `regs[c0.dst]` with boolean result so register state is 100% identical!
            if (c0.op == @intFromEnum(Op.lt_i32) and c1.op == @intFromEnum(Op.cond_br) and c1.a == c0.dst) {
                fused[pc] = .{
                    .op = @intFromEnum(Op.super_br_if_lt_i32),
                    .flags = 1,
                    .dst = c0.dst,
                    .a = c0.a,
                    .b = c0.b,
                    .imm32 = c1.imm32,
                    .aux = c1.aux,
                };
                fused[pc + 1] = .{ .op = @intFromEnum(Op.nop), .aux = c1.aux };
                fused_count += 1;
                pc += 1;
                continue;
            }
        }

        functions[fi] = .{
            .function_id = fid,
            .param_count = param_count,
            .reg_count = reg_count,
            .ref_reg_mask = ref_reg_mask,
            .is_exported = is_exported,
            .name = fn_name,
            .sig_hash = sig_hash,
            .effect_hash = effect_hash,
            .capture_layout_hash = capture_layout_hash,
            .unfused_ops = unfused,
            .fused_ops = fused,
            .cold_spans = spans,
            .handlers = handlers,
            .fused_count = fused_count,
        };
        parsed_fns += 1;
    }

    if (cur.pos != bytes.len) return error.TrailingBytes;

    // Cross-function call arity verification
    for (functions) |f| {
        for (f.unfused_ops) |ins| {
            if (ins.op == @intFromEnum(Op.call_direct)) {
                const callee = functions[@intCast(ins.imm32)];
                if (ins.b != callee.param_count) return error.InvalidArity;
            }
        }
    }

    const raw_copy = allocator.dupe(u8, bytes) catch return error.OutOfMemory;
    return .{
        .allocator = allocator,
        .version = ver,
        .module_id = module_id,
        .abi_hash = abi_hash,
        .static_schema_hash = static_schema_hash,
        .code_version = code_version,
        .global_count = global_count,
        .required_capabilities = caps,
        .const_pool_f64 = f64_pool,
        .const_pool_str = str_pool,
        .type_table = type_table,
        .functions = functions,
        .raw_bytes = raw_copy,
    };
}
