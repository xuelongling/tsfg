// SPDX-License-Identifier: MIT
//! Post-Verification Immutable Predecoded Instruction Stream & Cold Diagnostic Side Table (VM-4B).
//! Separates compact 8-byte hot `Inst8` dispatch stream (`8` instructions per 64-byte L1d cache line)
//! from 16-byte sidecar/unfused `PredecodedInst`, per-site `array_ics`, source-map spans, and
//! trap-budget metadata, with exact load-time memory accounting.
const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const super_mod = @import("superinstructions.zig");
const vec_math = @import("../core/vec-math.zig");
pub const regtypes = @import("predecode-regtypes.zig");
pub const tile_simd = @import("dispatch-tile-simd.zig");

pub const NO_VREG: u16 = 0xFFFF;

pub const NO_COMPACT_DESC: u32 = 0xFFFF_FFFF;

/// Internal `OP_FASTCALL_BUILTIN` IDs (`>= 128`) routing fused 3D `vregs[]` transform chains and
/// `const_f64 -> checked_to_f32` loads through out-of-line strict non-FMA micro-kernels in
/// `dispatch-fast-helpers.zig` (0 bytes added to `DISPATCH_TABLE*.run`, 0 `VecStore` allocations).
pub const FC_VEC3_FROM_SCALARS: u8 = 128;
pub const FC_TRS_MAT4_MUL: u8 = 129;
pub const FC_QUAT_ROT_TRS_MUL: u8 = 130;
pub const FC_MAT4_XFORM_V3W_ADD: u8 = 131;
pub const FC_MAT4_XFORM_V3W: u8 = 132;
pub const FC_QUAT_ROT_V3_ADD: u8 = 133;
pub const FC_CONST_F64_TO_F32: u8 = 134;
pub const FC_TRS_SKIN_ACCUM: u8 = 135;

/// 16-byte descriptor referenced by `OP_FASTCALL_BUILTIN` (`imm32 = fc_id | (desc_idx << 8)`).
pub const VecChainDesc = extern struct {
    dst: u8 = 0xFF,
    dst_vreg: u8 = 0xFF,
    r0: u8 = 0xFF,
    r1: u8 = 0xFF,
    r2: u8 = 0xFF,
    r3: u8 = 0xFF,
    r4: u8 = 0xFF,
    r5: u8 = 0xFF,
    aux0: u8 = 0xFF,
    aux0_vreg: u8 = 0xFF,
    aux1: u8 = 0xFF,
    aux1_vreg: u8 = 0xFF,
    flags: u8 = 0, // bit 0: scale is vec3 reg (r3); bit 1: checked f64->f32 conversion on scalar inputs
    rsv: [3]u8 = .{ 0, 0, 0 },
};

comptime {
    if (@sizeOf(VecChainDesc) != 16) @compileError("VecChainDesc must be 16 bytes");
}

pub const VmFieldSlotMap = extern struct {
    word_offset: u8, // 1 .. (num_scalars + num_edges)
    is_edge: u8, // 0 = scalar slot (1..num_scalars), 1 = managed ref slot (1+num_scalars..)
    static_tag: bc.ValTag,
    reserved: u8 = 0,
};

pub const VmCompactClassDesc = struct {
    eligible: bool = false,
    is_value_box: bool = false,
    type_id16: u16 = 0,
    num_scalars: u8 = 0,
    num_edges: u8 = 0,
    shape: u8 = 0,
    alloc_bytes: u8 = 0, // @max(16, 8 + (num_scalars + num_edges) * 8)
    header_word: u64 = 0, // type_id16 | (flags << 16) | (shape << 24) | (HI32_TAG_BITS << 32)
    fields: []const VmFieldSlotMap = &.{},
};

pub const CompactClassTable = struct {
    descs: []VmCompactClassDesc = &.{},
    idx_by_tid: []u32 = &.{},
    /// Temporary per-function, per-unfused-pc inferred receiver `type_id16` (0 = unknown/ineligible).
    site_tids: [][]u16 = &.{},

    pub fn deinitSiteTids(self: *CompactClassTable, allocator: std.mem.Allocator) void {
        for (self.site_tids) |s| {
            if (s.len > 0) allocator.free(s);
        }
        if (self.site_tids.len > 0) allocator.free(self.site_tids);
        self.site_tids = &.{};
    }

    pub fn deinit(self: *CompactClassTable, allocator: std.mem.Allocator) void {
        self.deinitSiteTids(allocator);
        for (self.descs) |d| {
            if (d.fields.len > 0) allocator.free(d.fields);
        }
        if (self.descs.len > 0) allocator.free(self.descs);
        if (self.idx_by_tid.len > 0) allocator.free(self.idx_by_tid);
        self.* = .{};
    }
};

/// Sentinel `u8` register encoding in `Inst8` corresponding to `0xFFFF` ("no register").
pub const NO_REG8: u8 = 0xFF;

/// Ultra-compact 8-byte hot fused instruction (`8` instructions per 64-byte L1d cache line, VM-4B).
/// Active for all functions with `reg_count <= 255` (register indices `0..254`, sentinel `0xFF`).
pub const Inst8 = extern struct {
    op: u8,
    dst: u8 = 0,
    a: u8 = 0,
    b: u8 = 0,
    imm32: i32 = 0,
};

/// 16-byte predecoded instruction used for `unfused_stream` (1:1 disk PCs up to `MAX_REGS = 512`)
/// and as the sidecar `extra`/`u16` metadata table indexed by `pc` on rare multi-operand super-ops.
pub const PredecodedInst = extern struct {
    op: u8,
    phys_cost: u8 = 1,
    dst: u16 = 0,
    a: u16 = 0,
    b: u16 = 0,
    imm32: i32 = 0,
    extra: u32 = 0,
};

comptime {
    if (@sizeOf(Inst8) != 8) @compileError("Inst8 must be 8 bytes");
    if (@alignOf(Inst8) > 8) @compileError("Inst8 alignment must not exceed 8");
    if (@sizeOf(PredecodedInst) != 16) @compileError("PredecodedInst must be 16 bytes");
    if (@alignOf(PredecodedInst) > 16) @compileError("PredecodedInst alignment must not exceed 16");
}

/// Cold per-instruction diagnostic metadata for fused streams (never touched on non-trapping fast paths).
pub const META_INLINE_FUEL_REFUND: u16 = 0x8000;
pub const META_INLINE_PHYS_MASK: u16 = 0x7FFF;

pub const ColdInstMeta = struct {
    orig_pc: u32 = 0,
    /// Original instruction count executed up to and including a mid-sequence trap (0 = use sub_offset + 1).
    trap_phys_cost: u8 = 0,
    sub_op_count: u8 = 1,
    /// For post-guard inlined callee ops: bit 15 = refund `+1` entry `Op.fuel(1)` on deopt,
    /// bits `0..14` = exact post-guard callee prefix `phys_cost` to roll back on deopt.
    reserved: u16 = 0,
};

pub inline fn isSyntheticGuardFnId(op: u8, b: u16, dst: u16, imm32: i32) bool {
    return op == @intFromEnum(bc.Op.guard_fn_id) and
        ((b == @intFromEnum(bc.GuardFnMode.val_tag) and imm32 == 0xFF) or
            (b == @intFromEnum(bc.GuardFnMode.direct_fn_unpatched) and dst == 0xFFFF));
}

pub inline fn isCondOrUncondBranchOp(op: u8) bool {
    return switch (op) {
        @intFromEnum(bc.Op.br),
        @intFromEnum(bc.Op.cond_br),
        @intFromEnum(bc.Op.super_br_if_eq_imm),
        @intFromEnum(bc.Op.super_br_if_lt_i32),
        @intFromEnum(bc.Op.super_br_if_cmp_i32),
        @intFromEnum(bc.Op.super_fuel_br_if_cmp),
        @intFromEnum(bc.Op.super_for_inc_lt_backedge),
        @intFromEnum(bc.Op.super_for_inc_imm_backedge),
        regtypes.OP_SUPER_FOR_INC1_LT_I32_SS,
        regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS,
        regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS,
        => true,
        else => false,
    };
}

/// Cold diagnostic & source-map side table separated from the hot instruction streams.
pub const ColdSideTable = struct {
    /// Non-owning view into `VerifiedFunction.cold_spans` (1:1 indexed by original disk PC).
    spans: []const bc.SourceSpan = &.{},
    /// Per-fused-PC mapping back to original disk PC and exact mid-sequence trap budget cost.
    fused_meta: []const ColdInstMeta = &.{},

    pub inline fn origPcAt(self: *const ColdSideTable, fused_pc: usize) u32 {
        if (fused_pc < self.fused_meta.len) return self.fused_meta[fused_pc].orig_pc;
        return @intCast(fused_pc);
    }

    pub inline fn trapPhysCostAt(self: *const ColdSideTable, fused_pc: usize, default_cost: u64) u64 {
        if (fused_pc < self.fused_meta.len and self.fused_meta[fused_pc].trap_phys_cost > 0) {
            return self.fused_meta[fused_pc].trap_phys_cost;
        }
        return default_cost;
    }

    pub inline fn spanAtOrig(self: *const ColdSideTable, orig_pc: usize) bc.SourceSpan {
        if (orig_pc < self.spans.len) return self.spans[orig_pc];
        if (self.spans.len > 0) return self.spans[0];
        return .{ .start = 0, .end = 0 };
    }

    pub inline fn spanAtFused(self: *const ColdSideTable, fused_pc: usize, sub_offset: usize) bc.SourceSpan {
        const base = @as(usize, self.origPcAt(fused_pc));
        return self.spanAtOrig(base + sub_offset);
    }
};

/// Per-pattern superinstruction fusion counters for telemetry and regression assertions.
pub const FusionHistogram = struct {
    add_i32_imm: u32 = 0,
    sub_mul_i32_imm: u32 = 0,
    local_arith_mov: u32 = 0,
    br_if_cmp: u32 = 0,
    fuel_br_if_cmp: u32 = 0,
    for_inc_lt_backedge: u32 = 0,
    span_get_const: u32 = 0,
    span_get_add: u32 = 0,
    field_get_ic_arith: u32 = 0,
    field_inc_ic: u32 = 0,
    ecs_col_get_arith: u32 = 0,
    arith2: u32 = 0,

    pub fn addAssign(self: *FusionHistogram, other: FusionHistogram) void {
        self.add_i32_imm += other.add_i32_imm;
        self.sub_mul_i32_imm += other.sub_mul_i32_imm;
        self.local_arith_mov += other.local_arith_mov;
        self.br_if_cmp += other.br_if_cmp;
        self.fuel_br_if_cmp += other.fuel_br_if_cmp;
        self.for_inc_lt_backedge += other.for_inc_lt_backedge;
        self.span_get_const += other.span_get_const;
        self.span_get_add += other.span_get_add;
        self.field_get_ic_arith += other.field_get_ic_arith;
        self.field_inc_ic += other.field_inc_ic;
        self.ecs_col_get_arith += other.ecs_col_get_arith;
        self.arith2 += other.arith2;
    }

    pub fn total(self: FusionHistogram) u32 {
        return self.add_i32_imm +
            self.sub_mul_i32_imm +
            self.local_arith_mov +
            self.br_if_cmp +
            self.fuel_br_if_cmp +
            self.for_inc_lt_backedge +
            self.span_get_const +
            self.span_get_add +
            self.field_get_ic_arith +
            self.field_inc_ic +
            self.ecs_col_get_arith +
            self.arith2;
    }
};

/// Exact load-time predecode memory and fusion accounting.
pub const PredecodeMemoryStats = struct {
    raw_tbc_bytes: usize = 0,
    hot_unfused_bytes: usize = 0,
    hot_fused_bytes: usize = 0,
    cold_side_table_bytes: usize = 0,
    total_predecode_bytes: usize = 0,
    unfused_inst_count: usize = 0,
    fused_inst_count: usize = 0,
    superinstructions_fused: u32 = 0,
    fusion_skipped_by_target: u32 = 0,
    fusion_counts: FusionHistogram = .{},

    pub fn addFunctionStats(self: *PredecodeMemoryStats, fn_stats: PredecodeMemoryStats) void {
        self.hot_unfused_bytes += fn_stats.hot_unfused_bytes;
        self.hot_fused_bytes += fn_stats.hot_fused_bytes;
        self.cold_side_table_bytes += fn_stats.cold_side_table_bytes;
        self.total_predecode_bytes += fn_stats.total_predecode_bytes;
        self.unfused_inst_count += fn_stats.unfused_inst_count;
        self.fused_inst_count += fn_stats.fused_inst_count;
        self.superinstructions_fused += fn_stats.superinstructions_fused;
        self.fusion_skipped_by_target += fn_stats.fusion_skipped_by_target;
        self.fusion_counts.addAssign(fn_stats.fusion_counts);
    }
};

/// Static 512-bit register mask tracking which slots in a frame may ever hold a managed `GcObject*`.
pub const RefBitSet = std.bit_set.Static(bc.MAX_REGS);

/// Compact 4-byte precomputed basic-block metadata indexed by block-leader PC in `fused_stream`.
pub const BlockMeta = extern struct {
    phys_cost: u16 = 1,
    end_pc: u16 = 0,
};

comptime {
    if (@sizeOf(BlockMeta) != 4) @compileError("BlockMeta must be 4 bytes");
}

/// Immutable post-verification predecoded function state owned by `VerifiedFunction`.
pub const PredecodedFunction = struct {
    /// 16-byte aligned unfused instruction stream (1:1 with disk PCs; used under DebugHook & --unfused).
    unfused_stream: []align(16) const PredecodedInst = &.{},
    /// 16-byte aligned compacted superinstruction-fused sidecar stream (`extra` / `u16` operands / cold costs).
    fused_stream: []align(16) const PredecodedInst = &.{},
    /// 16-byte aligned 8-byte fixed-width hot fused `Inst8` stream (`8` insts per 64B cache line, VM-4B).
    inst8_stream: []align(16) const Inst8 = &.{},
    /// Dense per-site monomorphic `PackedArrayKind` (`0..11`, `0xFF` = uncached) inline cache table.
    array_ics: []u8 = &.{},
    /// Basic-block physical budget & end-PC table indexed by fused block leader PC.
    fused_blocks: []const BlockMeta = &.{},
    /// Exception handler table remapped into compacted `fused_stream` PC space.
    fused_handlers: []const bc.ExceptionHandler = &.{},
    /// Cold source-map and fused->original PC diagnostic side table.
    cold: ColdSideTable = .{},
    /// Static bitset of registers that may hold a managed GC reference (computed at predecode time).
    may_hold_ref: RefBitSet = RefBitSet.empty,
    /// Superset of `may_hold_ref` covering non-static-scalar params and call dsts so OOP/ref calls skip `buildCalleeInlineMask` and `promoteSlotToRefInline`.
    call_ready_ref_mask: RefBitSet = RefBitSet.empty,
    /// Highest register index set in `may_hold_ref` (0 when pure scalar).
    max_ref_reg: u16 = 0,
    /// True iff `may_hold_ref.count() == 0` (enables O(1) GC frame skip).
    is_pure_scalar_frame: bool = true,
    /// True iff `is_pure_scalar_frame` AND module-wide fixed point proves no call/host/vtable site
    /// in this function (or its transitive `call_direct`/`call_hot` callees) can return a managed ref,
    /// so `ActiveRegFrame` push may be soundly elided under `code_version_epoch == 1 and total_hot_patches == 0`.
    can_elide_active_frame: bool = false,
    /// Entry-time tag template: static-scalar slots hold their deterministic `ValTag`, dynamic slots hold `.@"undefined"`.
    entry_tags: []const bc.ValTag = &.{},
    /// Packed little-endian `u64` view of `entry_tags` (`ceil(len / 8)` words, zero-padded) for 1-4 store frame init.
    entry_tags_u64: []const u64 = &.{},
    /// Bitset of registers statically proven single-tag scalar and never read before write.
    is_static_scalar: RefBitSet = RefBitSet.empty,
    call_window_overlap_regs: RefBitSet = RefBitSet.empty,
    /// Bitset of registers that may be read before being written along any reachable path from PC 0.
    uninit_scalar_mask: RefBitSet = RefBitSet.empty,
    /// True iff `uninit_scalar_mask` has at least one bit set.
    has_uninit_scalars: bool = false,
    /// True iff `uninit_scalar_mask` has at least one bit set at `r >= param_count`.
    has_uninit_nonparam_scalars: bool = false,
    /// Declared parameter count for O(1) non-param uninit entry check.
    param_count: u16 = 0,
    /// Number of bits set in `is_static_scalar`.
    static_scalar_count: u16 = 0,
    /// Number of `call_vtable` call sites in `fused_stream` (dense per-site IC table length).
    vtable_ic_count: u32 = 0,
    /// Number of monomorphic array/span access sites in `fused_stream`.
    array_ic_count: u32 = 0,
    /// True iff `fused_stream`, `inst8_stream`, and `fused_blocks` carry +1 trailing sentinel element.
    has_sentinel: bool = false,
    /// True iff all registers in this function fit in `0..254` and `inst8_stream` is active.
    has_inst8: bool = false,
    /// Number of 16B `[4]f32` slots needed per frame on the 3rd vector plane (`0` for pure-scalar/Vec2f-only).
    vreg_stride: u16 = 0,
    /// Logical register -> compact `vregs[]` frame slot offset (`0..vreg_stride-1`, or `NO_VREG = 0xFFFF`).
    vreg_map: []const u16 = &.{},
    /// Bitmask of parameters (`0..63`) mapped to `vregs[]` slots (enables O(1) call-side skip).
    vreg_param_mask: u64 = 0,
    /// True iff every mapped slot in `vreg_map` has `v_idx < 255`.
    vreg_all_compact: bool = true,
    /// Optional zero-JIT 64-Row L1d Tile-SIMD program compiled at load time.
    tile_programs: []const tile_simd.TileProgram = &.{},
    /// Fast O(1) flag indicating `tile_programs.len > 0`.
    has_tile_program: bool = false,
    /// Optional out-of-line descriptors for fused 3D `vregs[]` transform chains & `const_f64 -> f32`.
    vec_chain_descs: []const VecChainDesc = &.{},
    /// Number of callee call sites flattened into this function during predecode finalization.
    flattened_call_count: u16 = 0,
    /// Allocator used when constructing this function (reused cleanly during cross-fn flattening).
    alloc: ?std.mem.Allocator = null,
    /// Original bytecode `ref_reg_mask` input preserved for sound flattening rebuilds.
    ref_reg_mask_in: u64 = 0,
    /// Exact memory & fusion counters for this function.
    stats: PredecodeMemoryStats = .{},

    pub inline fn origPcAt(self: *const PredecodedFunction, use_fused: bool, pc: usize, sub_offset: usize) u32 {
        const base: u32 = if (use_fused) self.cold.origPcAt(pc) else @intCast(pc);
        return base + @as(u32, @intCast(sub_offset));
    }

    pub inline fn spanAt(self: *const PredecodedFunction, use_fused: bool, pc: usize, sub_offset: usize) bc.SourceSpan {
        if (use_fused) return self.cold.spanAtFused(pc, sub_offset);
        return self.cold.spanAtOrig(pc + sub_offset);
    }

    pub fn deinit(self: *PredecodedFunction, allocator: std.mem.Allocator) void {
        if (self.unfused_stream.len > 0) allocator.free(self.unfused_stream);
        if (self.fused_stream.len > 0) {
            if (self.has_sentinel) {
                allocator.free(self.fused_stream.ptr[0 .. self.fused_stream.len + 1]);
            } else {
                allocator.free(self.fused_stream);
            }
        }
        if (self.inst8_stream.len > 0) {
            if (self.has_sentinel) {
                allocator.free(self.inst8_stream.ptr[0 .. self.inst8_stream.len + 1]);
            } else {
                allocator.free(self.inst8_stream);
            }
        }
        if (self.array_ics.len > 0) allocator.free(self.array_ics);
        if (self.fused_blocks.len > 0) {
            if (self.has_sentinel) {
                allocator.free(self.fused_blocks.ptr[0 .. self.fused_blocks.len + 1]);
            } else {
                allocator.free(self.fused_blocks);
            }
        }
        if (self.fused_handlers.len > 0) allocator.free(self.fused_handlers);
        if (self.cold.fused_meta.len > 0) allocator.free(self.cold.fused_meta);
        if (self.entry_tags.len > 0) allocator.free(self.entry_tags);
        if (self.entry_tags_u64.len > 0) allocator.free(self.entry_tags_u64);
        if (self.vreg_map.len > 0) allocator.free(self.vreg_map);
        if (self.vec_chain_descs.len > 0) allocator.free(self.vec_chain_descs);
        if (self.tile_programs.len > 0) {
            for (self.tile_programs) |tp| {
                if (tp.ops.len > 0) allocator.free(tp.ops);
            }
            allocator.free(self.tile_programs);
        }
        self.* = .{};
    }
};

/// Compute exact physical instruction count executed within `[blk_start .. cur_pc)` plus `trap_cost`.
/// Called ONLY on cold trap/abort paths so the hot loop performs zero per-op `phys_ops` accounting.
pub fn prefixPhysCost(ops: []const PredecodedInst, blk_start: usize, cur_pc: usize, trap_cost: u64) u64 {
    var total: u64 = 0;
    var k = blk_start;
    while (k < cur_pc) : (k += 1) {
        total += ops[k].phys_cost;
    }
    return total + trap_cost;
}

/// True iff `op_e` can write a managed `GcObject*` into `ins.dst` (excluding `call_direct`/`call_hot`/
/// `call_host`, which stay pure-scalar for scalar callees and dynamically promote if a ref is returned).
pub fn opMayWriteManagedRefStatic(op_e: bc.Op) bool {
    return switch (op_e) {
        .make_closure,
        .global_get,
        .new_obj,
        .new_obj_dyn,
        .clone_obj,
        .field_get,
        .array_new,
        .array_get,
        .array_pop,
        .span_new,
        .span_mut_new,
        .catch_take,
        .const_str,
        .str_concat,
        .str_slice,
        .str_view,
        .str_to_string,
        .str_to_case,
        .typeof_op,
        .add_dyn,
        .env_new,
        .env_get,
        .map_new,
        .map_get,
        .set_new,
        .collection_entries,
        .call_vtable,
        .call_indirect,
        .call_method,
        => true,
        else => false,
    };
}

pub fn markOpManagedRefReads(ins: bc.DecodedOp, mask: *RefBitSet) void {
    const op_e: bc.Op = @enumFromInt(ins.op);
    switch (op_e) {
        .clone_obj,
        .field_get,
        .field_set,
        .call_vtable,
        .call_indirect,
        .array_len,
        .array_get,
        .array_set,
        .array_push,
        .array_pop,
        .array_resize,
        .span_new,
        .span_mut_new,
        .span_set,
        .span_release,
        .get_type_id,
        .mark_uninit,
        .mark_init,
        .check_init,
        .str_len,
        .str_slice,
        .str_char_code_at,
        .str_view,
        .str_view_len,
        .str_view_byte_at,
        .str_to_case,
        .env_get,
        .env_set,
        .map_get,
        .map_set,
        .map_has,
        .map_delete,
        .map_size,
        .set_add,
        .set_has,
        .set_delete,
        .set_size,
        .collection_entries,
        .instanceof_op,
        .guard_shape,
        .macro_field_ic,
        .macro_array_span,
        => if (ins.a < bc.MAX_REGS) mask.set(ins.a),
        .guard_fn_id => {
            if (ins.a < bc.MAX_REGS) {
                if (ins.b == @intFromEnum(bc.GuardFnMode.closure_fn_id) or
                    ins.b == @intFromEnum(bc.GuardFnMode.vtable_type_id))
                {
                    mask.set(ins.a);
                } else if (ins.b == @intFromEnum(bc.GuardFnMode.val_tag) and ins.imm32 >= 0 and ins.imm32 <= 23) {
                    const vt: bc.ValTag = @enumFromInt(@as(u8, @intCast(ins.imm32)));
                    if (vt.isManagedRef()) mask.set(ins.a);
                }
            }
        },
        .str_concat => {
            if (ins.a < bc.MAX_REGS) mask.set(ins.a);
            if (ins.b < bc.MAX_REGS) mask.set(ins.b);
        },
        .make_closure => if (ins.a != 0xFFFF and ins.a < bc.MAX_REGS) mask.set(ins.a),
        .env_new => if (ins.b != 0xFFFF and ins.b < bc.MAX_REGS) mask.set(ins.b),
        else => {},
    }
}

/// Propagate `mask` forward across `.mov` and `.assert_non_null` instructions until fixed point.
pub fn propagateRefClosure(unfused: []const bc.DecodedOp, mask: *RefBitSet) void {
    var changed = true;
    while (changed) {
        changed = false;
        for (unfused) |ins| {
            if (ins.op == @intFromEnum(bc.Op.mov) or ins.op == @intFromEnum(bc.Op.assert_non_null)) {
                if (ins.a < bc.MAX_REGS and ins.dst < bc.MAX_REGS and mask.isSet(ins.a) and !mask.isSet(ins.dst)) {
                    mask.set(ins.dst);
                    changed = true;
                }
            }
        }
    }
}

pub const MayHoldRefAnalysis = struct {
    mask: RefBitSet,
    max_ref_reg: u16,
    is_pure_scalar_frame: bool,
};

/// Compute `may_hold_ref` bitset combining bytecode `ref_reg_mask` metadata and static opcode analysis.
pub fn analyzeMayHoldRef(unfused: []const bc.DecodedOp, ref_reg_mask: u64) MayHoldRefAnalysis {
    var mask = RefBitSet.empty;
    var m = ref_reg_mask;
    while (m != 0) {
        const bit: usize = @ctz(m);
        m &= m - 1;
        if (bit < bc.MAX_REGS) mask.set(bit);
    }
    for (unfused) |ins| {
        const op_e: bc.Op = @enumFromInt(ins.op);
        if (opMayWriteManagedRefStatic(op_e) and ins.dst < bc.MAX_REGS) {
            mask.set(ins.dst);
        }
        markOpManagedRefReads(ins, &mask);
    }
    propagateRefClosure(unfused, &mask);

    var max_r: u16 = 0;
    const count = mask.count();
    if (count > 0) {
        const word_bits: usize = @bitSizeOf(RefBitSet.MaskInt);
        var wi: usize = mask.masks.len;
        while (wi > 0) {
            wi -= 1;
            const w = mask.masks[wi];
            if (w != 0) {
                const top_bit: usize = (word_bits - 1) - @clz(w);
                max_r = @intCast(wi * word_bits + top_bit);
                break;
            }
        }
    }
    return .{
        .mask = mask,
        .max_ref_reg = max_r,
        .is_pure_scalar_frame = (count == 0),
    };
}

inline fn isTraceTerminatorU8(op: u8) bool {
    return switch (op) {
        @intFromEnum(bc.Op.br),
        @intFromEnum(bc.Op.cond_br),
        @intFromEnum(bc.Op.ret),
        @intFromEnum(bc.Op.throw_exc),
        @intFromEnum(bc.Op.unreachable_trap),
        @intFromEnum(bc.Op.call_direct),
        @intFromEnum(bc.Op.call_method),
        @intFromEnum(bc.Op.call_hot),
        @intFromEnum(bc.Op.call_vtable),
        @intFromEnum(bc.Op.call_indirect),
        @intFromEnum(bc.Op.call_host),
        @intFromEnum(bc.Op.host_call),
        @intFromEnum(bc.Op.macro_branch_loop),
        @intFromEnum(bc.Op.super_br_if_eq_imm),
        @intFromEnum(bc.Op.super_br_if_lt_i32),
        @intFromEnum(bc.Op.super_br_if_cmp_i32),
        @intFromEnum(bc.Op.super_fuel_br_if_cmp),
        @intFromEnum(bc.Op.super_for_inc_lt_backedge),
        @intFromEnum(bc.Op.super_for_inc_imm_backedge),
        regtypes.OP_SUPER_FOR_INC1_LT_I32_SS,
        regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS,
        regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS,
        => true,
        else => false,
    };
}

pub fn buildFusedBlocks(
    allocator: std.mem.Allocator,
    fused_stream: []const PredecodedInst,
    fused_handlers: []const bc.ExceptionHandler,
) bc.VerifyError![]const BlockMeta {
    const n = fused_stream.len;
    if (n == 0) return &.{};

    const blocks = allocator.alloc(BlockMeta, n + 1) catch return error.OutOfMemory;
    blocks[n] = .{ .phys_cost = 0, .end_pc = @intCast(n) };

    var cur_cost: u32 = 0;
    var cur_end: u16 = @intCast(n);
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        const ins = fused_stream[i];
        if (isTraceTerminatorU8(ins.op)) {
            cur_cost = ins.phys_cost;
            cur_end = @intCast(i + 1);
        } else {
            cur_cost += ins.phys_cost;
        }
        blocks[i] = .{
            .phys_cost = @intCast(cur_cost),
            .end_pc = cur_end & 0x7FFF,
        };
    }

    // Tag branch targets and handler PCs in bit 15 of `end_pc` for O(1) fallthrough sync.
    blocks[0].end_pc |= 0x8000;
    for (fused_handlers) |h| {
        if (h.handler_pc < n) blocks[h.handler_pc].end_pc |= 0x8000;
    }
    for (fused_stream) |ins| {
        switch (ins.op) {
            @intFromEnum(bc.Op.br),
            @intFromEnum(bc.Op.cond_br),
            @intFromEnum(bc.Op.super_br_if_eq_imm),
            @intFromEnum(bc.Op.super_br_if_lt_i32),
            @intFromEnum(bc.Op.super_br_if_cmp_i32),
            @intFromEnum(bc.Op.super_fuel_br_if_cmp),
            => {
                if (ins.imm32 >= 0 and @as(usize, @intCast(ins.imm32)) < n) blocks[@intCast(ins.imm32)].end_pc |= 0x8000;
            },
            @intFromEnum(bc.Op.super_for_inc_lt_backedge),
            @intFromEnum(bc.Op.super_for_inc_imm_backedge),
            regtypes.OP_SUPER_FOR_INC1_LT_I32_SS,
            regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS,
            regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS,
            => {
                const body_pc: usize = @intCast(@as(u32, @bitCast(ins.imm32)) & 0x3FFF);
                const exit_pc: usize = @intCast((ins.extra >> 16) & 0x3FFF);
                if (body_pc < n) blocks[body_pc].end_pc |= 0x8000;
                if (exit_pc < n) blocks[exit_pc].end_pc |= 0x8000;
            },
            @intFromEnum(bc.Op.guard_fn_id) => {
                if (!isSyntheticGuardFnId(ins.op, ins.b, ins.dst, ins.imm32)) {
                    if (ins.dst < n) blocks[ins.dst].end_pc |= 0x8000;
                }
            },
            @intFromEnum(bc.Op.macro_branch_loop),
            @intFromEnum(bc.Op.guard_shape),
            => {
                if (ins.dst < n) blocks[ins.dst].end_pc |= 0x8000;
            },
            else => {},
        }
    }

    return blocks[0..n];
}

fn canBuildInst8Stream(
    unfused_decoded: []const bc.DecodedOp,
    fused_stream: []const PredecodedInst,
    param_count: u16,
    entry_tags_len: usize,
) bool {
    _ = unfused_decoded;
    // When `entry_tags_len <= 255` (`reg_count <= 255`), every valid register index is in `0..254`
    // (`< NO_REG8 = 0xFF`). Only check non-register `u8` fields read directly from `Inst8` (`ip[0]`)
    // in `execHotLeafArm` (all sidecar/cold ops read full 16-bit `s16` fields).
    if (param_count >= 255 or entry_tags_len > 255) return false;
    for (fused_stream) |ins| {
        switch (ins.op) {
            @intFromEnum(bc.Op.field_get),
            @intFromEnum(bc.Op.field_set),
            @intFromEnum(bc.Op.guard_shape),
            @intFromEnum(bc.Op.guard_fn_id),
            @intFromEnum(bc.Op.call_direct),
            @intFromEnum(bc.Op.call_method),
            @intFromEnum(bc.Op.call_vtable),
            @intFromEnum(bc.Op.call_hot),
            => if (ins.b >= 255) return false,
            else => {},
        }
    }
    return true;
}

pub fn buildPredecodedFunction(
    allocator: std.mem.Allocator,
    unfused_decoded: []const bc.DecodedOp,
    cold_spans: []const bc.SourceSpan,
    handlers: []const bc.ExceptionHandler,
    is_target: []const bool,
) bc.VerifyError!PredecodedFunction {
    return buildPredecodedFunctionWithMask(allocator, unfused_decoded, cold_spans, handlers, is_target, 0);
}

pub fn buildPredecodedFunctionWithMask(
    allocator: std.mem.Allocator,
    unfused_decoded: []const bc.DecodedOp,
    cold_spans: []const bc.SourceSpan,
    handlers: []const bc.ExceptionHandler,
    is_target: []const bool,
    ref_reg_mask: u64,
) bc.VerifyError!PredecodedFunction {
    return buildPredecodedFunctionFull(allocator, unfused_decoded, cold_spans, handlers, is_target, ref_reg_mask, 0, &.{});
}

pub fn buildPredecodedFunctionFull(
    allocator: std.mem.Allocator,
    unfused_decoded: []const bc.DecodedOp,
    cold_spans: []const bc.SourceSpan,
    handlers: []const bc.ExceptionHandler,
    is_target: []const bool,
    ref_reg_mask: u64,
    param_count: u16,
    type_table: []const bc.TypeEntry,
) bc.VerifyError!PredecodedFunction {
    return buildPredecodedFunctionWithCompact(allocator, unfused_decoded, cold_spans, handlers, is_target, ref_reg_mask, param_count, type_table, &.{}, &.{}, &.{}, &.{});
}

fn inferLocalArrayKinds(unfused: []const bc.DecodedOp, param_count: u16) [bc.MAX_REGS]u8 {
    // 0xFF = unknown/conflict; otherwise packed array kind (3=bool, 6=i32, 11=f64, 12=packed_ref)
    var kind: [bc.MAX_REGS]u8 = @splat(0);
    const p_lim = @min(@as(usize, param_count), bc.MAX_REGS);
    for (0..p_lim) |p| kind[p] = 0xFF;

    for (unfused) |ins| {
        const op_e: bc.Op = @enumFromInt(ins.op);
        switch (op_e) {
            .array_new => {
                if (ins.dst >= bc.MAX_REGS) continue;
                const k: u8 = if (ins.imm32 == 3 or ins.imm32 == 6 or ins.imm32 == 11 or ins.imm32 == 12) @intCast(ins.imm32) else 0xFF;
                if (kind[ins.dst] == 0) kind[ins.dst] = k else if (kind[ins.dst] != k) kind[ins.dst] = 0xFF;
            },
            .mov, .assert_non_null => {},
            .nop, .fuel, .br, .cond_br, .ret, .global_set, .field_set, .array_set, .span_release, .throw_exc, .gc_safepoint, .array_resize, .mark_uninit, .mark_init, .check_init, .unreachable_trap, .env_set, .map_set, .set_add, .span_set, .ecs_col_set, .console_log, .scratch_rewind, .scratch_span_set, .byte_view_release, .guard_fn_id, .guard_shape => {},
            else => if (ins.dst < bc.MAX_REGS) {
                kind[ins.dst] = 0xFF;
            },
        }
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (unfused) |ins| {
            const op_e: bc.Op = @enumFromInt(ins.op);
            if (op_e == .mov or op_e == .assert_non_null) {
                if (ins.dst >= bc.MAX_REGS or ins.a >= bc.MAX_REGS) continue;
                const src = kind[ins.a];
                if (src == 0) continue;
                if (kind[ins.dst] == 0) {
                    kind[ins.dst] = src;
                    changed = true;
                } else if (kind[ins.dst] != src and kind[ins.dst] != 0xFF) {
                    kind[ins.dst] = 0xFF;
                    changed = true;
                }
            }
        }
    }
    return kind;
}

pub fn buildPredecodedFunctionWithCompact(
    allocator: std.mem.Allocator,
    unfused_decoded: []const bc.DecodedOp,
    cold_spans: []const bc.SourceSpan,
    handlers: []const bc.ExceptionHandler,
    is_target: []const bool,
    ref_reg_mask: u64,
    param_count: u16,
    type_table: []const bc.TypeEntry,
    compact_descs: []const VmCompactClassDesc,
    compact_idx_by_tid: []const u32,
    fn_site_tids: []const u16,
    const_pool_str: []const []const u16,
) bc.VerifyError!PredecodedFunction {
    const n = unfused_decoded.len;
    const unfused_buf = allocator.alignedAlloc(PredecodedInst, .@"16", n) catch return error.OutOfMemory;
    errdefer allocator.free(unfused_buf);

    for (unfused_decoded, 0..) |d, i| {
        unfused_buf[i] = .{
            .op = d.op,
            .phys_cost = 1,
            .dst = d.dst,
            .a = d.a,
            .b = d.b,
            .imm32 = d.imm32,
            .extra = 0,
        };
    }

    const fused_res = try super_mod.fuseFunctionStream(
        allocator,
        unfused_decoded,
        handlers,
        is_target,
    );
    var cur_fused_stream = fused_res.fused_stream;
    var cur_fused_handlers = fused_res.fused_handlers;
    var cur_fused_meta = fused_res.fused_meta;
    var cur_has_sentinel = fused_res.has_sentinel;
    errdefer {
        if (cur_fused_stream.len > 0) {
            if (cur_has_sentinel) {
                allocator.free(cur_fused_stream.ptr[0 .. cur_fused_stream.len + 1]);
            } else {
                allocator.free(cur_fused_stream);
            }
        }
        if (cur_fused_handlers.len > 0) allocator.free(cur_fused_handlers);
        if (cur_fused_meta.len > 0) allocator.free(cur_fused_meta);
    }

    var fused_blocks = try buildFusedBlocks(allocator, cur_fused_stream, cur_fused_handlers);
    errdefer if (fused_blocks.len > 0) {
        if (cur_has_sentinel) {
            allocator.free(fused_blocks.ptr[0 .. fused_blocks.len + 1]);
        } else {
            allocator.free(fused_blocks);
        }
    };

    const ref_info = analyzeMayHoldRef(unfused_decoded, ref_reg_mask);
    var reg_types = try regtypes.analyzeStaticRegTypesWithParams(allocator, unfused_decoded, handlers, &ref_info.mask, param_count);
    errdefer if (reg_types.entry_tags.len > 0) allocator.free(reg_types.entry_tags);

    const vreg_info = try analyzeVregSlots(allocator, unfused_decoded, param_count, reg_types.entry_tags.len, const_pool_str);
    errdefer if (vreg_info.vreg_map.len > 0) allocator.free(vreg_info.vreg_map);

    try regtypes.specializeFusedStream(
        allocator,
        cur_fused_stream,
        cur_fused_meta,
        unfused_decoded,
        handlers,
        &ref_info.mask,
        type_table,
        &reg_types,
    );

    var call_ready_ref_mask = ref_info.mask;
    const p_lim_cr = @min(@as(usize, param_count), reg_types.entry_tags.len);
    for (0..p_lim_cr) |pr| {
        if (pr < bc.MAX_REGS and !reg_types.is_static_scalar.isSet(pr)) {
            call_ready_ref_mask.set(pr);
        }
    }
    for (unfused_decoded) |u_ins| {
        const u_op: bc.Op = @enumFromInt(u_ins.op);
        if (u_op == .call_direct or u_op == .call_hot or u_op == .call_host or u_op == .host_call) {
            if (u_ins.dst < bc.MAX_REGS and !reg_types.is_static_scalar.isSet(u_ins.dst)) {
                call_ready_ref_mask.set(u_ins.dst);
            }
        }
    }
    propagateRefClosure(unfused_decoded, &call_ready_ref_mask);

    const et_u64_words = (reg_types.entry_tags.len + 7) / 8;
    const entry_tags_u64: []u64 = if (et_u64_words > 0)
        (allocator.alloc(u64, et_u64_words) catch return error.OutOfMemory)
    else
        &.{};
    errdefer if (entry_tags_u64.len > 0) allocator.free(entry_tags_u64);
    if (et_u64_words > 0) {
        @memset(entry_tags_u64, 0);
        const dst_b = std.mem.sliceAsBytes(entry_tags_u64);
        const src_b = std.mem.sliceAsBytes(reg_types.entry_tags);
        @memcpy(dst_b[0..src_b.len], src_b);
    }

    const array_ics: []u8 = if (reg_types.array_ic_count > 0)
        (allocator.alloc(u8, reg_types.array_ic_count) catch return error.OutOfMemory)
    else
        &.{};
    errdefer if (array_ics.len > 0) allocator.free(array_ics);
    if (array_ics.len > 0) @memset(array_ics, 0xFF);

    var f_len = cur_fused_stream.len;
    const use_inst8 = f_len > 0 and canBuildInst8Stream(unfused_decoded, cur_fused_stream, param_count, reg_types.entry_tags.len);
    const local_arr_kinds: [bc.MAX_REGS]u8 = if (use_inst8) inferLocalArrayKinds(unfused_decoded, param_count) else @splat(0);
    var inst8_slice: []align(16) const Inst8 = &.{};
    var vec_chain_descs: []const VecChainDesc = &.{};
    errdefer if (vec_chain_descs.len > 0) allocator.free(vec_chain_descs);
    if (use_inst8) {
        const alloc_len = if (cur_has_sentinel) f_len + 1 else f_len;
        const inst8_buf = allocator.alignedAlloc(Inst8, .@"16", alloc_len) catch return error.OutOfMemory;
        for (cur_fused_stream, 0..) |ins, i| {
            const orig_pc: usize = if (i < cur_fused_meta.len) cur_fused_meta[i].orig_pc else i;
            const dst8: u8 = if (ins.dst == 0xFFFF) NO_REG8 else @truncate(ins.dst);
            const a8: u8 = if (ins.a == 0xFFFF) NO_REG8 else @truncate(ins.a);
            const b8: u8 = if (ins.b == 0xFFFF) NO_REG8 else @truncate(ins.b);
            var out_op: u8 = if (regtypes.isWarmPureSidecarOp(ins.op))
                regtypes.OP_WARM_PURE_SIDECAR
            else if (regtypes.isInternalInst8Alias(ins.op))
                regtypes.OP_COLD_SIDECAR
            else if (regtypes.isHotInst8OpcodeRuntime(ins.op))
                ins.op
            else
                regtypes.OP_COLD_SIDECAR;
            var out_a: u8 = a8;
            var out_b: u8 = b8;
            var out_imm32: i32 = ins.imm32;

            switch (ins.op) {
                regtypes.OP_SUPER_ADD_I32_IMM_SS => {
                    if ((ins.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) == 0) {
                        out_op = regtypes.OP_ADD_I32_IMM_SS;
                    }
                },
                regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS => {
                    if ((ins.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) == 0) {
                        const mode = ins.extra & 3;
                        if (mode == 0) {
                            out_op = regtypes.OP_SUB_I32_IMM_SS;
                            out_b = 0;
                        } else if (mode == 1) {
                            out_op = regtypes.OP_SUB_I32_IMM_SS;
                            out_b = 1;
                        } else {
                            out_op = regtypes.OP_MUL_I32_IMM_SS;
                        }
                    }
                },
                regtypes.OP_SUPER_ARITH2_SS => {
                    const ak0: super_mod.ArithKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xF)));
                    const ak1: super_mod.ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 4) & 0xF)));
                    const lhs_is_t0 = ((ins.extra >> 8) & 1) != 0;
                    const both_t0 = ((ins.extra >> 9) & 1) != 0;
                    const z_reg: u32 = @intCast(ins.imm32);
                    if (z_reg < 256) {
                        const packed_z: i32 = @bitCast(z_reg | (if (lhs_is_t0) @as(u32, 0x100) else 0) | (if (both_t0) @as(u32, 0x200) else 0));
                        if (ak0 == .mul_f64 and ak1 == .add_f64) {
                            out_op = regtypes.OP_FMUL_FADD_F64_SS;
                            out_imm32 = packed_z;
                        } else if (ak0 == .mul_f64 and ak1 == .sub_f64) {
                            out_op = regtypes.OP_FMUL_FSUB_F64_SS;
                            out_imm32 = packed_z;
                        } else if (ak0 == .mul_f32 and (ak1 == .add_f32 or ak1 == .sub_f32)) {
                            const f32_all = ins.a < reg_types.entry_tags.len and ins.b < reg_types.entry_tags.len and
                                reg_types.is_static_scalar.isSet(ins.a) and reg_types.entry_tags[ins.a] == .f32 and
                                reg_types.is_static_scalar.isSet(ins.b) and reg_types.entry_tags[ins.b] == .f32 and
                                (both_t0 or (z_reg < reg_types.entry_tags.len and reg_types.is_static_scalar.isSet(z_reg) and reg_types.entry_tags[z_reg] == .f32));
                            if (f32_all) {
                                out_op = if (ak1 == .add_f32) regtypes.OP_FMUL_FADD_F32_SS else regtypes.OP_FMUL_FSUB_F32_SS;
                                out_imm32 = packed_z;
                            }
                        }
                    }
                },
                @intFromEnum(bc.Op.super_for_inc_lt_backedge) => {
                    if ((@as(u32, @bitCast(ins.imm32)) & super_mod.STRIDE_REG_BIT) != 0) {
                        const is_ss = ins.dst < reg_types.entry_tags.len and reg_types.is_static_scalar.isSet(ins.dst) and reg_types.entry_tags[ins.dst] == .i32 and
                            ins.b < reg_types.entry_tags.len and reg_types.is_static_scalar.isSet(ins.b) and reg_types.entry_tags[ins.b] == .i32 and
                            ins.a < reg_types.entry_tags.len and reg_types.is_static_scalar.isSet(ins.a) and reg_types.entry_tags[ins.a] == .i32;
                        if (is_ss) {
                            const has_fuel = ((ins.extra >> 15) & 1) != 0;
                            out_op = if (has_fuel) regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS else regtypes.OP_FOR_INC_STRIDE_LT_I32_SS;
                            out_imm32 = @intCast(@as(u32, @bitCast(ins.imm32)) & 0x3FFF);
                        }
                    }
                },
                @intFromEnum(bc.Op.super_br_if_lt_i32) => {
                    if (ins.dst == 0xFFFF) {
                        out_op = regtypes.OP_BR_IF_LT_I32_FAST;
                    }
                },
                @intFromEnum(bc.Op.super_br_if_cmp_i32), @intFromEnum(bc.Op.super_fuel_br_if_cmp) => {
                    if (ins.dst == 0xFFFF) {
                        const with_fuel = (ins.op == @intFromEnum(bc.Op.super_fuel_br_if_cmp));
                        const ck: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xFF)));
                        const inv = ((ins.extra >> 8) & 1) != 0;
                        switch (ck) {
                            .lt_i32 => {
                                if (!inv) {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LT_I32_FAST else regtypes.OP_BR_IF_LT_I32_FAST;
                                } else {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LE_I32_FAST else regtypes.OP_BR_IF_LE_I32_FAST;
                                    out_a = b8;
                                    out_b = a8;
                                }
                            },
                            .le_i32 => {
                                if (!inv) {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LE_I32_FAST else regtypes.OP_BR_IF_LE_I32_FAST;
                                } else {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LT_I32_FAST else regtypes.OP_BR_IF_LT_I32_FAST;
                                    out_a = b8;
                                    out_b = a8;
                                }
                            },
                            .gt_i32 => {
                                if (!inv) {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LT_I32_FAST else regtypes.OP_BR_IF_LT_I32_FAST;
                                    out_a = b8;
                                    out_b = a8;
                                } else {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LE_I32_FAST else regtypes.OP_BR_IF_LE_I32_FAST;
                                }
                            },
                            .ge_i32 => {
                                if (!inv) {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LE_I32_FAST else regtypes.OP_BR_IF_LE_I32_FAST;
                                    out_a = b8;
                                    out_b = a8;
                                } else {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LT_I32_FAST else regtypes.OP_BR_IF_LT_I32_FAST;
                                }
                            },
                            .eq_strict, .ne_strict => {
                                const same_int_tag = ins.a < reg_types.entry_tags.len and ins.b < reg_types.entry_tags.len and
                                    reg_types.is_static_scalar.isSet(ins.a) and reg_types.is_static_scalar.isSet(ins.b) and
                                    reg_types.entry_tags[ins.a] == reg_types.entry_tags[ins.b] and
                                    (reg_types.entry_tags[ins.a] == .i32 or reg_types.entry_tags[ins.a] == .u32 or reg_types.entry_tags[ins.a] == .bool);
                                if (same_int_tag) {
                                    const want_ne = (ck == .ne_strict) != inv;
                                    out_op = if (with_fuel)
                                        (if (want_ne) regtypes.OP_FUEL_BR_IF_NE_I32_FAST else regtypes.OP_FUEL_BR_IF_EQ_I32_FAST)
                                    else
                                        (if (want_ne) regtypes.OP_BR_IF_NE_I32_FAST else regtypes.OP_BR_IF_EQ_I32_FAST);
                                }
                            },
                            .lt_u32 => {
                                if (!inv) {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LT_U32_FAST else regtypes.OP_BR_IF_LT_U32_FAST;
                                } else {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LE_U32_FAST else regtypes.OP_BR_IF_LE_U32_FAST;
                                    out_a = b8;
                                    out_b = a8;
                                }
                            },
                            .le_u32 => {
                                if (!inv) {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LE_U32_FAST else regtypes.OP_BR_IF_LE_U32_FAST;
                                } else {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LT_U32_FAST else regtypes.OP_BR_IF_LT_U32_FAST;
                                    out_a = b8;
                                    out_b = a8;
                                }
                            },
                            .gt_u32 => {
                                if (!inv) {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LT_U32_FAST else regtypes.OP_BR_IF_LT_U32_FAST;
                                    out_a = b8;
                                    out_b = a8;
                                } else {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LE_U32_FAST else regtypes.OP_BR_IF_LE_U32_FAST;
                                }
                            },
                            .ge_u32 => {
                                if (!inv) {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LE_U32_FAST else regtypes.OP_BR_IF_LE_U32_FAST;
                                    out_a = b8;
                                    out_b = a8;
                                } else {
                                    out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LT_U32_FAST else regtypes.OP_BR_IF_LT_U32_FAST;
                                }
                            },
                            .lt_f64, .gt_f64 => {
                                if ((ins.extra & regtypes.CMP_EXTRA_STATIC_F64) != 0) {
                                    if (ck == .gt_f64) {
                                        out_a = b8;
                                        out_b = a8;
                                    }
                                    out_op = if (with_fuel)
                                        (if (inv) regtypes.OP_FUEL_BR_IF_NLT_F64_SS else regtypes.OP_FUEL_BR_IF_LT_F64_SS)
                                    else
                                        (if (inv) regtypes.OP_BR_IF_NLT_F64_SS else regtypes.OP_BR_IF_LT_F64_SS);
                                }
                            },
                            .le_f64, .ge_f64 => {
                                if ((ins.extra & regtypes.CMP_EXTRA_STATIC_F64) != 0) {
                                    if (ck == .ge_f64) {
                                        out_a = b8;
                                        out_b = a8;
                                    }
                                    out_op = if (with_fuel)
                                        (if (inv) regtypes.OP_FUEL_BR_IF_NLE_F64_SS else regtypes.OP_FUEL_BR_IF_LE_F64_SS)
                                    else
                                        (if (inv) regtypes.OP_BR_IF_NLE_F64_SS else regtypes.OP_BR_IF_LE_F64_SS);
                                }
                            },
                            .lt_f32, .gt_f32 => {
                                const both_f32 = ins.a < reg_types.entry_tags.len and ins.b < reg_types.entry_tags.len and
                                    reg_types.is_static_scalar.isSet(ins.a) and reg_types.entry_tags[ins.a] == .f32 and
                                    reg_types.is_static_scalar.isSet(ins.b) and reg_types.entry_tags[ins.b] == .f32;
                                if (both_f32) {
                                    if (ck == .gt_f32) {
                                        out_a = b8;
                                        out_b = a8;
                                    }
                                    out_op = if (with_fuel)
                                        (if (inv) regtypes.OP_FUEL_BR_IF_NLT_F32_SS else regtypes.OP_FUEL_BR_IF_LT_F32_SS)
                                    else
                                        (if (inv) regtypes.OP_BR_IF_NLT_F32_SS else regtypes.OP_BR_IF_LT_F32_SS);
                                }
                            },
                            .le_f32, .ge_f32 => {
                                const both_f32 = ins.a < reg_types.entry_tags.len and ins.b < reg_types.entry_tags.len and
                                    reg_types.is_static_scalar.isSet(ins.a) and reg_types.entry_tags[ins.a] == .f32 and
                                    reg_types.is_static_scalar.isSet(ins.b) and reg_types.entry_tags[ins.b] == .f32;
                                if (both_f32) {
                                    if (ck == .ge_f32) {
                                        out_a = b8;
                                        out_b = a8;
                                    }
                                    out_op = if (with_fuel)
                                        (if (inv) regtypes.OP_FUEL_BR_IF_NLE_F32_SS else regtypes.OP_FUEL_BR_IF_LE_F32_SS)
                                    else
                                        (if (inv) regtypes.OP_BR_IF_NLE_F32_SS else regtypes.OP_BR_IF_LE_F32_SS);
                                }
                            },
                        }
                    }
                },
                @intFromEnum(bc.Op.call_direct),
                @intFromEnum(bc.Op.call_method),
                @intFromEnum(bc.Op.call_hot),
                => {
                    if (ins.imm32 >= 0 and @as(u32, @intCast(ins.imm32)) <= regtypes.CALL_IMM_TARGET_MASK) {
                        const imm_u: u32 = @as(u32, @intCast(ins.imm32)) |
                            (if ((ins.extra & regtypes.CALL_FLAG_OVERLAP_OK) != 0) regtypes.CALL_IMM_OVERLAP_BIT else 0);
                        out_imm32 = @bitCast(imm_u);
                    }
                },
                @intFromEnum(bc.Op.array_set) => {
                    if ((ins.extra & super_mod.ARRAY_SET_EXTRA_SWAP) != 0) {
                        if ((ins.extra & super_mod.ARRAY_SET_EXTRA_SWAP_SCRATCH) != 0) {
                            out_op = regtypes.OP_ARRAY_SWAP_I32_IC;
                            out_imm32 = 1;
                        } else if (ins.a < bc.MAX_REGS and local_arr_kinds[ins.a] == 6) {
                            out_op = regtypes.OP_ARRAY_SWAP_I32_IC;
                            out_imm32 = 0;
                        } else if (ins.a < bc.MAX_REGS and local_arr_kinds[ins.a] == 11) {
                            out_op = regtypes.OP_ARRAY_SWAP_I32_IC;
                            out_imm32 = 2;
                        } else {
                            out_op = regtypes.OP_ARRAY_SWAP_I32_IC;
                            out_imm32 = 3;
                        }
                    }
                },
                @intFromEnum(bc.Op.super_br_if_eq_imm) => {
                    if ((ins.extra & 1) != 0) {
                        out_op = if ((ins.extra & 2) != 0) regtypes.OP_BR_IF_NOT_NULL_FAST else regtypes.OP_BR_IF_NULL_FAST;
                        out_a = a8;
                        out_imm32 = ins.imm32;
                    }
                },
                regtypes.OP_ARRAY_GET_IC => {
                    if (ins.b < reg_types.entry_tags.len and reg_types.is_static_scalar.isSet(ins.b) and
                        (reg_types.entry_tags[ins.b] == .i32 or reg_types.entry_tags[ins.b] == .u32) and
                        ins.a < bc.MAX_REGS)
                    {
                        const ak = local_arr_kinds[ins.a];
                        const dst_ss = ins.dst < reg_types.entry_tags.len and reg_types.is_static_scalar.isSet(ins.dst);
                        if (ak == 6) {
                            out_op = regtypes.OP_ARRAY_GET_I32_IC_SS;
                            out_imm32 = if (dst_ss and reg_types.entry_tags[ins.dst] == .i32) 1 else 0;
                        } else if (ak == 11) {
                            out_op = regtypes.OP_ARRAY_GET_F64_IC_SS;
                            out_imm32 = if (dst_ss and reg_types.entry_tags[ins.dst] == .f64) 1 else 0;
                        } else if (ak == 3) {
                            out_op = regtypes.OP_ARRAY_GET_BOOL_IC_SS;
                            out_imm32 = if (dst_ss and reg_types.entry_tags[ins.dst] == .bool) 1 else 0;
                        } else if (ak == 12 and ins.dst < bc.MAX_REGS and ref_info.mask.isSet(ins.dst)) {
                            out_op = regtypes.OP_ARRAY_GET_PACKED_REF_IC;
                        }
                    }
                },
                regtypes.OP_ARRAY_SET_IC => {
                    if (ins.b < reg_types.entry_tags.len and reg_types.is_static_scalar.isSet(ins.b) and
                        (reg_types.entry_tags[ins.b] == .i32 or reg_types.entry_tags[ins.b] == .u32) and
                        ins.a < bc.MAX_REGS and
                        ins.dst < reg_types.entry_tags.len and reg_types.is_static_scalar.isSet(ins.dst))
                    {
                        const ak = local_arr_kinds[ins.a];
                        const vt = reg_types.entry_tags[ins.dst];
                        if (ak == 6 and vt == .i32) {
                            out_op = regtypes.OP_ARRAY_SET_I32_IC_SS;
                        } else if (ak == 11 and vt == .f64) {
                            out_op = regtypes.OP_ARRAY_SET_F64_IC_SS;
                        } else if (ak == 3 and vt == .bool) {
                            out_op = regtypes.OP_ARRAY_SET_BOOL_IC_SS;
                        }
                    }
                },
                @intFromEnum(bc.Op.scratch_span_get) => {
                    if ((ins.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) == 0 and
                        (ins.extra & regtypes.SCRATCH_GET_EXTRA_STATIC_DST) != 0 and
                        ins.b < reg_types.entry_tags.len)
                    {
                        out_op = regtypes.OP_SCRATCH_GET_SS;
                        out_imm32 = if (reg_types.is_static_scalar.isSet(ins.b) and reg_types.entry_tags[ins.b] == .u32)
                            regtypes.SCRATCH_GET_SS_STATIC_U32_IDX
                        else if (reg_types.is_static_scalar.isSet(ins.b) and reg_types.entry_tags[ins.b] == .i32)
                            regtypes.SCRATCH_GET_SS_STATIC_I32_IDX
                        else
                            0;
                    }
                },
                @intFromEnum(bc.Op.scratch_span_set) => {
                    if (ins.extra == 0 and
                        ins.b < reg_types.entry_tags.len and reg_types.is_static_scalar.isSet(ins.b) and
                        (reg_types.entry_tags[ins.b] == .i32 or reg_types.entry_tags[ins.b] == .u32) and
                        ins.dst < reg_types.entry_tags.len and reg_types.is_static_scalar.isSet(ins.dst))
                    {
                        const vt = reg_types.entry_tags[ins.dst];
                        if (vt == .i32 or vt == .u32 or vt == .f32 or vt == .f64 or vt == .bool) {
                            out_op = regtypes.OP_SCRATCH_SET_SS;
                            out_imm32 = @intFromEnum(vt);
                        }
                    }
                },
                @intFromEnum(bc.Op.conv_scalar) => {
                    if (ins.extra == regtypes.CONV_EXTRA_STATIC_I32_TO_U32) {
                        out_op = regtypes.OP_CONV_I32_TO_U32_SS;
                    }
                },
                @intFromEnum(bc.Op.new_obj) => {
                    if (ins.imm32 > 0) {
                        const tid_u: u32 = @intCast(ins.imm32);
                        if (tid_u < compact_idx_by_tid.len) {
                            const didx = compact_idx_by_tid[tid_u];
                            if (didx != NO_COMPACT_DESC and didx < compact_descs.len and compact_descs[didx].eligible) {
                                out_op = regtypes.OP_NEW_COMPACT8_FAST;
                                out_imm32 = @intCast(didx);
                            }
                        }
                    }
                },
                @intFromEnum(bc.Op.clone_obj) => {
                    if (orig_pc < fn_site_tids.len) {
                        const tid16 = fn_site_tids[orig_pc];
                        if (tid16 != 0 and tid16 < compact_idx_by_tid.len) {
                            const didx = compact_idx_by_tid[tid16];
                            if (didx != NO_COMPACT_DESC and didx < compact_descs.len and compact_descs[didx].eligible) {
                                out_op = regtypes.OP_CLONE_COMPACT8_FAST;
                                out_imm32 = @intCast(didx);
                            }
                        }
                    }
                },
                @intFromEnum(bc.Op.mov) => {
                    if (vreg_info.vreg_stride > 0 and ins.dst < vreg_info.vreg_map.len and ins.a < vreg_info.vreg_map.len) {
                        const dv = vreg_info.vreg_map[ins.dst];
                        const av = vreg_info.vreg_map[ins.a];
                        if (dv != NO_VREG or av != NO_VREG) {
                            out_op = regtypes.OP_VEC_MOV;
                            out_imm32 = @bitCast(@as(u32, dv) | (@as(u32, av) << 16));
                        }
                    }
                },
                @intFromEnum(bc.Op.vec_op) => {
                    const op_code: u32 = @bitCast(ins.imm32);
                    const base_op: u8 = @truncate(op_code & 0xFF);
                    const kind: u8 = @truncate((op_code >> 8) & 0xFF);
                    if (vec_math.isWideVecOp(base_op, kind) and vreg_info.vreg_stride > 0) {
                        const dv8: u8 = if (ins.dst < vreg_info.vreg_map.len and vreg_info.vreg_map[ins.dst] < 255)
                            @truncate(vreg_info.vreg_map[ins.dst])
                        else
                            NO_REG8;
                        const a0v8: u8 = if (ins.b >= 1 and ins.a < vreg_info.vreg_map.len and vreg_info.vreg_map[ins.a] < 255)
                            @truncate(vreg_info.vreg_map[ins.a])
                        else
                            NO_REG8;
                        const a1v8: u8 = if (ins.b >= 2 and ins.a + 1 < vreg_info.vreg_map.len and vreg_info.vreg_map[ins.a + 1] < 255)
                            @truncate(vreg_info.vreg_map[ins.a + 1])
                        else
                            NO_REG8;
                        const a2v8: u8 = if (ins.b >= 3 and ins.a + 2 < vreg_info.vreg_map.len and vreg_info.vreg_map[ins.a + 2] < 255)
                            @truncate(vreg_info.vreg_map[ins.a + 2])
                        else
                            NO_REG8;
                        const is_static_dst = (ins.extra == regtypes.MACRO_EXTRA_STATIC_DST);
                        const packed_extra: u32 = @as(u32, dv8) |
                            (@as(u32, a0v8) << 8) |
                            (@as(u32, a1v8) << 16) |
                            (@as(u32, a2v8) << 24);
                        @constCast(cur_fused_stream)[i].extra = packed_extra;
                        out_imm32 = @bitCast((op_code & 0xFFFF) | regtypes.VEC_IMM_VREG_PACKED | (if (is_static_dst) regtypes.VEC_IMM_STATIC_DST else 0));
                    }
                },
                @intFromEnum(bc.Op.vec_field_get) => {
                    const kind_u: u32 = @bitCast(ins.imm32);
                    const max_lane: u16 = if (kind_u == vec_math.VEC_KIND_VEC3F) 2 else 3;
                    if (kind_u >= vec_math.VEC_KIND_VEC3F and kind_u <= vec_math.VEC_KIND_QUATF and ins.b <= max_lane and
                        ins.a < vreg_info.vreg_map.len and vreg_info.vreg_map[ins.a] < 255)
                    {
                        const av8: u32 = vreg_info.vreg_map[ins.a];
                        const is_static_dst: u32 = if (ins.extra == regtypes.MACRO_EXTRA_STATIC_DST) regtypes.VEC_FIELD_IMM_STATIC_DST else 0;
                        out_imm32 = @bitCast((kind_u & 0xFF) | (av8 << 8) | is_static_dst | regtypes.VEC_FIELD_IMM_VREG_BIT);
                    }
                },
                @intFromEnum(bc.Op.field_get) => {
                    if (orig_pc < fn_site_tids.len) {
                        const tid16 = fn_site_tids[orig_pc];
                        if (tid16 != 0 and tid16 < compact_idx_by_tid.len) {
                            const didx = compact_idx_by_tid[tid16];
                            if (didx != NO_COMPACT_DESC and didx < compact_descs.len) {
                                const desc = &compact_descs[didx];
                                if (desc.eligible and ins.b < desc.fields.len) {
                                    const fm = desc.fields[ins.b];
                                    const is_wide_vec = fm.static_tag == .vec3f or fm.static_tag == .vec4f or fm.static_tag == .quatf or fm.static_tag == .mat4f;
                                    if (!is_wide_vec) {
                                        const dst_is_ss: u32 = if (fm.is_edge == 0 and ins.dst < reg_types.entry_tags.len and reg_types.is_static_scalar.isSet(ins.dst) and reg_types.entry_tags[ins.dst] == fm.static_tag) (1 << 23) else 0;
                                        out_op = if (fm.is_edge == 0) regtypes.OP_FIELD_GET_COMPACT_SCALAR else regtypes.OP_FIELD_GET_COMPACT_REF;
                                        out_b = fm.word_offset;
                                        const packed_u: u32 = @as(u32, desc.type_id16) | (@as(u32, @intFromEnum(fm.static_tag) & 0x7F) << 16) | dst_is_ss | (@as(u32, desc.shape) << 24);
                                        out_imm32 = @bitCast(packed_u);
                                    }
                                }
                            }
                        }
                    }
                },
                @intFromEnum(bc.Op.field_set) => {
                    if (orig_pc < fn_site_tids.len) {
                        const tid16 = fn_site_tids[orig_pc];
                        if (tid16 != 0 and tid16 < compact_idx_by_tid.len) {
                            const didx = compact_idx_by_tid[tid16];
                            if (didx != NO_COMPACT_DESC and didx < compact_descs.len) {
                                const desc = &compact_descs[didx];
                                if (desc.eligible and ins.b < desc.fields.len) {
                                    const fm = desc.fields[ins.b];
                                    const is_wide_vec = fm.static_tag == .vec3f or fm.static_tag == .vec4f or fm.static_tag == .quatf or fm.static_tag == .mat4f;
                                    if (!is_wide_vec) {
                                        out_op = if (fm.is_edge == 0) regtypes.OP_FIELD_SET_COMPACT_SCALAR else regtypes.OP_FIELD_SET_COMPACT_REF;
                                        out_b = fm.word_offset;
                                        const packed_u: u32 = @as(u32, desc.type_id16) | (@as(u32, @intFromEnum(fm.static_tag) & 0x7F) << 16) | (@as(u32, desc.shape) << 24);
                                        out_imm32 = @bitCast(packed_u);
                                    }
                                }
                            }
                        }
                    }
                },
                else => {},
            }

            inst8_buf[i] = .{
                .op = out_op,
                .dst = dst8,
                .a = out_a,
                .b = out_b,
                .imm32 = out_imm32,
            };
        }
        if (cur_has_sentinel) {
            inst8_buf[f_len] = .{
                .op = @intFromEnum(bc.Op.ret),
                .dst = 0,
                .a = NO_REG8,
                .b = 0,
                .imm32 = 0,
            };
        }
        inst8_slice = inst8_buf[0..f_len];
        if (try applyVecChainFusion(
            allocator,
            unfused_decoded,
            handlers,
            vreg_info.vreg_stride,
            vreg_info.vreg_map,
            &cur_fused_stream,
            &inst8_slice,
            &fused_blocks,
            &cur_fused_handlers,
            &cur_fused_meta,
            &cur_has_sentinel,
            &vec_chain_descs,
        )) {
            f_len = cur_fused_stream.len;
        }
    }

    const hot_unfused_bytes = unfused_buf.len * @sizeOf(PredecodedInst);
    const hot_fused_bytes = if (use_inst8) f_len * @sizeOf(Inst8) else f_len * @sizeOf(PredecodedInst);
    const sidecar_bytes = (if (use_inst8) f_len * @sizeOf(PredecodedInst) else 0) + array_ics.len;
    const cold_side_table_bytes =
        sidecar_bytes +
        cold_spans.len * @sizeOf(bc.SourceSpan) +
        cur_fused_meta.len * @sizeOf(ColdInstMeta) +
        cur_fused_handlers.len * @sizeOf(bc.ExceptionHandler) +
        fused_blocks.len * @sizeOf(BlockMeta) +
        vec_chain_descs.len * @sizeOf(VecChainDesc);

    const stats = PredecodeMemoryStats{
        .hot_unfused_bytes = hot_unfused_bytes,
        .hot_fused_bytes = hot_fused_bytes,
        .cold_side_table_bytes = cold_side_table_bytes,
        .total_predecode_bytes = hot_unfused_bytes + hot_fused_bytes + cold_side_table_bytes,
        .unfused_inst_count = unfused_buf.len,
        .fused_inst_count = f_len,
        .superinstructions_fused = fused_res.histogram.total(),
        .fusion_skipped_by_target = fused_res.skipped_by_target,
        .fusion_counts = fused_res.histogram,
    };

    return .{
        .unfused_stream = unfused_buf,
        .fused_stream = cur_fused_stream,
        .inst8_stream = inst8_slice,
        .array_ics = array_ics,
        .fused_blocks = fused_blocks,
        .fused_handlers = cur_fused_handlers,
        .cold = .{
            .spans = cold_spans,
            .fused_meta = cur_fused_meta,
        },
        .may_hold_ref = ref_info.mask,
        .call_ready_ref_mask = call_ready_ref_mask,
        .max_ref_reg = ref_info.max_ref_reg,
        .is_pure_scalar_frame = ref_info.is_pure_scalar_frame,
        .entry_tags = reg_types.entry_tags,
        .entry_tags_u64 = entry_tags_u64,
        .is_static_scalar = reg_types.is_static_scalar,
        .call_window_overlap_regs = reg_types.call_window_overlap_regs,
        .uninit_scalar_mask = reg_types.uninit_scalar_mask,
        .has_uninit_scalars = reg_types.has_uninit_scalars,
        .has_uninit_nonparam_scalars = reg_types.has_uninit_nonparam_scalars,
        .param_count = param_count,
        .static_scalar_count = reg_types.static_scalar_count,
        .vtable_ic_count = reg_types.vtable_ic_count,
        .array_ic_count = reg_types.array_ic_count,
        .has_sentinel = cur_has_sentinel,
        .has_inst8 = use_inst8,
        .vreg_stride = vreg_info.vreg_stride,
        .vreg_map = vreg_info.vreg_map,
        .vreg_param_mask = vreg_info.vreg_param_mask,
        .vreg_all_compact = vreg_info.vreg_all_compact,
        .vec_chain_descs = vec_chain_descs,
        .alloc = allocator,
        .ref_reg_mask_in = ref_reg_mask,
        .stats = stats,
    };
}

/// Find the innermost exception handler covering `pc`, if any.
pub fn findHandlerForPc(handlers: []const bc.ExceptionHandler, pc: usize) ?usize {
    const pc32: u32 = @intCast(pc);
    for (handlers) |h| {
        if (pc32 >= h.try_start and pc32 < h.try_end) return @intCast(h.handler_pc);
    }
    return null;
}

/// True iff executing `op_e` may transfer control to a managed exception handler.
pub fn opCanThrow(op_e: bc.Op) bool {
    return switch (op_e) {
        .throw_exc, .call_direct, .call_indirect, .call_method, .call_hot, .call_vtable, .call_host => true,
        else => false,
    };
}

/// Exact exhaustive register-read predicate over every `Op` for sound CFG liveness analysis.
pub fn opReadsReg(ins: bc.DecodedOp, reg: u16) bool {
    const op_e: bc.Op = @enumFromInt(ins.op);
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
        .scratch_mark,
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
        .scratch_rewind,
        .scratch_alloc_span,
        .scratch_alloc_read_span,
        .scratch_span_len,
        .vec_field_get,
        .byte_view_new,
        .byte_view_release,
        => ins.a == reg,

        .byte_op => ins.a == reg or (ins.b != 0xFFFF and ins.b == reg),

        .field_set, .env_set => ins.a == reg or ins.dst == reg,

        .array_set,
        .span_set,
        .map_set,
        .ecs_col_set,
        .scratch_span_set,
        => ins.a == reg or ins.b == reg or ins.dst == reg,

        .array_resize => ins.a == reg or ins.b == reg or (ins.dst != 0xFFFF and ins.dst == reg),

        .span_new, .span_mut_new, .str_slice => ins.a == reg or ins.b == reg or (ins.imm32 >= 0 and @as(u32, @intCast(ins.imm32)) == reg),

        .array_new, .call_direct, .call_method, .call_hot, .call_vtable, .call_host, .vec_op, .scratch_write => reg >= ins.a and @as(u32, reg) < @as(u32, ins.a) + @as(u32, ins.b),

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
        .scratch_span_get,
        => ins.a == reg or ins.b == reg,

        .guard_fn_id, .guard_shape => ins.a == reg,
        .macro_arith_i32 => blk: {
            if (ins.a == reg or ins.b == reg) break :blk true;
            const sub: bc.MacroArithI32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            break :blk switch (sub) {
                .madd_i32, .msub_i32, .shl_add_i32, .clamp_i32 => bc.unpackMacroRegC(ins.imm32) == reg,
                else => false,
            };
        },
        .macro_arith_f32 => blk: {
            if (ins.a == reg or ins.b == reg) break :blk true;
            const sub: bc.MacroArithF32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            break :blk switch (sub) {
                .madd_f32, .msub_f32, .nmadd_f32, .lerp_f32, .clamp_f32, .clamp_lerp_f32 => bc.unpackMacroRegC(ins.imm32) == reg,
                .step_damp_f32 => bc.unpackMacroRegC(ins.imm32) == reg or bc.unpackMacroRegD(ins.imm32) == reg,
                .square_add_f32 => false,
            };
        },
        .macro_arith_f64 => blk: {
            const sub: bc.MacroArithF64 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            if (sub == .add_imm_i64) break :blk ins.a == reg;
            if (ins.a == reg or ins.b == reg) break :blk true;
            break :blk switch (sub) {
                .madd_f64, .msub_f64, .nmadd_f64, .lerp_f64, .clamp_f64, .madd_i64 => bc.unpackMacroRegC(ins.imm32) == reg,
                else => false,
            };
        },
        .macro_vec_math => blk: {
            const sub: bc.MacroVecMath = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            break :blk switch (sub) {
                .vec2_dot_regs, .vec2_dist_sq_regs => (reg >= ins.a and reg < ins.a + 2) or (reg >= ins.b and reg < ins.b + 2),
                .vec3_dot_regs, .vec3_dist_sq_regs => (reg >= ins.a and reg < ins.a + 3) or (reg >= ins.b and reg < ins.b + 3),
                .vec2_madd_regs => (reg >= ins.a and reg < ins.a + 2) or (reg >= ins.b and reg < ins.b + 2) or bc.unpackMacroRegC(ins.imm32) == reg,
                .vec3_madd_regs => (reg >= ins.a and reg < ins.a + 3) or (reg >= ins.b and reg < ins.b + 3) or bc.unpackMacroRegC(ins.imm32) == reg,
                .vec2_val_dot => ins.a == reg or ins.b == reg,
                .vec2_val_madd => ins.a == reg or ins.b == reg or bc.unpackMacroRegC(ins.imm32) == reg,
            };
        },
        .macro_branch_loop => blk: {
            const sub: bc.MacroBranchLoop = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            break :blk if (sub == .br_if_lt_imm_i32) ins.a == reg else (ins.a == reg or ins.b == reg);
        },
        .macro_field_ic => blk: {
            if (ins.a == reg) break :blk true;
            const sub: bc.MacroFieldIc = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            break :blk switch (sub) {
                .field_get_i32_add, .field_get_f32_add, .field_get_f64_add, .field_add_i32_store, .field_add_f32_store, .field_get_mul_add_i32 => ins.b == reg,
                .field_get2_add_i32 => false,
                .field_get2_madd_f32 => bc.unpackMacroRegD(ins.imm32) == reg,
            };
        },
        .macro_array_span => blk: {
            if (ins.a == reg or ins.b == reg) break :blk true;
            const sub: bc.MacroArraySpan = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            break :blk switch (sub) {
                .arr_get_add_i32, .arr_get_add_f32, .arr_get_add_f64, .arr_add_store_i32 => bc.unpackMacroRegC(ins.imm32) == reg,
                .arr_get_madd_f32, .arr_get_madd_i32 => bc.unpackMacroRegC(ins.imm32) == reg or bc.unpackMacroRegD(ins.imm32) == reg,
                .arr_get_const_add_i32, .arr_get_const_add_f32 => false,
            };
        },
        .macro_soa_ecs => blk: {
            if (ins.a == reg or ins.b == reg) break :blk true;
            const sub: bc.MacroSoaEcs = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            break :blk switch (sub) {
                .soa_load_add_store_f32, .soa_load2_madd_store_f32, .soa_load_mul_store_f32, .soa_load_add_store_i32, .soa_load2_madd_f32 => ins.dst == reg,
                else => false,
            };
        },
        .ecs_chunk_len => ins.a == reg,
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
        => ins.a == reg or (ins.b != 0xFFFF and ins.b == reg),

        else => true,
    };
}

/// True iff `ins` unconditionally overwrites `reg` on normal flow without branching/failing before write.
pub fn opKillsRegOnNormalFlow(ins: bc.DecodedOp, reg: u16) bool {
    const op_e: bc.Op = @enumFromInt(ins.op);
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
        .scratch_rewind,
        .scratch_span_set,
        .byte_view_release,
        .guard_fn_id,
        .guard_shape,
        .macro_branch_loop,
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
        => false,
        .byte_op => ins.dst != 0xFFFF and ins.dst == reg,
        .macro_vec_math => blk: {
            const sub: bc.MacroVecMath = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            break :blk switch (sub) {
                .vec2_madd_regs => reg >= ins.dst and reg < ins.dst + 2,
                .vec3_madd_regs => reg >= ins.dst and reg < ins.dst + 3,
                else => ins.dst == reg,
            };
        },
        .macro_field_ic => blk: {
            const sub: bc.MacroFieldIc = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            break :blk switch (sub) {
                .field_add_i32_store, .field_add_f32_store => ins.dst != 0xFFFF and ins.dst == reg,
                else => ins.dst == reg,
            };
        },
        .macro_array_span => blk: {
            const sub: bc.MacroArraySpan = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            break :blk if (sub == .arr_add_store_i32) (ins.dst != 0xFFFF and ins.dst == reg) else (ins.dst == reg);
        },
        .macro_soa_ecs => blk: {
            const sub: bc.MacroSoaEcs = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            break :blk sub == .soa_load2_add_i32 and ins.dst == reg;
        },
        else => ins.dst == reg,
    };
}

/// Sound CFG forward-reachability proof that `reg` is NEVER read along ANY reachable path
/// (including exception handler edges) starting at `start_pc` before being redefined.
pub fn isRegDeadAfter(
    allocator: std.mem.Allocator,
    ops: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    start_pc: usize,
    reg: u16,
) bc.VerifyError!bool {
    if (start_pc >= ops.len) return true;
    const visited = allocator.alloc(bool, ops.len) catch return error.OutOfMemory;
    defer allocator.free(visited);
    @memset(visited, false);

    var work: std.ArrayList(usize) = .empty;
    defer work.deinit(allocator);
    visited[start_pc] = true;
    work.append(allocator, start_pc) catch return error.OutOfMemory;

    while (work.pop()) |u| {
        const ins = ops[u];
        const op_e: bc.Op = @enumFromInt(ins.op);
        if (opReadsReg(ins, reg)) return false;

        if (opCanThrow(op_e)) {
            if (findHandlerForPc(handlers, u)) |hpc| {
                if (!visited[hpc]) {
                    visited[hpc] = true;
                    work.append(allocator, hpc) catch return error.OutOfMemory;
                }
            }
        }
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
            .guard_fn_id, .guard_shape, .macro_branch_loop => {
                if (!isSyntheticGuardFnId(ins.op, ins.b, ins.dst, ins.imm32)) {
                    const tgt: usize = ins.dst;
                    if (tgt < ops.len and !visited[tgt]) {
                        visited[tgt] = true;
                        work.append(allocator, tgt) catch return error.OutOfMemory;
                    }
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

/// Classify whether a predecoded fused opcode has a genuine unboxed fast path without dropping
/// unconditionally to `execSlowStepCold` or untyped `*_dyn` slow-path tags.
fn classifyVmOptGoalOpcode(op_byte: u8) enum { fast_inline, untyped_dyn, cold_fallback } {
    const Op = bc.Op;
    const regtypes_mod = @import("predecode-regtypes.zig");
    return switch (op_byte) {
        regtypes_mod.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS,
        regtypes_mod.OP_SUPER_ARITH2_SS,
        regtypes_mod.OP_SUPER_FOR_INC1_LT_I32_SS,
        regtypes_mod.OP_CONST_I32_SS,
        regtypes_mod.OP_CONST_U32_SS,
        regtypes_mod.OP_CONST_BOOL_SS,
        regtypes_mod.OP_CONST_F32_SS,
        regtypes_mod.OP_CONST_F64_SS,
        regtypes_mod.OP_MOV_SS,
        regtypes_mod.OP_ADD_I32_SS,
        regtypes_mod.OP_SUB_I32_SS,
        regtypes_mod.OP_MUL_I32_SS,
        regtypes_mod.OP_NEG_I32_SS,
        regtypes_mod.OP_LT_I32_SS,
        regtypes_mod.OP_LE_I32_SS,
        regtypes_mod.OP_GT_I32_SS,
        regtypes_mod.OP_GE_I32_SS,
        regtypes_mod.OP_ADD_F32_SS,
        regtypes_mod.OP_SUB_F32_SS,
        regtypes_mod.OP_MUL_F32_SS,
        regtypes_mod.OP_DIV_F32_SS,
        regtypes_mod.OP_ADD_F64_SS,
        regtypes_mod.OP_SUB_F64_SS,
        regtypes_mod.OP_MUL_F64_SS,
        regtypes_mod.OP_DIV_F64_SS,
        regtypes_mod.OP_NEG_F64_SS,
        regtypes_mod.OP_LT_F64_SS,
        regtypes_mod.OP_LE_F64_SS,
        regtypes_mod.OP_GT_F64_SS,
        regtypes_mod.OP_GE_F64_SS,
        regtypes_mod.OP_BOOL_NOT_SS,
        regtypes_mod.OP_BIT_AND_I32_SS,
        regtypes_mod.OP_BIT_OR_I32_SS,
        regtypes_mod.OP_BIT_XOR_I32_SS,
        regtypes_mod.OP_SHL_I32_SS,
        regtypes_mod.OP_SHR_I32_SS,
        regtypes_mod.OP_USHR_I32_SS,
        regtypes_mod.OP_SUPER_ADD_I32_IMM_SS,
        regtypes_mod.OP_SUPER_SUB_MUL_I32_IMM_SS,
        regtypes_mod.OP_SUPER_LOCAL_ARITH_MOV_SS,
        regtypes_mod.OP_SUPER_FOR_INC_LT_BACKEDGE_SS,
        regtypes_mod.OP_MACRO_ARITH_I32_SS,
        regtypes_mod.OP_ARRAY_GET_IC,
        regtypes_mod.OP_ARRAY_SET_IC,
        regtypes_mod.OP_SUPER_SPAN_GET_CONST_IC,
        regtypes_mod.OP_SUPER_SPAN_GET_ADD_IC,
        => .fast_inline,
        @intFromEnum(Op.add_dyn),
        @intFromEnum(Op.sub_dyn),
        @intFromEnum(Op.mul_dyn),
        @intFromEnum(Op.div_dyn),
        @intFromEnum(Op.rem_dyn),
        @intFromEnum(Op.lt_dyn),
        @intFromEnum(Op.le_dyn),
        @intFromEnum(Op.gt_dyn),
        @intFromEnum(Op.ge_dyn),
        => .untyped_dyn,
        @intFromEnum(Op.nop),
        @intFromEnum(Op.fuel),
        @intFromEnum(Op.const_i32),
        @intFromEnum(Op.const_u32),
        @intFromEnum(Op.const_bool),
        @intFromEnum(Op.const_undef),
        @intFromEnum(Op.const_null),
        @intFromEnum(Op.const_f32),
        @intFromEnum(Op.const_f64),
        @intFromEnum(Op.mov),
        @intFromEnum(Op.assert_non_null),
        @intFromEnum(Op.add_i32),
        @intFromEnum(Op.sub_i32),
        @intFromEnum(Op.mul_i32),
        @intFromEnum(Op.div_i32),
        @intFromEnum(Op.rem_i32),
        @intFromEnum(Op.div_u32),
        @intFromEnum(Op.rem_u32),
        @intFromEnum(Op.neg_i32),
        @intFromEnum(Op.lt_i32),
        @intFromEnum(Op.le_i32),
        @intFromEnum(Op.gt_i32),
        @intFromEnum(Op.ge_i32),
        @intFromEnum(Op.lt_u32),
        @intFromEnum(Op.le_u32),
        @intFromEnum(Op.gt_u32),
        @intFromEnum(Op.ge_u32),
        @intFromEnum(Op.bit_and),
        @intFromEnum(Op.bit_or),
        @intFromEnum(Op.bit_xor),
        @intFromEnum(Op.bit_not),
        @intFromEnum(Op.shl_i32),
        @intFromEnum(Op.shr_i32),
        @intFromEnum(Op.ushr_i32),
        @intFromEnum(Op.int_wrap),
        @intFromEnum(Op.conv_scalar),
        @intFromEnum(Op.f32_round),
        @intFromEnum(Op.math_binary),
        @intFromEnum(Op.math_unary),
        @intFromEnum(Op.neg_f32),
        @intFromEnum(Op.add_f32),
        @intFromEnum(Op.sub_f32),
        @intFromEnum(Op.mul_f32),
        @intFromEnum(Op.div_f32),
        @intFromEnum(Op.lt_f32),
        @intFromEnum(Op.le_f32),
        @intFromEnum(Op.gt_f32),
        @intFromEnum(Op.ge_f32),
        @intFromEnum(Op.add_f64),
        @intFromEnum(Op.sub_f64),
        @intFromEnum(Op.mul_f64),
        @intFromEnum(Op.div_f64),
        @intFromEnum(Op.neg_f64),
        @intFromEnum(Op.lt_f64),
        @intFromEnum(Op.le_f64),
        @intFromEnum(Op.gt_f64),
        @intFromEnum(Op.ge_f64),
        @intFromEnum(Op.bool_not),
        @intFromEnum(Op.strict_eq),
        @intFromEnum(Op.br),
        @intFromEnum(Op.cond_br),
        @intFromEnum(Op.ret),
        @intFromEnum(Op.field_get),
        @intFromEnum(Op.field_set),
        @intFromEnum(Op.new_obj),
        @intFromEnum(Op.array_new),
        @intFromEnum(Op.mark_uninit),
        @intFromEnum(Op.mark_init),
        @intFromEnum(Op.check_init),
        @intFromEnum(Op.get_type_id),
        @intFromEnum(Op.instanceof_op),
        @intFromEnum(Op.array_len),
        @intFromEnum(Op.array_get),
        @intFromEnum(Op.array_set),
        @intFromEnum(Op.array_push),
        @intFromEnum(Op.array_pop),
        @intFromEnum(Op.span_set),
        @intFromEnum(Op.scratch_mark),
        @intFromEnum(Op.scratch_rewind),
        @intFromEnum(Op.scratch_alloc_span),
        @intFromEnum(Op.scratch_span_len),
        @intFromEnum(Op.scratch_span_get),
        @intFromEnum(Op.scratch_span_set),
        @intFromEnum(Op.vec_op),
        @intFromEnum(Op.vec_field_get),
        @intFromEnum(Op.byte_op),
        @intFromEnum(Op.str_len),
        @intFromEnum(Op.str_concat),
        @intFromEnum(Op.str_slice),
        @intFromEnum(Op.str_char_code_at),
        @intFromEnum(Op.str_view),
        @intFromEnum(Op.str_view_len),
        @intFromEnum(Op.str_view_byte_at),
        @intFromEnum(Op.env_new),
        @intFromEnum(Op.env_get),
        @intFromEnum(Op.env_set),
        @intFromEnum(Op.const_str),
        @intFromEnum(Op.clone_obj),
        @intFromEnum(Op.ecs_col_get),
        @intFromEnum(Op.map_new),
        @intFromEnum(Op.map_get),
        @intFromEnum(Op.map_set),
        @intFromEnum(Op.map_has),
        @intFromEnum(Op.map_size),
        @intFromEnum(Op.set_new),
        @intFromEnum(Op.set_add),
        @intFromEnum(Op.set_has),
        @intFromEnum(Op.set_size),
        @intFromEnum(Op.collection_entries),
        @intFromEnum(Op.span_new),
        @intFromEnum(Op.span_mut_new),
        @intFromEnum(Op.span_release),
        @intFromEnum(Op.byte_view_new),
        @intFromEnum(Op.byte_view_release),
        @intFromEnum(Op.super_span_get_const),
        @intFromEnum(Op.super_span_get_add),
        @intFromEnum(Op.super_field_get_ic_arith),
        @intFromEnum(Op.super_field_inc_ic),
        @intFromEnum(Op.super_ecs_col_get_arith),
        @intFromEnum(Op.global_get),
        @intFromEnum(Op.global_set),
        @intFromEnum(Op.call_direct),
        @intFromEnum(Op.call_method),
        @intFromEnum(Op.call_hot),
        @intFromEnum(Op.call_vtable),
        @intFromEnum(Op.call_indirect),
        @intFromEnum(Op.call_host),
        @intFromEnum(Op.throw_exc),
        @intFromEnum(Op.catch_take),
        @intFromEnum(Op.super_add_i32_imm),
        @intFromEnum(Op.super_inc_local_i32),
        @intFromEnum(Op.super_sub_mul_i32_imm),
        @intFromEnum(Op.super_local_arith_mov),
        @intFromEnum(Op.super_arith2),
        @intFromEnum(Op.super_br_if_lt_i32),
        @intFromEnum(Op.super_br_if_eq_imm),
        @intFromEnum(Op.super_br_if_cmp_i32),
        @intFromEnum(Op.super_fuel_br_if_cmp),
        @intFromEnum(Op.super_for_inc_imm_backedge),
        @intFromEnum(Op.super_for_inc_lt_backedge),
        @intFromEnum(Op.guard_fn_id),
        @intFromEnum(Op.guard_shape),
        @intFromEnum(Op.macro_arith_i32),
        @intFromEnum(Op.macro_arith_f32),
        @intFromEnum(Op.macro_arith_f64),
        @intFromEnum(Op.macro_vec_math),
        @intFromEnum(Op.macro_field_ic),
        @intFromEnum(Op.macro_array_span),
        @intFromEnum(Op.macro_branch_loop),
        @intFromEnum(Op.unreachable_trap),
        @intFromEnum(Op.ecs_chunk_len),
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
        @intFromEnum(Op.ecs_col_set),
        => .fast_inline,
        else => .cold_fallback,
    };
}

fn appendOptGoalJsonEscaped(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => try out.append(allocator, ch),
        }
    }
    try out.append(allocator, '"');
}

/// Emit `tsfg.opt-goals.v1` structured JSON optimization-obligation diagnostics for a predecoded VM module.
pub fn emitVmOptGoalsJsonAlloc(allocator: std.mem.Allocator, mod: *const bc.VerifiedModule) ![]u8 {
    const Op = bc.Op;
    var total_cold_fallback: usize = 0;
    var total_poly_regs: usize = 0;
    var total_dyn_array: usize = 0;

    var fn_entries: std.ArrayList(u8) = .empty;
    defer fn_entries.deinit(allocator);
    var emitted_fns: usize = 0;

    for (mod.functions, 0..) |*f, f_idx| {
        var cold_cnt: usize = 0;
        var dyn_op_cnt: usize = 0;
        var arr_op_cnt: usize = 0;
        var first_cold_name: []const u8 = "";

        for (f.predecoded.fused_stream, 0..) |ins, pc| {
            switch (classifyVmOptGoalOpcode(ins.op)) {
                .fast_inline => {},
                .untyped_dyn => {
                    cold_cnt += 1;
                    dyn_op_cnt += 1;
                    if (first_cold_name.len == 0) {
                        first_cold_name = @tagName(@as(Op, @enumFromInt(ins.op)));
                    }
                },
                .cold_fallback => {
                    cold_cnt += 1;
                    if (first_cold_name.len == 0) {
                        first_cold_name = std.enums.tagName(Op, @as(Op, @enumFromInt(ins.op))) orelse "unknown_op";
                    }
                },
            }
            if (ins.op == @intFromEnum(Op.array_get) or ins.op == @intFromEnum(Op.array_set) or
                ins.op == @intFromEnum(Op.super_span_get_const) or ins.op == @intFromEnum(Op.super_span_get_add))
            {
                const is_fused_swap_fast = (ins.op == @intFromEnum(Op.array_set) and
                    f.predecoded.has_inst8 and
                    pc < f.predecoded.inst8_stream.len and
                    f.predecoded.inst8_stream[pc].op == regtypes.OP_ARRAY_SWAP_I32_IC and
                    (ins.extra & super_mod.ARRAY_SET_EXTRA_SWAP) != 0);
                if (!is_fused_swap_fast) arr_op_cnt += 1;
            }
        }

        var poly_cnt: usize = 0;
        const reg_lim: usize = f.reg_count;
        const param_lim: usize = f.param_count;
        var reg_written_scalar: [bc.MAX_REGS]bool = @splat(false);
        for (f.unfused_ops) |uins| {
            const u_op: Op = @enumFromInt(uins.op);
            switch (u_op) {
                .const_i32, .const_u32, .const_bool, .const_f32, .const_f64, .const_i64, .const_u64,
                .add_i32, .sub_i32, .mul_i32, .div_i32, .rem_i32, .neg_i32,
                .add_f32, .sub_f32, .mul_f32, .div_f32, .neg_f32,
                .add_f64, .sub_f64, .mul_f64, .div_f64, .neg_f64,
                .lt_i32, .le_i32, .gt_i32, .ge_i32, .lt_f64, .le_f64, .gt_f64, .ge_f64,
                .add_dyn, .sub_dyn, .mul_dyn, .div_dyn,
                => {
                    if (uins.dst < bc.MAX_REGS) reg_written_scalar[uins.dst] = true;
                },
                else => {},
            }
        }
        for (param_lim..@min(reg_lim, bc.MAX_REGS)) |r_usize| {
            const r: u16 = @intCast(r_usize);
            if (!reg_written_scalar[r_usize]) continue;
            if (!f.predecoded.is_static_scalar.isSet(r) and !f.predecoded.call_window_overlap_regs.isSet(r)) {
                poly_cnt += 1;
            }
        }

        if (cold_cnt == 0 and poly_cnt == 0 and arr_op_cnt == 0) continue;
        total_cold_fallback += cold_cnt;
        total_poly_regs += poly_cnt;
        total_dyn_array += arr_op_cnt;

        if (emitted_fns > 0) try fn_entries.append(allocator, ',');
        emitted_fns += 1;

        var name_buf: [64]u8 = undefined;
        const fn_name = if (f.name.len > 0) f.name else try std.fmt.bufPrint(&name_buf, "fn#{d}", .{f_idx});
        try fn_entries.print(allocator, "{{\"fnIdx\":{d},\"name\":", .{f_idx});
        try appendOptGoalJsonEscaped(&fn_entries, allocator, fn_name);
        try fn_entries.appendSlice(allocator, ",\"tier\":\"vm\",\"obligations\":[");
        var ob_emitted: usize = 0;
        if (cold_cnt > 0) {
            if (ob_emitted > 0) try fn_entries.append(allocator, ',');
            ob_emitted += 1;
            try fn_entries.print(
                allocator,
                "{{\"kind\":\"VM_COLD_DISPATCH_FALLBACK\",\"count\":{d},\"detail\":\"{d} slow/dyn ops (first: {s}, untypedDyn={d})\"}}",
                .{ cold_cnt, cold_cnt, first_cold_name, dyn_op_cnt },
            );
        }
        if (poly_cnt > 0) {
            if (ob_emitted > 0) try fn_entries.append(allocator, ',');
            ob_emitted += 1;
            try fn_entries.print(
                allocator,
                "{{\"kind\":\"VM_POLYMORPHIC_REG_WEB\",\"count\":{d},\"detail\":\"{d} non-param scalar-written registers remained dynamic/uninit\"}}",
                .{ poly_cnt, poly_cnt },
            );
        }
        if (arr_op_cnt > 0) {
            if (ob_emitted > 0) try fn_entries.append(allocator, ',');
            ob_emitted += 1;
            try fn_entries.print(
                allocator,
                "{{\"kind\":\"DYNAMIC_ARRAY_KIND_SWITCH\",\"count\":{d},\"detail\":\"{d} runtime GcArray element dispatch ops in fused stream\"}}",
                .{ arr_op_cnt, arr_op_cnt },
            );
        }
        try fn_entries.appendSlice(allocator, "]}");
    }

    const total_unmet = total_cold_fallback + total_poly_regs + total_dyn_array;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\"schemaVersion\":\"tsfg.opt-goals.v1\",\"tier\":\"vm\",\"summary\":{{\"totalUnmetObligations\":{d},\"byKind\":{{\"VM_COLD_DISPATCH_FALLBACK\":{d},\"VM_POLYMORPHIC_REG_WEB\":{d},\"NESTED_SHADOW_FRAME\":0,\"UNCOALESCED_LOOP_FUEL\":0,\"DYNAMIC_ARRAY_KIND_SWITCH\":{d},\"BOXED_CALL_FALLBACK\":0,\"STRICT_NAN_SANITIZE_IN_LOOP\":0}}}},\"functions\":[",
        .{ total_unmet, total_cold_fallback, total_poly_regs, total_dyn_array },
    );
    try out.appendSlice(allocator, fn_entries.items);
    try out.appendSlice(allocator, "]}\n");
    return out.toOwnedSlice(allocator);
}

/// Sound module-wide fixed-point class-field layout & `ValTag` inference pass for `CompactObj8`
/// (Pitfall D). Infers per-type field tags, tracks `TidSet` (64-type exact bitmask or single-tid),
/// container element tags (`array_new`/`array_set`/`array_push`/`map_new`/`map_set`), globals,
/// inter-procedural calls/returns (`r0 = this` for ctors & vtable methods), escape-gated wildcard
/// writes, and must-init proof so scalar fields can never be read as `.undefined` before init.
pub fn inferAndBuildCompactClasses(
    allocator: std.mem.Allocator,
    type_table: []const bc.TypeEntry,
    global_count: u16,
    functions: []const bc.VerifiedFunction,
) bc.VerifyError!CompactClassTable {
    const num_types = type_table.len;
    if (num_types == 0 or functions.len == 0) return .{};

    var max_tid: u32 = 0;
    for (type_table) |te| {
        if (te.numeric_type_id <= 0xFFFF and te.numeric_type_id > max_tid) {
            max_tid = te.numeric_type_id;
        }
    }
    if (max_tid == 0) return .{};

    const MAX_TRACKED_TYPES_MASK: usize = 64;
    const use_mask = num_types <= MAX_TRACKED_TYPES_MASK;

    const TidSet = struct {
        kind: u8 = 0, // 0 = empty, 1 = set (mask or one), 2 = many
        one: u16 = 0,
        mask: u64 = 0,

        fn eql(self: @This(), other: @This()) bool {
            return self.kind == other.kind and self.one == other.one and self.mask == other.mask;
        }
        fn join(self: @This(), other: @This(), mask_mode: bool) @This() {
            if (other.kind == 0) return self;
            if (self.kind == 0) return other;
            if (self.kind == 2 or other.kind == 2) return .{ .kind = 2 };
            if (mask_mode) {
                return .{ .kind = 1, .mask = self.mask | other.mask };
            }
            if (self.one == other.one) return self;
            return .{ .kind = 2 };
        }
        fn single(ti: usize, mask_mode: bool) @This() {
            return if (mask_mode)
                .{ .kind = 1, .mask = (@as(u64, 1) << @intCast(ti)) }
            else
                .{ .kind = 1, .one = @intCast(ti) };
        }
        fn exactOne(self: @This(), mask_mode: bool) ?usize {
            if (self.kind != 1) return null;
            if (mask_mode) {
                if (@popCount(self.mask) != 1) return null;
                return @ctz(self.mask);
            }
            return self.one;
        }
    };

    const AbsTag = enum(u8) {
        bottom = 0,
        bool = 1,
        i32 = 2,
        u32 = 3,
        i64 = 4,
        u64 = 5,
        f32 = 6,
        f64 = 7,
        vec2f = 8,
        ref = 9,
        closure = 10,
        array = 11,
        span = 12,
        string = 13,
        map = 14,
        set = 15,
        conflict = 16,

        fn isScalar(self: @This()) bool {
            return switch (self) {
                .bool, .i32, .u32, .i64, .u64, .f32, .f64, .vec2f => true,
                else => false,
            };
        }
        fn isManagedRef(self: @This()) bool {
            return switch (self) {
                .ref, .closure, .array, .span, .string, .map, .set => true,
                else => false,
            };
        }
        fn toValTag(self: @This()) bc.ValTag {
            return switch (self) {
                .bool => .bool,
                .i32 => .i32,
                .u32 => .u32,
                .i64 => .i64,
                .u64 => .u64,
                .f32 => .f32,
                .f64 => .f64,
                .vec2f => .vec2f,
                .ref => .ref,
                .closure => .closure,
                .array => .array,
                .span => .span,
                .string => .string,
                .map => .map,
                .set => .set,
                else => .@"undefined",
            };
        }
    };

    const NO_SITE: u16 = 0xFFFF;
    const MANY_SITE: u16 = 0xFFFE;
    const MAX_SITES: usize = 512;

    const AbsVal = struct {
        tag: AbsTag = .bottom,
        has_null: bool = false,
        has_undef: bool = false,
        site: u16 = NO_SITE,
        tid: TidSet = .{},

        fn eql(self: @This(), other: @This()) bool {
            return self.tag == other.tag and self.has_null == other.has_null and
                self.has_undef == other.has_undef and self.site == other.site and
                self.tid.eql(other.tid);
        }
        fn joinSite(a: u16, b: u16) u16 {
            if (a == NO_SITE) return b;
            if (b == NO_SITE) return a;
            if (a == b) return a;
            return MANY_SITE;
        }
        fn join(self: @This(), other: @This(), mask_mode: bool) @This() {
            const next_tag: AbsTag = if (self.tag == .bottom)
                other.tag
            else if (other.tag == .bottom)
                self.tag
            else if (self.tag == other.tag)
                self.tag
            else
                .conflict;
            return .{
                .tag = next_tag,
                .has_null = self.has_null or other.has_null,
                .has_undef = self.has_undef or other.has_undef,
                .site = joinSite(self.site, other.site),
                .tid = self.tid.join(other.tid, mask_mode),
            };
        }
        fn unknownAll() @This() {
            return .{ .tag = .conflict, .has_null = true, .has_undef = true, .site = MANY_SITE, .tid = .{ .kind = 2 } };
        }
    };

    const packedKindToAbs = struct {
        fn f(k: i32) AbsTag {
            return switch (k) {
                1, 5, 7 => .u32,
                2, 4, 6 => .i32,
                3 => .bool,
                8 => .f32,
                9 => .i64,
                10 => .u64,
                11 => .f64,
                else => .bottom,
            };
        }
    }.f;

    const tid_to_tidx = allocator.alloc(u32, max_tid + 1) catch return error.OutOfMemory;
    defer allocator.free(tid_to_tidx);
    @memset(tid_to_tidx, NO_COMPACT_DESC);

    const disqualified = allocator.alloc(bool, num_types) catch return error.OutOfMemory;
    defer allocator.free(disqualified);
    const escaped_to_many = allocator.alloc(bool, num_types) catch return error.OutOfMemory;
    defer allocator.free(escaped_to_many);
    const field_offsets = allocator.alloc(usize, num_types + 1) catch return error.OutOfMemory;
    defer allocator.free(field_offsets);

    var total_field_slots: usize = 0;
    for (type_table, 0..) |te, ti| {
        field_offsets[ti] = total_field_slots;
        const tot = @as(usize, te.scalar_fields) + @as(usize, te.ref_fields);
        const ok = te.numeric_type_id > 0 and te.numeric_type_id <= 0xFFFF and
            te.scalar_fields <= 15 and te.ref_fields <= 15 and tot <= 30;
        disqualified[ti] = !ok;
        escaped_to_many[ti] = false;
        if (ok) {
            if (tid_to_tidx[te.numeric_type_id] == NO_COMPACT_DESC) {
                tid_to_tidx[te.numeric_type_id] = @intCast(ti);
            } else {
                disqualified[ti] = true;
            }
            total_field_slots += tot;
        }
    }
    field_offsets[num_types] = total_field_slots;

    const field_abs = allocator.alloc(AbsVal, total_field_slots) catch return error.OutOfMemory;
    defer allocator.free(field_abs);
    for (field_abs) |*fa| fa.* = .{};

    const field_maybe_uninit = allocator.alloc(bool, total_field_slots) catch return error.OutOfMemory;
    defer allocator.free(field_maybe_uninit);
    @memset(field_maybe_uninit, false);

    var wildcard_writes: [32]AbsVal = @splat(.{});
    var wildcard_overflow = false;
    var has_unknown_mark_uninit = false;
    var has_unknown_new_obj_dyn = false;

    const global_abs = allocator.alloc(AbsVal, global_count) catch return error.OutOfMemory;
    defer allocator.free(global_abs);
    for (global_abs) |*ga| ga.* = .{};

    const fn_count = functions.len;
    const fn_reg_base = allocator.alloc(usize, fn_count + 1) catch return error.OutOfMemory;
    defer allocator.free(fn_reg_base);
    var total_regs: usize = 0;
    for (functions, 0..) |f, fi| {
        fn_reg_base[fi] = total_regs;
        total_regs += f.reg_count;
    }
    fn_reg_base[fn_count] = total_regs;

    const reg_abs = allocator.alloc(AbsVal, total_regs) catch return error.OutOfMemory;
    defer allocator.free(reg_abs);
    for (reg_abs) |*ra| ra.* = .{};

    const fn_ret_abs = allocator.alloc(AbsVal, fn_count) catch return error.OutOfMemory;
    defer allocator.free(fn_ret_abs);
    for (fn_ret_abs) |*ra| ra.* = .{};

    const closure_escaped = allocator.alloc(bool, fn_count) catch return error.OutOfMemory;
    defer allocator.free(closure_escaped);
    @memset(closure_escaped, false);

    // Assign container sites for `array_new` (kind 0 or 12) and `map_new`.
    var next_site: usize = 0;
    const fn_op_site_base = allocator.alloc(usize, fn_count + 1) catch return error.OutOfMemory;
    defer allocator.free(fn_op_site_base);
    var total_ops_all: usize = 0;
    for (functions, 0..) |f, fi| {
        fn_op_site_base[fi] = total_ops_all;
        total_ops_all += f.unfused_ops.len;
    }
    fn_op_site_base[fn_count] = total_ops_all;

    const op_site = allocator.alloc(u16, total_ops_all) catch return error.OutOfMemory;
    defer allocator.free(op_site);
    @memset(op_site, NO_SITE);

    for (functions, 0..) |f, fi| {
        if (f.is_exported) {
            const base = fn_reg_base[fi];
            for (0..f.param_count) |p| reg_abs[base + p] = AbsVal.unknownAll();
        }
        const ob = fn_op_site_base[fi];
        for (f.unfused_ops, 0..) |ins, pc| {
            const op_e: bc.Op = @enumFromInt(ins.op);
            switch (op_e) {
                .make_closure => if (ins.imm32 >= 0 and @as(usize, @intCast(ins.imm32)) < fn_count) {
                    const cf: usize = @intCast(ins.imm32);
                    closure_escaped[cf] = true;
                    const cbase = fn_reg_base[cf];
                    for (0..functions[cf].param_count) |p| reg_abs[cbase + p] = AbsVal.unknownAll();
                },
                .array_new => if (ins.imm32 <= 0 or ins.imm32 == 12) {
                    if (next_site < MAX_SITES) {
                        op_site[ob + pc] = @intCast(next_site);
                        next_site += 1;
                    } else {
                        op_site[ob + pc] = MANY_SITE;
                    }
                },
                .map_new => {
                    if (next_site < MAX_SITES) {
                        op_site[ob + pc] = @intCast(next_site);
                        next_site += 1;
                    } else {
                        op_site[ob + pc] = MANY_SITE;
                    }
                },
                else => {},
            }
        }
    }

    const site_elems = allocator.alloc(AbsVal, next_site) catch return error.OutOfMemory;
    defer allocator.free(site_elems);
    for (site_elems) |*se| se.* = .{};

    const site_escaped = allocator.alloc(bool, next_site) catch return error.OutOfMemory;
    defer allocator.free(site_escaped);
    @memset(site_escaped, false);

    const markTidSetEscaped = struct {
        fn f(ts: TidSet, esc: []bool, n_types: usize, mask_mode: bool) bool {
            if (ts.kind != 1) return false;
            var ch = false;
            if (mask_mode) {
                var m = ts.mask;
                while (m != 0) {
                    const bit: usize = @ctz(m);
                    m &= m - 1;
                    if (bit < n_types and !esc[bit]) {
                        esc[bit] = true;
                        ch = true;
                    }
                }
            } else if (ts.one < n_types and !esc[ts.one]) {
                esc[ts.one] = true;
                ch = true;
            }
            return ch;
        }
    }.f;

    const markAbsValEscaped = struct {
        fn f(av: AbsVal, esc: []bool, s_esc: []bool, n_types: usize, mask_mode: bool) bool {
            var ch = markTidSetEscaped(av.tid, esc, n_types, mask_mode);
            if (av.site < s_esc.len and !s_esc[av.site]) {
                s_esc[av.site] = true;
                ch = true;
            }
            return ch;
        }
    }.f;

    const joinReg = struct {
        fn f(dst: *AbsVal, val: AbsVal, esc: []bool, s_esc: []bool, n_types: usize, mask_mode: bool, changed: *bool) void {
            const prev = dst.*;
            const next = prev.join(val, mask_mode);
            if (!next.eql(prev)) {
                dst.* = next;
                changed.* = true;
                if (next.tid.kind == 2 and prev.tid.kind != 2) {
                    _ = markTidSetEscaped(prev.tid, esc, n_types, mask_mode);
                    _ = markTidSetEscaped(val.tid, esc, n_types, mask_mode);
                }
                if (next.site == MANY_SITE and prev.site != MANY_SITE) {
                    if (prev.site < s_esc.len) s_esc[prev.site] = true;
                    if (val.site < s_esc.len) s_esc[val.site] = true;
                }
            }
        }
    }.f;

    var iter: usize = 0;
    while (iter < 16) : (iter += 1) {
        var changed = false;
        for (functions, 0..) |f, fi| {
            const rb = fn_reg_base[fi];
            const rcnt = f.reg_count;
            const ob = fn_op_site_base[fi];
            for (f.unfused_ops, 0..) |ins, pc| {
                const op_e: bc.Op = @enumFromInt(ins.op);
                switch (op_e) {
                    .const_i32, .add_i32, .sub_i32, .mul_i32, .div_i32, .rem_i32, .neg_i32, .shl_i32, .shr_i32, .ushr_i32, .narrow_i32, .get_type_id, .str_len, .str_char_code_at, .ecs_chunk_len, .macro_arith_i32 => if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], .{ .tag = .i32 }, escaped_to_many, site_escaped, num_types, use_mask, &changed),
                    .const_u32, .div_u32, .rem_u32, .array_len, .array_push => {
                        if (op_e == .array_push and ins.a < rcnt and ins.b < rcnt) {
                            const arr_v = reg_abs[rb + ins.a];
                            const val_v = reg_abs[rb + ins.b];
                            if (arr_v.site < site_elems.len) {
                                joinReg(&site_elems[arr_v.site], val_v, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                                if (site_escaped[arr_v.site] and markAbsValEscaped(val_v, escaped_to_many, site_escaped, num_types, use_mask)) changed = true;
                            } else if (arr_v.site == MANY_SITE) {
                                if (markAbsValEscaped(val_v, escaped_to_many, site_escaped, num_types, use_mask)) changed = true;
                            }
                        }
                        if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], .{ .tag = .u32 }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                    },
                    .str_view_len, .str_view_byte_at, .scratch_span_len, .scratch_write => if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], .{ .tag = .u32 }, escaped_to_many, site_escaped, num_types, use_mask, &changed),
                    .const_i64, .add_i64, .sub_i64, .mul_i64, .div_i64, .rem_i64, .shl_i64, .shr_i64, .ushr_i64 => if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], .{ .tag = .i64 }, escaped_to_many, site_escaped, num_types, use_mask, &changed),
                    .const_u64, .div_u64, .rem_u64, .scratch_mark => if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], .{ .tag = .u64 }, escaped_to_many, site_escaped, num_types, use_mask, &changed),
                    .const_f32, .add_f32, .sub_f32, .mul_f32, .div_f32, .rem_f32, .neg_f32, .f32_round, .macro_arith_f32, .vec_field_get => if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], .{ .tag = .f32 }, escaped_to_many, site_escaped, num_types, use_mask, &changed),
                    .const_f64, .add_f64, .sub_f64, .mul_f64, .div_f64, .neg_f64 => if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], .{ .tag = .f64 }, escaped_to_many, site_escaped, num_types, use_mask, &changed),
                    .const_bool, .bool_not, .strict_eq, .lt_i32, .le_i32, .gt_i32, .ge_i32, .lt_u32, .le_u32, .gt_u32, .ge_u32, .lt_i64, .le_i64, .gt_i64, .ge_i64, .lt_u64, .le_u64, .gt_u64, .ge_u64, .lt_f32, .le_f32, .gt_f32, .ge_f32, .lt_f64, .le_f64, .gt_f64, .ge_f64, .lt_dyn, .le_dyn, .gt_dyn, .ge_dyn, .instanceof_op, .map_has, .map_delete, .set_has, .set_delete => if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], .{ .tag = .bool }, escaped_to_many, site_escaped, num_types, use_mask, &changed),
                    .const_undef => if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], .{ .has_undef = true }, escaped_to_many, site_escaped, num_types, use_mask, &changed),
                    .const_null => if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], .{ .has_null = true }, escaped_to_many, site_escaped, num_types, use_mask, &changed),
                    .const_str, .str_concat, .str_slice, .str_view, .str_to_string, .str_to_case, .typeof_op => if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], .{ .tag = .string }, escaped_to_many, site_escaped, num_types, use_mask, &changed),
                    .make_closure => if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], .{ .tag = .closure }, escaped_to_many, site_escaped, num_types, use_mask, &changed),
                    .set_new => if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], .{ .tag = .set }, escaped_to_many, site_escaped, num_types, use_mask, &changed),
                    .map_new => if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], .{ .tag = .map, .site = op_site[ob + pc] }, escaped_to_many, site_escaped, num_types, use_mask, &changed),
                    .span_new, .span_mut_new => {
                        if (ins.dst < rcnt and ins.a < rcnt) {
                            joinReg(&reg_abs[rb + ins.dst], .{ .tag = .span, .site = reg_abs[rb + ins.a].site }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                        }
                    },
                    .array_new => if (ins.dst < rcnt) {
                        const sid = op_site[ob + pc];
                        joinReg(&reg_abs[rb + ins.dst], .{ .tag = .array, .site = sid }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                        if (sid < site_elems.len) {
                            for (0..ins.b) |k| {
                                if (ins.a + k < rcnt) {
                                    const ev = reg_abs[rb + ins.a + k];
                                    joinReg(&site_elems[sid], ev, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                                    if (site_escaped[sid] and markAbsValEscaped(ev, escaped_to_many, site_escaped, num_types, use_mask)) changed = true;
                                }
                            }
                        } else if (ins.imm32 <= 0 or ins.imm32 == 12) {
                            for (0..ins.b) |k| {
                                if (ins.a + k < rcnt and markAbsValEscaped(reg_abs[rb + ins.a + k], escaped_to_many, site_escaped, num_types, use_mask)) changed = true;
                            }
                        }
                    },
                    .array_set, .span_set => if (ins.a < rcnt and ins.dst < rcnt) {
                        const arr_v = reg_abs[rb + ins.a];
                        const val_v = reg_abs[rb + ins.dst];
                        if (arr_v.site < site_elems.len) {
                            joinReg(&site_elems[arr_v.site], val_v, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                            if (site_escaped[arr_v.site] and markAbsValEscaped(val_v, escaped_to_many, site_escaped, num_types, use_mask)) changed = true;
                        } else if (arr_v.site == MANY_SITE or arr_v.tag == .conflict) {
                            if (markAbsValEscaped(val_v, escaped_to_many, site_escaped, num_types, use_mask)) changed = true;
                        }
                    },
                    .array_get => if (ins.a < rcnt and ins.dst < rcnt) {
                        const arr_v = reg_abs[rb + ins.a];
                        if (arr_v.site < site_elems.len and !site_escaped[arr_v.site]) {
                            joinReg(&reg_abs[rb + ins.dst], site_elems[arr_v.site], escaped_to_many, site_escaped, num_types, use_mask, &changed);
                        } else {
                            // Check if this is a packed scalar array_new directly in this fn, otherwise conservative unknown.
                            var packed_tag: AbsTag = .bottom;
                            var found_other = false;
                            for (f.unfused_ops) |dins| {
                                if (opKillsRegOnNormalFlow(dins, ins.a)) {
                                    if (dins.op == @intFromEnum(bc.Op.array_new) and dins.imm32 > 0 and dins.imm32 <= 11) {
                                        const pt = packedKindToAbs(dins.imm32);
                                        if (packed_tag == .bottom) packed_tag = pt else if (packed_tag != pt) found_other = true;
                                    } else {
                                        found_other = true;
                                    }
                                }
                            }
                            if (packed_tag != .bottom and !found_other) {
                                joinReg(&reg_abs[rb + ins.dst], .{ .tag = packed_tag }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                            } else {
                                joinReg(&reg_abs[rb + ins.dst], AbsVal.unknownAll(), escaped_to_many, site_escaped, num_types, use_mask, &changed);
                            }
                        }
                    },
                    .array_pop => if (ins.a < rcnt and ins.dst < rcnt) {
                        const arr_v = reg_abs[rb + ins.a];
                        if (arr_v.site < site_elems.len and !site_escaped[arr_v.site]) {
                            var popped = site_elems[arr_v.site];
                            popped.has_undef = true;
                            joinReg(&reg_abs[rb + ins.dst], popped, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                        } else {
                            joinReg(&reg_abs[rb + ins.dst], AbsVal.unknownAll(), escaped_to_many, site_escaped, num_types, use_mask, &changed);
                        }
                    },
                    .map_set => if (ins.a < rcnt and ins.dst < rcnt) {
                        const mv = reg_abs[rb + ins.a];
                        const vv = reg_abs[rb + ins.dst];
                        if (mv.site < site_elems.len) {
                            joinReg(&site_elems[mv.site], vv, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                            if (site_escaped[mv.site] and markAbsValEscaped(vv, escaped_to_many, site_escaped, num_types, use_mask)) changed = true;
                        } else if (markAbsValEscaped(vv, escaped_to_many, site_escaped, num_types, use_mask)) {
                            changed = true;
                        }
                        if (ins.b < rcnt and markAbsValEscaped(reg_abs[rb + ins.b], escaped_to_many, site_escaped, num_types, use_mask)) changed = true;
                    },
                    .map_get => if (ins.a < rcnt and ins.dst < rcnt) {
                        const mv = reg_abs[rb + ins.a];
                        if (mv.site < site_elems.len and !site_escaped[mv.site]) {
                            var got = site_elems[mv.site];
                            got.has_undef = true;
                            joinReg(&reg_abs[rb + ins.dst], got, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                        } else {
                            joinReg(&reg_abs[rb + ins.dst], AbsVal.unknownAll(), escaped_to_many, site_escaped, num_types, use_mask, &changed);
                        }
                    },
                    .set_add => if (ins.b < rcnt and markAbsValEscaped(reg_abs[rb + ins.b], escaped_to_many, site_escaped, num_types, use_mask)) {
                        changed = true;
                    },
                    .mov, .assert_non_null, .clone_obj => if (ins.a < rcnt and ins.dst < rcnt) {
                        var src_v = reg_abs[rb + ins.a];
                        if (op_e == .assert_non_null) {
                            src_v.has_null = false;
                            src_v.has_undef = false;
                        }
                        joinReg(&reg_abs[rb + ins.dst], src_v, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                    },
                    .bit_and, .bit_or, .bit_xor, .bit_not => if (ins.dst < rcnt and ins.a < rcnt) {
                        const ta = reg_abs[rb + ins.a].tag;
                        const out_t: AbsTag = if (ta == .u32 or ta == .i64 or ta == .u64) ta else .i32;
                        joinReg(&reg_abs[rb + ins.dst], .{ .tag = out_t }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                    },
                    .int_wrap => if (ins.dst < rcnt) {
                        const wt: AbsTag = switch (ins.imm32) {
                            -8, -16, -32 => .u32,
                            64 => .i64,
                            -64 => .u64,
                            else => .i32,
                        };
                        joinReg(&reg_abs[rb + ins.dst], .{ .tag = wt }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                    },
                    .f16_round => if (ins.dst < rcnt) {
                        joinReg(&reg_abs[rb + ins.dst], .{ .tag = if (ins.imm32 == 1) .u32 else .f32 }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                    },
                    .math_unary => if (ins.dst < rcnt) {
                        const mt: AbsTag = switch (@as(bc.MathUnaryOp, @enumFromInt(@as(u32, @intCast(ins.imm32))))) {
                            .clz32 => .i32,
                            .is_nan, .is_finite, .is_integer => .bool,
                            else => .f64,
                        };
                        joinReg(&reg_abs[rb + ins.dst], .{ .tag = mt }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                    },
                    .math_binary => if (ins.dst < rcnt) {
                        const mt: AbsTag = if (@as(bc.MathBinaryOp, @enumFromInt(@as(u32, @intCast(ins.imm32)))) == .imul) .i32 else .f64;
                        joinReg(&reg_abs[rb + ins.dst], .{ .tag = mt }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                    },
                    .conv_scalar => if (ins.dst < rcnt) {
                        const ct: AbsTag = switch (@as(bc.ConvCode, @enumFromInt(@as(u32, @intCast(ins.imm32))))) {
                            .checked_to_i8, .checked_to_i16, .checked_to_i32, .wrap_to_i8, .wrap_to_i16, .wrap_to_i32, .bits_f32_to_i32 => .i32,
                            .checked_to_u8, .checked_to_u16, .checked_to_u32, .wrap_to_u8, .wrap_to_u16, .wrap_to_u32, .bits_f32_to_u32 => .u32,
                            .checked_to_i64, .wrap_to_i64, .bits_f64_to_i64 => .i64,
                            .checked_to_u64, .wrap_to_u64, .bits_f64_to_u64 => .u64,
                            .checked_to_f32, .bits_u32_to_f32, .bits_i32_to_f32 => .f32,
                            .checked_to_f64, .bits_u64_to_f64, .bits_i64_to_f64 => .f64,
                        };
                        joinReg(&reg_abs[rb + ins.dst], .{ .tag = ct }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                    },
                    .map_size, .set_size => if (ins.dst < rcnt) {
                        joinReg(&reg_abs[rb + ins.dst], if (ins.imm32 == 0) .{ .tag = .u32 } else .{ .has_undef = true }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                    },
                    .global_set => if (ins.a < rcnt and @as(usize, @intCast(ins.imm32)) < global_count) {
                        joinReg(&global_abs[@intCast(ins.imm32)], reg_abs[rb + ins.a], escaped_to_many, site_escaped, num_types, use_mask, &changed);
                    },
                    .global_get => if (ins.dst < rcnt and @as(usize, @intCast(ins.imm32)) < global_count) {
                        joinReg(&reg_abs[rb + ins.dst], global_abs[@intCast(ins.imm32)], escaped_to_many, site_escaped, num_types, use_mask, &changed);
                    },
                    .new_obj => {
                        if (ins.dst < rcnt) {
                            if (ins.imm32 > 0 and ins.imm32 <= max_tid) {
                                const ti = tid_to_tidx[@intCast(ins.imm32)];
                                if (ti != NO_COMPACT_DESC) {
                                    const tot = @as(usize, type_table[ti].scalar_fields) + @as(usize, type_table[ti].ref_fields);
                                    if (@as(usize, ins.a) + @as(usize, ins.b) > tot) disqualified[ti] = true;
                                    joinReg(&reg_abs[rb + ins.dst], .{ .tag = .ref, .tid = TidSet.single(ti, use_mask) }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                                } else {
                                    joinReg(&reg_abs[rb + ins.dst], .{ .tag = .ref, .tid = .{ .kind = 2 } }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                                }
                            } else {
                                joinReg(&reg_abs[rb + ins.dst], .{ .tag = .ref, .tid = .{ .kind = 2 } }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                            }
                        }
                    },
                    .new_obj_dyn => {
                        has_unknown_new_obj_dyn = true;
                        if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], .{ .tag = .ref, .tid = .{ .kind = 2 } }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                    },
                    .mark_uninit => {
                        if (ins.a < rcnt) {
                            const ts = reg_abs[rb + ins.a].tid;
                            if (ts.kind == 1) {
                                if (use_mask) {
                                    var m = ts.mask;
                                    while (m != 0) {
                                        const bit: usize = @ctz(m);
                                        m &= m - 1;
                                        if (bit < num_types) disqualified[bit] = true;
                                    }
                                } else if (ts.one < num_types) {
                                    disqualified[ts.one] = true;
                                }
                            } else {
                                has_unknown_mark_uninit = true;
                            }
                        } else {
                            has_unknown_mark_uninit = true;
                        }
                    },
                    .field_set => if (ins.a < rcnt and ins.dst < rcnt) {
                        const obj_v = reg_abs[rb + ins.a];
                        const val_v = reg_abs[rb + ins.dst];
                        const fidx: usize = ins.b;
                        if (obj_v.tid.kind == 1) {
                            if (use_mask) {
                                var m = obj_v.tid.mask;
                                while (m != 0) {
                                    const ti: usize = @ctz(m);
                                    m &= m - 1;
                                    if (ti < num_types and !disqualified[ti]) {
                                        const foff = field_offsets[ti];
                                        const fcnt = field_offsets[ti + 1] - foff;
                                        if (fidx < fcnt) {
                                            joinReg(&field_abs[foff + fidx], val_v, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                                        } else {
                                            disqualified[ti] = true;
                                        }
                                    }
                                }
                            } else {
                                const ti: usize = obj_v.tid.one;
                                if (ti < num_types and !disqualified[ti]) {
                                    const foff = field_offsets[ti];
                                    const fcnt = field_offsets[ti + 1] - foff;
                                    if (fidx < fcnt) {
                                        joinReg(&field_abs[foff + fidx], val_v, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                                    } else {
                                        disqualified[ti] = true;
                                    }
                                }
                            }
                        } else if (obj_v.tid.kind == 2 or obj_v.tag == .conflict) {
                            if (fidx < wildcard_writes.len) {
                                const prev = wildcard_writes[fidx];
                                const next = prev.join(val_v, use_mask);
                                if (!next.eql(prev)) {
                                    wildcard_writes[fidx] = next;
                                    changed = true;
                                }
                            } else {
                                wildcard_overflow = true;
                            }
                        }
                    },
                    .field_get => if (ins.a < rcnt and ins.dst < rcnt) {
                        const obj_v = reg_abs[rb + ins.a];
                        const fidx: usize = ins.b;
                        if (obj_v.tid.kind == 1) {
                            if (use_mask) {
                                var m = obj_v.tid.mask;
                                while (m != 0) {
                                    const ti: usize = @ctz(m);
                                    m &= m - 1;
                                    if (ti < num_types and !disqualified[ti]) {
                                        const foff = field_offsets[ti];
                                        const fcnt = field_offsets[ti + 1] - foff;
                                        if (fidx < fcnt) {
                                            joinReg(&reg_abs[rb + ins.dst], field_abs[foff + fidx], escaped_to_many, site_escaped, num_types, use_mask, &changed);
                                        }
                                    }
                                }
                            } else {
                                const ti: usize = obj_v.tid.one;
                                if (ti < num_types and !disqualified[ti]) {
                                    const foff = field_offsets[ti];
                                    const fcnt = field_offsets[ti + 1] - foff;
                                    if (fidx < fcnt) {
                                        joinReg(&reg_abs[rb + ins.dst], field_abs[foff + fidx], escaped_to_many, site_escaped, num_types, use_mask, &changed);
                                    }
                                }
                            }
                        } else if (obj_v.tid.kind == 2 or obj_v.tag == .conflict) {
                            joinReg(&reg_abs[rb + ins.dst], AbsVal.unknownAll(), escaped_to_many, site_escaped, num_types, use_mask, &changed);
                        }
                    },
                    .call_direct, .call_method, .call_hot => if (ins.imm32 >= 0 and @as(usize, @intCast(ins.imm32)) < fn_count) {
                        const cf: usize = @intCast(ins.imm32);
                        const cbase = fn_reg_base[cf];
                        const n_arg = @min(@as(usize, ins.b), functions[cf].param_count);
                        for (0..n_arg) |k| {
                            if (ins.a + k < rcnt) {
                                joinReg(&reg_abs[cbase + k], reg_abs[rb + ins.a + k], escaped_to_many, site_escaped, num_types, use_mask, &changed);
                            }
                        }
                        if (ins.dst < rcnt) {
                            joinReg(&reg_abs[rb + ins.dst], fn_ret_abs[cf], escaped_to_many, site_escaped, num_types, use_mask, &changed);
                        }
                    },
                    .call_vtable => {
                        const vslot: u32 = @intCast(ins.imm32);
                        const recv_v = if (ins.a < rcnt) reg_abs[rb + ins.a] else AbsVal.unknownAll();
                        var matched_any = false;
                        for (type_table, 0..) |te, ti| {
                            if (recv_v.tid.kind == 1) {
                                const in_set = if (use_mask) ((recv_v.tid.mask & (@as(u64, 1) << @intCast(ti))) != 0) else (recv_v.tid.one == ti);
                                if (!in_set) continue;
                            }
                            if (vslot >= te.vtable_fn_indices.len) continue;
                            const target = te.vtable_fn_indices[vslot];
                            if (target == 0xFFFF_FFFF or target >= fn_count) continue;
                            matched_any = true;
                            const cbase = fn_reg_base[target];
                            const n_arg = @min(@as(usize, ins.b), functions[target].param_count);
                            for (0..n_arg) |k| {
                                if (ins.a + k < rcnt) {
                                    const av = if (k == 0 and recv_v.tid.kind != 1)
                                        AbsVal{ .tag = .ref, .tid = TidSet.single(ti, use_mask) }
                                    else
                                        reg_abs[rb + ins.a + k];
                                    joinReg(&reg_abs[cbase + k], av, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                                }
                            }
                            if (ins.dst < rcnt) {
                                joinReg(&reg_abs[rb + ins.dst], fn_ret_abs[target], escaped_to_many, site_escaped, num_types, use_mask, &changed);
                            }
                        }
                        if (!matched_any and ins.dst < rcnt) {
                            joinReg(&reg_abs[rb + ins.dst], AbsVal.unknownAll(), escaped_to_many, site_escaped, num_types, use_mask, &changed);
                        }
                    },
                    .call_indirect, .call_host, .host_call => {
                        if (op_e == .call_indirect) {
                            for (0..ins.b) |k| {
                                if (ins.a + 1 + k < rcnt and markAbsValEscaped(reg_abs[rb + ins.a + 1 + k], escaped_to_many, site_escaped, num_types, use_mask)) changed = true;
                            }
                        } else {
                            for (0..ins.b) |k| {
                                if (ins.a + k < rcnt and markAbsValEscaped(reg_abs[rb + ins.a + k], escaped_to_many, site_escaped, num_types, use_mask)) changed = true;
                            }
                        }
                        if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], AbsVal.unknownAll(), escaped_to_many, site_escaped, num_types, use_mask, &changed);
                    },
                    .env_set => {
                        if (ins.dst < rcnt and markAbsValEscaped(reg_abs[rb + ins.dst], escaped_to_many, site_escaped, num_types, use_mask)) changed = true;
                    },
                    .macro_field_ic => {
                        const sub: bc.MacroFieldIc = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                        const dst_tag: AbsTag = switch (sub) {
                            .field_get_i32_add, .field_add_i32_store, .field_get2_add_i32, .field_get_mul_add_i32 => .i32,
                            .field_get_f32_add, .field_add_f32_store, .field_get2_madd_f32 => .f32,
                            .field_get_f64_add => .f64,
                        };
                        if (sub == .field_add_i32_store or sub == .field_add_f32_store) {
                            const fidx: usize = bc.unpackMacroRegC(ins.imm32);
                            const val_v = AbsVal{ .tag = if (sub == .field_add_i32_store) .i32 else .f32 };
                            if (ins.a < rcnt) {
                                const obj_v = reg_abs[rb + ins.a];
                                if (obj_v.tid.kind == 1) {
                                    if (use_mask) {
                                        var m = obj_v.tid.mask;
                                        while (m != 0) {
                                            const ti: usize = @ctz(m);
                                            m &= m - 1;
                                            if (ti < num_types and !disqualified[ti]) {
                                                const foff = field_offsets[ti];
                                                const fcnt = field_offsets[ti + 1] - foff;
                                                if (fidx < fcnt) {
                                                    joinReg(&field_abs[foff + fidx], val_v, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                                                } else {
                                                    disqualified[ti] = true;
                                                }
                                            }
                                        }
                                    } else {
                                        const ti: usize = obj_v.tid.one;
                                        if (ti < num_types and !disqualified[ti]) {
                                            const foff = field_offsets[ti];
                                            const fcnt = field_offsets[ti + 1] - foff;
                                            if (fidx < fcnt) {
                                                joinReg(&field_abs[foff + fidx], val_v, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                                            } else {
                                                disqualified[ti] = true;
                                            }
                                        }
                                    }
                                } else if (obj_v.tid.kind == 2 or obj_v.tag == .conflict) {
                                    if (fidx < wildcard_writes.len) {
                                        const prev = wildcard_writes[fidx];
                                        const next = prev.join(val_v, use_mask);
                                        if (!next.eql(prev)) {
                                            wildcard_writes[fidx] = next;
                                            changed = true;
                                        }
                                    } else {
                                        wildcard_overflow = true;
                                    }
                                }
                            }
                        }
                        if (ins.dst != 0xFFFF and ins.dst < rcnt) {
                            joinReg(&reg_abs[rb + ins.dst], .{ .tag = dst_tag }, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                        }
                    },
                    .env_get, .catch_take, .add_dyn, .sub_dyn, .mul_dyn, .div_dyn, .rem_dyn, .neg_dyn, .byte_op, .ecs_col_get, .scratch_span_get, .macro_array_span, .macro_soa_ecs => {
                        if (ins.dst < rcnt) joinReg(&reg_abs[rb + ins.dst], AbsVal.unknownAll(), escaped_to_many, site_escaped, num_types, use_mask, &changed);
                    },
                    .ret => {
                        const rv = if (ins.a == 0xFFFF) AbsVal{ .has_undef = true } else if (ins.a < rcnt) reg_abs[rb + ins.a] else AbsVal{};
                        joinReg(&fn_ret_abs[fi], rv, escaped_to_many, site_escaped, num_types, use_mask, &changed);
                        if (f.is_exported and markAbsValEscaped(rv, escaped_to_many, site_escaped, num_types, use_mask)) changed = true;
                    },
                    .throw_exc => {
                        if (ins.a < rcnt and markAbsValEscaped(reg_abs[rb + ins.a], escaped_to_many, site_escaped, num_types, use_mask)) changed = true;
                    },
                    else => {},
                }
            }
        }
        // Transitively close `escaped_to_many` / `site_escaped` over escaped object fields and containers.
        for (0..num_types) |ti| {
            if (!escaped_to_many[ti]) continue;
            const foff = field_offsets[ti];
            const fcnt = field_offsets[ti + 1] - foff;
            for (0..fcnt) |fidx| {
                if (markAbsValEscaped(field_abs[foff + fidx], escaped_to_many, site_escaped, num_types, use_mask)) changed = true;
            }
        }
        for (0..next_site) |sid| {
            if (!site_escaped[sid]) continue;
            if (markAbsValEscaped(site_elems[sid], escaped_to_many, site_escaped, num_types, use_mask)) changed = true;
        }
        if (!changed) break;
    }

    // Apply escape-gated wildcard writes & unknown mark_uninit / new_obj_dyn checks.
    for (type_table, 0..) |_, ti| {
        if (has_unknown_new_obj_dyn) {
            disqualified[ti] = true;
            continue;
        }
        if (disqualified[ti]) continue;
        if (escaped_to_many[ti]) {
            if (has_unknown_mark_uninit or wildcard_overflow) {
                disqualified[ti] = true;
                continue;
            }
            const foff = field_offsets[ti];
            const fcnt = field_offsets[ti + 1] - foff;
            for (0..fcnt) |fidx| {
                if (fidx < wildcard_writes.len) {
                    field_abs[foff + fidx] = field_abs[foff + fidx].join(wildcard_writes[fidx], use_mask);
                }
            }
        }
    }

    // Must-init check for `new_obj` + constructors + struct literals so fields can never be read as `.undefined` prior to init!
    const computeCtorMustInit = struct {
        fn run(
            alloc: std.mem.Allocator,
            fns: []const bc.VerifiedFunction,
            ctor_fi: usize,
            ti: usize,
            foff: usize,
            fcnt: usize,
            maybe_uninit: []bool,
            depth: u8,
        ) bc.VerifyError!u32 {
            if (depth > 4 or ctor_fi >= fns.len or fcnt == 0) return 0;
            const ops = fns[ctor_fi].unfused_ops;
            const n = ops.len;
            if (n == 0 or n > 512) return 0;
            const all_bits: u32 = if (fcnt >= 32) ~@as(u32, 0) else (@as(u32, 1) << @intCast(fcnt)) - 1;
            const in_mask = alloc.alloc(u32, n) catch return error.OutOfMemory;
            defer alloc.free(in_mask);
            const vis = alloc.alloc(bool, n) catch return error.OutOfMemory;
            defer alloc.free(vis);
            @memset(in_mask, all_bits);
            @memset(vis, false);
            in_mask[0] = 0;
            vis[0] = true;

            var ret_mask: u32 = all_bits;
            var saw_ret = false;
            var changed_any = true;
            while (changed_any) {
                changed_any = false;
                for (0..n) |pc| {
                    if (!vis[pc]) continue;
                    var cur = in_mask[pc];
                    const ins = ops[pc];
                    const op_e: bc.Op = @enumFromInt(ins.op);
                    if (op_e == .field_set and ins.a == 0 and ins.b < fcnt) {
                        cur |= (@as(u32, 1) << @intCast(ins.b));
                    } else if (op_e == .field_get and ins.a == 0 and ins.b < fcnt) {
                        if ((cur & (@as(u32, 1) << @intCast(ins.b))) == 0) {
                            maybe_uninit[foff + ins.b] = true;
                        }
                    } else if ((op_e == .call_direct or op_e == .call_hot) and ins.b > 0 and ins.a == 0 and ins.imm32 >= 0) {
                        const sub_fi: usize = @intCast(ins.imm32);
                        if (sub_fi != ctor_fi) {
                            cur |= try run(alloc, fns, sub_fi, ti, foff, fcnt, maybe_uninit, depth + 1);
                        }
                    }
                    const propSucc = struct {
                        fn p(s: usize, m: u32, im: []u32, v: []bool, ch: *bool) void {
                            if (s >= im.len) return;
                            if (!v[s]) {
                                v[s] = true;
                                im[s] = m;
                                ch.* = true;
                            } else {
                                const nm = im[s] & m;
                                if (nm != im[s]) {
                                    im[s] = nm;
                                    ch.* = true;
                                }
                            }
                        }
                    }.p;
                    if (opCanThrow(op_e)) {
                        if (findHandlerForPc(fns[ctor_fi].handlers, pc)) |hpc| {
                            propSucc(hpc, cur, in_mask, vis, &changed_any);
                        }
                    }
                    switch (op_e) {
                        .ret => {
                            saw_ret = true;
                            ret_mask &= cur;
                        },
                        .br => propSucc(@intCast(ins.imm32), cur, in_mask, vis, &changed_any),
                        .cond_br => {
                            propSucc(@intCast(ins.imm32), cur, in_mask, vis, &changed_any);
                            propSucc(pc + 1, cur, in_mask, vis, &changed_any);
                        },
                        .guard_fn_id, .guard_shape, .macro_branch_loop => {
                            propSucc(ins.dst, cur, in_mask, vis, &changed_any);
                            propSucc(pc + 1, cur, in_mask, vis, &changed_any);
                        },
                        .throw_exc, .unreachable_trap => {},
                        else => propSucc(pc + 1, cur, in_mask, vis, &changed_any),
                    }
                }
            }
            return if (saw_ret) ret_mask else 0;
        }
    }.run;

    for (functions) |f| {
        const ops = f.unfused_ops;
        for (ops, 0..) |ins, pc| {
            if (ins.op != @intFromEnum(bc.Op.new_obj) or ins.imm32 <= 0 or ins.imm32 > max_tid) continue;
            const ti = tid_to_tidx[@intCast(ins.imm32)];
            if (ti == NO_COMPACT_DESC or disqualified[ti]) continue;
            const foff = field_offsets[ti];
            const fcnt = field_offsets[ti + 1] - foff;
            if (fcnt == 0) continue;
            const all_bits: u32 = if (fcnt >= 32) ~@as(u32, 0) else (@as(u32, 1) << @intCast(fcnt)) - 1;
            var aliases: [8]u16 = undefined;
            var alias_len: usize = 1;
            aliases[0] = ins.dst;
            var inited: u32 = 0;
            var have_fb = false;
            var fb_inited: u32 = all_bits;
            var p = pc + 1;
            while (p < ops.len and inited != all_bits) : (p += 1) {
                const s = ops[p];
                const sop: bc.Op = @enumFromInt(s.op);
                var is_a_alias = false;
                for (aliases[0..alias_len]) |ar| {
                    if (ar == s.a) {
                        is_a_alias = true;
                        break;
                    }
                }
                if (sop == .mov and is_a_alias) {
                    if (s.dst != s.a and alias_len < aliases.len) {
                        var exists = false;
                        for (aliases[0..alias_len]) |ar| {
                            if (ar == s.dst) exists = true;
                        }
                        if (!exists) {
                            aliases[alias_len] = s.dst;
                            alias_len += 1;
                        }
                    }
                    continue;
                }
                if (sop == .field_set and is_a_alias and s.b < fcnt) {
                    inited |= (@as(u32, 1) << @intCast(s.b));
                    continue;
                }
                if (sop == .field_get and is_a_alias and s.b < fcnt) {
                    if ((inited & (@as(u32, 1) << @intCast(s.b))) == 0) {
                        field_maybe_uninit[foff + s.b] = true;
                    }
                    continue;
                }
                if (sop == .mark_init and is_a_alias) break;
                if ((sop == .call_direct or sop == .call_hot) and s.b > 0 and is_a_alias and s.imm32 >= 0) {
                    const ctor_fi: usize = @intCast(s.imm32);
                    inited |= try computeCtorMustInit(allocator, functions, ctor_fi, ti, foff, fcnt, field_maybe_uninit, 0);
                    break;
                }
                if (sop == .guard_fn_id and s.b == @intFromEnum(bc.GuardFnMode.direct_fn_unpatched) and s.dst < ops.len) {
                    const fb = ops[s.dst];
                    var fb_a_alias = false;
                    for (aliases[0..alias_len]) |ar| {
                        if (ar == fb.a) {
                            fb_a_alias = true;
                            break;
                        }
                    }
                    if ((fb.op == @intFromEnum(bc.Op.call_hot) or fb.op == @intFromEnum(bc.Op.call_direct)) and
                        fb.b > 0 and fb.imm32 >= 0 and @as(usize, @intCast(fb.imm32)) < functions.len and fb_a_alias)
                    {
                        const fb_ctor_fi: usize = @intCast(fb.imm32);
                        fb_inited &= (inited | try computeCtorMustInit(allocator, functions, fb_ctor_fi, ti, foff, fcnt, field_maybe_uninit, 0));
                        have_fb = true;
                        continue;
                    }
                    break;
                }
                if (sop == .br or sop == .cond_br or sop == .ret or sop == .throw_exc or sop == .unreachable_trap or sop == .guard_fn_id or sop == .guard_shape or sop == .macro_branch_loop) break;
                if (sop == .call_direct or sop == .call_hot or sop == .call_method) {
                    var arg_hit = false;
                    var ai: usize = 0;
                    while (ai < s.b) : (ai += 1) {
                        const areg: u16 = s.a +| @as(u16, @intCast(ai));
                        for (aliases[0..alias_len]) |ar| {
                            if (ar == areg) arg_hit = true;
                        }
                    }
                    if (arg_hit) break;
                    var k: usize = 0;
                    while (k < alias_len) {
                        if (opKillsRegOnNormalFlow(s, aliases[k])) {
                            alias_len -= 1;
                            aliases[k] = aliases[alias_len];
                        } else {
                            k += 1;
                        }
                    }
                    if (alias_len == 0) break;
                    continue;
                }
                var read_hit = false;
                for (aliases[0..alias_len]) |ar| {
                    if (opReadsReg(s, ar)) {
                        read_hit = true;
                        break;
                    }
                }
                if (read_hit) break;
                var k: usize = 0;
                while (k < alias_len) {
                    if (opKillsRegOnNormalFlow(s, aliases[k])) {
                        alias_len -= 1;
                        aliases[k] = aliases[alias_len];
                    } else {
                        k += 1;
                    }
                }
                if (alias_len == 0) break;
            }
            if (have_fb) inited &= fb_inited;
            if (inited != all_bits) {
                for (0..fcnt) |fidx| {
                    if ((inited & (@as(u32, 1) << @intCast(fidx))) == 0) {
                        field_maybe_uninit[foff + fidx] = true;
                    }
                }
            }
        }
    }

    // Build final `VmCompactClassDesc` entries.
    var desc_list: std.ArrayList(VmCompactClassDesc) = .empty;
    errdefer {
        for (desc_list.items) |d| {
            if (d.fields.len > 0) allocator.free(d.fields);
        }
        desc_list.deinit(allocator);
    }

    const idx_by_tid = allocator.alloc(u32, max_tid + 1) catch return error.OutOfMemory;
    errdefer allocator.free(idx_by_tid);
    @memset(idx_by_tid, NO_COMPACT_DESC);

    for (type_table, 0..) |te, ti| {
        if (disqualified[ti]) continue;
        const foff = field_offsets[ti];
        const fcnt = field_offsets[ti + 1] - foff;
        var num_scalars: u8 = 0;
        var num_edges: u8 = 0;
        var ok = true;

        const fmaps: []VmFieldSlotMap = if (fcnt > 0) (allocator.alloc(VmFieldSlotMap, fcnt) catch return error.OutOfMemory) else &.{};
        errdefer if (fmaps.len > 0) allocator.free(fmaps);

        for (0..fcnt) |fidx| {
            const fa = field_abs[foff + fidx];
            if (fa.has_undef or field_maybe_uninit[foff + fidx]) {
                ok = false;
                break;
            }
            if (fa.tag.isScalar() and !fa.has_null) {
                fmaps[fidx] = .{
                    .word_offset = 0,
                    .is_edge = 0,
                    .static_tag = fa.tag.toValTag(),
                };
                num_scalars += 1;
            } else if (fa.tag.isManagedRef()) {
                fmaps[fidx] = .{
                    .word_offset = 0,
                    .is_edge = 1,
                    .static_tag = fa.tag.toValTag(),
                };
                num_edges += 1;
            } else if (fa.tag == .bottom and fa.has_null) {
                fmaps[fidx] = .{
                    .word_offset = 0,
                    .is_edge = 1,
                    .static_tag = .ref,
                };
                num_edges += 1;
            } else {
                ok = false;
                break;
            }
        }
        if (!ok or num_scalars > 15 or num_edges > 15) {
            if (fmaps.len > 0) allocator.free(fmaps);
            continue;
        }
        var s_cur: u8 = 0;
        for (fmaps) |*fm| {
            if (fm.is_edge == 0) {
                fm.word_offset = 1 + s_cur;
                s_cur += 1;
            }
        }
        var e_cur: u8 = 0;
        for (fmaps) |*fm| {
            if (fm.is_edge == 1) {
                fm.word_offset = 1 + num_scalars + e_cur;
                e_cur += 1;
            }
        }
        const tid16: u16 = @intCast(te.numeric_type_id);
        const shape = gc_mod.CompactObj8.packShape(num_scalars, num_edges);
        const words: u16 = @max(@as(u16, 1), @as(u16, num_scalars) + @as(u16, num_edges));
        const alloc_bytes: u8 = @intCast(8 + words * 8);
        const is_vbox = (te.kind == .value or te.kind == .struct_lit or te.kind == .tuple);
        const flags: u8 = if (is_vbox) 0x20 else 0x00;
        const header_word: u64 = @as(u64, tid16) |
            (@as(u64, flags) << 16) |
            (@as(u64, shape) << 24) |
            (@as(u64, gc_mod.CompactObj8.HI32_TAG_BITS) << 32);

        const didx: u32 = @intCast(desc_list.items.len);
        desc_list.append(allocator, .{
            .eligible = true,
            .is_value_box = is_vbox,
            .type_id16 = tid16,
            .num_scalars = num_scalars,
            .num_edges = num_edges,
            .shape = shape,
            .alloc_bytes = alloc_bytes,
            .header_word = header_word,
            .fields = fmaps,
        }) catch {
            if (fmaps.len > 0) allocator.free(fmaps);
            return error.OutOfMemory;
        };
        idx_by_tid[tid16] = didx;
    }

    const descs = desc_list.toOwnedSlice(allocator) catch return error.OutOfMemory;
    errdefer {
        for (descs) |d| {
            if (d.fields.len > 0) allocator.free(d.fields);
        }
        allocator.free(descs);
    }

    if (descs.len == 0) {
        allocator.free(idx_by_tid);
        allocator.free(descs);
        return .{};
    }

    const site_tids = allocator.alloc([]u16, fn_count) catch return error.OutOfMemory;
    var filled_sites: usize = 0;
    errdefer {
        for (site_tids[0..filled_sites]) |st| {
            if (st.len > 0) allocator.free(st);
        }
        allocator.free(site_tids);
    }

    for (functions, 0..) |f, fi| {
        const rb = fn_reg_base[fi];
        const rcnt = f.reg_count;
        const st = allocator.alloc(u16, f.unfused_ops.len) catch return error.OutOfMemory;
        @memset(st, 0);
        for (f.unfused_ops, 0..) |ins, pc| {
            const op_e: bc.Op = @enumFromInt(ins.op);
            if (op_e == .field_get or op_e == .field_set or op_e == .clone_obj) {
                if (ins.a < rcnt) {
                    if (reg_abs[rb + ins.a].tid.exactOne(use_mask)) |ti| {
                        const tid_u = type_table[ti].numeric_type_id;
                        if (tid_u > 0 and tid_u < idx_by_tid.len and idx_by_tid[tid_u] != NO_COMPACT_DESC) {
                            st[pc] = @intCast(tid_u);
                        }
                    }
                }
            }
        }
        site_tids[fi] = st;
        filled_sites += 1;
    }

    return .{
        .descs = descs,
        .idx_by_tid = idx_by_tid,
        .site_tids = site_tids,
    };
}

fn fnHasByteViewNew(ops: []const bc.DecodedOp) bool {
    for (ops) |ins| {
        if (ins.op == @intFromEnum(bc.Op.byte_view_new)) return true;
    }
    return false;
}

pub const VregAllocInfo = struct {
    vreg_stride: u16 = 0,
    vreg_map: []const u16 = &.{},
    vreg_param_mask: u64 = 0,
    vreg_all_compact: bool = true,
};

const VK_VEC3: u8 = 1 << 0;
const VK_VEC4: u8 = 1 << 1;
const VK_QUAT: u8 = 1 << 2;
const VK_MAT4: u8 = 1 << 3;

inline fn kindMaskFromVecKind(kind: u8) u8 {
    return switch (kind) {
        vec_math.VEC_KIND_VEC3F => VK_VEC3,
        vec_math.VEC_KIND_VEC4F => VK_VEC4,
        vec_math.VEC_KIND_QUATF => VK_QUAT,
        vec_math.VEC_KIND_MAT4F => VK_MAT4,
        else => 0,
    };
}

inline fn vecOpOutKindMask(base_op: u8, kind: u8) u8 {
    return switch (base_op) {
        vec_math.VEC_OP_VEC3F, vec_math.VEC_OP_CROSS, vec_math.VEC_OP_QUAT_ROTATE_VEC3 => VK_VEC3,
        vec_math.VEC_OP_VEC4F, vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 => VK_VEC4,
        vec_math.VEC_OP_QUATF_IDENTITY, vec_math.VEC_OP_QUATF_FROM_AXIS_ANGLE, vec_math.VEC_OP_QUAT_MUL, vec_math.VEC_OP_QUAT_SLERP => VK_QUAT,
        vec_math.VEC_OP_MAT4F_IDENTITY, vec_math.VEC_OP_MAT4F_PERSPECTIVE, vec_math.VEC_OP_MAT4F_TRS, vec_math.VEC_OP_MAT4_MUL, vec_math.VEC_OP_MAT4_TRANSPOSE => VK_MAT4,
        vec_math.VEC_OP_ADD, vec_math.VEC_OP_SUB, vec_math.VEC_OP_MUL, vec_math.VEC_OP_SCALE, vec_math.VEC_OP_NORMALIZE, vec_math.VEC_OP_LERP, vec_math.VEC_OP_CLAMP => kindMaskFromVecKind(kind),
        else => 0,
    };
}

fn markVecOpReads(ins: bc.DecodedOp, mask: []u8, read_hint: []u8) void {
    const op_code: u32 = @bitCast(ins.imm32);
    const base_op: u8 = @truncate(op_code & 0xFF);
    const kind: u8 = @truncate((op_code >> 8) & 0xFF);
    const mark = struct {
        fn set(m: []u8, h: []u8, r: usize, km: u8) void {
            if (km != 0 and r < m.len) {
                h[r] |= km;
            }
        }
    }.set;
    switch (base_op) {
        vec_math.VEC_OP_QUATF_FROM_AXIS_ANGLE => if (ins.b >= 1) mark(mask, read_hint, ins.a, VK_VEC3),
        vec_math.VEC_OP_MAT4F_TRS => if (ins.b >= 3) {
            mark(mask, read_hint, ins.a, VK_VEC3);
            mark(mask, read_hint, ins.a + 1, VK_QUAT);
            mark(mask, read_hint, ins.a + 2, VK_VEC3);
        },
        vec_math.VEC_OP_ADD, vec_math.VEC_OP_SUB, vec_math.VEC_OP_MUL, vec_math.VEC_OP_DOT, vec_math.VEC_OP_LERP => {
            const km = kindMaskFromVecKind(kind);
            if (ins.b >= 2) {
                mark(mask, read_hint, ins.a, km);
                mark(mask, read_hint, ins.a + 1, km);
            }
        },
        vec_math.VEC_OP_SCALE, vec_math.VEC_OP_LENGTH, vec_math.VEC_OP_LENGTH_SQ, vec_math.VEC_OP_NORMALIZE => {
            if (ins.b >= 1) mark(mask, read_hint, ins.a, kindMaskFromVecKind(kind));
        },
        vec_math.VEC_OP_CROSS => if (ins.b >= 2) {
            mark(mask, read_hint, ins.a, VK_VEC3);
            mark(mask, read_hint, ins.a + 1, VK_VEC3);
        },
        vec_math.VEC_OP_CLAMP => {
            const km = kindMaskFromVecKind(kind);
            if (ins.b >= 3) {
                mark(mask, read_hint, ins.a, km);
                mark(mask, read_hint, ins.a + 1, km);
                mark(mask, read_hint, ins.a + 2, km);
            }
        },
        vec_math.VEC_OP_QUAT_MUL, vec_math.VEC_OP_QUAT_SLERP => if (ins.b >= 2) {
            mark(mask, read_hint, ins.a, VK_QUAT);
            mark(mask, read_hint, ins.a + 1, VK_QUAT);
        },
        vec_math.VEC_OP_QUAT_ROTATE_VEC3 => if (ins.b >= 2) {
            mark(mask, read_hint, ins.a, VK_QUAT);
            mark(mask, read_hint, ins.a + 1, VK_VEC3);
        },
        vec_math.VEC_OP_MAT4_MUL => if (ins.b >= 2) {
            mark(mask, read_hint, ins.a, VK_MAT4);
            mark(mask, read_hint, ins.a + 1, VK_MAT4);
        },
        vec_math.VEC_OP_MAT4_TRANSPOSE => if (ins.b >= 1) mark(mask, read_hint, ins.a, VK_MAT4),
        vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 => if (ins.b >= 2) {
            mark(mask, read_hint, ins.a, VK_MAT4);
            mark(mask, read_hint, ins.a + 1, VK_VEC4);
        },
        else => {},
    }
}

fn canSourceWideVec(op_e: bc.Op) bool {
    return switch (op_e) {
        .mov, .assert_non_null, .call_direct, .call_method, .call_hot, .call_vtable, .call_indirect, .call_host, .field_get, .array_get, .array_pop, .global_get, .env_get, .map_get, .catch_take, .vec_op, .vec_field_get => true,
        else => false,
    };
}

/// Static predecode allocation of compact 16B `vregs[]` slots for `Vec3f`/`Vec4f`/`Quatf` (1 slot)
/// and `Mat4f` (4 contiguous column slots). `Vec2f` stays 64-bit inline in `scalars[]`.
pub fn analyzeVregSlots(
    allocator: std.mem.Allocator,
    unfused: []const bc.DecodedOp,
    param_count: u16,
    reg_count: usize,
    const_pool_str: []const []const u16,
) bc.VerifyError!VregAllocInfo {
    if (reg_count == 0) return .{};
    var has_any_wide = false;
    for (unfused) |ins| {
        const op_e: bc.Op = @enumFromInt(ins.op);
        if (op_e == .vec_op) {
            const op_code: u32 = @bitCast(ins.imm32);
            const base_op: u8 = @truncate(op_code & 0xFF);
            const kind: u8 = @truncate((op_code >> 8) & 0xFF);
            if (vec_math.isWideVecOp(base_op, kind)) {
                has_any_wide = true;
                break;
            }
        } else if (op_e == .vec_field_get) {
            if (@as(u32, @bitCast(ins.imm32)) >= vec_math.VEC_KIND_VEC3F) {
                has_any_wide = true;
                break;
            }
        } else if (op_e == .call_host and ins.imm32 >= 0) {
            const sidx: usize = @intCast(ins.imm32);
            if (sidx < const_pool_str.len) {
                if (matchFastCallBuiltin(const_pool_str[sidx], ins.b)) |fc_id| {
                    if (isWideVecFastCall(fc_id)) {
                        has_any_wide = true;
                        break;
                    }
                }
            }
        }
    }
    if (!has_any_wide) return .{};

    const kmask = allocator.alloc(u8, reg_count) catch return error.OutOfMemory;
    defer allocator.free(kmask);
    @memset(kmask, 0);

    const read_hint = allocator.alloc(u8, reg_count) catch return error.OutOfMemory;
    defer allocator.free(read_hint);
    @memset(read_hint, 0);

    const may_src = allocator.alloc(bool, reg_count) catch return error.OutOfMemory;
    defer allocator.free(may_src);
    @memset(may_src, false);
    const p_lim = @min(@as(usize, param_count), reg_count);
    for (0..p_lim) |p| may_src[p] = true;

    for (unfused) |ins| {
        const op_e: bc.Op = @enumFromInt(ins.op);
        if (ins.dst < reg_count and canSourceWideVec(op_e)) may_src[ins.dst] = true;
        if (op_e == .vec_op) {
            const op_code: u32 = @bitCast(ins.imm32);
            const out_k = vecOpOutKindMask(@truncate(op_code & 0xFF), @truncate((op_code >> 8) & 0xFF));
            if (out_k != 0 and ins.dst < reg_count) kmask[ins.dst] |= out_k;
            markVecOpReads(ins, kmask, read_hint);
        } else if (op_e == .vec_field_get) {
            const kind_u: u32 = @bitCast(ins.imm32);
            if (kind_u <= 255) {
                const km = kindMaskFromVecKind(@truncate(kind_u));
                if (km != 0 and ins.a < reg_count) read_hint[ins.a] |= km;
                if (kind_u == vec_math.VEC_KIND_MAT4F and ins.dst < reg_count) kmask[ins.dst] |= VK_VEC4;
            }
        } else if (op_e == .call_host and ins.imm32 >= 0) {
            const sidx: usize = @intCast(ins.imm32);
            if (sidx < const_pool_str.len) {
                if (matchFastCallBuiltin(const_pool_str[sidx], ins.b)) |fc_id| {
                    markFastCallVregHints(fc_id, ins, kmask, read_hint);
                }
            }
        }
    }

    for (0..reg_count) |r| {
        if (read_hint[r] != 0 and may_src[r]) kmask[r] |= read_hint[r];
    }

    // Propagate forward & backward across `mov` / `assert_non_null` until fixed point.
    var changed = true;
    while (changed) {
        changed = false;
        for (unfused) |ins| {
            const op_e: bc.Op = @enumFromInt(ins.op);
            if (op_e == .mov or op_e == .assert_non_null) {
                if (ins.dst < reg_count and ins.a < reg_count) {
                    const fwd = kmask[ins.dst] | kmask[ins.a];
                    if (fwd != kmask[ins.dst]) {
                        kmask[ins.dst] = fwd;
                        changed = true;
                    }
                    if (may_src[ins.a]) {
                        const bwd = kmask[ins.a] | kmask[ins.dst];
                        if (bwd != kmask[ins.a]) {
                            kmask[ins.a] = bwd;
                            changed = true;
                        }
                    }
                }
            }
        }
    }

    var total_slots: u32 = 0;
    for (0..reg_count) |r| {
        if (kmask[r] == 0) continue;
        total_slots += if ((kmask[r] & VK_MAT4) != 0) 4 else 1;
    }
    if (total_slots == 0 or total_slots > 0xFFFE) return .{};

    const vmap = allocator.alloc(u16, reg_count) catch return error.OutOfMemory;
    @memset(vmap, NO_VREG);
    var cur: u16 = 0;
    var param_mask: u64 = 0;
    var all_compact = true;
    for (0..reg_count) |r| {
        if (kmask[r] == 0) continue;
        if (cur >= 255) all_compact = false;
        vmap[r] = cur;
        if (r < param_count and r < 64) param_mask |= (@as(u64, 1) << @intCast(r));
        cur += if ((kmask[r] & VK_MAT4) != 0) 4 else 1;
    }
    return .{
        .vreg_stride = cur,
        .vreg_map = vmap,
        .vreg_param_mask = param_mask,
        .vreg_all_compact = all_compact,
    };
}

fn isWideVecFastCall(fc: regtypes.FastCallId) bool {
    return switch (fc) {
        .vec3f, .vec4f, .quatf_identity, .quatf_from_axis_angle, .mat4f_identity, .mat4f_trs,
        .vec_add, .vec_sub, .vec_mul, .vec_scale, .vec_dot, .vec_length_sq, .vec_length,
        .vec_normalize, .vec_lerp, .vec_clamp, .quat_mul, .quat_rotate_vec3,
        .mat4_mul, .mat4_transform_vec4 => true,
        else => false,
    };
}

fn markFastCallVregHints(fc: regtypes.FastCallId, ins: bc.DecodedOp, kmask: []u8, read_hint: []u8) void {
    const dst = ins.dst;
    const all_vec: u8 = VK_VEC3 | VK_VEC4;
    switch (fc) {
        .vec3f => if (dst < kmask.len) { kmask[dst] |= VK_VEC3; },
        .vec4f => if (dst < kmask.len) { kmask[dst] |= VK_VEC4; },
        .quatf_identity => if (dst < kmask.len) { kmask[dst] |= VK_QUAT; },
        .quatf_from_axis_angle => {
            if (dst < kmask.len) kmask[dst] |= VK_QUAT;
            if (ins.b >= 1 and ins.a < read_hint.len) read_hint[ins.a] |= VK_VEC3;
        },
        .mat4f_identity => if (dst < kmask.len) { kmask[dst] |= VK_MAT4; },
        .mat4f_trs => {
            if (dst < kmask.len) kmask[dst] |= VK_MAT4;
            if (ins.b >= 3 and ins.a + 2 < read_hint.len) {
                read_hint[ins.a] |= VK_VEC3;
                read_hint[ins.a + 1] |= VK_QUAT;
                read_hint[ins.a + 2] |= VK_VEC3;
            }
        },
        .vec_add, .vec_sub, .vec_mul, .vec_lerp, .vec_clamp => {
            if (dst < kmask.len) kmask[dst] |= all_vec;
            if (ins.b >= 2 and ins.a + 1 < read_hint.len) {
                read_hint[ins.a] |= all_vec;
                read_hint[ins.a + 1] |= all_vec;
            }
            if (fc == .vec_clamp and ins.b >= 3 and ins.a + 2 < read_hint.len) read_hint[ins.a + 2] |= all_vec;
        },
        .vec_scale, .vec_normalize => {
            if (dst < kmask.len) kmask[dst] |= all_vec;
            if (ins.b >= 1 and ins.a < read_hint.len) read_hint[ins.a] |= all_vec;
        },
        .vec_dot => {
            if (ins.b >= 2 and ins.a + 1 < read_hint.len) {
                read_hint[ins.a] |= all_vec;
                read_hint[ins.a + 1] |= all_vec;
            }
        },
        .vec_length_sq, .vec_length => {
            if (ins.b >= 1 and ins.a < read_hint.len) read_hint[ins.a] |= all_vec;
        },
        .quat_mul => {
            if (dst < kmask.len) kmask[dst] |= VK_QUAT;
            if (ins.b >= 2 and ins.a + 1 < read_hint.len) {
                read_hint[ins.a] |= VK_QUAT;
                read_hint[ins.a + 1] |= VK_QUAT;
            }
        },
        .quat_rotate_vec3 => {
            if (dst < kmask.len) kmask[dst] |= VK_VEC3;
            if (ins.b >= 2 and ins.a + 1 < read_hint.len) {
                read_hint[ins.a] |= VK_QUAT;
                read_hint[ins.a + 1] |= VK_VEC3;
            }
        },
        .mat4_mul => {
            if (dst < kmask.len) kmask[dst] |= VK_MAT4;
            if (ins.b >= 2 and ins.a + 1 < read_hint.len) {
                read_hint[ins.a] |= VK_MAT4;
                read_hint[ins.a + 1] |= VK_MAT4;
            }
        },
        .mat4_transform_vec4 => {
            if (dst < kmask.len) kmask[dst] |= VK_VEC4;
            if (ins.b >= 2 and ins.a + 1 < read_hint.len) {
                read_hint[ins.a] |= VK_MAT4;
                read_hint[ins.a + 1] |= VK_VEC4;
            }
        },
        else => {},
    }
}

pub fn matchFastCallBuiltin(name_u16: []const u16, argc: u16) ?regtypes.FastCallId {
    const Match = struct { ascii: []const u8, id: regtypes.FastCallId, min_args: u16, max_args: u16 };
    const table = [_]Match{
        .{ .ascii = "Math.sin", .id = .math_sin, .min_args = 1, .max_args = 1 },
        .{ .ascii = "Math.cos", .id = .math_cos, .min_args = 1, .max_args = 1 },
        .{ .ascii = "Math.sqrt", .id = .math_sqrt, .min_args = 1, .max_args = 1 },
        .{ .ascii = "Math.abs", .id = .math_abs, .min_args = 1, .max_args = 1 },
        .{ .ascii = "Math.min", .id = .math_min, .min_args = 2, .max_args = 2 },
        .{ .ascii = "Math.max", .id = .math_max, .min_args = 2, .max_args = 2 },
        .{ .ascii = "Math.floor", .id = .math_floor, .min_args = 1, .max_args = 1 },
        .{ .ascii = "Math.ceil", .id = .math_ceil, .min_args = 1, .max_args = 1 },
        .{ .ascii = "Math.imul", .id = .math_imul, .min_args = 2, .max_args = 2 },
        .{ .ascii = "Math.clz32", .id = .math_clz32, .min_args = 1, .max_args = 1 },
        .{ .ascii = "Math.fround", .id = .math_fround, .min_args = 1, .max_args = 1 },
        .{ .ascii = "vec2f", .id = .vec2f, .min_args = 2, .max_args = 2 },
        .{ .ascii = "vec3f", .id = .vec3f, .min_args = 3, .max_args = 3 },
        .{ .ascii = "vec4f", .id = .vec4f, .min_args = 4, .max_args = 4 },
        .{ .ascii = "quatfIdentity", .id = .quatf_identity, .min_args = 0, .max_args = 0 },
        .{ .ascii = "quatfFromAxisAngle", .id = .quatf_from_axis_angle, .min_args = 2, .max_args = 2 },
        .{ .ascii = "mat4fIdentity", .id = .mat4f_identity, .min_args = 0, .max_args = 0 },
        .{ .ascii = "mat4fTRS", .id = .mat4f_trs, .min_args = 3, .max_args = 3 },
        .{ .ascii = "vecAdd", .id = .vec_add, .min_args = 2, .max_args = 2 },
        .{ .ascii = "vecSub", .id = .vec_sub, .min_args = 2, .max_args = 2 },
        .{ .ascii = "vecMul", .id = .vec_mul, .min_args = 2, .max_args = 2 },
        .{ .ascii = "vecScale", .id = .vec_scale, .min_args = 2, .max_args = 2 },
        .{ .ascii = "vecDot", .id = .vec_dot, .min_args = 2, .max_args = 2 },
        .{ .ascii = "vecLengthSq", .id = .vec_length_sq, .min_args = 1, .max_args = 1 },
        .{ .ascii = "vecLength", .id = .vec_length, .min_args = 1, .max_args = 1 },
        .{ .ascii = "vecNormalize", .id = .vec_normalize, .min_args = 1, .max_args = 1 },
        .{ .ascii = "vecLerp", .id = .vec_lerp, .min_args = 3, .max_args = 3 },
        .{ .ascii = "vecClamp", .id = .vec_clamp, .min_args = 3, .max_args = 3 },
        .{ .ascii = "quatMul", .id = .quat_mul, .min_args = 2, .max_args = 2 },
        .{ .ascii = "quatRotateVec3", .id = .quat_rotate_vec3, .min_args = 2, .max_args = 2 },
        .{ .ascii = "mat4Mul", .id = .mat4_mul, .min_args = 2, .max_args = 2 },
        .{ .ascii = "mat4TransformVec4", .id = .mat4_transform_vec4, .min_args = 2, .max_args = 2 },
    };
    for (table) |e| {
        if (name_u16.len != e.ascii.len) continue;
        if (argc < e.min_args or argc > e.max_args) continue;
        var eq = true;
        for (e.ascii, 0..) |ch, i| {
            if (name_u16[i] != ch) {
                eq = false;
                break;
            }
        }
        if (eq) return e.id;
    }
    return null;
}

/// Rewrite non-overridden pure non-GC math/vector `Op.call_host` builtins to `OP_FASTCALL_BUILTIN`.
/// Runtime checks `vm.host_fn_hook == null` before executing zero-frame inline.
pub fn finalizeFastCalls(functions: []bc.VerifiedFunction, const_pool_str: []const []const u16) void {
    if (const_pool_str.len == 0) return;
    for (functions) |*f| {
        if (!f.predecoded.has_inst8) continue;
        const inst8_mut = @constCast(f.predecoded.inst8_stream);
        const s16_slice = f.predecoded.fused_stream;
        for (inst8_mut, 0..) |*inst8_p, pc| {
            const s16 = s16_slice[pc];
            if (s16.op != @intFromEnum(bc.Op.call_host)) continue;
            if (s16.imm32 < 0) continue;
            const sidx: usize = @intCast(s16.imm32);
            if (sidx >= const_pool_str.len) continue;
            if (matchFastCallBuiltin(const_pool_str[sidx], s16.b)) |fc_id| {
                inst8_p.op = regtypes.OP_FASTCALL_BUILTIN;
                inst8_p.imm32 = @intFromEnum(fc_id);
            }
        }
    }
}

/// Cross-function `Inst8` finalization (runs once all functions have built `predecoded`):
///   1. Pre-biases `call_vtable` `Inst8.imm32` to the global `vtable_ic_idx` (zero `side16` load).
///   2. Rewrites eligible intra-module pure-scalar `call_direct`/`call_method`/`call_hot` sites to
///      `OP_CALL_INTRA_SCALAR_FAST` (keeping `CALL_IMM_OVERLAP_BIT` in bit 30 and `side16` intact).
pub fn finalizeInst8CrossFnHints(functions: []bc.VerifiedFunction) void {
    // 0. Bounded predecode callee flattening + same-object `field_get` CSE before
    //    `can_elide_active_frame` fixed point and `OP_CALL_INTRA_SCALAR_FAST` rewriting.
    flattenEligibleCalleesAndCse(functions) catch {};

    // 1. Fixed-point soundness proof for `can_elide_active_frame`:
    //    `opMayWriteManagedRefStatic` excludes `call_direct`/`call_hot`/`call_host`/`host_call`,
    //    so a pure-looking wrapper calling a ref-returning function MUST keep an `ActiveRegFrame`
    //    for `promoteSlotToRef` (never `NO_ACTIVE_FRAME`).
    for (functions) |*f| {
        var ok = f.predecoded.is_pure_scalar_frame and f.predecoded.vreg_stride == 0;
        if (ok) {
            for (f.unfused_ops) |uins| {
                const u_op: bc.Op = @enumFromInt(uins.op);
                switch (u_op) {
                    .call_host, .host_call, .call_indirect, .call_vtable, .call_method, .byte_view_new => {
                        ok = false;
                        break;
                    },
                    .call_direct, .call_hot => {
                        if (uins.imm32 < 0 or @as(usize, @intCast(uins.imm32)) >= functions.len) {
                            ok = false;
                            break;
                        }
                    },
                    else => {},
                }
            }
        }
        f.predecoded.can_elide_active_frame = ok;
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (functions) |*f| {
            if (!f.predecoded.can_elide_active_frame) continue;
            for (f.unfused_ops) |uins| {
                const u_op: bc.Op = @enumFromInt(uins.op);
                if (u_op == .call_direct or u_op == .call_hot) {
                    const tidx: usize = @intCast(uins.imm32);
                    if (!functions[tidx].predecoded.can_elide_active_frame) {
                        f.predecoded.can_elide_active_frame = false;
                        changed = true;
                        break;
                    }
                }
            }
        }
    }

    var running_ic_base: u32 = 0;
    for (functions) |*f| {
        const fn_ic_base = running_ic_base;
        running_ic_base +|= f.predecoded.vtable_ic_count;
        if (f.reg_count > 255) f.predecoded.has_inst8 = false;
        if (!f.predecoded.has_inst8) continue;
        const inst8_mut = @constCast(f.predecoded.inst8_stream);
        const s16_slice = f.predecoded.fused_stream;
        for (inst8_mut, 0..) |*inst8_p, pc| {
            const s16 = s16_slice[pc];
            switch (s16.op) {
                @intFromEnum(bc.Op.call_vtable) => {
                    const g_idx: u32 = fn_ic_base +| s16.extra;
                    if (g_idx <= 0x7FFF_FFFF) {
                        inst8_p.imm32 = @bitCast(g_idx);
                    }
                },
                @intFromEnum(bc.Op.call_direct),
                @intFromEnum(bc.Op.call_method),
                @intFromEnum(bc.Op.call_hot),
                => {
                    if (s16.imm32 >= 0 and @as(usize, @intCast(s16.imm32)) < functions.len) {
                        const callee = &functions[@intCast(s16.imm32)];
                        if (callee.predecoded.can_elide_active_frame and
                            callee.predecoded.has_inst8 and
                            !callee.predecoded.has_uninit_nonparam_scalars and
                            !callee.predecoded.has_tile_program and
                            s16.b == callee.param_count and
                            !fnHasByteViewNew(callee.unfused_ops))
                        {
                            inst8_p.op = regtypes.OP_CALL_INTRA_SCALAR_FAST;
                        }
                    }
                },
                else => {},
            }
        }
    }
}

/// Sound proof that `reg` is dead along all reachable paths from BOTH `pc_a` and `pc_b`.
pub fn isRegDeadAtBoth(
    allocator: std.mem.Allocator,
    ops: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    pc_a: usize,
    pc_b: usize,
    reg: u16,
) bc.VerifyError!bool {
    if (!try isRegDeadAfter(allocator, ops, handlers, pc_a, reg)) return false;
    return isRegDeadAfter(allocator, ops, handlers, pc_b, reg);
}

// ============================================================================
// Track C2: 3D Transform Chain `vregs[]` Macro-Fusion & `const_f64 -> f32` Fold
// ============================================================================

inline fn isMovOpCode(op: u8) bool {
    return op == @intFromEnum(bc.Op.mov) or op == regtypes.OP_MOV_SS;
}

inline fn isConstF64OpCode(op: u8) bool {
    return op == @intFromEnum(bc.Op.const_f64) or op == regtypes.OP_CONST_F64_SS;
}

inline fn isVecOpWith(ins: PredecodedInst, base_op: u8, kind: u8) bool {
    if (ins.op != @intFromEnum(bc.Op.vec_op)) return false;
    const oc: u32 = @bitCast(ins.imm32);
    return @as(u8, @truncate(oc & 0xFF)) == base_op and @as(u8, @truncate((oc >> 8) & 0xFF)) == kind;
}

inline fn isVecFieldGetWith(ins: PredecodedInst, kind: u8, lane: u16) bool {
    return ins.op == @intFromEnum(bc.Op.vec_field_get) and
        @as(u32, @bitCast(ins.imm32)) == kind and
        ins.b == lane;
}

inline fn isConvToF32(ins: PredecodedInst) bool {
    return ins.op == @intFromEnum(bc.Op.conv_scalar) and ins.imm32 == @intFromEnum(bc.ConvCode.checked_to_f32);
}

inline fn anyBlockLeader(blocks: []const BlockMeta, start: usize, end: usize) bool {
    var k = start;
    while (k < end) : (k += 1) {
        if ((blocks[k].end_pc & 0x8000) != 0) return true;
    }
    return false;
}

inline fn sumPhysCost(fused: []const PredecodedInst, start: usize, end: usize) u32 {
    var s: u32 = 0;
    var k = start;
    while (k < end) : (k += 1) s += fused[k].phys_cost;
    return s;
}

inline fn origEndOfRange(meta: []const ColdInstMeta, end_fi: usize) usize {
    if (end_fi == 0) return 0;
    const m = meta[end_fi - 1];
    return @as(usize, m.orig_pc) + @as(usize, m.sub_op_count);
}

inline fn resolveAliasMov(map_dst: []const u16, map_src: []const u16, reg: u16) u16 {
    var i: usize = map_dst.len;
    while (i > 0) {
        i -= 1;
        if (map_dst[i] == reg) return map_src[i];
    }
    return reg;
}

inline fn isRegWrittenInSlice(fused: []const PredecodedInst, start: usize, end: usize, reg: u16) bool {
    var k = start;
    while (k < end) : (k += 1) {
        const ins = fused[k];
        if (ins.dst == reg) return true;
    }
    return false;
}

inline fn tempDeadOrOverwritten(
    allocator: std.mem.Allocator,
    unfused: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    orig_end: usize,
    temp_reg: u16,
    final_dst: u16,
) bc.VerifyError!bool {
    if (temp_reg == final_dst) return true;
    return isRegDeadAfter(allocator, unfused, handlers, orig_end, temp_reg);
}

inline fn compactVregOf(vreg_map: []const u16, reg: u16) ?u8 {
    if (reg >= vreg_map.len) return null;
    const v = vreg_map[reg];
    if (v == NO_VREG or v >= 255) return null;
    return @truncate(v);
}

const VecChainMatch = struct {
    fc_id: u8,
    end_fi: usize,
    desc: VecChainDesc,
    hoist_fi: ?usize = null,
};

fn collectMovs(fused: []const PredecodedInst, blocks: []const BlockMeta, start: usize, max_movs: usize, dsts: []u16, srcs: []u16) struct { next: usize, count: usize } {
    var cur = start;
    var cnt: usize = 0;
    while (cnt < max_movs and cur < fused.len) {
        if (cur > start and (blocks[cur].end_pc & 0x8000) != 0) break;
        const ins = fused[cur];
        if (!isMovOpCode(ins.op)) break;
        if (ins.dst >= 255 or ins.a >= 255) break;
        dsts[cnt] = ins.dst;
        srcs[cnt] = ins.a;
        cnt += 1;
        cur += 1;
    }
    return .{ .next = cur, .count = cnt };
}

fn matchQuatRotTrsMul(
    allocator: std.mem.Allocator,
    unfused: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    fused: []const PredecodedInst,
    blocks: []const BlockMeta,
    meta: []const ColdInstMeta,
    vreg_map: []const u16,
    fi: usize,
) bc.VerifyError!?VecChainMatch {
    var tmp_dsts: [24]u16 = undefined;
    var tmp_cnt: usize = 0;

    var q_md: [2]u16 = undefined;
    var q_ms: [2]u16 = undefined;
    const qm = collectMovs(fused, blocks, fi, 2, &q_md, &q_ms);
    if (qm.next >= fused.len) return null;
    if (qm.next > fi and (blocks[qm.next].end_pc & 0x8000) != 0) return null;
    const qr_ins = fused[qm.next];
    if (!isVecOpWith(qr_ins, vec_math.VEC_OP_QUAT_ROTATE_VEC3, vec_math.VEC_KIND_QUATF) or qr_ins.b != 2) return null;
    if (qr_ins.dst >= 255 or qr_ins.a >= 255 or qr_ins.a + 1 >= 255) return null;
    const q_reg = resolveAliasMov(q_md[0..qm.count], q_ms[0..qm.count], qr_ins.a);
    const local_pos_reg = resolveAliasMov(q_md[0..qm.count], q_ms[0..qm.count], qr_ins.a + 1);
    if (q_reg >= 255 or local_pos_reg >= 255) return null;
    for (0..qm.count) |i| {
        if (tmp_cnt < tmp_dsts.len) { tmp_dsts[tmp_cnt] = q_md[i]; tmp_cnt += 1; }
    }
    const pos_dst = qr_ins.dst;
    var cur = qm.next + 1;

    // Optional inline scale construction: `[conv_scalar | const_f64 | mov]* + vec3f(sx, sy, sz)`
    var s_is_vec_reg = true;
    var sx_reg: u16 = 0xFFFF;
    var sy_reg: u16 = 0xFFFF;
    var sz_reg: u16 = 0xFFFF;
    var scale_dst: u16 = 0xFFFF;
    var need_chk_f64 = false;
    var hoist_fi: ?usize = null;
    var hoist_dst: u16 = 0xFFFF;

    {
        var sc_cur = cur;
        var s_md: [8]u16 = undefined;
        var s_ms: [8]u16 = undefined;
        var s_m_cnt: usize = 0;
        var s_cd: [6]u16 = undefined;
        var s_cs: [6]u16 = undefined;
        var s_c_cnt: usize = 0;
        var sc_tmps: [10]u16 = undefined;
        var sc_tmp_cnt: usize = 0;
        var sc_hoist: ?usize = null;
        var sc_hoist_dst: u16 = 0xFFFF;
        var steps: usize = 0;
        while (sc_cur < fused.len and steps < 10) : (steps += 1) {
            if ((blocks[sc_cur].end_pc & 0x8000) != 0) break;
            const si = fused[sc_cur];
            if (isMovOpCode(si.op)) {
                if (s_m_cnt >= s_md.len or si.dst >= 255 or si.a >= 255) break;
                s_md[s_m_cnt] = si.dst;
                s_ms[s_m_cnt] = si.a;
                s_m_cnt += 1;
                if (sc_tmp_cnt < sc_tmps.len) { sc_tmps[sc_tmp_cnt] = si.dst; sc_tmp_cnt += 1; }
                sc_cur += 1;
                continue;
            }
            if (isConvToF32(si)) {
                if (s_c_cnt >= s_cd.len or si.dst >= 255 or si.a >= 255) break;
                s_cd[s_c_cnt] = si.dst;
                s_cs[s_c_cnt] = si.a;
                s_c_cnt += 1;
                if (sc_tmp_cnt < sc_tmps.len) { sc_tmps[sc_tmp_cnt] = si.dst; sc_tmp_cnt += 1; }
                sc_cur += 1;
                continue;
            }
            if (isConstF64OpCode(si.op) and sc_hoist == null and si.dst < 255) {
                sc_hoist = sc_cur;
                sc_hoist_dst = si.dst;
                sc_cur += 1;
                continue;
            }
            if (isVecOpWith(si, vec_math.VEC_OP_VEC3F, vec_math.VEC_KIND_VEC3F) and si.b == 3 and si.dst < 255 and si.a + 2 < 255) {
                const raw0 = resolveAliasMov(s_md[0..s_m_cnt], s_ms[0..s_m_cnt], si.a);
                const raw1 = resolveAliasMov(s_md[0..s_m_cnt], s_ms[0..s_m_cnt], si.a + 1);
                const raw2 = resolveAliasMov(s_md[0..s_m_cnt], s_ms[0..s_m_cnt], si.a + 2);
                const r0 = resolveAliasMov(s_cd[0..s_c_cnt], s_cs[0..s_c_cnt], raw0);
                const r1 = resolveAliasMov(s_cd[0..s_c_cnt], s_cs[0..s_c_cnt], raw1);
                const r2 = resolveAliasMov(s_cd[0..s_c_cnt], s_cs[0..s_c_cnt], raw2);
                const used_conv = (r0 != raw0) or (r1 != raw1) or (r2 != raw2);
                if (r0 < 255 and r1 < 255 and r2 < 255) {
                    const clobbered_src =
                        (sc_hoist_dst != r0 and isRegWrittenInSlice(fused, cur, sc_cur, r0)) or
                        (sc_hoist_dst != r1 and isRegWrittenInSlice(fused, cur, sc_cur, r1)) or
                        (sc_hoist_dst != r2 and isRegWrittenInSlice(fused, cur, sc_cur, r2));
                    const hoist_safe = sc_hoist == null or (sc_hoist_dst != q_reg and sc_hoist_dst != local_pos_reg and sc_hoist_dst != pos_dst and
                        !isRegWrittenInSlice(fused, sc_hoist.? + 1, sc_cur, sc_hoist_dst));
                    if (!clobbered_src and hoist_safe) {
                        s_is_vec_reg = false;
                        sx_reg = r0;
                        sy_reg = r1;
                        sz_reg = r2;
                        scale_dst = si.dst;
                        need_chk_f64 = used_conv;
                        hoist_fi = sc_hoist;
                        hoist_dst = sc_hoist_dst;
                        for (0..sc_tmp_cnt) |i| {
                            if (tmp_cnt < tmp_dsts.len) { tmp_dsts[tmp_cnt] = sc_tmps[i]; tmp_cnt += 1; }
                        }
                        if (tmp_cnt < tmp_dsts.len) { tmp_dsts[tmp_cnt] = scale_dst; tmp_cnt += 1; }
                        cur = sc_cur + 1;
                    }
                }
            }
            break;
        }
    }

    var t_md: [3]u16 = undefined;
    var t_ms: [3]u16 = undefined;
    const tm = collectMovs(fused, blocks, cur, 3, &t_md, &t_ms);
    if (tm.next >= fused.len or (blocks[tm.next].end_pc & 0x8000) != 0) return null;
    const trs_ins = fused[tm.next];
    if (!isVecOpWith(trs_ins, vec_math.VEC_OP_MAT4F_TRS, vec_math.VEC_KIND_MAT4F) or trs_ins.b != 3) return null;
    if (trs_ins.dst >= 255 or trs_ins.a + 2 >= 255) return null;
    const trs_t = resolveAliasMov(t_md[0..tm.count], t_ms[0..tm.count], trs_ins.a);
    const trs_q = resolveAliasMov(t_md[0..tm.count], t_ms[0..tm.count], trs_ins.a + 1);
    const trs_s = resolveAliasMov(t_md[0..tm.count], t_ms[0..tm.count], trs_ins.a + 2);
    if (trs_t != pos_dst or trs_q != q_reg) return null;
    if (!s_is_vec_reg) {
        if (trs_s != scale_dst) return null;
    } else {
        if (trs_s >= 255 or isRegWrittenInSlice(fused, qm.next, tm.next, trs_s)) return null;
        sx_reg = trs_s;
    }
    if (isRegWrittenInSlice(fused, qm.next, tm.next, q_reg)) return null;
    for (0..tm.count) |i| {
        if (tmp_cnt < tmp_dsts.len) { tmp_dsts[tmp_cnt] = t_md[i]; tmp_cnt += 1; }
    }
    const local_dst = trs_ins.dst;
    const after_trs = tm.next + 1;

    var m_md: [2]u16 = undefined;
    var m_ms: [2]u16 = undefined;
    const mm = collectMovs(fused, blocks, after_trs, 2, &m_md, &m_ms);
    if (mm.next >= fused.len or (blocks[mm.next].end_pc & 0x8000) != 0) return null;
    const mul_ins = fused[mm.next];
    if (!isVecOpWith(mul_ins, vec_math.VEC_OP_MAT4_MUL, vec_math.VEC_KIND_MAT4F) or mul_ins.b != 2) return null;
    if (mul_ins.dst >= 255 or mul_ins.a + 1 >= 255) return null;
    const parent_reg = resolveAliasMov(m_md[0..mm.count], m_ms[0..mm.count], mul_ins.a);
    const rhs_mat = resolveAliasMov(m_md[0..mm.count], m_ms[0..mm.count], mul_ins.a + 1);
    if (rhs_mat != local_dst or parent_reg >= 255) return null;
    if (isRegWrittenInSlice(fused, qm.next, mm.next, parent_reg)) return null;
    if (hoist_fi != null and (hoist_dst == parent_reg or hoist_dst == mul_ins.dst or hoist_dst == local_dst)) return null;
    for (0..mm.count) |i| {
        if (tmp_cnt < tmp_dsts.len) { tmp_dsts[tmp_cnt] = m_md[i]; tmp_cnt += 1; }
    }
    const world_dst = mul_ins.dst;
    const world_vreg = compactVregOf(vreg_map, world_dst) orelse return null;
    const end_fi = mm.next + 1;
    if (anyBlockLeader(blocks, fi + 1, end_fi)) return null;
    const orig_end = origEndOfRange(meta, end_fi);
    for (tmp_dsts[0..tmp_cnt]) |tr| {
        if (!try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, tr, world_dst)) return null;
    }

    var aux0: u8 = 0xFF;
    var aux0_vreg: u8 = 0xFF;
    if (pos_dst != world_dst and !try isRegDeadAfter(allocator, unfused, handlers, orig_end, pos_dst)) {
        aux0_vreg = compactVregOf(vreg_map, pos_dst) orelse return null;
        aux0 = @truncate(pos_dst);
    }
    var aux1: u8 = 0xFF;
    var aux1_vreg: u8 = 0xFF;
    if (local_dst != world_dst and !try isRegDeadAfter(allocator, unfused, handlers, orig_end, local_dst)) {
        aux1_vreg = compactVregOf(vreg_map, local_dst) orelse return null;
        aux1 = @truncate(local_dst);
    }
    if (hoist_fi != null and hoist_dst != 0xFFFF and !try isRegDeadAfter(allocator, unfused, handlers, orig_end, hoist_dst)) {
        // Keep hoisted const_f64 before the fused op when live after `world_dst`.
    } else {
        // Hoisted const_f64 is dead after `world_dst`; keep it hoisted only if needed as a scale source.
        if (hoist_fi != null and hoist_dst != sx_reg and hoist_dst != sy_reg and hoist_dst != sz_reg) {
            hoist_fi = null;
        }
    }
    if (sumPhysCost(fused, fi, end_fi) > 255) return null;

    return .{
        .fc_id = FC_QUAT_ROT_TRS_MUL,
        .end_fi = end_fi,
        .hoist_fi = hoist_fi,
        .desc = .{
            .dst = @truncate(world_dst),
            .dst_vreg = world_vreg,
            .r0 = @truncate(parent_reg),
            .r1 = @truncate(q_reg),
            .r2 = @truncate(local_pos_reg),
            .r3 = @truncate(sx_reg),
            .r4 = if (s_is_vec_reg) 0xFF else @truncate(sy_reg),
            .r5 = if (s_is_vec_reg) 0xFF else @truncate(sz_reg),
            .aux0 = aux0,
            .aux0_vreg = aux0_vreg,
            .aux1 = aux1,
            .aux1_vreg = aux1_vreg,
            .flags = (if (s_is_vec_reg) @as(u8, 1) else 0) | (if (need_chk_f64) @as(u8, 2) else 0),
        },
    };
}

fn matchTrsMat4Mul(
    allocator: std.mem.Allocator,
    unfused: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    fused: []const PredecodedInst,
    blocks: []const BlockMeta,
    meta: []const ColdInstMeta,
    vreg_map: []const u16,
    fi: usize,
) bc.VerifyError!?VecChainMatch {
    var t_md: [3]u16 = undefined;
    var t_ms: [3]u16 = undefined;
    const tm = collectMovs(fused, blocks, fi, 3, &t_md, &t_ms);
    if (tm.next >= fused.len or (tm.next > fi and (blocks[tm.next].end_pc & 0x8000) != 0)) return null;
    const trs_ins = fused[tm.next];
    if (!isVecOpWith(trs_ins, vec_math.VEC_OP_MAT4F_TRS, vec_math.VEC_KIND_MAT4F) or trs_ins.b != 3) return null;
    if (trs_ins.dst >= 255 or trs_ins.a + 2 >= 255) return null;
    const t_reg = resolveAliasMov(t_md[0..tm.count], t_ms[0..tm.count], trs_ins.a);
    const q_reg = resolveAliasMov(t_md[0..tm.count], t_ms[0..tm.count], trs_ins.a + 1);
    const s_reg = resolveAliasMov(t_md[0..tm.count], t_ms[0..tm.count], trs_ins.a + 2);
    if (t_reg >= 255 or q_reg >= 255 or s_reg >= 255) return null;

    var m_md: [2]u16 = undefined;
    var m_ms: [2]u16 = undefined;
    const mm = collectMovs(fused, blocks, tm.next + 1, 2, &m_md, &m_ms);
    if (mm.next >= fused.len or (blocks[mm.next].end_pc & 0x8000) != 0) return null;
    const mul_ins = fused[mm.next];
    if (!isVecOpWith(mul_ins, vec_math.VEC_OP_MAT4_MUL, vec_math.VEC_KIND_MAT4F) or mul_ins.b != 2) return null;
    if (mul_ins.dst >= 255 or mul_ins.a + 1 >= 255) return null;
    const parent_reg = resolveAliasMov(m_md[0..mm.count], m_ms[0..mm.count], mul_ins.a);
    const local_in = resolveAliasMov(m_md[0..mm.count], m_ms[0..mm.count], mul_ins.a + 1);
    if (local_in != trs_ins.dst or parent_reg >= 255) return null;
    if (isRegWrittenInSlice(fused, fi, mm.next, parent_reg)) return null;
    const world_vreg = compactVregOf(vreg_map, mul_ins.dst) orelse return null;
    const end_fi = mm.next + 1;
    if (anyBlockLeader(blocks, fi + 1, end_fi)) return null;
    const orig_end = origEndOfRange(meta, end_fi);
    for (t_md[0..tm.count]) |tr| if (!try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, tr, mul_ins.dst)) return null;
    for (m_md[0..mm.count]) |tr| if (!try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, tr, mul_ins.dst)) return null;

    var aux1: u8 = 0xFF;
    var aux1_vreg: u8 = 0xFF;
    if (trs_ins.dst != mul_ins.dst and !try isRegDeadAfter(allocator, unfused, handlers, orig_end, trs_ins.dst)) {
        aux1_vreg = compactVregOf(vreg_map, trs_ins.dst) orelse return null;
        aux1 = @truncate(trs_ins.dst);
    }
    if (sumPhysCost(fused, fi, end_fi) > 255) return null;
    return .{
        .fc_id = FC_TRS_MAT4_MUL,
        .end_fi = end_fi,
        .desc = .{
            .dst = @truncate(mul_ins.dst),
            .dst_vreg = world_vreg,
            .r0 = @truncate(parent_reg),
            .r1 = @truncate(q_reg),
            .r2 = @truncate(t_reg),
            .r3 = @truncate(s_reg),
            .aux1 = aux1,
            .aux1_vreg = aux1_vreg,
        },
    };
}

fn matchMat4XformV3w(
    allocator: std.mem.Allocator,
    unfused: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    fused: []const PredecodedInst,
    blocks: []const BlockMeta,
    meta: []const ColdInstMeta,
    vreg_map: []const u16,
    fi: usize,
) bc.VerifyError!?VecChainMatch {
    if (fi + 5 >= fused.len) return null;
    const g0 = fused[fi];
    const g1 = fused[fi + 1];
    const g2 = fused[fi + 2];
    if (!isVecFieldGetWith(g0, vec_math.VEC_KIND_VEC3F, 0)) return null;
    if (!isVecFieldGetWith(g1, vec_math.VEC_KIND_VEC3F, 1) or g1.a != g0.a) return null;
    if (!isVecFieldGetWith(g2, vec_math.VEC_KIND_VEC3F, 2) or g2.a != g0.a) return null;
    if (g0.a >= 255) return null;
    const v3_reg = g0.a;
    var cur = fi + 3;
    var tmp_dsts: [16]u16 = undefined;
    var tmp_cnt: usize = 3;
    tmp_dsts[0] = g0.dst;
    tmp_dsts[1] = g1.dst;
    tmp_dsts[2] = g2.dst;

    var w_cd: [2]u16 = undefined;
    var w_cs: [2]u16 = undefined;
    var w_cc: usize = 0;
    var w_md: [4]u16 = undefined;
    var w_ms: [4]u16 = undefined;
    var w_mc: usize = 0;
    var steps: usize = 0;
    while (cur < fused.len and steps < 6) : (steps += 1) {
        if ((blocks[cur].end_pc & 0x8000) != 0) break;
        const si = fused[cur];
        if (isConvToF32(si) and w_cc < w_cd.len and si.dst < 255 and si.a < 255) {
            w_cd[w_cc] = si.dst;
            w_cs[w_cc] = si.a;
            w_cc += 1;
            if (tmp_cnt < tmp_dsts.len) { tmp_dsts[tmp_cnt] = si.dst; tmp_cnt += 1; }
            cur += 1;
        } else if (isMovOpCode(si.op) and w_mc < w_md.len and si.dst < 255 and si.a < 255) {
            w_md[w_mc] = si.dst;
            w_ms[w_mc] = si.a;
            w_mc += 1;
            if (tmp_cnt < tmp_dsts.len) { tmp_dsts[tmp_cnt] = si.dst; tmp_cnt += 1; }
            cur += 1;
        } else break;
    }
    if (cur >= fused.len or (blocks[cur].end_pc & 0x8000) != 0) return null;
    const v4_ins = fused[cur];
    if (!isVecOpWith(v4_ins, vec_math.VEC_OP_VEC4F, vec_math.VEC_KIND_VEC4F) or v4_ins.b != 4 or v4_ins.dst >= 255 or v4_ins.a + 3 >= 255) return null;
    if (resolveAliasMov(w_md[0..w_mc], w_ms[0..w_mc], v4_ins.a + 0) != g0.dst) return null;
    if (resolveAliasMov(w_md[0..w_mc], w_ms[0..w_mc], v4_ins.a + 1) != g1.dst) return null;
    if (resolveAliasMov(w_md[0..w_mc], w_ms[0..w_mc], v4_ins.a + 2) != g2.dst) return null;
    const w_raw = resolveAliasMov(w_md[0..w_mc], w_ms[0..w_mc], v4_ins.a + 3);
    const w_reg = resolveAliasMov(w_cd[0..w_cc], w_cs[0..w_cc], w_raw);
    if (w_reg >= 255) return null;
    const need_chk_f64 = (w_reg != w_raw);
    if (tmp_cnt < tmp_dsts.len) { tmp_dsts[tmp_cnt] = v4_ins.dst; tmp_cnt += 1; }
    const v4_dst = v4_ins.dst;
    cur += 1;

    var x_md: [2]u16 = undefined;
    var x_ms: [2]u16 = undefined;
    const xm = collectMovs(fused, blocks, cur, 2, &x_md, &x_ms);
    if (xm.next >= fused.len or (blocks[xm.next].end_pc & 0x8000) != 0) return null;
    const xf_ins = fused[xm.next];
    if (!isVecOpWith(xf_ins, vec_math.VEC_OP_MAT4_TRANSFORM_VEC4, vec_math.VEC_KIND_MAT4F) or xf_ins.b != 2) return null;
    if (xf_ins.dst >= 255 or xf_ins.a + 1 >= 255) return null;
    const m_reg = resolveAliasMov(x_md[0..xm.count], x_ms[0..xm.count], xf_ins.a);
    const xf_v4 = resolveAliasMov(x_md[0..xm.count], x_ms[0..xm.count], xf_ins.a + 1);
    if (xf_v4 != v4_dst or m_reg >= 255) return null;
    if (isRegWrittenInSlice(fused, fi, xm.next, m_reg)) return null;
    for (0..xm.count) |i| {
        if (tmp_cnt < tmp_dsts.len) { tmp_dsts[tmp_cnt] = x_md[i]; tmp_cnt += 1; }
    }
    const p4_dst = xf_ins.dst;
    const after_xf = xm.next + 1;

    // Try extending with `vec3f(p4.xyz) + vecAdd(acc, _)` -> `FC_MAT4_XFORM_V3W_ADD`!
    if (after_xf + 4 < fused.len and !anyBlockLeader(blocks, after_xf, after_xf + 3)) {
        const p0 = fused[after_xf];
        const p1 = fused[after_xf + 1];
        const p2 = fused[after_xf + 2];
        if (isVecFieldGetWith(p0, vec_math.VEC_KIND_VEC4F, 0) and p0.a == p4_dst and
            isVecFieldGetWith(p1, vec_math.VEC_KIND_VEC4F, 1) and p1.a == p4_dst and
            isVecFieldGetWith(p2, vec_math.VEC_KIND_VEC4F, 2) and p2.a == p4_dst)
        {
            var p3_md: [3]u16 = undefined;
            var p3_ms: [3]u16 = undefined;
            const p3m = collectMovs(fused, blocks, after_xf + 3, 3, &p3_md, &p3_ms);
            if (p3m.next < fused.len and (blocks[p3m.next].end_pc & 0x8000) == 0) {
                const p3_ins = fused[p3m.next];
                if (isVecOpWith(p3_ins, vec_math.VEC_OP_VEC3F, vec_math.VEC_KIND_VEC3F) and p3_ins.b == 3 and p3_ins.dst < 255 and p3_ins.a + 2 < 255 and
                    resolveAliasMov(p3_md[0..p3m.count], p3_ms[0..p3m.count], p3_ins.a + 0) == p0.dst and
                    resolveAliasMov(p3_md[0..p3m.count], p3_ms[0..p3m.count], p3_ins.a + 1) == p1.dst and
                    resolveAliasMov(p3_md[0..p3m.count], p3_ms[0..p3m.count], p3_ins.a + 2) == p2.dst)
                {
                    var a_md: [2]u16 = undefined;
                    var a_ms: [2]u16 = undefined;
                    const am = collectMovs(fused, blocks, p3m.next + 1, 2, &a_md, &a_ms);
                    if (am.next < fused.len and (blocks[am.next].end_pc & 0x8000) == 0) {
                        const add_ins = fused[am.next];
                        if (isVecOpWith(add_ins, vec_math.VEC_OP_ADD, vec_math.VEC_KIND_VEC3F) and add_ins.b == 2 and add_ins.dst < 255 and add_ins.a + 1 < 255) {
                            const aa0 = resolveAliasMov(a_md[0..am.count], a_ms[0..am.count], add_ins.a);
                            const aa1 = resolveAliasMov(a_md[0..am.count], a_ms[0..am.count], add_ins.a + 1);
                            const acc_in: u16 = if (aa1 == p3_ins.dst) aa0 else if (aa0 == p3_ins.dst) aa1 else 0xFFFF;
                            if (acc_in < 255 and !isRegWrittenInSlice(fused, fi, am.next, acc_in)) {
                                const acc_dst = add_ins.dst;
                                if (compactVregOf(vreg_map, acc_dst)) |acc_vreg| {
                                    const end_fi = am.next + 1;
                                    if (!anyBlockLeader(blocks, fi + 1, end_fi)) {
                                        const orig_end = origEndOfRange(meta, end_fi);
                                        var all_ok = true;
                                        for (tmp_dsts[0..tmp_cnt]) |tr| {
                                            if (!try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, tr, acc_dst)) { all_ok = false; break; }
                                        }
                                        if (all_ok) all_ok = try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, p0.dst, acc_dst);
                                        if (all_ok) all_ok = try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, p1.dst, acc_dst);
                                        if (all_ok) all_ok = try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, p2.dst, acc_dst);
                                        if (all_ok) all_ok = try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, p3_ins.dst, acc_dst);
                                        if (all_ok) for (p3_md[0..p3m.count]) |tr| {
                                            if (!try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, tr, acc_dst)) { all_ok = false; break; }
                                        };
                                        if (all_ok) for (a_md[0..am.count]) |tr| {
                                            if (!try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, tr, acc_dst)) { all_ok = false; break; }
                                        };
                                        if (all_ok and sumPhysCost(fused, fi, end_fi) <= 255) {
                                            var aux0: u8 = 0xFF;
                                            var aux0_vreg: u8 = 0xFF;
                                            if (p4_dst != acc_dst and !try isRegDeadAfter(allocator, unfused, handlers, orig_end, p4_dst)) {
                                                if (compactVregOf(vreg_map, p4_dst)) |pv| {
                                                    aux0 = @truncate(p4_dst);
                                                    aux0_vreg = pv;
                                                } else {
                                                    all_ok = false;
                                                }
                                            }
                                            if (all_ok) return .{
                                                .fc_id = FC_MAT4_XFORM_V3W_ADD,
                                                .end_fi = end_fi,
                                                .desc = .{
                                                    .dst = @truncate(acc_dst),
                                                    .dst_vreg = acc_vreg,
                                                    .r0 = @truncate(m_reg),
                                                    .r1 = @truncate(v3_reg),
                                                    .r2 = @truncate(acc_in),
                                                    .r3 = @truncate(w_reg),
                                                    .aux0 = aux0,
                                                    .aux0_vreg = aux0_vreg,
                                                    .flags = if (need_chk_f64) 2 else 0,
                                                },
                                            };
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    const p4_vreg = compactVregOf(vreg_map, p4_dst) orelse return null;
    if (anyBlockLeader(blocks, fi + 1, after_xf)) return null;
    const orig_end = origEndOfRange(meta, after_xf);
    for (tmp_dsts[0..tmp_cnt]) |tr| if (!try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, tr, p4_dst)) return null;
    if (sumPhysCost(fused, fi, after_xf) > 255) return null;
    return .{
        .fc_id = FC_MAT4_XFORM_V3W,
        .end_fi = after_xf,
        .desc = .{
            .dst = @truncate(p4_dst),
            .dst_vreg = p4_vreg,
            .r0 = @truncate(m_reg),
            .r1 = @truncate(v3_reg),
            .r3 = @truncate(w_reg),
            .flags = if (need_chk_f64) 2 else 0,
        },
    };
}

fn matchQuatRotV3Add(
    allocator: std.mem.Allocator,
    unfused: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    fused: []const PredecodedInst,
    blocks: []const BlockMeta,
    meta: []const ColdInstMeta,
    vreg_map: []const u16,
    fi: usize,
) bc.VerifyError!?VecChainMatch {
    var q_md: [2]u16 = undefined;
    var q_ms: [2]u16 = undefined;
    const qm = collectMovs(fused, blocks, fi, 2, &q_md, &q_ms);
    if (qm.next >= fused.len or (qm.next > fi and (blocks[qm.next].end_pc & 0x8000) != 0)) return null;
    const qr_ins = fused[qm.next];
    if (!isVecOpWith(qr_ins, vec_math.VEC_OP_QUAT_ROTATE_VEC3, vec_math.VEC_KIND_QUATF) or qr_ins.b != 2) return null;
    if (qr_ins.dst >= 255 or qr_ins.a + 1 >= 255) return null;
    const q_reg = resolveAliasMov(q_md[0..qm.count], q_ms[0..qm.count], qr_ins.a);
    const v3_reg = resolveAliasMov(q_md[0..qm.count], q_ms[0..qm.count], qr_ins.a + 1);
    if (q_reg >= 255 or v3_reg >= 255) return null;

    var a_md: [2]u16 = undefined;
    var a_ms: [2]u16 = undefined;
    const am = collectMovs(fused, blocks, qm.next + 1, 2, &a_md, &a_ms);
    if (am.next >= fused.len or (blocks[am.next].end_pc & 0x8000) != 0) return null;
    const add_ins = fused[am.next];
    if (!isVecOpWith(add_ins, vec_math.VEC_OP_ADD, vec_math.VEC_KIND_VEC3F) or add_ins.b != 2 or add_ins.dst >= 255 or add_ins.a + 1 >= 255) return null;
    const aa0 = resolveAliasMov(a_md[0..am.count], a_ms[0..am.count], add_ins.a);
    const aa1 = resolveAliasMov(a_md[0..am.count], a_ms[0..am.count], add_ins.a + 1);
    const acc_in: u16 = if (aa1 == qr_ins.dst) aa0 else if (aa0 == qr_ins.dst) aa1 else return null;
    if (acc_in >= 255 or isRegWrittenInSlice(fused, fi, am.next, acc_in)) return null;
    const acc_vreg = compactVregOf(vreg_map, add_ins.dst) orelse return null;
    const end_fi = am.next + 1;
    if (anyBlockLeader(blocks, fi + 1, end_fi)) return null;
    const orig_end = origEndOfRange(meta, end_fi);
    for (q_md[0..qm.count]) |tr| if (!try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, tr, add_ins.dst)) return null;
    for (a_md[0..am.count]) |tr| if (!try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, tr, add_ins.dst)) return null;

    var aux0: u8 = 0xFF;
    var aux0_vreg: u8 = 0xFF;
    if (qr_ins.dst != add_ins.dst and !try isRegDeadAfter(allocator, unfused, handlers, orig_end, qr_ins.dst)) {
        aux0_vreg = compactVregOf(vreg_map, qr_ins.dst) orelse return null;
        aux0 = @truncate(qr_ins.dst);
    }
    if (sumPhysCost(fused, fi, end_fi) > 255) return null;
    return .{
        .fc_id = FC_QUAT_ROT_V3_ADD,
        .end_fi = end_fi,
        .desc = .{
            .dst = @truncate(add_ins.dst),
            .dst_vreg = acc_vreg,
            .r0 = @truncate(q_reg),
            .r1 = @truncate(v3_reg),
            .r2 = @truncate(acc_in),
            .aux0 = aux0,
            .aux0_vreg = aux0_vreg,
        },
    };
}

fn matchVec3FromScalars(
    allocator: std.mem.Allocator,
    unfused: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    fused: []const PredecodedInst,
    blocks: []const BlockMeta,
    meta: []const ColdInstMeta,
    vreg_map: []const u16,
    fi: usize,
) bc.VerifyError!?VecChainMatch {
    var md: [3]u16 = undefined;
    var ms: [3]u16 = undefined;
    const m = collectMovs(fused, blocks, fi, 3, &md, &ms);
    if (m.count == 0 or m.next >= fused.len or (blocks[m.next].end_pc & 0x8000) != 0) return null;
    const v3_ins = fused[m.next];
    if (!isVecOpWith(v3_ins, vec_math.VEC_OP_VEC3F, vec_math.VEC_KIND_VEC3F) or v3_ins.b != 3) return null;
    if (v3_ins.dst >= 255 or v3_ins.a + 2 >= 255) return null;
    const r0 = resolveAliasMov(md[0..m.count], ms[0..m.count], v3_ins.a + 0);
    const r1 = resolveAliasMov(md[0..m.count], ms[0..m.count], v3_ins.a + 1);
    const r2 = resolveAliasMov(md[0..m.count], ms[0..m.count], v3_ins.a + 2);
    if (r0 >= 255 or r1 >= 255 or r2 >= 255) return null;
    const dst_vreg = compactVregOf(vreg_map, v3_ins.dst) orelse return null;
    const end_fi = m.next + 1;
    if (anyBlockLeader(blocks, fi + 1, end_fi)) return null;
    const orig_end = origEndOfRange(meta, end_fi);
    for (md[0..m.count]) |tr| if (!try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, tr, v3_ins.dst)) return null;
    if (sumPhysCost(fused, fi, end_fi) > 255) return null;
    return .{
        .fc_id = FC_VEC3_FROM_SCALARS,
        .end_fi = end_fi,
        .desc = .{
            .dst = @truncate(v3_ins.dst),
            .dst_vreg = dst_vreg,
            .r0 = @truncate(r0),
            .r1 = @truncate(r1),
            .r2 = @truncate(r2),
        },
    };
}

fn remapStreamTargetsAfterCompaction(
    fused: []PredecodedInst,
    inst8: []Inst8,
    handlers: []bc.ExceptionHandler,
    remap: []const u32,
) void {
    const n = remap.len - 1;
    for (fused, inst8) |*s16, *ins8| {
        switch (s16.op) {
            @intFromEnum(bc.Op.br),
            @intFromEnum(bc.Op.cond_br),
            @intFromEnum(bc.Op.super_br_if_eq_imm),
            @intFromEnum(bc.Op.super_br_if_lt_i32),
            @intFromEnum(bc.Op.super_br_if_cmp_i32),
            @intFromEnum(bc.Op.super_fuel_br_if_cmp),
            => {
                if (s16.imm32 >= 0 and @as(usize, @intCast(s16.imm32)) <= n) {
                    const nt: i32 = @intCast(remap[@intCast(s16.imm32)]);
                    s16.imm32 = nt;
                    ins8.imm32 = nt;
                }
            },
            @intFromEnum(bc.Op.super_for_inc_lt_backedge),
            @intFromEnum(bc.Op.super_for_inc_imm_backedge),
            regtypes.OP_SUPER_FOR_INC1_LT_I32_SS,
            regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS,
            regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS,
            => {
                const imm_u: u32 = @bitCast(s16.imm32);
                const is_imm = (s16.op == @intFromEnum(bc.Op.super_for_inc_imm_backedge) or s16.op == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS);
                const stride_bit: u32 = if (!is_imm) (imm_u & super_mod.STRIDE_REG_BIT) else 0;
                const old_body: usize = @intCast(imm_u & 0x3FFF);
                const old_exit: usize = @intCast((s16.extra >> 16) & 0x3FFF);
                const new_body: u32 = if (old_body <= n) remap[old_body] else @intCast(old_body);
                const new_exit: u32 = if (old_exit <= n) remap[old_exit] else @intCast(old_exit);
                s16.imm32 = @bitCast(stride_bit | new_body);
                s16.extra = (s16.extra & 0xC000_FFFF) | (new_exit << 16);
                if (ins8.op == regtypes.OP_FOR_INC_STRIDE_LT_I32_SS or ins8.op == regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS) {
                    ins8.imm32 = @intCast(new_body);
                } else {
                    ins8.imm32 = s16.imm32;
                }
            },
            @intFromEnum(bc.Op.guard_fn_id) => {
                // Skip synthetic `val_tag == 0xFF` and `direct_fn_unpatched / 0xFFFF` deopt anchors.
                if (isSyntheticGuardFnId(s16.op, s16.b, s16.dst, s16.imm32)) {
                    // Nothing to remap; `s16.extra` already holds exact `orig_pc`.
                } else if (s16.dst <= n) {
                    s16.dst = @intCast(remap[s16.dst]);
                    ins8.dst = @truncate(s16.dst);
                }
            },
            @intFromEnum(bc.Op.guard_shape),
            @intFromEnum(bc.Op.macro_branch_loop),
            => {
                if (s16.dst <= n) {
                    s16.dst = @intCast(remap[s16.dst]);
                    ins8.dst = @truncate(s16.dst);
                }
            },
            else => {},
        }
    }
    for (handlers) |*h| {
        if (h.try_start <= n) h.try_start = remap[h.try_start];
        if (h.try_end <= n) h.try_end = remap[h.try_end];
        if (h.handler_pc <= n) h.handler_pc = remap[h.handler_pc];
    }
}

fn applyVecChainFusion(
    allocator: std.mem.Allocator,
    unfused: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    vreg_stride: u16,
    vreg_map: []const u16,
    cur_fused_stream: *[]align(16) PredecodedInst,
    cur_inst8_slice: *[]align(16) const Inst8,
    cur_blocks: *[]const BlockMeta,
    cur_handlers: *[]const bc.ExceptionHandler,
    cur_meta: *[]const ColdInstMeta,
    cur_has_sentinel: *bool,
    out_descs: *[]const VecChainDesc,
) bc.VerifyError!bool {
    const fused = cur_fused_stream.*;
    const inst8 = cur_inst8_slice.*;
    const blocks = cur_blocks.*;
    const meta = cur_meta.*;
    const n = fused.len;
    if (n == 0 or inst8.len != n or blocks.len < n or meta.len < n) return false;

    // Quick scan so functions with neither `vec_op` nor `const_f64` skip all allocation.
    var has_candidate = false;
    for (fused) |ins| {
        if ((vreg_stride > 0 and ins.op == @intFromEnum(bc.Op.vec_op)) or isConstF64OpCode(ins.op)) {
            has_candidate = true;
            break;
        }
    }
    if (!has_candidate) return false;

    var new_fused: std.ArrayListUnmanaged(PredecodedInst) = .empty;
    defer new_fused.deinit(allocator);
    var new_inst8: std.ArrayListUnmanaged(Inst8) = .empty;
    defer new_inst8.deinit(allocator);
    var new_meta: std.ArrayListUnmanaged(ColdInstMeta) = .empty;
    defer new_meta.deinit(allocator);
    var descs: std.ArrayListUnmanaged(VecChainDesc) = .empty;
    defer descs.deinit(allocator);

    const remap = allocator.alloc(u32, n + 1) catch return error.OutOfMemory;
    defer allocator.free(remap);

    var changed = false;
    var fi: usize = 0;
    while (fi < n) {
        const out_idx: u32 = @intCast(new_fused.items.len);

        var matched: ?VecChainMatch = null;
        if (vreg_stride > 0 and fi + 2 < n) {
            // Compose `[vec3f] + [hoisted const_f64] + quatRotTrsMul + mat4XformV3wAdd` -> single XMM-resident kernel!
            if (try matchVec3FromScalars(allocator, unfused, handlers, fused, blocks, meta, vreg_map, fi)) |v3m| {
                const q_start = v3m.end_fi;
                if (q_start < n and !anyBlockLeader(blocks, fi + 1, q_start + 1)) {
                    if (try matchQuatRotTrsMul(allocator, unfused, handlers, fused, blocks, meta, vreg_map, q_start)) |qm| {
                        const x_start = qm.end_fi;
                        if (x_start < n and !anyBlockLeader(blocks, q_start + 1, x_start + 1)) {
                            if (try matchMat4XformV3w(allocator, unfused, handlers, fused, blocks, meta, vreg_map, x_start)) |xm| {
                                if (xm.fc_id == FC_MAT4_XFORM_V3W_ADD and
                                    qm.desc.r2 == v3m.desc.dst and xm.desc.r1 == v3m.desc.dst and
                                    xm.desc.r0 == qm.desc.dst and
                                    qm.desc.aux0 == 0xFF and qm.desc.aux1 == 0xFF and xm.desc.aux0 == 0xFF)
                                {
                                    const end_fi = xm.end_fi;
                                    const orig_end = origEndOfRange(meta, end_fi);
                                    const hoist_ok = qm.hoist_fi == null or blk: {
                                        const hd = fused[qm.hoist_fi.?].dst;
                                        break :blk hd != v3m.desc.r0 and hd != v3m.desc.r1 and hd != v3m.desc.r2 and hd != xm.desc.dst;
                                    };
                                    if (hoist_ok and
                                        !anyBlockLeader(blocks, fi + 1, end_fi) and
                                        try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, v3m.desc.dst, xm.desc.dst) and
                                        try tempDeadOrOverwritten(allocator, unfused, handlers, orig_end, qm.desc.dst, xm.desc.dst) and
                                        sumPhysCost(fused, fi, end_fi) <= 255 and
                                        descs.items.len + 3 <= 0x00FF_FFFF)
                                    {
                                        changed = true;
                                        var total_cost = sumPhysCost(fused, fi, end_fi);
                                        if (qm.hoist_fi) |hfi| {
                                            new_fused.append(allocator, fused[hfi]) catch return error.OutOfMemory;
                                            new_inst8.append(allocator, inst8[hfi]) catch return error.OutOfMemory;
                                            new_meta.append(allocator, meta[hfi]) catch return error.OutOfMemory;
                                            total_cost -= fused[hfi].phys_cost;
                                        }
                                        const base_di: u32 = @intCast(descs.items.len);
                                        var qd = qm.desc;
                                        qd.flags |= 4;
                                        descs.append(allocator, qd) catch return error.OutOfMemory;
                                        descs.append(allocator, xm.desc) catch return error.OutOfMemory;
                                        descs.append(allocator, v3m.desc) catch return error.OutOfMemory;
                                        const orig_pc = meta[fi].orig_pc;
                                        new_fused.append(allocator, .{
                                            .op = @intFromEnum(bc.Op.guard_fn_id),
                                            .phys_cost = @intCast(@min(total_cost, 255)),
                                            .dst = 0,
                                            .a = 0,
                                            .b = @intFromEnum(bc.GuardFnMode.val_tag),
                                            .imm32 = 0xFF,
                                            .extra = orig_pc,
                                        }) catch return error.OutOfMemory;
                                        new_inst8.append(allocator, .{
                                            .op = regtypes.OP_FASTCALL_BUILTIN,
                                            .dst = 0,
                                            .a = 0,
                                            .b = 0,
                                            .imm32 = @bitCast(@as(u32, FC_TRS_SKIN_ACCUM) | (base_di << 8)),
                                        }) catch return error.OutOfMemory;
                                        new_meta.append(allocator, .{
                                            .orig_pc = orig_pc,
                                            .trap_phys_cost = 0,
                                            .sub_op_count = @intCast(@min(orig_end -| orig_pc, 255)),
                                        }) catch return error.OutOfMemory;
                                        for (fi..end_fi) |k| remap[k] = out_idx;
                                        fi = end_fi;
                                        continue;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        if (vreg_stride > 0) {
            matched = try matchQuatRotTrsMul(allocator, unfused, handlers, fused, blocks, meta, vreg_map, fi);
            if (matched == null) matched = try matchMat4XformV3w(allocator, unfused, handlers, fused, blocks, meta, vreg_map, fi);
            if (matched == null) matched = try matchTrsMat4Mul(allocator, unfused, handlers, fused, blocks, meta, vreg_map, fi);
            if (matched == null) matched = try matchQuatRotV3Add(allocator, unfused, handlers, fused, blocks, meta, vreg_map, fi);
            if (matched == null) matched = try matchVec3FromScalars(allocator, unfused, handlers, fused, blocks, meta, vreg_map, fi);
        }

        if (matched) |m| {
            const desc_idx: u32 = @intCast(descs.items.len);
            if (desc_idx <= 0x00FF_FFFF) {
                changed = true;
                var total_cost = sumPhysCost(fused, fi, m.end_fi);
                if (m.hoist_fi) |hfi| {
                    new_fused.append(allocator, fused[hfi]) catch return error.OutOfMemory;
                    new_inst8.append(allocator, inst8[hfi]) catch return error.OutOfMemory;
                    new_meta.append(allocator, meta[hfi]) catch return error.OutOfMemory;
                    total_cost -= fused[hfi].phys_cost;
                }
                descs.append(allocator, m.desc) catch return error.OutOfMemory;
                const orig_pc = meta[fi].orig_pc;
                const orig_end = origEndOfRange(meta, m.end_fi);
                new_fused.append(allocator, .{
                    .op = @intFromEnum(bc.Op.guard_fn_id),
                    .phys_cost = @intCast(@min(total_cost, 255)),
                    .dst = 0,
                    .a = 0,
                    .b = @intFromEnum(bc.GuardFnMode.val_tag),
                    .imm32 = 0xFF,
                    .extra = orig_pc,
                }) catch return error.OutOfMemory;
                new_inst8.append(allocator, .{
                    .op = regtypes.OP_FASTCALL_BUILTIN,
                    .dst = 0,
                    .a = 0,
                    .b = 0,
                    .imm32 = @bitCast(@as(u32, m.fc_id) | (desc_idx << 8)),
                }) catch return error.OutOfMemory;
                new_meta.append(allocator, .{
                    .orig_pc = orig_pc,
                    .trap_phys_cost = 0,
                    .sub_op_count = @intCast(@min(orig_end -| orig_pc, 255)),
                }) catch return error.OutOfMemory;
                for (fi..m.end_fi) |k| remap[k] = out_idx;
                fi = m.end_fi;
                continue;
            }
        }

        new_fused.append(allocator, fused[fi]) catch return error.OutOfMemory;
        new_inst8.append(allocator, inst8[fi]) catch return error.OutOfMemory;
        new_meta.append(allocator, meta[fi]) catch return error.OutOfMemory;
        remap[fi] = out_idx;
        fi += 1;
    }
    if (!changed) return false;
    remap[n] = @intCast(new_fused.items.len);

    const new_handlers = allocator.dupe(bc.ExceptionHandler, cur_handlers.*) catch return error.OutOfMemory;
    errdefer allocator.free(new_handlers);
    remapStreamTargetsAfterCompaction(new_fused.items, new_inst8.items, new_handlers, remap);

    const new_len = new_fused.items.len;
    const f_buf = allocator.alignedAlloc(PredecodedInst, .@"16", new_len + 1) catch return error.OutOfMemory;
    errdefer allocator.free(f_buf);
    @memcpy(f_buf[0..new_len], new_fused.items);
    f_buf[new_len] = .{ .op = @intFromEnum(bc.Op.ret), .phys_cost = 0, .dst = 0, .a = 0xFFFF, .b = 0, .imm32 = 0, .extra = 0 };

    const i8_buf = allocator.alignedAlloc(Inst8, .@"16", new_len + 1) catch return error.OutOfMemory;
    errdefer allocator.free(i8_buf);
    @memcpy(i8_buf[0..new_len], new_inst8.items);
    i8_buf[new_len] = .{ .op = @intFromEnum(bc.Op.ret), .dst = 0, .a = NO_REG8, .b = 0, .imm32 = 0 };

    const m_buf = allocator.dupe(ColdInstMeta, new_meta.items) catch return error.OutOfMemory;
    errdefer allocator.free(m_buf);

    const b_buf = try buildFusedBlocks(allocator, f_buf[0..new_len], new_handlers);
    errdefer if (b_buf.len > 0) allocator.free(b_buf.ptr[0 .. b_buf.len + 1]);

    const d_buf = allocator.dupe(VecChainDesc, descs.items) catch return error.OutOfMemory;
    errdefer allocator.free(d_buf);

    if (cur_fused_stream.*.len > 0) {
        if (cur_has_sentinel.*) allocator.free(cur_fused_stream.*.ptr[0 .. cur_fused_stream.*.len + 1]) else allocator.free(cur_fused_stream.*);
    }
    if (cur_inst8_slice.*.len > 0) {
        if (cur_has_sentinel.*) allocator.free(cur_inst8_slice.*.ptr[0 .. cur_inst8_slice.*.len + 1]) else allocator.free(cur_inst8_slice.*);
    }
    if (cur_blocks.*.len > 0) {
        if (cur_has_sentinel.*) allocator.free(cur_blocks.*.ptr[0 .. cur_blocks.*.len + 1]) else allocator.free(cur_blocks.*);
    }
    if (cur_handlers.*.len > 0) allocator.free(cur_handlers.*);
    if (cur_meta.*.len > 0) allocator.free(cur_meta.*);

    cur_fused_stream.* = f_buf[0..new_len];
    cur_inst8_slice.* = i8_buf[0..new_len];
    cur_blocks.* = b_buf;
    cur_handlers.* = new_handlers;
    cur_meta.* = m_buf;
    cur_has_sentinel.* = true;
    out_descs.* = d_buf;
    return true;
}

// ============================================================================
// Track C2: Bounded Predecode Callee Flattening + Same-Object `field_get` CSE
// ============================================================================

const CompactSiteHint = struct {
    op: u8 = 0,
    b: u8 = 0,
    imm32: i32 = 0,
    s16_extra: u32 = 0,
};

const InlineEligibility = enum {
    ineligible,
    single_block,
    pure_acyclic_multi_block,
};

fn isPureNoSideEffectOp(op_e: bc.Op) bool {
    return switch (op_e) {
        .nop, .fuel, .br, .cond_br, .ret, .mov, .assert_non_null,
        .const_i32, .const_u32, .const_i64, .const_u64, .const_f32, .const_f64, .const_bool, .const_null, .const_undef, .const_str,
        .add_i32, .sub_i32, .mul_i32, .div_i32, .rem_i32, .neg_i32, .bit_and, .bit_or, .bit_xor, .bit_not, .shl_i32, .shr_i32, .ushr_i32,
        .lt_i32, .le_i32, .gt_i32, .ge_i32, .div_u32, .rem_u32, .lt_u32, .le_u32, .gt_u32, .ge_u32,
        .add_f32, .sub_f32, .mul_f32, .div_f32, .rem_f32, .neg_f32, .lt_f32, .le_f32, .gt_f32, .ge_f32,
        .add_f64, .sub_f64, .mul_f64, .div_f64, .neg_f64, .lt_f64, .le_f64, .gt_f64, .ge_f64,
        .add_i64, .sub_i64, .mul_i64, .div_i64, .rem_i64, .lt_i64, .le_i64, .gt_i64, .ge_i64,
        .shl_i64, .shr_i64, .ushr_i64, .div_u64, .rem_u64, .lt_u64, .le_u64, .gt_u64, .ge_u64,
        .strict_eq, .bool_not, .int_wrap, .narrow_i32, .f32_round, .f16_round, .conv_scalar,
        .field_get, .array_get, .scratch_span_get, .scratch_span_len, .get_type_id, .array_len, .global_get, .env_get, .str_len, .typeof_op, .instanceof_op,
        .math_unary, .math_binary,
        => true,
        else => false,
    };
}

fn classifyInlineCallee(f: *const bc.VerifiedFunction) InlineEligibility {
    const ops = f.unfused_ops;
    if (ops.len == 0 or ops.len > 18) return .ineligible;
    if (f.handlers.len > 0) return .ineligible;
    if (!f.predecoded.has_inst8 or f.predecoded.has_tile_program or f.predecoded.vreg_stride != 0) return .ineligible;
    if (f.reg_count >= 224) return .ineligible;
    if (ops[ops.len - 1].op != @intFromEnum(bc.Op.ret)) return .ineligible;

    var has_branch = false;
    var all_pure = true;
    for (ops, 0..) |ins, pc| {
        const op_e: bc.Op = @enumFromInt(ins.op);
        switch (op_e) {
            .throw_exc, .unreachable_trap, .call_direct, .call_method, .call_hot, .call_vtable, .call_indirect,
            .call_host, .host_call, .byte_view_new, .byte_view_release, .scratch_mark, .scratch_rewind,
            .scratch_span_set, .gc_safepoint, .catch_take, .guard_fn_id, .guard_shape, .macro_branch_loop,
            .vec_op, .vec_field_get, .new_obj_dyn, .env_new, .make_closure,
            => return .ineligible,
            .br, .cond_br => {
                if (ins.imm32 <= @as(i32, @intCast(pc)) or @as(usize, @intCast(ins.imm32)) >= ops.len) return .ineligible;
                has_branch = true;
            },
            .ret => {
                if (pc + 1 < ops.len) has_branch = true;
            },
            .fuel => {
                if (pc != 0 or ins.a > 1) return .ineligible;
            },
            else => {
                if (!isPureNoSideEffectOp(op_e)) all_pure = false;
            },
        }
    }
    if (!has_branch) return .single_block;
    return if (all_pure) .pure_acyclic_multi_block else .ineligible;
}

fn remapDecodedOpRegs(ins: *bc.DecodedOp, base: u16) void {
    const op_e: bc.Op = @enumFromInt(ins.op);
    switch (op_e) {
        .nop, .fuel, .br, .gc_safepoint, .unreachable_trap => {},
        .cond_br => ins.a +|= base,
        .ret => if (ins.a != 0xFFFF) { ins.a +|= base; },
        .const_i32, .const_bool, .const_undef, .const_null, .const_f64, .const_str,
        .const_i64, .const_u32, .const_u64, .const_f32, .global_get, .new_obj, .map_new, .set_new,
        => ins.dst +|= base,
        .global_set, .span_release, .mark_uninit, .mark_init, .check_init, .console_log => ins.a +|= base,
        .mov, .neg_i32, .bit_not, .neg_f64, .neg_f32, .neg_dyn, .bool_not, .narrow_i32, .assert_non_null,
        .clone_obj, .field_get, .array_len, .get_type_id, .str_len, .f32_round, .int_wrap, .env_get,
        .map_size, .set_size, .array_pop, .math_unary, .conv_scalar, .str_view, .str_to_string,
        .str_to_case, .str_view_len, .collection_entries, .f16_round, .typeof_op, .instanceof_op,
        .scratch_alloc_span, .scratch_alloc_read_span, .scratch_span_len,
        => {
            ins.dst +|= base;
            ins.a +|= base;
        },
        .field_set, .env_set => {
            ins.dst +|= base;
            ins.a +|= base;
        },
        .array_set, .span_set, .map_set, .ecs_col_set, .scratch_span_set => {
            ins.dst +|= base;
            ins.a +|= base;
            ins.b +|= base;
        },
        .array_resize => {
            if (ins.dst != 0xFFFF) ins.dst +|= base;
            ins.a +|= base;
            ins.b +|= base;
        },
        .span_new, .span_mut_new, .str_slice => {
            ins.dst +|= base;
            ins.a +|= base;
            ins.b +|= base;
            if (ins.imm32 >= 0) ins.imm32 += base;
        },
        .array_new, .scratch_write => {
            ins.dst +|= base;
            ins.a +|= base;
        },
        .byte_op => {
            ins.dst +|= base;
            ins.a +|= base;
            if (ins.b != 0xFFFF) ins.b +|= base;
        },
        else => {
            if (ins.dst != 0xFFFF) ins.dst +|= base;
            if (ins.a != 0xFFFF) ins.a +|= base;
            if (ins.b != 0xFFFF) ins.b +|= base;
        },
    }
}

fn canRewriteReadsInOp(op_e: bc.Op) bool {
    return switch (op_e) {
        .array_get, .array_push, .scratch_span_get, .add_i32, .sub_i32, .mul_i32, .div_i32, .rem_i32,
        .bit_and, .bit_or, .bit_xor, .shl_i32, .shr_i32, .ushr_i32, .lt_i32, .le_i32, .gt_i32, .ge_i32,
        .add_f64, .sub_f64, .mul_f64, .div_f64, .lt_f64, .le_f64, .gt_f64, .ge_f64, .strict_eq,
        .add_f32, .sub_f32, .mul_f32, .div_f32, .rem_f32, .lt_f32, .le_f32, .gt_f32, .ge_f32,
        .add_i64, .sub_i64, .mul_i64, .div_i64, .rem_i64, .lt_i64, .le_i64, .gt_i64, .ge_i64,
        .shl_i64, .shr_i64, .ushr_i64, .div_u64, .rem_u64, .lt_u64, .le_u64, .gt_u64, .ge_u64,
        .div_u32, .rem_u32, .lt_u32, .le_u32, .gt_u32, .ge_u32,
        .add_dyn, .sub_dyn, .mul_dyn, .div_dyn, .lt_dyn, .le_dyn, .gt_dyn, .ge_dyn,
        .map_get, .map_has, .map_delete, .set_add, .set_has, .set_delete, .str_concat, .str_char_code_at,
        .str_view_byte_at, .math_binary, .ecs_col_get,
        .array_set, .span_set, .map_set, .ecs_col_set, .scratch_span_set, .array_resize,
        .field_set, .env_set,
        .mov, .assert_non_null, .field_get, .array_len, .get_type_id, .clone_obj, .neg_i32, .bit_not,
        .neg_f64, .neg_f32, .neg_dyn, .bool_not, .narrow_i32, .f32_round, .f16_round, .int_wrap,
        .conv_scalar, .math_unary, .str_len, .str_view, .str_view_len, .str_to_string, .str_to_case,
        .typeof_op, .instanceof_op, .map_size, .set_size, .cond_br, .ret, .global_set, .span_release,
        .mark_uninit, .mark_init, .check_init, .scratch_span_len, .array_pop, .env_get, .console_log,
        .span_new, .span_mut_new, .str_slice, .byte_op,
        => true,
        else => false,
    };
}

fn replaceReadRegInOp(ins: *bc.DecodedOp, old_r: u16, new_r: u16) bool {
    const op_e: bc.Op = @enumFromInt(ins.op);
    switch (op_e) {
        .array_get, .array_push, .scratch_span_get, .add_i32, .sub_i32, .mul_i32, .div_i32, .rem_i32,
        .bit_and, .bit_or, .bit_xor, .shl_i32, .shr_i32, .ushr_i32, .lt_i32, .le_i32, .gt_i32, .ge_i32,
        .add_f64, .sub_f64, .mul_f64, .div_f64, .lt_f64, .le_f64, .gt_f64, .ge_f64, .strict_eq,
        .add_f32, .sub_f32, .mul_f32, .div_f32, .rem_f32, .lt_f32, .le_f32, .gt_f32, .ge_f32,
        .add_i64, .sub_i64, .mul_i64, .div_i64, .rem_i64, .lt_i64, .le_i64, .gt_i64, .ge_i64,
        .shl_i64, .shr_i64, .ushr_i64, .div_u64, .rem_u64, .lt_u64, .le_u64, .gt_u64, .ge_u64,
        .div_u32, .rem_u32, .lt_u32, .le_u32, .gt_u32, .ge_u32,
        .add_dyn, .sub_dyn, .mul_dyn, .div_dyn, .lt_dyn, .le_dyn, .gt_dyn, .ge_dyn,
        .map_get, .map_has, .map_delete, .set_add, .set_has, .set_delete, .str_concat, .str_char_code_at,
        .str_view_byte_at, .math_binary, .ecs_col_get,
        => {
            if (ins.a == old_r) ins.a = new_r;
            if (ins.b == old_r) ins.b = new_r;
            return true;
        },
        .array_set, .span_set, .map_set, .ecs_col_set, .scratch_span_set => {
            if (ins.dst == old_r) ins.dst = new_r;
            if (ins.a == old_r) ins.a = new_r;
            if (ins.b == old_r) ins.b = new_r;
            return true;
        },
        .array_resize => {
            if (ins.dst != 0xFFFF and ins.dst == old_r) ins.dst = new_r;
            if (ins.a == old_r) ins.a = new_r;
            if (ins.b == old_r) ins.b = new_r;
            return true;
        },
        .field_set, .env_set => {
            if (ins.dst == old_r) ins.dst = new_r;
            if (ins.a == old_r) ins.a = new_r;
            return true;
        },
        .mov, .assert_non_null, .field_get, .array_len, .get_type_id, .clone_obj, .neg_i32, .bit_not,
        .neg_f64, .neg_f32, .neg_dyn, .bool_not, .narrow_i32, .f32_round, .f16_round, .int_wrap,
        .conv_scalar, .math_unary, .str_len, .str_view, .str_view_len, .str_to_string, .str_to_case,
        .typeof_op, .instanceof_op, .map_size, .set_size, .cond_br, .ret, .global_set, .span_release,
        .mark_uninit, .mark_init, .check_init, .scratch_span_len, .array_pop, .env_get, .console_log,
        => {
            if (ins.a == old_r) ins.a = new_r;
            return true;
        },
        .span_new, .span_mut_new, .str_slice => {
            if (ins.a == old_r) ins.a = new_r;
            if (ins.b == old_r) ins.b = new_r;
            if (ins.imm32 == old_r) ins.imm32 = new_r;
            return true;
        },
        .byte_op => {
            if (ins.a == old_r) ins.a = new_r;
            if (ins.b == old_r) ins.b = new_r;
            return true;
        },
        else => return false,
    }
}

fn opWritesDstReg(ins: bc.DecodedOp, reg: u16) bool {
    const op_e: bc.Op = @enumFromInt(ins.op);
    return switch (op_e) {
        .nop, .fuel, .br, .cond_br, .ret, .global_set, .field_set, .array_set, .span_set, .span_release,
        .throw_exc, .gc_safepoint, .array_resize, .mark_uninit, .mark_init, .check_init, .unreachable_trap,
        .env_set, .map_set, .set_add, .ecs_col_set, .console_log, .scratch_rewind, .scratch_span_set,
        .byte_view_release, .guard_fn_id, .guard_shape, .macro_branch_loop,
        => false,
        else => ins.dst == reg,
    };
}

fn opAllowsFieldCseAcross(op_e: bc.Op) bool {
    return switch (op_e) {
        .nop, .fuel, .mov, .assert_non_null, .field_get, .array_get, .array_set, .array_len,
        .scratch_span_get, .scratch_span_set, .scratch_span_len, .get_type_id,
        .const_i32, .const_u32, .const_i64, .const_u64, .const_f32, .const_f64, .const_bool, .const_null, .const_undef,
        .add_i32, .sub_i32, .mul_i32, .div_i32, .rem_i32, .neg_i32, .bit_and, .bit_or, .bit_xor, .bit_not,
        .shl_i32, .shr_i32, .ushr_i32, .lt_i32, .le_i32, .gt_i32, .ge_i32, .div_u32, .rem_u32, .lt_u32, .le_u32, .gt_u32, .ge_u32,
        .add_f32, .sub_f32, .mul_f32, .div_f32, .rem_f32, .neg_f32, .lt_f32, .le_f32, .gt_f32, .ge_f32,
        .add_f64, .sub_f64, .mul_f64, .div_f64, .neg_f64, .lt_f64, .le_f64, .gt_f64, .ge_f64,
        .strict_eq, .bool_not, .int_wrap, .narrow_i32, .conv_scalar, .math_unary, .math_binary,
        => true,
        else => false,
    };
}

const FlatMetaLists = struct {
    ops: std.ArrayListUnmanaged(bc.DecodedOp) = .empty,
    phys_cost: std.ArrayListUnmanaged(u8) = .empty,
    src_fn: std.ArrayListUnmanaged(u32) = .empty,
    src_pc: std.ArrayListUnmanaged(u32) = .empty,
    caller_orig_pc: std.ArrayListUnmanaged(u32) = .empty,
    guard_call_pc: std.ArrayListUnmanaged(u32) = .empty,
    callee_span_id: std.ArrayListUnmanaged(u16) = .empty,
    callee_flags: std.ArrayListUnmanaged(u8) = .empty, // bit 0 = has_fuel1, bit 1 = is_guard, bit 2 = is_entry_fuel

    fn appendMeta(
        self: *FlatMetaLists,
        allocator: std.mem.Allocator,
        op: bc.DecodedOp,
        cost: u8,
        sfn: u32,
        spc: u32,
        corig: u32,
        gcall: u32,
        span_id: u16,
        cflags: u8,
    ) bc.VerifyError!void {
        self.ops.append(allocator, op) catch return error.OutOfMemory;
        self.phys_cost.append(allocator, cost) catch return error.OutOfMemory;
        self.src_fn.append(allocator, sfn) catch return error.OutOfMemory;
        self.src_pc.append(allocator, spc) catch return error.OutOfMemory;
        self.caller_orig_pc.append(allocator, corig) catch return error.OutOfMemory;
        self.guard_call_pc.append(allocator, gcall) catch return error.OutOfMemory;
        self.callee_span_id.append(allocator, span_id) catch return error.OutOfMemory;
        self.callee_flags.append(allocator, cflags) catch return error.OutOfMemory;
    }

    fn deinit(self: *FlatMetaLists, allocator: std.mem.Allocator) void {
        self.ops.deinit(allocator);
        self.phys_cost.deinit(allocator);
        self.src_fn.deinit(allocator);
        self.src_pc.deinit(allocator);
        self.caller_orig_pc.deinit(allocator);
        self.guard_call_pc.deinit(allocator);
        self.callee_span_id.deinit(allocator);
        self.callee_flags.deinit(allocator);
    }
};

const CALLEE_FLAG_HAS_FUEL1: u8 = 1;
const CALLEE_FLAG_IS_GUARD: u8 = 2;
const CALLEE_FLAG_IS_ENTRY_FUEL: u8 = 4;

fn fusedOpCanMidDeopt(s16: PredecodedInst) bool {
    return switch (s16.op) {
        @intFromEnum(bc.Op.array_set) => (s16.extra & super_mod.ARRAY_SET_EXTRA_SWAP) != 0,
        @intFromEnum(bc.Op.scratch_span_get) => (s16.extra & (super_mod.SCRATCH_GET_EXTRA_CONST_IDX | super_mod.SCRATCH_GET_EXTRA_FUSED_IDX)) != 0,
        @intFromEnum(bc.Op.scratch_span_set) => s16.extra != 0,
        @intFromEnum(bc.Op.super_local_arith_mov),
        regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS,
        => true,
        @intFromEnum(bc.Op.super_add_i32_imm),
        @intFromEnum(bc.Op.super_sub_mul_i32_imm),
        @intFromEnum(bc.Op.super_arith2),
        regtypes.OP_SUPER_ADD_I32_IMM_SS,
        regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS,
        regtypes.OP_SUPER_ARITH2_SS,
        => (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0,
        else => false,
    };
}

fn canReplaceFieldGetSafely(
    allocator: std.mem.Allocator,
    ops: []const bc.DecodedOp,
    is_target: []const bool,
    pc: usize,
    old_r: u16,
    prev_r: u16,
) bc.VerifyError!bool {
    var k = pc + 1;
    while (k < ops.len) : (k += 1) {
        if (is_target[k]) {
            return isRegDeadAfter(allocator, ops, &.{}, k, old_r);
        }
        const op_e: bc.Op = @enumFromInt(ops[k].op);
        if (op_e == .br or op_e == .cond_br or op_e == .ret or op_e == .throw_exc or op_e == .unreachable_trap or
            op_e == .guard_fn_id or op_e == .guard_shape or op_e == .macro_branch_loop)
        {
            // Check liveness starting at `k` inclusive so taken branch targets are never skipped.
            return !opReadsReg(ops[k], old_r) and try isRegDeadAfter(allocator, ops, &.{}, k, old_r);
        }
        if (op_e == .array_new or op_e == .scratch_write or op_e == .call_direct or op_e == .call_method or
            op_e == .call_hot or op_e == .call_vtable or op_e == .call_indirect or op_e == .call_host or op_e == .host_call)
        {
            if (opReadsReg(ops[k], old_r)) return false;
            return isRegDeadAfter(allocator, ops, &.{}, k, old_r);
        }
        if (opReadsReg(ops[k], old_r) and !canRewriteReadsInOp(op_e)) return false;
        const writes_old = opWritesDstReg(ops[k], old_r);
        const writes_prev = opWritesDstReg(ops[k], prev_r);
        if (writes_old) return true;
        if (writes_prev) {
            if (opReadsReg(ops[k], old_r)) return false;
            return isRegDeadAfter(allocator, ops, &.{}, k, old_r);
        }
    }
    return true;
}

fn cseRedundantFieldGets(
    allocator: std.mem.Allocator,
    in_lists: *FlatMetaLists,
    is_target_in: []const bool,
) bc.VerifyError!struct { lists: FlatMetaLists, is_target: []bool, changed: bool } {
    const n = in_lists.ops.items.len;
    const CacheEntry = struct { obj: u16, fidx: u16, dst: u16 };
    var cache: [16]CacheEntry = undefined;
    var cache_len: usize = 0;

    var drop = allocator.alloc(bool, n) catch return error.OutOfMemory;
    defer allocator.free(drop);
    @memset(drop, false);

    var cost_mut = allocator.dupe(u8, in_lists.phys_cost.items) catch return error.OutOfMemory;
    defer allocator.free(cost_mut);

    var changed = false;
    const ops = in_lists.ops.items;
    var pc: usize = 0;
    while (pc < n) : (pc += 1) {
        if (is_target_in[pc]) cache_len = 0;
        const ins = ops[pc];
        const op_e: bc.Op = @enumFromInt(ins.op);
        if (!opAllowsFieldCseAcross(op_e)) {
            cache_len = 0;
            continue;
        }
        if (op_e == .field_get) {
            var hit: ?CacheEntry = null;
            for (cache[0..cache_len]) |e| {
                if (e.obj == ins.a and e.fidx == ins.b) {
                    hit = e;
                    break;
                }
            }
            if (hit) |h| {
                if (h.dst != ins.dst and h.dst != ins.a and ins.dst != ins.a and
                    pc + 1 < n and !is_target_in[pc + 1] and
                    in_lists.callee_span_id.items[pc] == in_lists.callee_span_id.items[pc + 1] and
                    try canReplaceFieldGetSafely(allocator, ops, is_target_in, pc, ins.dst, h.dst))
                {
                    var k = pc + 1;
                    while (k < n and !is_target_in[k]) : (k += 1) {
                        const ko: bc.Op = @enumFromInt(ops[k].op);
                        if (ko == .br or ko == .cond_br or ko == .ret or ko == .throw_exc or ko == .unreachable_trap or
                            ko == .guard_fn_id or ko == .guard_shape or ko == .macro_branch_loop) break;
                        if (ko == .array_new or ko == .scratch_write or ko == .call_direct or ko == .call_method or
                            ko == .call_hot or ko == .call_vtable or ko == .call_indirect or ko == .call_host or ko == .host_call) break;
                        _ = replaceReadRegInOp(&ops[k], ins.dst, h.dst);
                        if (opWritesDstReg(ops[k], ins.dst) or opWritesDstReg(ops[k], h.dst)) break;
                    }
                    drop[pc] = true;
                    cost_mut[pc + 1] = @intCast(@min(@as(u32, cost_mut[pc + 1]) + @as(u32, cost_mut[pc]), 255));
                    changed = true;
                    continue;
                }
            }
            var w: usize = 0;
            for (cache[0..cache_len]) |e| {
                if (e.obj != ins.dst and e.dst != ins.dst) {
                    cache[w] = e;
                    w += 1;
                }
            }
            cache_len = w;
            if (ins.dst != ins.a and cache_len < cache.len) {
                cache[cache_len] = .{ .obj = ins.a, .fidx = ins.b, .dst = ins.dst };
                cache_len += 1;
            }
            continue;
        }
        // Invalidate entries whose base obj or cached dst is overwritten by this op.
        var w: usize = 0;
        for (cache[0..cache_len]) |e| {
            if (!opWritesDstReg(ins, e.obj) and !opWritesDstReg(ins, e.dst)) {
                cache[w] = e;
                w += 1;
            }
        }
        cache_len = w;
    }

    var out: FlatMetaLists = .{};
    errdefer out.deinit(allocator);
    const remap = allocator.alloc(u32, n + 1) catch return error.OutOfMemory;
    defer allocator.free(remap);
    for (0..n) |i| {
        remap[i] = @intCast(out.ops.items.len);
        if (drop[i]) continue;
        try out.appendMeta(
            allocator,
            ops[i],
            cost_mut[i],
            in_lists.src_fn.items[i],
            in_lists.src_pc.items[i],
            in_lists.caller_orig_pc.items[i],
            in_lists.guard_call_pc.items[i],
            in_lists.callee_span_id.items[i],
            in_lists.callee_flags.items[i],
        );
    }
    remap[n] = @intCast(out.ops.items.len);
    for (out.ops.items) |*ins| {
        const op_e: bc.Op = @enumFromInt(ins.op);
        if (op_e == .br or op_e == .cond_br) {
            if (ins.imm32 >= 0 and @as(usize, @intCast(ins.imm32)) <= n) {
                ins.imm32 = @intCast(remap[@intCast(ins.imm32)]);
            }
        } else if ((op_e == .guard_fn_id and !isSyntheticGuardFnId(ins.op, ins.b, ins.dst, ins.imm32)) or
            op_e == .guard_shape or op_e == .macro_branch_loop)
        {
            if (ins.dst <= n) {
                ins.dst = @intCast(remap[ins.dst]);
            }
        }
    }
    const new_targets = allocator.alloc(bool, out.ops.items.len) catch return error.OutOfMemory;
    @memset(new_targets, false);
    if (new_targets.len > 0) new_targets[0] = true;
    for (0..n) |i| {
        if (is_target_in[i] and remap[i] < new_targets.len) new_targets[remap[i]] = true;
    }
    for (out.ops.items) |ins| {
        const op_e: bc.Op = @enumFromInt(ins.op);
        if (op_e == .br or op_e == .cond_br) {
            if (ins.imm32 >= 0 and @as(usize, @intCast(ins.imm32)) < new_targets.len) {
                new_targets[@intCast(ins.imm32)] = true;
            }
        } else if ((op_e == .guard_fn_id and !isSyntheticGuardFnId(ins.op, ins.b, ins.dst, ins.imm32)) or
            op_e == .guard_shape or op_e == .macro_branch_loop)
        {
            if (ins.dst < new_targets.len) {
                new_targets[ins.dst] = true;
            }
        }
    }
    return .{ .lists = out, .is_target = new_targets, .changed = changed };
}

fn flattenEligibleCalleesAndCse(functions: []bc.VerifiedFunction) bc.VerifyError!void {
    if (functions.len == 0) return;
    const alloc = for (functions) |*f| {
        if (f.predecoded.alloc) |a| break a;
    } else return;

    const elig = alloc.alloc(InlineEligibility, functions.len) catch return error.OutOfMemory;
    defer alloc.free(elig);
    var any_elig = false;
    for (functions, 0..) |*f, i| {
        elig[i] = classifyInlineCallee(f);
        if (elig[i] != .ineligible) any_elig = true;
    }
    if (!any_elig) return;

    // Harvest CompactObj8 & NEW_OBJ_EXTRA hints keyed by `(fn_idx, orig_pc)` BEFORE rebuilding any fn.
    const hint_tables = alloc.alloc([]CompactSiteHint, functions.len) catch return error.OutOfMemory;
    defer {
        for (hint_tables) |ht| if (ht.len > 0) alloc.free(ht);
        alloc.free(hint_tables);
    }
    @memset(hint_tables, &.{});
    for (functions, 0..) |*f, fi| {
        if (!f.predecoded.has_inst8 or f.unfused_ops.len == 0) continue;
        const ht = alloc.alloc(CompactSiteHint, f.unfused_ops.len) catch return error.OutOfMemory;
        @memset(ht, .{});
        const i8s = f.predecoded.inst8_stream;
        const s16s = f.predecoded.fused_stream;
        const meta = f.predecoded.cold.fused_meta;
        for (0..i8s.len) |pc| {
            const opc = i8s[pc].op;
            const orig_pc: usize = if (pc < meta.len) meta[pc].orig_pc else pc;
            if (orig_pc >= ht.len) continue;
            if (opc == regtypes.OP_FIELD_GET_COMPACT_SCALAR or
                opc == regtypes.OP_FIELD_GET_COMPACT_REF or
                opc == regtypes.OP_FIELD_SET_COMPACT_SCALAR or
                opc == regtypes.OP_FIELD_SET_COMPACT_REF or
                opc == regtypes.OP_NEW_COMPACT8_FAST or
                opc == regtypes.OP_CLONE_COMPACT8_FAST)
            {
                ht[orig_pc] = .{
                    .op = opc,
                    .b = i8s[pc].b,
                    .imm32 = i8s[pc].imm32,
                    .s16_extra = if (pc < s16s.len) s16s[pc].extra else 0,
                };
            } else if (pc < s16s.len and s16s[pc].op == @intFromEnum(bc.Op.new_obj) and s16s[pc].extra != 0) {
                ht[orig_pc].s16_extra = s16s[pc].extra;
            }
        }
        hint_tables[fi] = ht;
    }

    // Snapshot original callee masks and ops so flattening one fn never perturbs another's snapshot.
    const orig_ref_masks = alloc.alloc(RefBitSet, functions.len) catch return error.OutOfMemory;
    defer alloc.free(orig_ref_masks);
    const orig_cr_masks = alloc.alloc(RefBitSet, functions.len) catch return error.OutOfMemory;
    defer alloc.free(orig_cr_masks);
    for (functions, 0..) |*f, i| {
        orig_ref_masks[i] = f.predecoded.may_hold_ref;
        orig_cr_masks[i] = f.predecoded.call_ready_ref_mask;
    }

    for (functions, 0..) |*caller, caller_idx| {
        const f_alloc = caller.predecoded.alloc orelse continue;
        if (!caller.predecoded.has_inst8 or caller.predecoded.has_tile_program or caller.predecoded.vreg_stride != 0) continue;
        if (caller.handlers.len > 0 or caller.reg_count >= 224 or caller.unfused_ops.len == 0) continue;

        const orig_ops = caller.unfused_ops;
        const max_ops_cap: usize = @min(@as(usize, 256), @max(@as(usize, 96), orig_ops.len * 3));
        const skip_call = alloc.alloc(bool, orig_ops.len) catch return error.OutOfMemory;
        defer alloc.free(skip_call);
        @memset(skip_call, false);

        caller_retry: while (true) {
            var flat: FlatMetaLists = .{};
            defer flat.deinit(alloc);
            const caller_orig_to_flat = alloc.alloc(u32, orig_ops.len + 1) catch return error.OutOfMemory;
            defer alloc.free(caller_orig_to_flat);
            const TargetFixup = struct { flat_pc: usize, orig_tgt: u32, is_dst: bool };
            var caller_fixups: std.ArrayListUnmanaged(TargetFixup) = .empty;
            defer caller_fixups.deinit(alloc);
            var span_end_flat_pcs: std.ArrayListUnmanaged(u32) = .empty;
            defer span_end_flat_pcs.deinit(alloc);
            var span_call_pcs: std.ArrayListUnmanaged(u32) = .empty;
            defer span_call_pcs.deinit(alloc);

            var extra_ref_mask = RefBitSet.empty;
            var extra_cr_mask = RefBitSet.empty;
            var next_reg: u16 = caller.reg_count;
            var flat_calls: u16 = 0;

            for (orig_ops, 0..) |ins, pc| {
                caller_orig_to_flat[pc] = @intCast(flat.ops.items.len);
                const op_e: bc.Op = @enumFromInt(ins.op);
                var did_inline = false;
                if (!skip_call[pc] and (op_e == .call_direct or op_e == .call_method or op_e == .call_hot)) {
                    if (ins.imm32 >= 0 and @as(usize, @intCast(ins.imm32)) < functions.len) {
                        const callee_idx: usize = @intCast(ins.imm32);
                        const callee = &functions[callee_idx];
                        if (callee_idx != caller_idx and
                            elig[callee_idx] != .ineligible and
                            !(caller.predecoded.is_pure_scalar_frame and !callee.predecoded.is_pure_scalar_frame) and
                            !(op_e == .call_direct and callee.predecoded.is_pure_scalar_frame) and
                            ins.b == callee.param_count and
                            @as(u32, ins.a) + @as(u32, ins.b) <= caller.reg_count and
                            (ins.dst == 0xFFFF or ins.dst < caller.reg_count) and
                            @as(u32, next_reg) + @as(u32, callee.reg_count) <= 224 and
                            flat.ops.items.len + callee.unfused_ops.len + @as(usize, callee.param_count) + 4 + (orig_ops.len - pc) <= max_ops_cap)
                        {
                            did_inline = true;
                            flat_calls += 1;
                            const span_id: u16 = flat_calls;
                            span_call_pcs.append(alloc, @intCast(pc)) catch return error.OutOfMemory;
                            const reg_base = next_reg;
                            next_reg += callee.reg_count;

                            // Propagate callee's expanded ref masks into caller's mask bitsets.
                            for (0..callee.reg_count) |r| {
                                if (orig_ref_masks[callee_idx].isSet(r) and @as(usize, reg_base) + r < bc.MAX_REGS) {
                                    extra_ref_mask.set(@as(usize, reg_base) + r);
                                }
                                if (orig_cr_masks[callee_idx].isSet(r) and @as(usize, reg_base) + r < bc.MAX_REGS) {
                                    extra_cr_mask.set(@as(usize, reg_base) + r);
                                }
                            }

                            const c_ops = callee.unfused_ops;
                            const void_last_ret = (ins.dst == 0xFFFF and c_ops[c_ops.len - 1].a == 0xFFFF);
                            const call_phys_extra: u8 = if (void_last_ret) 2 else 1;
                            const has_fuel1 = (c_ops[0].op == @intFromEnum(bc.Op.fuel) and c_ops[0].a == 1);
                            const base_cflags: u8 = if (has_fuel1) CALLEE_FLAG_HAS_FUEL1 else 0;

                            // 1. Leading hot-patch guard: `dst = 0xFFFF` avoids fake branch targets;
                            //    `phys_cost = 0` avoids double-charging on guard miss (cost attaches to callee entry).
                            try flat.appendMeta(
                                alloc,
                                .{
                                    .op = @intFromEnum(bc.Op.guard_fn_id),
                                    .dst = 0xFFFF,
                                    .a = 0,
                                    .b = @intFromEnum(bc.GuardFnMode.direct_fn_unpatched),
                                    .imm32 = @intCast(callee_idx),
                                },
                                0,
                                @intCast(caller_idx),
                                @intCast(pc),
                                @intCast(pc),
                                @intCast(pc),
                                span_id,
                                base_cflags | CALLEE_FLAG_IS_GUARD,
                            );

                            // 2. Copy call arguments into fresh non-overlapping callee parameter slots (`cost = 0`).
                            for (0..callee.param_count) |p| {
                                try flat.appendMeta(
                                    alloc,
                                    .{
                                        .op = @intFromEnum(bc.Op.mov),
                                        .dst = reg_base + @as(u16, @intCast(p)),
                                        .a = ins.a + @as(u16, @intCast(p)),
                                    },
                                    0,
                                    @intCast(caller_idx),
                                    @intCast(pc),
                                    @intCast(pc),
                                    0xFFFF_FFFF,
                                    span_id,
                                    base_cflags,
                                );
                            }

                            // 3. Emit remapped callee body, shifting replaced `call` (+ elided void `ret`) cost onto `c_ops[0]`.
                            const c_base_flat: u32 = @intCast(flat.ops.items.len);
                            var c_pc_map: [20]u32 = undefined;
                            var ret_br_fixups: [18]usize = undefined;
                            var ret_br_cnt: usize = 0;

                            for (c_ops, 0..) |cins, cpc| {
                                c_pc_map[cpc] = @intCast(flat.ops.items.len);
                                const cop_e: bc.Op = @enumFromInt(cins.op);
                                const entry_extra: u8 = if (cpc == 0) call_phys_extra else 0;
                                const entry_fuel_flag: u8 = if (cpc == 0 and has_fuel1) CALLEE_FLAG_IS_ENTRY_FUEL else 0;
                                if (cop_e == .ret) {
                                    const is_last = (cpc + 1 == c_ops.len);
                                    if (ins.dst != 0xFFFF) {
                                        const ret_op: bc.DecodedOp = if (cins.a != 0xFFFF)
                                            .{ .op = @intFromEnum(bc.Op.mov), .dst = ins.dst, .a = reg_base + cins.a }
                                        else
                                            .{ .op = @intFromEnum(bc.Op.const_undef), .dst = ins.dst };
                                        try flat.appendMeta(alloc, ret_op, 1 + entry_extra, @intCast(callee_idx), @intCast(cpc), @intCast(pc), 0xFFFF_FFFF, span_id, base_cflags | entry_fuel_flag);
                                    } else if (!is_last or !void_last_ret) {
                                        try flat.appendMeta(alloc, .{ .op = @intFromEnum(bc.Op.nop) }, 1 + entry_extra, @intCast(callee_idx), @intCast(cpc), @intCast(pc), 0xFFFF_FFFF, span_id, base_cflags | entry_fuel_flag);
                                    }
                                    if (!is_last) {
                                        ret_br_fixups[ret_br_cnt] = flat.ops.items.len;
                                        ret_br_cnt += 1;
                                        try flat.appendMeta(alloc, .{ .op = @intFromEnum(bc.Op.br), .imm32 = 0 }, 0, @intCast(callee_idx), @intCast(cpc), @intCast(pc), 0xFFFF_FFFF, span_id, base_cflags);
                                    }
                                } else {
                                    var remapped = cins;
                                    remapDecodedOpRegs(&remapped, reg_base);
                                    if (cop_e == .br or cop_e == .cond_br) {
                                        // Encode callee-relative placeholder in high bit until `c_pc_map` completes.
                                        remapped.imm32 = @bitCast(@as(u32, 0x4000_0000) | @as(u32, @intCast(cins.imm32)));
                                    }
                                    try flat.appendMeta(alloc, remapped, 1 + entry_extra, @intCast(callee_idx), @intCast(cpc), @intCast(pc), 0xFFFF_FFFF, span_id, base_cflags | entry_fuel_flag);
                                }
                            }
                            const c_end_flat: u32 = @intCast(flat.ops.items.len);
                            span_end_flat_pcs.append(alloc, c_end_flat) catch return error.OutOfMemory;
                            for (c_base_flat..c_end_flat) |k| {
                                const fop = flat.ops.items[k].op;
                                if (fop == @intFromEnum(bc.Op.br) or fop == @intFromEnum(bc.Op.cond_br)) {
                                    const raw: u32 = @bitCast(flat.ops.items[k].imm32);
                                    if ((raw & 0x4000_0000) != 0) {
                                        flat.ops.items[k].imm32 = @intCast(c_pc_map[raw & 0x3FFF_FFFF]);
                                    }
                                }
                            }
                            for (ret_br_fixups[0..ret_br_cnt]) |fix_pc| {
                                flat.ops.items[fix_pc].imm32 = @intCast(c_end_flat);
                            }
                        }
                    }
                }
                if (!did_inline) {
                    const kept_flat_pc = flat.ops.items.len;
                    var guard_orig_fb: u32 = 0xFFFF_FFFF;
                    if (op_e == .br or op_e == .cond_br) {
                        if (ins.imm32 >= 0 and @as(usize, @intCast(ins.imm32)) <= orig_ops.len) {
                            caller_fixups.append(alloc, .{ .flat_pc = kept_flat_pc, .orig_tgt = @intCast(ins.imm32), .is_dst = false }) catch return error.OutOfMemory;
                        }
                    } else if (op_e == .macro_branch_loop or
                        (op_e == .guard_fn_id and !isSyntheticGuardFnId(ins.op, ins.b, ins.dst, ins.imm32)) or
                        op_e == .guard_shape)
                    {
                        if (ins.dst <= orig_ops.len) {
                            caller_fixups.append(alloc, .{ .flat_pc = kept_flat_pc, .orig_tgt = ins.dst, .is_dst = true }) catch return error.OutOfMemory;
                        }
                        if (op_e == .guard_fn_id or op_e == .guard_shape) guard_orig_fb = ins.dst;
                    }
                    try flat.appendMeta(alloc, ins, 1, @intCast(caller_idx), @intCast(pc), @intCast(pc), guard_orig_fb, 0, 0);
                }
            }
            if (flat_calls == 0) break;
            caller_orig_to_flat[orig_ops.len] = @intCast(flat.ops.items.len);

            // Remap caller branch targets (`br`/`cond_br` in `imm32`, `macro_branch_loop`/`guard_*` in `dst`).
            for (caller_fixups.items) |fx| {
                const nt = caller_orig_to_flat[fx.orig_tgt];
                if (fx.is_dst) {
                    flat.ops.items[fx.flat_pc].dst = @intCast(nt);
                } else {
                    flat.ops.items[fx.flat_pc].imm32 = @intCast(nt);
                }
            }

            const is_target_pre = alloc.alloc(bool, flat.ops.items.len) catch return error.OutOfMemory;
            defer alloc.free(is_target_pre);
            @memset(is_target_pre, false);
            if (is_target_pre.len > 0) is_target_pre[0] = true;
            for (span_end_flat_pcs.items) |end_pc| {
                if (end_pc < is_target_pre.len) is_target_pre[end_pc] = true;
            }
            for (flat.ops.items) |fins| {
                const fop_e: bc.Op = @enumFromInt(fins.op);
                if (fop_e == .br or fop_e == .cond_br) {
                    if (fins.imm32 >= 0 and @as(usize, @intCast(fins.imm32)) < is_target_pre.len) {
                        is_target_pre[@intCast(fins.imm32)] = true;
                    }
                } else if (fop_e == .macro_branch_loop or
                    (fop_e == .guard_fn_id and !isSyntheticGuardFnId(fins.op, fins.b, fins.dst, fins.imm32)) or
                    fop_e == .guard_shape)
                {
                    if (fins.dst < is_target_pre.len) {
                        is_target_pre[fins.dst] = true;
                    }
                }
            }

            // Run safe straight-line same-object `field_get` CSE (folds `Permute#swap` -> `OP_ARRAY_SWAP_I32_IC`).
            var cse_res = try cseRedundantFieldGets(alloc, &flat, is_target_pre);
            defer cse_res.lists.deinit(alloc);
            defer alloc.free(cse_res.is_target);

            const fl_ops = cse_res.lists.ops.items;
            const fl_targets = cse_res.is_target;
            const fl_costs = cse_res.lists.phys_cost.items;
            const fl_src_fn = cse_res.lists.src_fn.items;
            const fl_src_pc = cse_res.lists.src_pc.items;
            const fl_caller_orig = cse_res.lists.caller_orig_pc.items;
            const fl_guard_call = cse_res.lists.guard_call_pc.items;
            const fl_span_id = cse_res.lists.callee_span_id.items;
            const fl_cflags = cse_res.lists.callee_flags.items;

            // Rebuild caller's fused stream, ref masks, static regtypes, block metadata & Inst8 stream.
            const fused_res = try super_mod.fuseFunctionStream(f_alloc, fl_ops, &.{}, fl_targets);
            const cur_fused_stream = fused_res.fused_stream;
            const cur_fused_handlers = fused_res.fused_handlers;
            const cur_fused_meta = fused_res.fused_meta;
            const cur_has_sentinel = fused_res.has_sentinel;
            errdefer {
                if (cur_fused_stream.len > 0) {
                    if (cur_has_sentinel) f_alloc.free(cur_fused_stream.ptr[0 .. cur_fused_stream.len + 1]) else f_alloc.free(cur_fused_stream);
                }
                if (cur_fused_handlers.len > 0) f_alloc.free(cur_fused_handlers);
                if (cur_fused_meta.len > 0) f_alloc.free(cur_fused_meta);
            }

            // Recompute exact `phys_cost` from per-op synthetic costs before building `fused_blocks`.
            for (cur_fused_stream, 0..) |*s16, fi| {
                const m = cur_fused_meta[fi];
                const st: usize = m.orig_pc;
                const en: usize = @min(st + m.sub_op_count, fl_costs.len);
                var sum: u32 = 0;
                for (st..en) |k| sum += fl_costs[k];
                s16.phys_cost = @intCast(@min(sum, 255));
            }

            // Validate post-fusion callee spans for side-effect-before-deopt safety and compute
            // exact `(META_INLINE_FUEL_REFUND | prefix_phys)` rollback metadata in `ColdInstMeta.reserved`.
            var rejected_any = false;
            {
                const fn_len = cur_fused_stream.len;
                const min_cost = alloc.alloc(u32, fn_len) catch return error.OutOfMemory;
                defer alloc.free(min_cost);
                const max_cost = alloc.alloc(u32, fn_len) catch return error.OutOfMemory;
                defer alloc.free(max_cost);
                const saw_side_in = alloc.alloc(bool, fn_len) catch return error.OutOfMemory;
                defer alloc.free(saw_side_in);
                const saw_fuel_in = alloc.alloc(bool, fn_len) catch return error.OutOfMemory;
                defer alloc.free(saw_fuel_in);
                const reached = alloc.alloc(bool, fn_len) catch return error.OutOfMemory;
                defer alloc.free(reached);
                @memset(reached, false);
                @memset(saw_side_in, false);
                @memset(saw_fuel_in, false);

                var fi_scan: usize = 0;
                while (fi_scan < fn_len) {
                    const m0 = cur_fused_meta[fi_scan];
                    const st0: usize = m0.orig_pc;
                    const sid = if (st0 < fl_span_id.len) fl_span_id[st0] else 0;
                    if (sid == 0) {
                        fi_scan += 1;
                        continue;
                    }
                    const sp_start = fi_scan;
                    var sp_end = fi_scan;
                    var bad_span = false;
                    while (sp_end < fn_len) : (sp_end += 1) {
                        const ms = cur_fused_meta[sp_end];
                        const st: usize = ms.orig_pc;
                        const en: usize = @min(st + ms.sub_op_count, fl_span_id.len);
                        if (st >= fl_span_id.len or fl_span_id[st] != sid) break;
                        for (st..en) |k| {
                            if (fl_span_id[k] != sid) bad_span = true;
                        }
                    }
                    fi_scan = sp_end;
                    if (bad_span) {
                        skip_call[span_call_pcs.items[sid - 1]] = true;
                        rejected_any = true;
                        continue;
                    }

                    // Acyclic forward DP over `[sp_start .. sp_end)`.
                    reached[sp_start] = true;
                    min_cost[sp_start] = 0;
                    max_cost[sp_start] = 0;
                    saw_side_in[sp_start] = false;
                    saw_fuel_in[sp_start] = false;

                    for (sp_start..sp_end) |fi| {
                        if (!reached[fi]) continue;
                        const s16 = cur_fused_stream[fi];
                        const ms = cur_fused_meta[fi];
                        const st: usize = ms.orig_pc;
                        const en: usize = @min(st + ms.sub_op_count, fl_ops.len);

                        var op_is_guard = false;
                        var op_has_entry_fuel = false;
                        var op_has_side_effect = false;
                        for (st..en) |k| {
                            if ((fl_cflags[k] & CALLEE_FLAG_IS_GUARD) != 0) op_is_guard = true;
                            if ((fl_cflags[k] & CALLEE_FLAG_IS_ENTRY_FUEL) != 0) op_has_entry_fuel = true;
                            if (!isPureNoSideEffectOp(@enumFromInt(fl_ops[k].op))) op_has_side_effect = true;
                        }

                        if (!op_is_guard) {
                            const can_mid = fusedOpCanMidDeopt(s16);
                            if (can_mid) {
                                if (saw_side_in[fi] or min_cost[fi] != max_cost[fi] or min_cost[fi] > META_INLINE_PHYS_MASK) {
                                    bad_span = true;
                                    break;
                                }
                                @constCast(cur_fused_meta)[fi].reserved =
                                    (if (saw_fuel_in[fi]) META_INLINE_FUEL_REFUND else 0) |
                                    @as(u16, @intCast(min_cost[fi]));
                            }
                            if (isCondOrUncondBranchOp(s16.op)) {
                                // Branch target deopt (`execStateDeoptTgt`) inspects `fused_meta[tgt].reserved`.
                                const br_tgt_ok = (s16.imm32 >= 0 and @as(usize, @intCast(s16.imm32)) >= sp_start and @as(usize, @intCast(s16.imm32)) < sp_end);
                                if (br_tgt_ok) {
                                    const bt: usize = @intCast(s16.imm32);
                                    if (saw_side_in[fi] or op_has_side_effect) {
                                        bad_span = true;
                                        break;
                                    }
                                    // Mark target checked (populated after DP completes below).
                                    _ = bt;
                                }
                                if (s16.op != @intFromEnum(bc.Op.br) and fi + 1 < sp_end) {
                                    if (saw_side_in[fi] or op_has_side_effect) {
                                        bad_span = true;
                                        break;
                                    }
                                }
                            }
                        }

                        const out_min = min_cost[fi] + s16.phys_cost;
                        const out_max = max_cost[fi] + s16.phys_cost;
                        const out_side = saw_side_in[fi] or (!op_is_guard and op_has_side_effect);
                        const out_fuel = saw_fuel_in[fi] or op_has_entry_fuel;

                        const is_uncond_br = (s16.op == @intFromEnum(bc.Op.br));
                        if (!is_uncond_br and fi + 1 < sp_end) {
                            const nf = fi + 1;
                            if (!reached[nf]) {
                                reached[nf] = true;
                                min_cost[nf] = out_min;
                                max_cost[nf] = out_max;
                                saw_side_in[nf] = out_side;
                                saw_fuel_in[nf] = out_fuel;
                            } else {
                                min_cost[nf] = @min(min_cost[nf], out_min);
                                max_cost[nf] = @max(max_cost[nf], out_max);
                                saw_side_in[nf] = saw_side_in[nf] or out_side;
                                saw_fuel_in[nf] = saw_fuel_in[nf] or out_fuel;
                            }
                        }
                        if (isCondOrUncondBranchOp(s16.op) and s16.imm32 >= 0) {
                            const bt: usize = @intCast(s16.imm32);
                            if (bt >= sp_start and bt < sp_end) {
                                if (!reached[bt]) {
                                    reached[bt] = true;
                                    min_cost[bt] = out_min;
                                    max_cost[bt] = out_max;
                                    saw_side_in[bt] = out_side;
                                    saw_fuel_in[bt] = out_fuel;
                                } else {
                                    min_cost[bt] = @min(min_cost[bt], out_min);
                                    max_cost[bt] = @max(max_cost[bt], out_max);
                                    saw_side_in[bt] = saw_side_in[bt] or out_side;
                                    saw_fuel_in[bt] = saw_fuel_in[bt] or out_fuel;
                                }
                            }
                        }
                    }

                    if (!bad_span) {
                        // Store exact rollback on each in-span branch site `fi` (for `execStateDeoptTgt`
                        // when target stays inside the same callee): handles short-circuit `&&`/`||` merges.
                        for (sp_start..sp_end) |fi| {
                            if (!reached[fi]) continue;
                            const s16 = cur_fused_stream[fi];
                            if (!isCondOrUncondBranchOp(s16.op)) continue;
                            const bt_in_span = (s16.imm32 >= 0 and @as(usize, @intCast(s16.imm32)) >= sp_start and @as(usize, @intCast(s16.imm32)) < sp_end);
                            const fall_in_span = (s16.op != @intFromEnum(bc.Op.br) and fi + 1 < sp_end);
                            if (!bt_in_span and !fall_in_span) continue;
                            const out_min_br = min_cost[fi] + s16.phys_cost;
                            const out_max_br = max_cost[fi] + s16.phys_cost;
                            if (out_min_br != out_max_br or out_min_br > META_INLINE_PHYS_MASK) {
                                bad_span = true;
                                break;
                            }
                            var br_has_fuel = saw_fuel_in[fi];
                            const ms_br = cur_fused_meta[fi];
                            const st_br: usize = ms_br.orig_pc;
                            const en_br: usize = @min(st_br + ms_br.sub_op_count, fl_cflags.len);
                            for (st_br..en_br) |k| {
                                if ((fl_cflags[k] & CALLEE_FLAG_IS_ENTRY_FUEL) != 0) br_has_fuel = true;
                            }
                            @constCast(cur_fused_meta)[fi].reserved =
                                (if (br_has_fuel) META_INLINE_FUEL_REFUND else 0) |
                                @as(u16, @intCast(out_min_br));
                        }
                    }

                    if (bad_span) {
                        skip_call[span_call_pcs.items[sid - 1]] = true;
                        rejected_any = true;
                    }
                }
            }
            if (rejected_any) {
                if (cur_fused_stream.len > 0) {
                    if (cur_has_sentinel) f_alloc.free(cur_fused_stream.ptr[0 .. cur_fused_stream.len + 1]) else f_alloc.free(cur_fused_stream);
                }
                if (cur_fused_handlers.len > 0) f_alloc.free(cur_fused_handlers);
                if (cur_fused_meta.len > 0) f_alloc.free(cur_fused_meta);
                continue :caller_retry;
            }

            const fused_blocks = try buildFusedBlocks(f_alloc, cur_fused_stream, cur_fused_handlers);
        errdefer if (fused_blocks.len > 0) {
            if (cur_has_sentinel) f_alloc.free(fused_blocks.ptr[0 .. fused_blocks.len + 1]) else f_alloc.free(fused_blocks);
        };

        var ref_info = analyzeMayHoldRef(fl_ops, caller.predecoded.ref_reg_mask_in);
        ref_info.mask.setUnion(extra_ref_mask);
        propagateRefClosure(fl_ops, &ref_info.mask);
        const ref_count = ref_info.mask.count();
        var max_r: u16 = 0;
        if (ref_count > 0) {
            const wb: usize = @bitSizeOf(RefBitSet.MaskInt);
            var wi: usize = ref_info.mask.masks.len;
            while (wi > 0) {
                wi -= 1;
                if (ref_info.mask.masks[wi] != 0) {
                    max_r = @intCast(wi * wb + ((wb - 1) - @clz(ref_info.mask.masks[wi])));
                    break;
                }
            }
        }
        ref_info.max_ref_reg = max_r;
        ref_info.is_pure_scalar_frame = (ref_count == 0);

        const reg_ops = alloc.dupe(bc.DecodedOp, fl_ops) catch return error.OutOfMemory;
        defer alloc.free(reg_ops);
        for (reg_ops) |*ro| {
            if (isSyntheticGuardFnId(ro.op, ro.b, ro.dst, ro.imm32)) {
                ro.* = .{ .op = @intFromEnum(bc.Op.nop) };
            }
        }

        var reg_types = try regtypes.analyzeStaticRegTypesWithParams(f_alloc, reg_ops, &.{}, &ref_info.mask, caller.param_count);
        errdefer if (reg_types.entry_tags.len > 0) f_alloc.free(reg_types.entry_tags);

        try regtypes.specializeFusedStream(
            f_alloc,
            cur_fused_stream,
            cur_fused_meta,
            reg_ops,
            &.{},
            &ref_info.mask,
            &.{},
            &reg_types,
        );

        var call_ready_ref_mask = ref_info.mask;
        call_ready_ref_mask.setUnion(extra_cr_mask);
        const p_lim_cr = @min(@as(usize, caller.param_count), reg_types.entry_tags.len);
        for (0..p_lim_cr) |pr| {
            if (pr < bc.MAX_REGS and !reg_types.is_static_scalar.isSet(pr)) call_ready_ref_mask.set(pr);
        }
        for (fl_ops) |u_ins| {
            const u_op: bc.Op = @enumFromInt(u_ins.op);
            if (u_op == .call_direct or u_op == .call_hot or u_op == .call_host or u_op == .host_call) {
                if (u_ins.dst < bc.MAX_REGS and !reg_types.is_static_scalar.isSet(u_ins.dst)) call_ready_ref_mask.set(u_ins.dst);
            }
        }
        propagateRefClosure(fl_ops, &call_ready_ref_mask);

        const et_u64_words = (reg_types.entry_tags.len + 7) / 8;
        const entry_tags_u64: []u64 = if (et_u64_words > 0) (f_alloc.alloc(u64, et_u64_words) catch return error.OutOfMemory) else &.{};
        errdefer if (entry_tags_u64.len > 0) f_alloc.free(entry_tags_u64);
        if (et_u64_words > 0) {
            @memset(entry_tags_u64, 0);
            const dst_b = std.mem.sliceAsBytes(entry_tags_u64);
            const src_b = std.mem.sliceAsBytes(reg_types.entry_tags);
            @memcpy(dst_b[0..src_b.len], src_b);
        }

        const array_ics: []u8 = if (reg_types.array_ic_count > 0) (f_alloc.alloc(u8, reg_types.array_ic_count) catch return error.OutOfMemory) else &.{};
        errdefer if (array_ics.len > 0) f_alloc.free(array_ics);
        if (array_ics.len > 0) @memset(array_ics, 0xFF);

        const f_len = cur_fused_stream.len;
        const use_inst8 = f_len > 0 and canBuildInst8Stream(fl_ops, cur_fused_stream, caller.param_count, reg_types.entry_tags.len);
        if (!use_inst8) {
            // Free candidate allocations and keep original predecoded intact if register cap exceeded.
            if (array_ics.len > 0) f_alloc.free(array_ics);
            if (entry_tags_u64.len > 0) f_alloc.free(entry_tags_u64);
            if (reg_types.entry_tags.len > 0) f_alloc.free(reg_types.entry_tags);
            if (fused_blocks.len > 0) {
                if (cur_has_sentinel) f_alloc.free(fused_blocks.ptr[0 .. fused_blocks.len + 1]) else f_alloc.free(fused_blocks);
            }
            if (cur_fused_stream.len > 0) {
                if (cur_has_sentinel) f_alloc.free(cur_fused_stream.ptr[0 .. cur_fused_stream.len + 1]) else f_alloc.free(cur_fused_stream);
            }
            if (cur_fused_handlers.len > 0) f_alloc.free(cur_fused_handlers);
            if (cur_fused_meta.len > 0) f_alloc.free(cur_fused_meta);
            break :caller_retry;
        }

        const local_arr_kinds = inferLocalArrayKinds(fl_ops, caller.param_count);
        const alloc_len = if (cur_has_sentinel) f_len + 1 else f_len;
        const inst8_buf = f_alloc.alignedAlloc(Inst8, .@"16", alloc_len) catch return error.OutOfMemory;
        for (cur_fused_stream, 0..) |*ins, i| {
            const flat_pc: usize = if (i < cur_fused_meta.len) cur_fused_meta[i].orig_pc else i;
            const dst8: u8 = if (ins.dst == 0xFFFF) NO_REG8 else @truncate(ins.dst);
            var out_a: u8 = if (ins.a == 0xFFFF) NO_REG8 else @truncate(ins.a);
            var out_b: u8 = if (ins.b == 0xFFFF) NO_REG8 else @truncate(ins.b);
            var out_imm32: i32 = ins.imm32;
            var out_op: u8 = if (regtypes.isWarmPureSidecarOp(ins.op))
                regtypes.OP_WARM_PURE_SIDECAR
            else if (regtypes.isInternalInst8Alias(ins.op))
                regtypes.OP_COLD_SIDECAR
            else if (regtypes.isHotInst8OpcodeRuntime(ins.op))
                ins.op
            else
                regtypes.OP_COLD_SIDECAR;

            switch (ins.op) {
                regtypes.OP_SUPER_ADD_I32_IMM_SS => if ((ins.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) == 0) {
                    out_op = regtypes.OP_ADD_I32_IMM_SS;
                },
                regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS => if ((ins.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) == 0) {
                    const mode = ins.extra & 3;
                    if (mode == 0) { out_op = regtypes.OP_SUB_I32_IMM_SS; out_b = 0; }
                    else if (mode == 1) { out_op = regtypes.OP_SUB_I32_IMM_SS; out_b = 1; }
                    else { out_op = regtypes.OP_MUL_I32_IMM_SS; }
                },
                @intFromEnum(bc.Op.super_br_if_lt_i32) => if (ins.dst == 0xFFFF) {
                    out_op = regtypes.OP_BR_IF_LT_I32_FAST;
                },
                @intFromEnum(bc.Op.super_br_if_cmp_i32), @intFromEnum(bc.Op.super_fuel_br_if_cmp) => if (ins.dst == 0xFFFF) {
                    const with_fuel = (ins.op == @intFromEnum(bc.Op.super_fuel_br_if_cmp));
                    const ck: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xFF)));
                    const inv = ((ins.extra >> 8) & 1) != 0;
                    switch (ck) {
                        .lt_i32 => {
                            if (!inv) out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LT_I32_FAST else regtypes.OP_BR_IF_LT_I32_FAST
                            else { out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LE_I32_FAST else regtypes.OP_BR_IF_LE_I32_FAST; const t = out_a; out_a = out_b; out_b = t; }
                        },
                        .le_i32 => {
                            if (!inv) out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LE_I32_FAST else regtypes.OP_BR_IF_LE_I32_FAST
                            else { out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LT_I32_FAST else regtypes.OP_BR_IF_LT_I32_FAST; const t = out_a; out_a = out_b; out_b = t; }
                        },
                        .gt_i32 => {
                            if (!inv) { out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LT_I32_FAST else regtypes.OP_BR_IF_LT_I32_FAST; const t = out_a; out_a = out_b; out_b = t; }
                            else out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LE_I32_FAST else regtypes.OP_BR_IF_LE_I32_FAST;
                        },
                        .ge_i32 => {
                            if (!inv) { out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LE_I32_FAST else regtypes.OP_BR_IF_LE_I32_FAST; const t = out_a; out_a = out_b; out_b = t; }
                            else out_op = if (with_fuel) regtypes.OP_FUEL_BR_IF_LT_I32_FAST else regtypes.OP_BR_IF_LT_I32_FAST;
                        },
                        .eq_strict, .ne_strict => {
                            const same_int = ins.a < reg_types.entry_tags.len and ins.b < reg_types.entry_tags.len and
                                reg_types.is_static_scalar.isSet(ins.a) and reg_types.is_static_scalar.isSet(ins.b) and
                                reg_types.entry_tags[ins.a] == reg_types.entry_tags[ins.b] and
                                (reg_types.entry_tags[ins.a] == .i32 or reg_types.entry_tags[ins.a] == .u32 or reg_types.entry_tags[ins.a] == .bool);
                            if (same_int) {
                                const want_ne = (ck == .ne_strict) != inv;
                                out_op = if (with_fuel)
                                    (if (want_ne) regtypes.OP_FUEL_BR_IF_NE_I32_FAST else regtypes.OP_FUEL_BR_IF_EQ_I32_FAST)
                                else
                                    (if (want_ne) regtypes.OP_BR_IF_NE_I32_FAST else regtypes.OP_BR_IF_EQ_I32_FAST);
                            }
                        },
                        else => {},
                    }
                },
                @intFromEnum(bc.Op.super_br_if_eq_imm) => if ((ins.extra & 1) != 0) {
                    out_op = if ((ins.extra & 2) != 0) regtypes.OP_BR_IF_NOT_NULL_FAST else regtypes.OP_BR_IF_NULL_FAST;
                },
                @intFromEnum(bc.Op.call_direct), @intFromEnum(bc.Op.call_method), @intFromEnum(bc.Op.call_hot) => {
                    if (ins.imm32 >= 0 and @as(u32, @intCast(ins.imm32)) <= regtypes.CALL_IMM_TARGET_MASK) {
                        const imm_u: u32 = @as(u32, @intCast(ins.imm32)) |
                            (if ((ins.extra & regtypes.CALL_FLAG_OVERLAP_OK) != 0) regtypes.CALL_IMM_OVERLAP_BIT else 0);
                        out_imm32 = @bitCast(imm_u);
                    }
                },
                @intFromEnum(bc.Op.array_set) => if ((ins.extra & super_mod.ARRAY_SET_EXTRA_SWAP) != 0) {
                    if ((ins.extra & super_mod.ARRAY_SET_EXTRA_SWAP_SCRATCH) != 0) { out_op = regtypes.OP_ARRAY_SWAP_I32_IC; out_imm32 = 1; }
                    else if (ins.a < bc.MAX_REGS and local_arr_kinds[ins.a] == 6) { out_op = regtypes.OP_ARRAY_SWAP_I32_IC; out_imm32 = 0; }
                    else if (ins.a < bc.MAX_REGS and local_arr_kinds[ins.a] == 11) { out_op = regtypes.OP_ARRAY_SWAP_I32_IC; out_imm32 = 2; }
                    else { out_op = regtypes.OP_ARRAY_SWAP_I32_IC; out_imm32 = 3; }
                },
                regtypes.OP_ARRAY_GET_IC => {
                    if (ins.b < reg_types.entry_tags.len and reg_types.is_static_scalar.isSet(ins.b) and
                        (reg_types.entry_tags[ins.b] == .i32 or reg_types.entry_tags[ins.b] == .u32) and ins.a < bc.MAX_REGS)
                    {
                        const ak = local_arr_kinds[ins.a];
                        const dst_ss = ins.dst < reg_types.entry_tags.len and reg_types.is_static_scalar.isSet(ins.dst);
                        if (ak == 6) { out_op = regtypes.OP_ARRAY_GET_I32_IC_SS; out_imm32 = if (dst_ss and reg_types.entry_tags[ins.dst] == .i32) 1 else 0; }
                        else if (ak == 11) { out_op = regtypes.OP_ARRAY_GET_F64_IC_SS; out_imm32 = if (dst_ss and reg_types.entry_tags[ins.dst] == .f64) 1 else 0; }
                        else if (ak == 3) { out_op = regtypes.OP_ARRAY_GET_BOOL_IC_SS; out_imm32 = if (dst_ss and reg_types.entry_tags[ins.dst] == .bool) 1 else 0; }
                        else if (ak == 12 and ins.dst < bc.MAX_REGS and ref_info.mask.isSet(ins.dst)) { out_op = regtypes.OP_ARRAY_GET_PACKED_REF_IC; }
                    }
                },
                regtypes.OP_ARRAY_SET_IC => {
                    if (ins.b < reg_types.entry_tags.len and reg_types.is_static_scalar.isSet(ins.b) and
                        (reg_types.entry_tags[ins.b] == .i32 or reg_types.entry_tags[ins.b] == .u32) and ins.a < bc.MAX_REGS and
                        ins.dst < reg_types.entry_tags.len and reg_types.is_static_scalar.isSet(ins.dst))
                    {
                        const ak = local_arr_kinds[ins.a];
                        const vt = reg_types.entry_tags[ins.dst];
                        if (ak == 6 and vt == .i32) out_op = regtypes.OP_ARRAY_SET_I32_IC_SS
                        else if (ak == 11 and vt == .f64) out_op = regtypes.OP_ARRAY_SET_F64_IC_SS
                        else if (ak == 3 and vt == .bool) out_op = regtypes.OP_ARRAY_SET_BOOL_IC_SS;
                    }
                },
                @intFromEnum(bc.Op.conv_scalar) => if (ins.extra == regtypes.CONV_EXTRA_STATIC_I32_TO_U32) {
                    out_op = regtypes.OP_CONV_I32_TO_U32_SS;
                },
                @intFromEnum(bc.Op.field_get), @intFromEnum(bc.Op.field_set), @intFromEnum(bc.Op.new_obj), @intFromEnum(bc.Op.clone_obj) => {
                    if (flat_pc < fl_src_fn.len) {
                        const sfn = fl_src_fn[flat_pc];
                        const spc = fl_src_pc[flat_pc];
                        if (sfn < hint_tables.len and spc < hint_tables[sfn].len) {
                            const h = hint_tables[sfn][spc];
                            if (ins.op == @intFromEnum(bc.Op.new_obj) and h.s16_extra != 0) ins.extra = h.s16_extra;
                            if (h.op != 0) {
                                out_op = h.op;
                                out_b = h.b;
                                out_imm32 = h.imm32;
                                if (h.op == regtypes.OP_FIELD_GET_COMPACT_SCALAR) {
                                    const pu: u32 = @bitCast(h.imm32);
                                    const tag_byte: u8 = @truncate((pu >> 16) & 0x7F);
                                    const dst_is_ss: u32 = if (ins.dst < reg_types.entry_tags.len and
                                        reg_types.is_static_scalar.isSet(ins.dst) and
                                        @intFromEnum(reg_types.entry_tags[ins.dst]) == tag_byte) (1 << 23) else 0;
                                    out_imm32 = @bitCast((pu & ~@as(u32, 1 << 23)) | dst_is_ss);
                                }
                            }
                        }
                    }
                },
                else => {},
            }

            // Restore exact caller `orig_pc` for deopt (`guard_fn_id`/`guard_shape`) and diagnostics.
            if (flat_pc < fl_guard_call.len and fl_guard_call[flat_pc] != 0xFFFF_FFFF and
                (ins.op == @intFromEnum(bc.Op.guard_fn_id) or ins.op == @intFromEnum(bc.Op.guard_shape)))
            {
                ins.extra = fl_guard_call[flat_pc];
                @constCast(cur_fused_meta)[i].orig_pc = fl_caller_orig[flat_pc];
            } else if (flat_pc < fl_caller_orig.len) {
                @constCast(cur_fused_meta)[i].orig_pc = fl_caller_orig[flat_pc];
            }

            inst8_buf[i] = .{ .op = out_op, .dst = dst8, .a = out_a, .b = out_b, .imm32 = out_imm32 };
        }
        if (cur_has_sentinel) {
            inst8_buf[f_len] = .{ .op = @intFromEnum(bc.Op.ret), .dst = 0, .a = NO_REG8, .b = 0, .imm32 = 0 };
        }

        // Preserve caller's original `unfused_stream` (for `guard_fn_id` deopt & `DebugHook`).
        const saved_unfused = caller.predecoded.unfused_stream;
        const saved_spans = caller.predecoded.cold.spans;
        const saved_ref_in = caller.predecoded.ref_reg_mask_in;
        const hot_unfused_bytes = saved_unfused.len * @sizeOf(PredecodedInst);
        const hot_fused_bytes = f_len * @sizeOf(Inst8);
        const cold_side_table_bytes = f_len * @sizeOf(PredecodedInst) + array_ics.len +
            saved_spans.len * @sizeOf(bc.SourceSpan) + cur_fused_meta.len * @sizeOf(ColdInstMeta) +
            cur_fused_handlers.len * @sizeOf(bc.ExceptionHandler) + fused_blocks.len * @sizeOf(BlockMeta);

        caller.predecoded.unfused_stream = &.{};
        caller.predecoded.deinit(f_alloc);
        caller.predecoded = .{
            .unfused_stream = saved_unfused,
            .fused_stream = cur_fused_stream,
            .inst8_stream = inst8_buf[0..f_len],
            .array_ics = array_ics,
            .fused_blocks = fused_blocks,
            .fused_handlers = cur_fused_handlers,
            .cold = .{ .spans = saved_spans, .fused_meta = cur_fused_meta },
            .may_hold_ref = ref_info.mask,
            .call_ready_ref_mask = call_ready_ref_mask,
            .max_ref_reg = ref_info.max_ref_reg,
            .is_pure_scalar_frame = ref_info.is_pure_scalar_frame,
            .entry_tags = reg_types.entry_tags,
            .entry_tags_u64 = entry_tags_u64,
            .is_static_scalar = reg_types.is_static_scalar,
            .call_window_overlap_regs = reg_types.call_window_overlap_regs,
            .uninit_scalar_mask = reg_types.uninit_scalar_mask,
            .has_uninit_scalars = reg_types.has_uninit_scalars,
            .has_uninit_nonparam_scalars = reg_types.has_uninit_nonparam_scalars,
            .param_count = caller.param_count,
            .static_scalar_count = reg_types.static_scalar_count,
            .vtable_ic_count = reg_types.vtable_ic_count,
            .array_ic_count = reg_types.array_ic_count,
            .has_sentinel = cur_has_sentinel,
            .has_inst8 = true,
            .flattened_call_count = flat_calls,
            .alloc = f_alloc,
            .ref_reg_mask_in = saved_ref_in,
            .stats = .{
                .hot_unfused_bytes = hot_unfused_bytes,
                .hot_fused_bytes = hot_fused_bytes,
                .cold_side_table_bytes = cold_side_table_bytes,
                .total_predecode_bytes = hot_unfused_bytes + hot_fused_bytes + cold_side_table_bytes,
                .unfused_inst_count = saved_unfused.len,
                .fused_inst_count = f_len,
                .superinstructions_fused = fused_res.histogram.total(),
                .fusion_skipped_by_target = fused_res.skipped_by_target,
                .fusion_counts = fused_res.histogram,
            },
        };
        caller.reg_count = next_reg;
        break :caller_retry;
        }
    }
}

test "Inst8 layout is compact 8 bytes, PredecodedInst is 16 bytes, and cold side table resolves exact spans" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Inst8));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(PredecodedInst));

    const alloc = std.testing.allocator;
    const ops = [_]bc.DecodedOp{
        .{ .op = @intFromEnum(bc.Op.fuel), .a = 1, .aux = 0 },
        .{ .op = @intFromEnum(bc.Op.const_i32), .dst = 1, .imm32 = 7, .aux = 1 },
        .{ .op = @intFromEnum(bc.Op.add_i32), .dst = 0, .a = 0, .b = 1, .aux = 2 },
        .{ .op = @intFromEnum(bc.Op.ret), .a = 0, .aux = 3 },
    };
    const spans = [_]bc.SourceSpan{
        .{ .start = 0, .end = 5 },
        .{ .start = 10, .end = 15 },
        .{ .start = 16, .end = 24 },
        .{ .start = 25, .end = 30 },
    };
    const targets = [_]bool{ true, false, false, false };

    var pf = try buildPredecodedFunction(alloc, &ops, &spans, &.{}, &targets);
    defer pf.deinit(alloc);

    try std.testing.expect(pf.has_inst8);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(pf.unfused_stream.ptr) % 16);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(pf.inst8_stream.ptr) % 16);
    try std.testing.expectEqual(@as(usize, 4), pf.stats.unfused_inst_count);
    try std.testing.expectEqual(@as(usize, 3), pf.stats.fused_inst_count);
    try std.testing.expectEqual(@as(u32, 1), pf.stats.superinstructions_fused);
    try std.testing.expectEqual(@as(usize, 64), pf.stats.hot_unfused_bytes);
    try std.testing.expectEqual(@as(usize, 24), pf.stats.hot_fused_bytes);
    try std.testing.expect(pf.stats.cold_side_table_bytes > 0);
    try std.testing.expectEqual(
        pf.stats.hot_unfused_bytes + pf.stats.hot_fused_bytes + pf.stats.cold_side_table_bytes,
        pf.stats.total_predecode_bytes,
    );

    const s0 = pf.spanAt(true, 1, 0);
    const s1 = pf.spanAt(true, 1, 1);
    try std.testing.expectEqual(@as(u32, 10), s0.start);
    try std.testing.expectEqual(@as(u32, 16), s1.start);
    try std.testing.expectEqual(@as(u32, 24), s1.end);
}
