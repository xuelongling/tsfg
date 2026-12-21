// SPDX-License-Identifier: MIT
//! Post-Verification Immutable Predecoded Instruction Stream & Cold Diagnostic Side Table (VM-4B).
//! Separates compact 8-byte hot `Inst8` dispatch stream (`8` instructions per 64-byte L1d cache line)
//! from 16-byte sidecar/unfused `PredecodedInst`, per-site `array_ics`, source-map spans, and
//! trap-budget metadata, with exact load-time memory accounting.
const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const super_mod = @import("superinstructions.zig");
pub const regtypes = @import("predecode-regtypes.zig");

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
pub const ColdInstMeta = struct {
    orig_pc: u32 = 0,
    /// Original instruction count executed up to and including a mid-sequence trap (0 = use sub_offset + 1).
    trap_phys_cost: u8 = 0,
    sub_op_count: u8 = 1,
    reserved: u16 = 0,
};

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
pub const RefBitSet = std.bit_set.StaticBitSet(bc.MAX_REGS);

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
    /// Highest register index set in `may_hold_ref` (0 when pure scalar).
    max_ref_reg: u16 = 0,
    /// True iff `may_hold_ref.count() == 0` (enables O(1) GC frame skip).
    is_pure_scalar_frame: bool = true,
    /// Entry-time tag template: static-scalar slots hold their deterministic `ValTag`, dynamic slots hold `.@"undefined"`.
    entry_tags: []const bc.ValTag = &.{},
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

inline fn isTraceTerminator(op_e: bc.Op) bool {
    return switch (op_e) {
        .br, .cond_br, .ret, .throw_exc, .unreachable_trap, .call_direct, .call_method, .call_hot, .call_vtable, .call_indirect, .call_host, .host_call, .macro_branch_loop, .super_br_if_eq_imm, .super_br_if_lt_i32, .super_br_if_cmp_i32, .super_fuel_br_if_cmp, .super_for_inc_lt_backedge, .super_for_inc_imm_backedge => true,
        else => false,
    };
}

pub fn buildFusedBlocks(
    allocator: std.mem.Allocator,
    fused_stream: []const PredecodedInst,
    fused_handlers: []const bc.ExceptionHandler,
) bc.VerifyError![]const BlockMeta {
    _ = fused_handlers;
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
        const op_e: bc.Op = @enumFromInt(ins.op);
        if (isTraceTerminator(op_e)) {
            cur_cost = ins.phys_cost;
            cur_end = @intCast(i + 1);
        } else {
            cur_cost += ins.phys_cost;
        }
        blocks[i] = .{
            .phys_cost = @intCast(cur_cost),
            .end_pc = cur_end,
        };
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
    if (param_count > 255 or entry_tags_len > 255) return false;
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
    errdefer {
        if (fused_res.fused_stream.len > 0) {
            if (fused_res.has_sentinel) {
                allocator.free(fused_res.fused_stream.ptr[0 .. fused_res.fused_stream.len + 1]);
            } else {
                allocator.free(fused_res.fused_stream);
            }
        }
        if (fused_res.fused_handlers.len > 0) allocator.free(fused_res.fused_handlers);
        if (fused_res.fused_meta.len > 0) allocator.free(fused_res.fused_meta);
    }

    const fused_blocks = try buildFusedBlocks(allocator, fused_res.fused_stream, fused_res.fused_handlers);
    errdefer if (fused_blocks.len > 0) {
        if (fused_res.has_sentinel) {
            allocator.free(fused_blocks.ptr[0 .. fused_blocks.len + 1]);
        } else {
            allocator.free(fused_blocks);
        }
    };

    const ref_info = analyzeMayHoldRef(unfused_decoded, ref_reg_mask);
    var reg_types = try regtypes.analyzeStaticRegTypesWithParams(allocator, unfused_decoded, handlers, &ref_info.mask, param_count);
    errdefer if (reg_types.entry_tags.len > 0) allocator.free(reg_types.entry_tags);

    try regtypes.specializeFusedStream(
        allocator,
        fused_res.fused_stream,
        fused_res.fused_meta,
        unfused_decoded,
        handlers,
        &ref_info.mask,
        type_table,
        &reg_types,
    );

    const array_ics: []u8 = if (reg_types.array_ic_count > 0)
        (allocator.alloc(u8, reg_types.array_ic_count) catch return error.OutOfMemory)
    else
        &.{};
    errdefer if (array_ics.len > 0) allocator.free(array_ics);
    if (array_ics.len > 0) @memset(array_ics, 0xFF);

    const f_len = fused_res.fused_stream.len;
    const use_inst8 = f_len > 0 and canBuildInst8Stream(unfused_decoded, fused_res.fused_stream, param_count, reg_types.entry_tags.len);
    var inst8_slice: []align(16) const Inst8 = &.{};
    if (use_inst8) {
        const alloc_len = if (fused_res.has_sentinel) f_len + 1 else f_len;
        const inst8_buf = allocator.alignedAlloc(Inst8, .@"16", alloc_len) catch return error.OutOfMemory;
        for (fused_res.fused_stream, 0..) |ins, i| {
            inst8_buf[i] = .{
                .op = ins.op,
                .dst = if (ins.dst == 0xFFFF) NO_REG8 else @truncate(ins.dst),
                .a = if (ins.a == 0xFFFF) NO_REG8 else @truncate(ins.a),
                .b = if (ins.b == 0xFFFF) NO_REG8 else @truncate(ins.b),
                .imm32 = ins.imm32,
            };
        }
        if (fused_res.has_sentinel) {
            inst8_buf[f_len] = .{
                .op = @intFromEnum(bc.Op.ret),
                .dst = 0,
                .a = NO_REG8,
                .b = 0,
                .imm32 = 0,
            };
        }
        inst8_slice = inst8_buf[0..f_len];
    }

    const hot_unfused_bytes = unfused_buf.len * @sizeOf(PredecodedInst);
    const hot_fused_bytes = if (use_inst8) f_len * @sizeOf(Inst8) else f_len * @sizeOf(PredecodedInst);
    const sidecar_bytes = (if (use_inst8) f_len * @sizeOf(PredecodedInst) else 0) + array_ics.len;
    const cold_side_table_bytes =
        sidecar_bytes +
        cold_spans.len * @sizeOf(bc.SourceSpan) +
        fused_res.fused_meta.len * @sizeOf(ColdInstMeta) +
        fused_res.fused_handlers.len * @sizeOf(bc.ExceptionHandler) +
        fused_blocks.len * @sizeOf(BlockMeta);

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
        .fused_stream = fused_res.fused_stream,
        .inst8_stream = inst8_slice,
        .array_ics = array_ics,
        .fused_blocks = fused_blocks,
        .fused_handlers = fused_res.fused_handlers,
        .cold = .{
            .spans = cold_spans,
            .fused_meta = fused_res.fused_meta,
        },
        .may_hold_ref = ref_info.mask,
        .max_ref_reg = ref_info.max_ref_reg,
        .is_pure_scalar_frame = ref_info.is_pure_scalar_frame,
        .entry_tags = reg_types.entry_tags,
        .is_static_scalar = reg_types.is_static_scalar,
        .call_window_overlap_regs = reg_types.call_window_overlap_regs,
        .uninit_scalar_mask = reg_types.uninit_scalar_mask,
        .has_uninit_scalars = reg_types.has_uninit_scalars,
        .has_uninit_nonparam_scalars = reg_types.has_uninit_nonparam_scalars,
        .param_count = param_count,
        .static_scalar_count = reg_types.static_scalar_count,
        .vtable_ic_count = reg_types.vtable_ic_count,
        .array_ic_count = reg_types.array_ic_count,
        .has_sentinel = fused_res.has_sentinel,
        .has_inst8 = use_inst8,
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

    var work: std.ArrayListUnmanaged(usize) = .empty;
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
                const tgt: usize = ins.dst;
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

fn appendOptGoalJsonEscaped(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, s: []const u8) !void {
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

    var fn_entries: std.ArrayListUnmanaged(u8) = .empty;
    defer fn_entries.deinit(allocator);
    var emitted_fns: usize = 0;

    for (mod.functions, 0..) |*f, f_idx| {
        var cold_cnt: usize = 0;
        var dyn_op_cnt: usize = 0;
        var arr_op_cnt: usize = 0;
        var first_cold_name: []const u8 = "";

        for (f.predecoded.fused_stream) |ins| {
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
                arr_op_cnt += 1;
            }
        }

        var poly_cnt: usize = 0;
        const reg_lim: usize = f.reg_count;
        const param_lim: usize = f.param_count;
        var reg_written_scalar = [_]bool{false} ** bc.MAX_REGS;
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
    var out: std.ArrayListUnmanaged(u8) = .empty;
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
