// SPDX-License-Identifier: MIT
//! 2-Plane (`vals` + `tags`), 8-Byte `Inst8`, Zero-Frame Leaf Tail-Call VM Dispatch Engine (VM-4A/4B/4C).
//!
//! Architecture:
//!   - 5-GPR register-pinned signature `(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState)`
//!     mapped to `x86_64_preserve_none` (`%r12, %r13, %r14, %r15, %rdi`), leaving scratch GPRs + 16 XMMs free.
//!   - ~180 hot opcodes instantiate dedicated zero-frame leaf handlers (`<= 32,768 B` `.text` L1i budget,
//!     ZERO `callq`, ZERO `push`/`pop` stack frames on every bytecode step) while all remaining medium/cold
//!     opcodes share `noinline fn execColdDispatchArm` / `execColdPureArm`.
//!   - 8-byte `Inst8` hot stream packs 8 instructions per 64-byte L1d cache line; multi-operand/IC metadata
//!     lives in 1:1 sidecar `fs.side16_base` and dense `fs.array_ics`.

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const numeric_ops = @import("../core/numeric-ops.zig");
const values = @import("../core/values.zig");
const predecode = @import("predecode.zig");
const regtypes = @import("predecode-regtypes.zig");
const super_mod = @import("superinstructions.zig");
const dispatch_simd = @import("dispatch-simd.zig");
const dispatch_tile_simd = @import("dispatch-tile-simd.zig");
const dispatch_objects = @import("dispatch-objects.zig");
const dispatch_scratch_vec = @import("dispatch-scratch-vec.zig");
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
const Inst8 = predecode.Inst8;
const NO_REG8 = predecode.NO_REG8;
const PredecodedInst = predecode.PredecodedInst;
const BlockMeta = predecode.BlockMeta;
const OVERFLOW_SP = call_frames_mod.OVERFLOW_SP;

const ptrFromRaw = helpers.ptrFromRaw;
const rawFromPtr = helpers.rawFromPtr;
const rI32 = helpers.rI32;
const rU32 = helpers.rU32;
const rF32 = helpers.rF32;
const rF64 = helpers.rF64;
const syncFuel = helpers.syncFuel;
const pcFromIp8 = helpers.pcFromIp8;
const writeDyn = helpers.writeDyn;
const writeRefKeepTag = helpers.writeRefKeepTag;
const toTypedInline = helpers.toTypedInline;

const TAIL_DISPATCH_SUPPORTED = !@import("builtin").target.cpu.arch.isWasm();
const TAIL_MOD: std.lang.CallModifier = .always_tail;
pub const TAIL_CC: std.lang.CallingConvention = switch (@import("builtin").target.cpu.arch) {
    .x86_64 => .{ .x86_64_preserve_none = .{} },
    .aarch64 => .{ .aarch64_preserve_none = .{} },
    else => .auto,
};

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
    vm: *VmInstance,
    phys_ops: u64,
    entry_fctx: *FrameExecCtx,
    entry_cf_sp: usize,
    entry_cs_len: usize,
    depth_limit: u32,
    cur_mod: *const bc.VerifiedModule,
    cur_func: *const bc.VerifiedFunction,
    cur_fn_idx: u32,
    const_f64: [*]const u64,
    ops_base: [*]const Inst8,
    side16_base: [*]align(16) const PredecodedInst,
    array_ics: [*]u8,
    blocks: [*]const BlockMeta,
    cur_base_sp: usize,
    cur_frame_idx: usize,
    cur_reg_count: u16,
    scalars: [*]u64,
    tags: [*]ValTag,
    vregs: [*]align(16) [4]f32 = undefined,
    cur_vreg_base: usize = 0,
    cur_vreg_stride: u16 = 0,
    vregs_ever_active: bool = false,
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
    compact_descs: [*]const predecode.VmCompactClassDesc = undefined,
    nursery_cur: usize = 0,
    eff_nursery_limit: usize = 0,
    young_ptr: [*]*gc_mod.GcObject = undefined,
    young_len: usize = 0,
    fast_alloc_count: u32 = 0,
    nursery_active: bool = false,
    major_marking_active: bool = false,
    env_obj: ?*gc_mod.GcObject = null,
    prev_stencil_fs: ?*LoopFrameState = null,
    stencil_interrupt_armed: bool = false,
    ret_val: TypedVal = TypedVal.undef(),
    ret_nb64: NanBox64 = NanBox64.undef(),
    deopt_orig_pc: usize = 0,
    deopt_tgt_pc: usize = 0,
    callee_idx: u32 = 0,
    hot_slot: u32 = 0xFFFF_FFFF,
    arg_base: u16 = 0,
    argc: u16 = 0,
    dst: u16 = 0,
    overlap: bool = false,
    prepend_env: bool = false,
    ret_raw: u64 = 0,
    ret_tag: ValTag = .@"undefined",
    stencil_ret_addr: u64 = 0,
    stencil_save_r9: u64 = 0,
    stencil_hoist1_ptr: u64 = 0,
    stencil_hoist1_len: u64 = 0,
    stencil_hoist2_ptr: u64 = 0,
    stencil_hoist2_len: u64 = 0,
    hoist_ptrs: [8]usize = @splat(0),
    hoist_lens: [8]u32 = @splat(0),
    ras_root_rsp: usize = 0,
    ras_depth: u32 = 0,
    ras_max_depth: u32 = 0,
};

pub const TailDispatchFn = *const fn (
    [*]const Inst8,
    [*]u64,
    [*]ValTag,
    u64,
    *LoopFrameState,
) callconv(TAIL_CC) void;

// ============================================================================
// Outlined Cold Tail-Call State & Trap Endpoints (Keeps Hot Handlers 0-Frame!)
// ============================================================================

fn execTrapFuelCold(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    helpers.flushVmNurseryCursor(fs.vm, fs);
    fs.scalars = vals;
    fs.tags = tags;
    const rv = helpers.trapAndUnwindCtx(fs.vm, fs, fuel_rem, pcFromIp8(ip, fs.ops_base), fs.blk_start, fs.phys_ops, .fuel);
    fs.ret_val = rv;
    fs.ret_nb64 = NanBox64.fromTypedVal(rv);
}

fn execTrapShiftCold(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    helpers.flushVmNurseryCursor(fs.vm, fs);
    fs.scalars = vals;
    fs.tags = tags;
    const rv = helpers.trapAndUnwindCtx(fs.vm, fs, fuel_rem, pcFromIp8(ip, fs.ops_base), fs.blk_start, fs.phys_ops, .shift_count);
    fs.ret_val = rv;
    fs.ret_nb64 = NanBox64.fromTypedVal(rv);
}

fn execTrapNarrowCold(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    helpers.flushVmNurseryCursor(fs.vm, fs);
    fs.scalars = vals;
    fs.tags = tags;
    const rv = helpers.trapAndUnwindCtx(fs.vm, fs, fuel_rem, pcFromIp8(ip, fs.ops_base), fs.blk_start, fs.phys_ops, .narrow);
    fs.ret_val = rv;
    fs.ret_nb64 = NanBox64.fromTypedVal(rv);
}

fn execUnexpectedRefInPureFrameCold(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const self = fs.vm;
    helpers.flushVmNurseryCursor(self, fs);
    syncFuel(self, &fs.fuel_snap, fuel_rem);
    fs.scalars = vals;
    fs.tags = tags;
    const cur_pc = pcFromIp8(ip, fs.ops_base);
    call_frames_mod.syncVmCallStackForCold(self, fs.entry_cf_sp, fs.entry_cs_len, fs.cur_mod, fs.cur_func, fs.cur_fn_idx, cur_pc);
    const tctx = TrapCtx{ .func = fs.cur_func, .use_fused = true, .blk_start = fs.blk_start, .blk_base_phys = fs.phys_ops, .cur_pc = cur_pc };
    self.abortAt(tctx, 0, 1, "r05-execution-abort-invalid-frame");
    call_frames_mod.unwindAllInLoopFrames(self, fs.entry_cf_sp, fs.entry_cs_len, fs.cur_frame_idx, vals, tags, fs.cur_reg_count, fs.cur_pure);
    const rv = TypedVal.undef();
    fs.ret_val = rv;
    fs.ret_nb64 = NanBox64.fromTypedVal(rv);
}

inline fn disarmStencilInterrupt(fs: *LoopFrameState) bool {
    if (fs.stencil_interrupt_armed) {
        fs.stencil_interrupt_armed = false;
        fs.phys_limit = fs.vm.limits.physical_instructions;
        return true;
    }
    return false;
}

fn execStateDeoptCore(ip: [*]const Inst8, vals_in: [*]u64, tags_in: [*]ValTag, fuel_in: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const self = fs.vm;
    _ = disarmStencilInterrupt(fs);
    helpers.flushVmNurseryCursor(self, fs);
    fs.scalars = vals_in;
    fs.tags = tags_in;
    var fuel_rem = fuel_in;
    var phys_ops = fs.phys_ops;
    const act = helpers.handleStateDeoptCold(self, fs, &fuel_rem, &phys_ops, pcFromIp8(ip, fs.ops_base));
    fs.phys_ops = phys_ops;
    fs.active_arena = self.rt.activeArena();
    fs.sc_epoch = fs.active_arena.rewind_epoch ^ @intFromPtr(fs.active_arena);
    fs.ops_base = fs.cur_func.predecoded.inst8_stream.ptr;
    fs.side16_base = fs.cur_func.predecoded.fused_stream.ptr;
    fs.array_ics = fs.cur_func.predecoded.array_ics.ptr;
    fs.blocks = fs.cur_func.predecoded.fused_blocks.ptr;
    const vals = fs.scalars;
    const tags = fs.tags;
    switch (act) {
        .exit => |rv| {
            fs.ret_val = rv;
            fs.ret_nb64 = NanBox64.fromTypedVal(rv);
            return;
        },
        .goto_unwind => |upc| {
            @call(TAIL_MOD, &execStateUnwind, .{ fs.ops_base + upc, vals, tags, fuel_rem, fs });
            return;
        },
        .goto_return => {
            @call(TAIL_MOD, &execStateReturn, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        else => unreachable,
    }
}

fn execStateDeoptTgt(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    // Gate C: armed loop-backedge interrupt (`phys_limit = 0`) resumes cleanly in `DISPATCH_TABLE`.
    if (disarmStencilInterrupt(fs)) {
        const tgt = fs.deopt_tgt_pc;
        if (tgt < fs.cur_func.predecoded.fused_stream.len) {
            const next_blk = fs.blocks[tgt];
            if (fs.phys_ops + next_blk.phys_cost <= fs.phys_limit) {
                fs.blk_start = tgt;
                fs.blk_cost = next_blk.phys_cost;
                const tgt_ip = fs.ops_base + tgt;
                @call(TAIL_MOD, DISPATCH_TABLE[tgt_ip[0].op], .{ tgt_ip, vals, tags, fuel_rem, fs });
                return;
            }
        }
    }
    fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(fs.deopt_tgt_pc);
    @call(TAIL_MOD, &execStateDeoptCore, .{ ip, vals, tags, fuel_rem, fs });
}

fn execStateDeoptMidBlock(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const self = fs.vm;
    self.mid_block_deopts += 1;
    _ = disarmStencilInterrupt(fs);
    const cur_pc = pcFromIp8(ip, fs.ops_base);
    fs.phys_ops += predecode.prefixPhysCost(fs.cur_func.predecoded.fused_stream, fs.blk_start, cur_pc, 0);
    fs.deopt_orig_pc = fs.cur_func.predecoded.cold.origPcAt(cur_pc);
    @call(TAIL_MOD, &execStateDeoptCore, .{ ip, vals, tags, fuel_rem, fs });
}

fn execStateDeoptGuard(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const self = fs.vm;
    _ = disarmStencilInterrupt(fs);
    const cur_pc = pcFromIp8(ip, fs.ops_base);
    const s16 = fs.side16_base[cur_pc];
    fs.phys_ops += predecode.prefixPhysCost(fs.cur_func.predecoded.fused_stream, fs.blk_start, cur_pc, s16.phys_cost);
    _ = self.pgo_deopt.recordDeopt(fs.cur_mod, self.mod, fs.cur_fn_idx, self.limits.pgo_deopt_threshold);
    fs.deopt_orig_pc = s16.extra;
    @call(TAIL_MOD, &execStateDeoptCore, .{ ip, vals, tags, fuel_rem, fs });
}

fn execStateUnwind(ip_in: [*]const Inst8, vals_in: [*]u64, tags_in: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const self = fs.vm;
    _ = disarmStencilInterrupt(fs);
    helpers.flushVmNurseryCursor(self, fs);
    fs.scalars = vals_in;
    fs.tags = tags_in;
    const act = helpers.handleStateUnwindCold(self, fs, fuel_rem, fs.phys_ops, fs.phys_limit, pcFromIp8(ip_in, fs.ops_base));
    fs.active_arena = self.rt.activeArena();
    fs.sc_epoch = fs.active_arena.rewind_epoch ^ @intFromPtr(fs.active_arena);
    const vals = fs.scalars;
    const tags = fs.tags;
    switch (act) {
        .exit => |rv| {
            fs.ret_val = rv;
            fs.ret_nb64 = NanBox64.fromTypedVal(rv);
            return;
        },
        .jump_tgt => |hpc| {
            fs.blk_start = hpc;
            fs.blk_cost = fs.blocks[hpc].phys_cost;
            helpers.refreshVmNurseryCursor(self, fs);
            const ip = fs.ops_base + hpc;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        .goto_deopt => {
            @call(TAIL_MOD, &execStateDeoptCore, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        else => unreachable,
    }
}

fn execStateSlowOp(ip_in: [*]const Inst8, vals_in: [*]u64, tags_in: [*]ValTag, fuel_in: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const self = fs.vm;
    _ = disarmStencilInterrupt(fs);
    helpers.flushVmNurseryCursor(self, fs);
    fs.scalars = vals_in;
    fs.tags = tags_in;
    const cur_pc = pcFromIp8(ip_in, fs.ops_base);
    var fuel_rem = fuel_in;
    var phys_ops = fs.phys_ops;
    const act = helpers.handleStateSlowOpCold(self, fs, &fuel_rem, &phys_ops, fs.phys_limit, fs.blk_cost, cur_pc, fs.side16_base[cur_pc]);
    fs.phys_ops = phys_ops;
    fs.active_arena = self.rt.activeArena();
    fs.sc_epoch = fs.active_arena.rewind_epoch ^ @intFromPtr(fs.active_arena);
    const vals = fs.scalars;
    const tags = fs.tags;
    switch (act) {
        .exit => |rv| {
            fs.ret_val = rv;
            fs.ret_nb64 = NanBox64.fromTypedVal(rv);
            return;
        },
        .next_ip => {
            helpers.refreshVmNurseryCursor(self, fs);
            const ip = ip_in + 1;
            stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
            return;
        },
        .jump_tgt => |tgt| {
            fs.blk_start = tgt;
            fs.blk_cost = fs.blocks[tgt].phys_cost;
            helpers.refreshVmNurseryCursor(self, fs);
            const ip = fs.ops_base + tgt;
            if (stencilResumeFn(fs, tgt)) |sfn| {
                @call(TAIL_MOD, sfn, .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        .goto_deopt => {
            @call(TAIL_MOD, &execStateDeoptCore, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        .goto_unwind => |upc| {
            @call(TAIL_MOD, &execStateUnwind, .{ fs.ops_base + upc, vals, tags, fuel_rem, fs });
            return;
        },
        .goto_return => {
            @call(TAIL_MOD, &execStateReturn, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
    }
}

fn execAllocCompactSlow(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const self = fs.vm;
    helpers.flushVmNurseryCursor(self, fs);
    const ins = ip[0];
    if (self.hot_dispatch_hook != null or
        self.code_version_epoch != 1 or
        self.total_hot_patches != 0 or
        fs.cur_mod != self.mod or
        fs.cur_pure or
        !fs.cur_mask.isSet(ins.dst))
    {
        @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
        return;
    }
    const desc = &fs.compact_descs[@intCast(ins.imm32)];
    const ab: usize = desc.alloc_bytes;
    if (ab <= 248 and fs.nursery_cur + ab <= fs.eff_nursery_limit) {
        const cur_addr = fs.nursery_cur;
        const p: [*]u64 = @ptrFromInt(cur_addr);
        p[0] = desc.header_word;
        @memset(p[1 .. ab >> 3], 0);
        fs.nursery_cur = cur_addr + ab;
        const ylen = fs.young_len;
        fs.young_ptr[ylen] = @ptrFromInt(cur_addr);
        fs.young_len = ylen + 1;
        fs.fast_alloc_count +%= 1;
        vals[ins.dst] = cur_addr;
        tags[ins.dst] = .ref;
        helpers.refreshVmNurseryCursor(self, fs);
        const next_ip = ip + 1;
        stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
        return;
    }
    const obj = self.rt.gc.allocCompact8(desc.type_id16, desc.is_value_box, desc.num_scalars, desc.num_edges) catch {
        const cur_pc = pcFromIp8(ip, fs.ops_base);
        syncFuel(self, &fs.fuel_snap, fuel_rem);
        fs.scalars = vals;
        fs.tags = tags;
        call_frames_mod.syncVmCallStackForCold(self, fs.entry_cf_sp, fs.entry_cs_len, fs.cur_mod, fs.cur_func, fs.cur_fn_idx, cur_pc);
        const tctx = TrapCtx{ .func = fs.cur_func, .use_fused = true, .blk_start = fs.blk_start, .blk_base_phys = fs.phys_ops, .cur_pc = cur_pc };
        self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
        call_frames_mod.unwindAllInLoopFrames(self, fs.entry_cf_sp, fs.entry_cs_len, fs.cur_frame_idx, vals, tags, fs.cur_reg_count, fs.cur_pure);
        const rv = TypedVal.undef();
        fs.ret_val = rv;
        fs.ret_nb64 = NanBox64.fromTypedVal(rv);
        return;
    };
    vals[ins.dst] = @intFromPtr(obj);
    tags[ins.dst] = .ref;
    self.alloc_counter += 1;
    if (self.limits.gc_stress_interval > 0 and (self.alloc_counter % self.limits.gc_stress_interval == 0)) {
        const cur_pc = pcFromIp8(ip, fs.ops_base);
        fs.scalars = vals;
        fs.tags = tags;
        call_frames_mod.syncVmCallStackForCold(self, fs.entry_cf_sp, fs.entry_cs_len, fs.cur_mod, fs.cur_func, fs.cur_fn_idx, cur_pc);
        self.rt.gc.collectMinor() catch {
            syncFuel(self, &fs.fuel_snap, fuel_rem);
            const tctx = TrapCtx{ .func = fs.cur_func, .use_fused = true, .blk_start = fs.blk_start, .blk_base_phys = fs.phys_ops, .cur_pc = cur_pc };
            self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
            call_frames_mod.unwindAllInLoopFrames(self, fs.entry_cf_sp, fs.entry_cs_len, fs.cur_frame_idx, vals, tags, fs.cur_reg_count, fs.cur_pure);
            const rv = TypedVal.undef();
            fs.ret_val = rv;
            fs.ret_nb64 = NanBox64.fromTypedVal(rv);
            return;
        };
        self.call_stack_len = fs.entry_cs_len;
    }
    helpers.refreshVmNurseryCursor(self, fs);
    const next_ip = ip + 1;
    stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
}

fn execCompactFieldGetMissCold(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const self = fs.vm;
    const cur_pc = pcFromIp8(ip, fs.ops_base);
    const s16 = fs.side16_base[cur_pc];
    if (tags[s16.a].isManagedRef()) {
        if (ptrFromRaw(vals[s16.a])) |obj| {
            if (obj.isCompact8()) {
                const desc = dispatch_objects.findCompactClassDescWithFallback(fs.cur_mod, self.mod, obj) orelse {
                    @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
                    return;
                };
                if (s16.b >= desc.fields.len) {
                    writeDyn(vals, tags, s16.dst, .@"undefined", 0);
                } else {
                    const fm = desc.fields[s16.b];
                    const p: [*]align(8) const u64 = @ptrCast(@alignCast(obj));
                    const word = p[fm.word_offset];
                    if (fm.is_edge != 0) {
                        if (fs.cur_pure or !fs.cur_mask.isSet(s16.dst)) {
                            @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                        if (word == 0) writeDyn(vals, tags, s16.dst, .@"null", 0) else writeDyn(vals, tags, s16.dst, fm.static_tag, word);
                    } else {
                        writeDyn(vals, tags, s16.dst, fm.static_tag, word);
                    }
                }
                const next_ip = ip + 1;
                stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
                return;
            }
            if (helpers.execFieldGetLeafFast(fs.cur_mod, self.mod, vals, tags, .{
                .op = @intFromEnum(Op.field_get),
                .dst = @intCast(s16.dst),
                .a = @intCast(s16.a),
                .b = @intCast(s16.b),
                .imm32 = s16.imm32,
            })) {
                const next_ip = ip + 1;
                stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
                return;
            }
        }
    }
    @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
}

fn execCompactFieldSetMissCold(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const self = fs.vm;
    const cur_pc = pcFromIp8(ip, fs.ops_base);
    const s16 = fs.side16_base[cur_pc];
    if (tags[s16.a].isManagedRef()) {
        if (ptrFromRaw(vals[s16.a])) |obj| {
            if (obj.isCompact8()) {
                const desc = dispatch_objects.findCompactClassDescWithFallback(fs.cur_mod, self.mod, obj) orelse {
                    @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
                    return;
                };
                if (s16.b >= desc.fields.len) {
                    @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
                    return;
                }
                const fm = desc.fields[s16.b];
                if (fm.is_edge != 0) {
                    const child_raw = vals[s16.dst];
                    const child_tag = tags[s16.dst];
                    if (child_tag != .@"null" and child_tag != fm.static_tag) {
                        @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                    const child: ?*gc_mod.GcObject = if (child_tag == .@"null" or child_raw == 0)
                        null
                    else
                        ptrFromRaw(child_raw);
                    const edge_idx: usize = @as(usize, fm.word_offset) - 1 - desc.num_scalars;
                    helpers.flushVmNurseryCursor(self, fs);
                    self.rt.gc.writeEdge(obj, edge_idx, child) catch {
                        @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    };
                    helpers.refreshVmNurseryCursor(self, fs);
                } else {
                    const val_tag = tags[s16.dst];
                    if (val_tag != fm.static_tag) {
                        @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                    var store_val = vals[s16.dst];
                    if (fm.static_tag == .f64) {
                        const d: f64 = @bitCast(store_val);
                        if (d != d) store_val = types.CANON_NAN_F64;
                    } else if (fm.static_tag == .f32) {
                        const raw32: u32 = @truncate(store_val);
                        const f: f32 = @bitCast(raw32);
                        store_val = if (f != f) types.CANON_NAN_F32 else raw32;
                    } else if (fm.static_tag == .i32 or fm.static_tag == .u32) {
                        store_val = @as(u32, @truncate(store_val));
                    }
                    const p: [*]align(8) u64 = @ptrCast(@alignCast(obj));
                    p[fm.word_offset] = store_val;
                }
                const next_ip = ip + 1;
                stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
                return;
            }
            if (helpers.execFieldSetLeafFast(&self.rt.gc, fs.cur_mod, self.mod, vals, tags, .{
                .op = @intFromEnum(Op.field_set),
                .dst = @intCast(s16.dst),
                .a = @intCast(s16.a),
                .b = @intCast(s16.b),
                .imm32 = s16.imm32,
            })) {
                const next_ip = ip + 1;
                stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
                return;
            }
        }
    }
    @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
}

fn execCompactWriteBarrierSlow(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const self = fs.vm;
    const ins = ip[0];
    const obj = ptrFromRaw(vals[ins.a]).?;
    const desc = dispatch_objects.findCompactClassDescWithFallback(fs.cur_mod, self.mod, obj) orelse {
        @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
        return;
    };
    const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
    if (s16.b >= desc.fields.len or desc.fields[s16.b].is_edge == 0) {
        @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
        return;
    }
    const fm = desc.fields[s16.b];
    const child_raw = vals[ins.dst];
    const child_tag = tags[ins.dst];
    if (child_tag != .@"null" and child_tag != fm.static_tag) {
        @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
        return;
    }
    const child: ?*gc_mod.GcObject = if (child_tag == .@"null" or child_raw == 0)
        null
    else
        ptrFromRaw(child_raw);
    const edge_idx: usize = @as(usize, fm.word_offset) - 1 - desc.num_scalars;
    helpers.flushVmNurseryCursor(self, fs);
    self.rt.gc.writeEdge(obj, edge_idx, child) catch {
        @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
        return;
    };
    helpers.refreshVmNurseryCursor(self, fs);
    const next_ip = ip + 1;
    stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
}

fn execStateCallPush(ip_in: [*]const Inst8, vals_in: [*]u64, tags_in: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @setRuntimeSafety(false);
    const self = fs.vm;
    _ = disarmStencilInterrupt(fs);
    fs.scalars = vals_in;
    fs.tags = tags_in;
    const call_pc = pcFromIp8(ip_in, fs.ops_base);
    const callee_func = &fs.callee_mod.functions[fs.callee_idx];
    if (callee_func.predecoded.has_tile_program and fs.cur_mod == self.mod and self.code_version_epoch == 1 and self.total_hot_patches == 0 and self.hot_dispatch_hook == null and !fs.prepend_env and fs.argc <= 16) {
        var tile_raw: u64 = 0;
        var tile_tag: ValTag = .@"undefined";
        var tile_fuel = fuel_rem;
        var tile_phys = fs.phys_ops;
        if (dispatch_tile_simd.tryExecTileFromCallPush(
            self,
            callee_func,
            vals_in + fs.arg_base,
            tags_in + fs.arg_base,
            fs.argc,
            &tile_fuel,
            &tile_phys,
            fs.phys_limit,
            fs.fuel_enabled,
            &tile_raw,
            &tile_tag,
        )) {
            fs.phys_ops = tile_phys + fs.blk_cost;
            if (fs.dst != 0xFFFF) writeDyn(vals_in, tags_in, fs.dst, tile_tag, tile_raw);
            const next_pc = call_pc + 1;
            const next_blk = fs.blocks[next_pc];
            if (fs.phys_ops + next_blk.phys_cost > fs.phys_limit) {
                fs.deopt_tgt_pc = next_pc;
                @call(TAIL_MOD, &execStateDeoptTgt, .{ ip_in, vals_in, tags_in, tile_fuel, fs });
                return;
            }
            fs.blk_start = next_pc;
            fs.blk_cost = next_blk.phys_cost;
            const next_ip = ip_in + 1;
            helpers.refreshVmNurseryCursor(self, fs);
            stencilOrTableFallthrough(next_ip, vals_in, tags_in, tile_fuel, fs);
            return;
        }
    }
    if (!callee_func.predecoded.has_inst8 or self.pgo_deopt.isPinnedUnfused(fs.callee_mod, self.mod, fs.callee_idx)) {
        @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals_in, tags_in, fuel_rem, fs });
        return;
    }
    if (self.depth >= fs.depth_limit) {
        helpers.flushVmNurseryCursor(self, fs);
        const rv = helpers.handleCallDepthTrapCold(self, fs, fuel_rem, call_pc, fs.phys_ops + fs.blk_cost);
        fs.ret_val = rv;
        fs.ret_nb64 = NanBox64.fromTypedVal(rv);
        return;
    }

    const callee_reg_count: usize = callee_func.reg_count;
    const aligned_count: usize = (callee_reg_count + 1) & ~@as(usize, 1);
    const callee_vreg_stride = callee_func.predecoded.vreg_stride;
    const sp_before = self.reg_file.sp;
    const can_overlap = callee_vreg_stride == 0 and fs.overlap and !fs.prepend_env and fs.cur_base_sp != OVERFLOW_SP and
        ((fs.arg_base & 1) == 0) and
        (fs.cur_pure or fs.cur_reg_count <= 64) and
        fs.argc == callee_func.param_count and (fs.cur_base_sp + fs.arg_base + aligned_count <= self.reg_file.scalars.len);
    const callee_base_sp: usize = if (can_overlap) fs.cur_base_sp + fs.arg_base else sp_before;
    if (self.call_frames.sp >= self.call_frames.frames.len or callee_base_sp + aligned_count > self.reg_file.scalars.len) {
        @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals_in, tags_in, fuel_rem, fs });
        return;
    }

    const callee_vreg_base = self.reg_file.vreg_sp;
    if (callee_vreg_stride > 0) {
        fs.vregs_ever_active = true;
        _ = self.call_frames.ensureVregSide(self.rt.allocator) catch {
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals_in, tags_in, fuel_rem, fs });
            return;
        };
        const needed_v = callee_vreg_base + callee_vreg_stride;
        if (needed_v > self.reg_file.vregs.len) {
            self.reg_file.ensureVregCapacity(self.rt.allocator, needed_v) catch {
                @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals_in, tags_in, fuel_rem, fs });
                return;
            };
        }
        self.reg_file.vreg_sp = needed_v;
    }

    fs.phys_ops += fs.blk_cost;
    self.reg_file.sp = if (can_overlap) @max(sp_before, (callee_base_sp + callee_reg_count + 1) & ~@as(usize, 1)) else callee_base_sp + aligned_count;
    const c_vals: [*]u64 = self.reg_file.scalars.ptr + callee_base_sp;
    const c_tags: [*]ValTag = self.reg_file.tags.ptr + callee_base_sp;

    const use_call_ready_mask = !callee_func.predecoded.is_pure_scalar_frame;
    const base_callee_mask: *const RefBitSet = if (use_call_ready_mask) &callee_func.predecoded.call_ready_ref_mask else &callee_func.predecoded.may_hold_ref;
    const pcnt: usize = callee_func.param_count;
    const param_mask: u64 = if (pcnt == 0) 0 else if (pcnt >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(pcnt)) - 1;
    const skip_arg_ref_scan = use_call_ready_mask and !fs.prepend_env and pcnt <= 64 and
        (param_mask & ~callee_func.predecoded.call_ready_ref_mask.masks[0]) == 0;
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
                    tags_in[b] = .@"undefined";
                }
            }
            if (!skip_arg_ref_scan) {
                const argc_mask: u64 = if (fs.argc == 0) 0 else if (fs.argc >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(fs.argc)) - 1;
                const pot_refs: u64 = (fs.cur_mask.masks[0] >> @intCast(fs.arg_base)) & argc_mask;
                if (pot_refs != 0 and (pot_refs & ~base_callee_mask.masks[0]) != 0) {
                    var mw = pot_refs;
                    while (mw != 0) {
                        const k: usize = @ctz(mw);
                        mw &= mw - 1;
                        if (c_tags[k].isManagedRef() and c_vals[k] != 0) {
                            entry_ref_mask |= (@as(u64, 1) << @intCast(k));
                        }
                    }
                }
            }
        }
    } else {
        var off: usize = 0;
        if (fs.prepend_env and off < pcnt) {
            if (fs.env_obj) |env| {
                c_vals[0] = @intFromPtr(env);
                c_tags[0] = .ref;
                entry_ref_mask |= 1;
            } else {
                c_vals[0] = 0;
                c_tags[0] = .@"null";
            }
            off = 1;
        }
        const n = @min(@as(usize, fs.argc), pcnt -| off);
        if (n > 0) {
            const src_off: usize = fs.arg_base;
            if (fs.cur_pure or skip_arg_ref_scan) {
                for (0..n) |k| {
                    c_vals[off + k] = vals_in[src_off + k];
                    c_tags[off + k] = tags_in[src_off + k];
                }
            } else {
                for (0..n) |k| {
                    const s_i = src_off + k;
                    const d_i = off + k;
                    const tg = tags_in[s_i];
                    const v = vals_in[s_i];
                    c_vals[d_i] = v;
                    c_tags[d_i] = tg;
                    if (tg.isManagedRef() and v != 0) {
                        if (d_i < 64) entry_ref_mask |= (@as(u64, 1) << @intCast(d_i)) else has_high_ref = true;
                    }
                }
            }
        }
        copied = off + n;
    }

    VmRegFile.initFusedEntryTags(c_vals, c_tags, copied, callee_reg_count, &callee_func.predecoded, &entry_ref_mask);
    if (callee_vreg_stride > 0 and callee_func.predecoded.vreg_param_mask != 0) {
        self.reg_file.copyOrUnboxVectorArgs(
            &self.rt.vec_store,
            c_vals,
            c_tags,
            copied,
            callee_vreg_base,
            callee_func.predecoded.vreg_map,
            callee_func.predecoded.vreg_param_mask,
        );
    }
    var c_pure = callee_func.predecoded.is_pure_scalar_frame;
    var c_mask_idx: u16 = 0xFFFF;
    if (entry_ref_mask != 0 or has_high_ref) {
        c_pure = false;
        if (has_high_ref or (entry_ref_mask & ~callee_func.predecoded.call_ready_ref_mask.masks[0]) != 0) {
            c_mask_idx = helpers.buildCalleeInlineMask(self, callee_func, c_vals, c_tags, copied, entry_ref_mask, has_high_ref) catch {
                helpers.flushVmNurseryCursor(self, fs);
                const rv = helpers.handleCallOomCold(self, fs, fuel_rem, call_pc, sp_before, c_tags, copied, 0xFFFF);
                fs.ret_val = rv;
                fs.ret_nb64 = NanBox64.fromTypedVal(rv);
                return;
            };
        }
    }
    const c_mask_ptr: *const RefBitSet = if (c_mask_idx != 0xFFFF)
        &self.reg_file.inline_masks.items[c_mask_idx]
    else if (!c_pure)
        &callee_func.predecoded.call_ready_ref_mask
    else
        &callee_func.predecoded.may_hold_ref;

    const skip_active_frame = c_pure and
        callee_func.predecoded.can_elide_active_frame and
        (!can_overlap or fs.cur_pure) and
        self.code_version_epoch == 1 and
        self.total_hot_patches == 0 and
        fs.hot_slot == 0xFFFF_FFFF and
        !fs.prepend_env;
    var new_frame_idx: usize = call_frames_mod.NO_ACTIVE_FRAME;
    if (!skip_active_frame) {
        new_frame_idx = self.reg_file.frames.items.len;
        const new_af = reg_file_mod.ActiveRegFrame{
            .base = callee_base_sp,
            .may_hold_ref = if (!c_pure) &callee_func.predecoded.call_ready_ref_mask else &callee_func.predecoded.may_hold_ref,
            .overflow = null,
            .reg_count = callee_func.reg_count,
            .inline_mask_idx = c_mask_idx,
            .is_pure_scalar_frame = c_pure,
            .is_overflow = false,
            .vreg_base = callee_vreg_base,
            .vreg_stride = callee_vreg_stride,
        };
        if (self.reg_file.frames.items.len < self.reg_file.frames.capacity) {
            self.reg_file.frames.appendAssumeCapacity(new_af);
        } else {
            self.reg_file.frames.append(self.rt.allocator, new_af) catch {
                helpers.flushVmNurseryCursor(self, fs);
                const rv = helpers.handleCallOomCold(self, fs, fuel_rem, call_pc, sp_before, c_tags, copied, c_mask_idx);
                fs.ret_val = rv;
                fs.ret_nb64 = NanBox64.fromTypedVal(rv);
                return;
            };
        }
    }

    const caller_s_ret: ?[*]const u8 = if (stencilResumeFn(fs, call_pc + 1)) |sfn| @ptrCast(sfn) else null;
    const caller_s_ep: u64 = if (caller_s_ret != null) self.code_version_epoch else 0;
    self.call_frames.frames[self.call_frames.sp] = .{
        .caller_mod = fs.cur_mod,
        .caller_func = fs.cur_func,
        .caller_fn_idx = fs.cur_fn_idx,
        .return_ip = ip_in + 1,
        .call_pc = @intCast(call_pc),
        .dst_reg = fs.dst,
        .caller_base_sp = fs.cur_base_sp,
        .caller_scalars = vals_in,
        .caller_tags = tags_in,
        .caller_reg_count = fs.cur_reg_count,
        .caller_frame_idx = fs.cur_frame_idx,
        .caller_is_pure_scalar = fs.cur_pure,
        .callee_sp_restore = sp_before,
        .callee_borrow_mark = self.active_borrows.items.len,
        .callee_byte_view_mark = self.active_byte_views.items.len,
        .callee_hot_slot = fs.hot_slot,
        .was_overlapped = can_overlap,
        .pushed_active_frame = !skip_active_frame,
        .caller_stencil_ret = caller_s_ret,
        .caller_stencil_epoch = caller_s_ep,
    };
    if (fs.vregs_ever_active) {
        self.call_frames.vreg_side[self.call_frames.sp] = .{
            .caller_vreg_base = fs.cur_vreg_base,
            .caller_vreg_stride = fs.cur_vreg_stride,
            .callee_vreg_base = callee_vreg_base,
            .callee_vreg_stride = callee_vreg_stride,
            .vec_store_wm = self.rt.vec_store.mark(),
            .vec_escaped = false,
        };
    }
    self.call_frames.sp += 1;
    self.depth += 1;
    if (fs.hot_slot != 0xFFFF_FFFF) self.hot_slots[fs.hot_slot].active_frames += 1;

    const same_fn = (fs.callee_idx == fs.cur_fn_idx and fs.callee_mod == fs.cur_mod);
    if (!same_fn) {
        if (fs.callee_mod != fs.cur_mod) {
            helpers.flushVmNurseryCursor(self, fs);
            fs.cur_mod = fs.callee_mod;
            fs.const_f64 = fs.cur_mod.const_pool_f64.ptr;
            fs.compact_descs = fs.cur_mod.compact_descs.ptr;
            helpers.refreshVmNurseryCursor(self, fs);
        }
        fs.cur_func = callee_func;
        fs.cur_fn_idx = fs.callee_idx;
        fs.ops_base = callee_func.predecoded.inst8_stream.ptr;
        fs.side16_base = callee_func.predecoded.fused_stream.ptr;
        fs.array_ics = callee_func.predecoded.array_ics.ptr;
        fs.blocks = callee_func.predecoded.fused_blocks.ptr;
        fs.cur_reg_count = callee_func.reg_count;
    }
    fs.cur_base_sp = callee_base_sp;
    fs.cur_frame_idx = new_frame_idx;
    fs.scalars = c_vals;
    fs.tags = c_tags;
    fs.cur_vreg_base = callee_vreg_base;
    fs.cur_vreg_stride = callee_vreg_stride;
    if (self.reg_file.vregs.len > 0) {
        fs.vregs = self.reg_file.vregs.ptr + callee_vreg_base;
    }
    fs.cur_mask = c_mask_ptr;
    fs.cur_pure = c_pure;

    const entry_blk = fs.blocks[0];
    if (fs.phys_ops + entry_blk.phys_cost > fs.phys_limit) {
        fs.deopt_orig_pc = 0;
        @call(TAIL_MOD, &execStateDeoptCore, .{ fs.ops_base, c_vals, c_tags, fuel_rem, fs });
        return;
    }
    fs.blk_start = 0;
    fs.blk_cost = entry_blk.phys_cost;
    const ip = fs.ops_base;
    if (fs.hot_slot == 0xFFFF_FFFF) {
        if (stencilResumeFn(fs, 0)) |sfn| {
            @call(TAIL_MOD, sfn, .{ ip, c_vals, c_tags, fuel_rem, fs });
            return;
        }
        if (comptime !IS_AARCH64_TARGET) {
            if (self.stencil_cache.deferred_any and fs.callee_mod == self.mod and self.code_version_epoch == self.stencil_cache.compiled_epoch) {
                self.stencil_cache.recordDeferredCall(fs.callee_idx);
            }
        }
    }
    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, c_vals, c_tags, fuel_rem, fs });
}

fn execStateReturn(ip_in: [*]const Inst8, vals_in: [*]u64, tags_in: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @setRuntimeSafety(false);
    const self = fs.vm;
    _ = disarmStencilInterrupt(fs);
    const rtag = fs.ret_tag;
    var rraw = fs.ret_raw;
    const is_wide_ret = reg_file_mod.isWideVecTag(rtag);
    if (self.call_frames.sp == fs.entry_cf_sp) {
        if (is_wide_ret and reg_file_mod.isInlineVregRaw(rraw)) {
            var copied_unboxed = false;
            if (self.unboxed_ret_depth == self.depth and self.depth != 0) {
                if (self.unboxed_ret_vreg) |dst_v| {
                    const src_abs = reg_file_mod.inlineVregAbsIdx(rraw);
                    const n = reg_file_mod.vregSlotCountForTag(rtag);
                    if (n > 0 and n <= self.unboxed_ret_vreg_cap and src_abs + n <= self.reg_file.vregs.len) {
                        const dst_many: [*]align(16) [4]f32 = @ptrCast(dst_v);
                        var k: usize = 0;
                        while (k < n) : (k += 1) dst_many[k] = self.reg_file.vregs[src_abs + k];
                        self.unboxed_ret_vreg_written = @intCast(n);
                        rraw = 0;
                        copied_unboxed = true;
                    }
                }
            }
            if (!copied_unboxed) {
                rraw = self.reg_file.materializeInlineVecToStore(&self.rt.vec_store, rtag, rraw) catch 0;
            }
        }
        helpers.flushVmNurseryCursor(self, fs);
        syncFuel(self, &fs.fuel_snap, fuel_rem);
        self.phys_ops = fs.phys_ops;
        fs.entry_fctx.frame.may_hold_ref = fs.cur_mask;
        fs.entry_fctx.frame.is_pure_scalar = fs.cur_pure;
        const rv: TypedVal = if (rtag.isManagedRef()) blk: {
            const p = ptrFromRaw(rraw);
            break :blk .{ .tag = rtag, .payload = if (p) |o| o.getExistingStableId() else 0, .obj_ptr = p };
        } else .{ .tag = rtag, .payload = rraw, .obj_ptr = null };
        fs.ret_val = rv;
        fs.ret_nb64 = NanBox64.fromTypedVal(rv);
        return;
    }
    const prev_mod = fs.cur_mod;
    const cf_ptr: *const call_frames_mod.VmCallFrame = blk: {
        const next_sp = self.call_frames.sp - 1;
        self.call_frames.sp = next_sp;
        const frame_cf = &self.call_frames.frames[next_sp];
        if (!fs.vregs_ever_active and
            !frame_cf.was_overlapped and
            !is_wide_ret and
            frame_cf.callee_hot_slot == 0xFFFF_FFFF and
            self.active_byte_views.items.len == frame_cf.callee_byte_view_mark and
            self.active_borrows.items.len == frame_cf.callee_borrow_mark)
        {
            if (frame_cf.pushed_active_frame) {
                const popped_af = self.reg_file.frames.pop().?;
                if (popped_af.inline_mask_idx != 0xFFFF) self.reg_file.popInlineMask(popped_af.inline_mask_idx);
            }
            self.reg_file.sp = frame_cf.callee_sp_restore;
            self.depth -= 1;
            break :blk frame_cf;
        }
        self.call_frames.sp = next_sp + 1;
        const raw_cf = &self.call_frames.frames[next_sp];
        const raw_vs = if (self.call_frames.vreg_side.len > next_sp) &self.call_frames.vreg_side[next_sp] else null;
        if (is_wide_ret and reg_file_mod.isInlineVregRaw(rraw)) {
            const cmap = raw_cf.caller_func.predecoded.vreg_map;
            if (raw_vs != null and raw_vs.?.caller_vreg_stride > 0 and raw_cf.dst_reg < cmap.len and cmap[raw_cf.dst_reg] != reg_file_mod.NO_VREG) {
                const src_abs = reg_file_mod.inlineVregAbsIdx(rraw);
                const dst_abs = raw_vs.?.caller_vreg_base + cmap[raw_cf.dst_reg];
                const n = reg_file_mod.vregSlotCountForTag(rtag);
                if (src_abs + n <= self.reg_file.vregs.len and dst_abs + n <= self.reg_file.vregs.len) {
                    var k: usize = 0;
                    while (k < n) : (k += 1) self.reg_file.vregs[dst_abs + k] = self.reg_file.vregs[src_abs + k];
                    rraw = reg_file_mod.packInlineVregRaw(dst_abs);
                } else {
                    rraw = self.reg_file.materializeInlineVecToStore(&self.rt.vec_store, rtag, rraw) catch 0;
                    if (next_sp > fs.entry_cf_sp and self.call_frames.vreg_side.len > next_sp - 1) self.call_frames.vreg_side[next_sp - 1].vec_escaped = true;
                }
            } else {
                rraw = self.reg_file.materializeInlineVecToStore(&self.rt.vec_store, rtag, rraw) catch 0;
                if (next_sp > fs.entry_cf_sp and self.call_frames.vreg_side.len > next_sp - 1) self.call_frames.vreg_side[next_sp - 1].vec_escaped = true;
            }
        }
        _ = helpers.popCalleeFrame(self, vals_in, tags_in, fs.cur_reg_count, fs.cur_mask, fs.cur_pure);
        break :blk &self.call_frames.frames[self.call_frames.sp];
    };
    const cf = cf_ptr;
    if (fs.vregs_ever_active and self.call_frames.vreg_side.len > self.call_frames.sp) {
        const vs = self.call_frames.vreg_side[self.call_frames.sp];
        fs.cur_vreg_base = vs.caller_vreg_base;
        fs.cur_vreg_stride = vs.caller_vreg_stride;
        if (self.reg_file.vregs.len > 0) {
            fs.vregs = self.reg_file.vregs.ptr + vs.caller_vreg_base;
        }
    }
    if (cf.caller_fn_idx == fs.cur_fn_idx and cf.caller_mod == prev_mod) {
        fs.cur_base_sp = cf.caller_base_sp;
        fs.cur_frame_idx = cf.caller_frame_idx;
        fs.scalars = cf.caller_scalars;
        fs.tags = cf.caller_tags;
        if (cf.caller_frame_idx == call_frames_mod.NO_ACTIVE_FRAME) {
            fs.cur_mask = &cf.caller_func.predecoded.may_hold_ref;
            fs.cur_pure = true;
        } else {
            const caller_af = &self.reg_file.frames.items[cf.caller_frame_idx];
            fs.cur_mask = self.reg_file.maskPtrFor(caller_af);
            fs.cur_pure = caller_af.is_pure_scalar_frame;
        }
    } else {
        helpers.syncCalleeFramePointers(self, fs, cf.*);
        if (fs.cur_mod != prev_mod) {
            helpers.refreshVmNurseryCursor(self, fs);
        }
    }
    const vals = fs.scalars;
    const tags = fs.tags;

    if (!rtag.isManagedRef()) {
        vals[cf.dst_reg] = rraw;
        if (!cf.caller_func.predecoded.is_static_scalar.isSet(cf.dst_reg)) {
            tags[cf.dst_reg] = rtag;
        }
    } else if (rraw != 0) {
        if (cf.caller_frame_idx == call_frames_mod.NO_ACTIVE_FRAME) {
            @call(TAIL_MOD, &execUnexpectedRefInPureFrameCold, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        }
        if (fs.cur_pure or !fs.cur_mask.isSet(cf.dst_reg)) {
            fs.cur_mask = self.reg_file.promoteSlotToRefInline(self.rt.allocator, cf.caller_frame_idx, cf.caller_func, cf.dst_reg);
            fs.cur_pure = false;
        }
        vals[cf.dst_reg] = rraw;
        tags[cf.dst_reg] = rtag;
    } else {
        writeDyn(vals, tags, cf.dst_reg, rtag, 0);
    }

    const next_pc: usize = @as(usize, cf.call_pc) + 1;
    const next_blk = fs.blocks[next_pc];
    if (fs.phys_ops + next_blk.phys_cost > fs.phys_limit) {
        fs.deopt_orig_pc = cf.caller_func.predecoded.cold.origPcAt(next_pc);
        @call(TAIL_MOD, &execStateDeoptCore, .{ cf.return_ip, vals, tags, fuel_rem, fs });
        return;
    }
    fs.blk_start = next_pc;
    fs.blk_cost = next_blk.phys_cost;
    const ip = cf.return_ip;
    // Gate B: resume caller's compiled stencil only when epoch & debug hook still match.
    if (cf.caller_stencil_ret) |ret_ptr| {
        if (self.active_stencil_fs != null and
            self.code_version_epoch == cf.caller_stencil_epoch and
            self.hot_dispatch_hook == null and
            self.total_hot_patches == 0 and
            fs.cur_mod == self.mod)
        {
            const sfn: StencilFn = @ptrCast(@alignCast(ret_ptr));
            @call(TAIL_MOD, sfn, .{ ip, vals, tags, fuel_rem, fs });
            return;
        }
    }
    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
}

// ============================================================================
// Shared Medium/Cold Dispatcher (1 Function in L1i for ~180 Non-Inner-Loop Ops)
// ============================================================================

fn execMacroArithF32SlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    helpers.execMacroArithF32Fast(vals, tags, fs.side16_base[pcFromIp8(ip, fs.ops_base)]);
    const next_ip = ip + 1;
    stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
}

fn execMacroArithF64SlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    helpers.execMacroArithF64Fast(vals, tags, fs.side16_base[pcFromIp8(ip, fs.ops_base)]);
    const next_ip = ip + 1;
    stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
}

fn execMathUnarySlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    if (helpers.execMathUnaryFast(vals, tags, fs.side16_base[pcFromIp8(ip, fs.ops_base)])) {
        const next_ip = ip + 1;
        stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
        return;
    }
    @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
}

fn execMathBinarySlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    if (helpers.execMathBinaryFast(vals, tags, fs.side16_base[pcFromIp8(ip, fs.ops_base)])) {
        const next_ip = ip + 1;
        stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
        return;
    }
    @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
}

fn execVecOpVregTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const ins = ip[0];
    const op_u: u32 = @bitCast(ins.imm32);
    const op_code: u32 = op_u & 0xFFFF;
    const base_op: u8 = @truncate(op_code);
    const self = fs.vm;
    // Zero-indirection fast path using pre-packed `side16.extra` (`dv | a0v<<8 | a1v<<16 | a2v<<24`).
    if ((op_u & regtypes.VEC_IMM_VREG_PACKED) != 0 and fs.cur_vreg_stride > 0) {
        const extra = fs.side16_base[pcFromIp8(ip, fs.ops_base)].extra;
        const dv: u8 = @truncate(extra);
        const a0v: u8 = @truncate(extra >> 8);
        const a1v: u8 = @truncate(extra >> 16);
        const a2v: u8 = @truncate(extra >> 24);
        const fv = fs.vregs;
        const vec_math = rt_mod.vec_math;
        if (dv != NO_REG8) {
            if (base_op == vec_math.VEC_OP_MAT4_MUL and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                tags[ins.a] == .mat4f and tags[ins.a + 1] == .mat4f and
                reg_file_mod.isInlineVregRaw(vals[ins.a]) and reg_file_mod.isInlineVregRaw(vals[ins.a + 1]))
            {
                const ma: *const [4][4]f32 = @ptrCast(&fv[a0v]);
                const mb: *const [4][4]f32 = @ptrCast(&fv[a1v]);
                const md: *[4][4]f32 = @ptrCast(&fv[dv]);
                vec_math.mat4MulArr(ma, mb, md);
                vals[ins.dst] = reg_file_mod.packInlineVregRaw(fs.cur_vreg_base + dv);
                if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) tags[ins.dst] = .mat4f;
                stencilOrTableFallthrough(ip + 1, vals, tags, fuel_rem, fs);
                return;
            }
            if (base_op == vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                tags[ins.a] == .mat4f and tags[ins.a + 1] == .vec4f and
                reg_file_mod.isInlineVregRaw(vals[ins.a]) and reg_file_mod.isInlineVregRaw(vals[ins.a + 1]))
            {
                const ma: *const [4][4]f32 = @ptrCast(&fv[a0v]);
                fv[dv] = vec_math.mat4TransformVec4Arr(ma, fv[a1v]);
                vals[ins.dst] = reg_file_mod.packInlineVregRaw(fs.cur_vreg_base + dv);
                if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) tags[ins.dst] = .vec4f;
                stencilOrTableFallthrough(ip + 1, vals, tags, fuel_rem, fs);
                return;
            }
            if (base_op == vec_math.VEC_OP_QUAT_ROTATE_VEC3 and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                tags[ins.a] == .quatf and tags[ins.a + 1] == .vec3f and
                reg_file_mod.isInlineVregRaw(vals[ins.a]) and reg_file_mod.isInlineVregRaw(vals[ins.a + 1]))
            {
                fv[dv] = vec_math.quatRotateVec3Arr(fv[a0v], fv[a1v]);
                vals[ins.dst] = reg_file_mod.packInlineVregRaw(fs.cur_vreg_base + dv);
                if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) tags[ins.dst] = .vec3f;
                stencilOrTableFallthrough(ip + 1, vals, tags, fuel_rem, fs);
                return;
            }
            if (base_op == vec_math.VEC_OP_MAT4F_TRS and ins.b >= 3 and a0v != NO_REG8 and a1v != NO_REG8 and a2v != NO_REG8 and
                tags[ins.a] == .vec3f and tags[ins.a + 1] == .quatf and tags[ins.a + 2] == .vec3f and
                reg_file_mod.isInlineVregRaw(vals[ins.a]) and reg_file_mod.isInlineVregRaw(vals[ins.a + 1]) and reg_file_mod.isInlineVregRaw(vals[ins.a + 2]))
            {
                const md: *[4][4]f32 = @ptrCast(&fv[dv]);
                vec_math.mat4TrsArr(fv[a0v], fv[a1v], fv[a2v], md);
                vals[ins.dst] = reg_file_mod.packInlineVregRaw(fs.cur_vreg_base + dv);
                if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) tags[ins.dst] = .mat4f;
                stencilOrTableFallthrough(ip + 1, vals, tags, fuel_rem, fs);
                return;
            }
        }
    }
    if (dispatch_scratch_vec.evalWideVecOpDirect(
        &self.reg_file,
        &self.rt.vec_store,
        fs.cur_vreg_base,
        fs.cur_func.predecoded.vreg_map,
        vals,
        tags,
        op_code,
        ins.dst,
        ins.a,
        ins.b,
    )) {
        const next_ip = ip + 1;
        stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
        return;
    }
    @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
}

fn execVecMovTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @setRuntimeSafety(false);
    const ins = ip[0];
    const tag = tags[ins.a];
    const raw = vals[ins.a];
    if (reg_file_mod.isWideVecTag(tag) and reg_file_mod.isInlineVregRaw(raw)) {
        const packed_v: u32 = @bitCast(ins.imm32);
        const dst_v: u16 = @truncate(packed_v);
        if (dst_v != reg_file_mod.NO_VREG and fs.cur_vreg_stride > 0) {
            const src_abs = reg_file_mod.inlineVregAbsIdx(raw);
            const dst_abs = fs.cur_vreg_base + dst_v;
            const n = reg_file_mod.vregSlotCountForTag(tag);
            const all_v = fs.vm.reg_file.vregs;
            if (src_abs + n <= all_v.len and dst_abs + n <= all_v.len) {
                var k: usize = 0;
                while (k < n) : (k += 1) all_v[dst_abs + k] = all_v[src_abs + k];
                vals[ins.dst] = reg_file_mod.packInlineVregRaw(dst_abs);
                tags[ins.dst] = tag;
                const next_ip = ip + 1;
                stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
                return;
            }
        }
        @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
        return;
    }
    vals[ins.dst] = raw;
    tags[ins.dst] = tag;
    const next_ip = ip + 1;
    stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
}

fn execFastCallBuiltinTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @setRuntimeSafety(false);
    if (helpers.execFastCallBuiltin(fs.vm, fs, vals, tags, ip[0])) {
        const next_ip = ip + 1;
        stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
        return;
    }
    @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
}

fn execMacroArraySpanTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    if (helpers.execMacroArraySpanFast(fs.vm, vals, tags, fs.side16_base[pcFromIp8(ip, fs.ops_base)])) {
        const next_ip = ip + 1;
        stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
        return;
    }
    @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
}

fn execMacroFieldIcTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    if (helpers.execMacroFieldIcFast(fs.vm, fs.cur_mod, vals, tags, fs.side16_base[pcFromIp8(ip, fs.ops_base)])) {
        const next_ip = ip + 1;
        stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
        return;
    }
    @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
}

fn execMacroVecMathTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    if (helpers.execMacroVecMathFast(vals, tags, fs.side16_base[pcFromIp8(ip, fs.ops_base)])) {
        const next_ip = ip + 1;
        stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
        return;
    }
    @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
}

fn execByteOpTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    if (helpers.execByteOpFast(fs.vm, vals, tags, fs.side16_base[pcFromIp8(ip, fs.ops_base)])) {
        const next_ip = ip + 1;
        stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
        return;
    }
    @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
}

inline fn stencilOrTable(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) void {
    if (stencilResumeFn(fs, pcFromIp8(ip, fs.ops_base))) |sfn| {
        @call(TAIL_MOD, sfn, .{ ip, vals, tags, fuel_rem, fs });
        return;
    }
    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
}

inline fn stencilOrTableFallthrough(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) void {
    const next_pc = pcFromIp8(ip, fs.ops_base);
    if (stencilResumeEntry(fs, next_pc)) |re| {
        if (re.blk_start != fs.blk_start and
            (fs.blocks[fs.blk_start].end_pc & 0x7FFF) == (fs.blocks[next_pc].end_pc & 0x7FFF) and
            fs.blk_cost > re.blk_cost)
        {
            fs.phys_ops += fs.blk_cost - re.blk_cost;
            fs.blk_start = re.blk_start;
            fs.blk_cost = re.blk_cost;
        }
        @call(TAIL_MOD, re.sfn, .{ ip, vals, tags, fuel_rem, fs });
        return;
    }
    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
}

fn execSuperLocalArithMovTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    if (helpers.execSuperLocalArithMovLeaf(vals, tags, fs.side16_base[pcFromIp8(ip, fs.ops_base)])) {
        const next_ip = ip + 1;
        stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
        return;
    }
    @call(TAIL_MOD, &execStateDeoptMidBlock, .{ ip, vals, tags, fuel_rem, fs });
}

fn execFieldGetSlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    if (helpers.execFieldGetLeafFast(fs.cur_mod, fs.vm.mod, vals, tags, ip[0])) {
        const next_ip = ip + 1;
        @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
        return;
    }
    @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
}

fn execFieldSetSlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    if (helpers.execFieldSetLeafFast(&fs.vm.rt.gc, fs.cur_mod, fs.vm.mod, vals, tags, ip[0])) {
        const next_ip = ip + 1;
        @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
        return;
    }
    @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
}

fn execSuperFieldArithSlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    if (helpers.execSuperFieldGetIcArithLeaf(fs.cur_mod, fs.vm.mod, vals, tags, fs.side16_base[pcFromIp8(ip, fs.ops_base)])) {
        const next_ip = ip + 1;
        @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
        return;
    }
    @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
}

fn execSuperFieldIncSlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    if (helpers.execSuperFieldIncIcLeaf(fs.cur_mod, fs.vm.mod, vals, tags, fs.side16_base[pcFromIp8(ip, fs.ops_base)])) {
        const next_ip = ip + 1;
        @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
        return;
    }
    @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
}

fn execSuperArith2SlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    helpers.storeSuperArith2SS(vals, fs.side16_base[pcFromIp8(ip, fs.ops_base)]);
    const next_ip = ip + 1;
    @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
}

fn execArraySwapSlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const ins = ip[0];
    const ti = tags[ins.b];
    const tj = tags[ins.dst];
    if ((ti == .i32 or ti == .u32) and (tj == .i32 or tj == .u32)) {
        const ii: u32 = @bitCast(rI32(vals, ins.b));
        const jj: u32 = @bitCast(rI32(vals, ins.dst));
        if ((ins.imm32 == 0 or ins.imm32 == 2 or ins.imm32 == 3) and tags[ins.a] == .array) {
            if (ptrFromRaw(vals[ins.a])) |arr| {
                if (!arr.isCompact() and arr.kind == .array_backing and ii < arr.aux_u32 and jj < arr.aux_u32) {
                    if ((ins.imm32 == 0 or ins.imm32 == 3) and (arr.aux_u64 == 6 or arr.aux_u64 == 7)) {
                        const pi = (arr.bytes.ptr + @as(usize, ii) * 4)[0..4];
                        const pj = (arr.bytes.ptr + @as(usize, jj) * 4)[0..4];
                        const tmp = std.mem.readInt(u32, pi, .little);
                        std.mem.writeInt(u32, pi, std.mem.readInt(u32, pj, .little), .little);
                        std.mem.writeInt(u32, pj, tmp, .little);
                        const next_ip = ip + 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                    if (arr.aux_u64 == 11) {
                        const pi = (arr.bytes.ptr + @as(usize, ii) * 8)[0..8];
                        const pj = (arr.bytes.ptr + @as(usize, jj) * 8)[0..8];
                        const tmp = std.mem.readInt(u64, pi, .little);
                        std.mem.writeInt(u64, pi, std.mem.readInt(u64, pj, .little), .little);
                        std.mem.writeInt(u64, pj, tmp, .little);
                        const next_ip = ip + 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
        } else if (tags[ins.a] == .scratch_span) {
            if (helpers.resolveScratchMruOrCache(fs, vals[ins.a])) |view| {
                const ek = view.elem_kind;
                if (view.is_mut != 0 and ii < view.len and jj < view.len) {
                    if (ek == values.SCRATCH_ELEM_I32 or ek == values.SCRATCH_ELEM_U32 or ek == values.SCRATCH_ELEM_F32) {
                        const pi = (view.ptr + @as(usize, ii) * 4)[0..4];
                        const pj = (view.ptr + @as(usize, jj) * 4)[0..4];
                        const tmp = std.mem.readInt(u32, pi, .little);
                        std.mem.writeInt(u32, pi, std.mem.readInt(u32, pj, .little), .little);
                        std.mem.writeInt(u32, pj, tmp, .little);
                        const next_ip = ip + 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                    if (ek == values.SCRATCH_ELEM_F64) {
                        const pi = (view.ptr + @as(usize, ii) * 8)[0..8];
                        const pj = (view.ptr + @as(usize, jj) * 8)[0..8];
                        const tmp = std.mem.readInt(u64, pi, .little);
                        std.mem.writeInt(u64, pi, std.mem.readInt(u64, pj, .little), .little);
                        std.mem.writeInt(u64, pj, tmp, .little);
                        const next_ip = ip + 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
        }
    }
    @call(TAIL_MOD, &execStateDeoptMidBlock, .{ ip, vals, tags, fuel_rem, fs });
}

inline fn dispatchCondBranch(
    take: bool,
    ip: [*]const Inst8,
    tgt_taken: usize,
    vals: [*]u64,
    tags: [*]ValTag,
    fuel_rem: u64,
    fs: *LoopFrameState,
) void {
    @setRuntimeSafety(false);
    const next_phys = fs.phys_ops + fs.blk_cost;
    fs.phys_ops = next_phys;
    if (take) {
        const next_blk = fs.blocks[tgt_taken];
        if (next_phys + next_blk.phys_cost > fs.phys_limit) {
            fs.deopt_tgt_pc = tgt_taken;
            @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs });
            return;
        }
        fs.blk_start = tgt_taken;
        fs.blk_cost = next_blk.phys_cost;
        const nip = fs.ops_base + tgt_taken;
        var next_fn = DISPATCH_TABLE[nip[0].op];
        if (comptime @import("builtin").target.cpu.arch == .x86_64) {
            asm volatile ("# bt_taken" : [fn_ptr] "+r" (next_fn));
        }
        @call(TAIL_MOD, next_fn, .{ nip, vals, tags, fuel_rem, fs });
        return;
    }
    const tgt_fall = pcFromIp8(ip, fs.ops_base) + 1;
    const next_blk = fs.blocks[tgt_fall];
    if (next_phys + next_blk.phys_cost > fs.phys_limit) {
        fs.deopt_tgt_pc = tgt_fall;
        @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs });
        return;
    }
    fs.blk_start = tgt_fall;
    fs.blk_cost = next_blk.phys_cost;
    const nip = ip + 1;
    var next_fn = DISPATCH_TABLE[nip[0].op];
    if (comptime @import("builtin").target.cpu.arch == .x86_64) {
        asm volatile ("# bt_fall" : [fn_ptr] "+r" (next_fn));
    }
    @call(TAIL_MOD, next_fn, .{ nip, vals, tags, fuel_rem, fs });
}

inline fn dispatchCondBranchTargets(
    take: bool,
    ip: [*]const Inst8,
    tgt_taken: usize,
    tgt_fall: usize,
    vals: [*]u64,
    tags: [*]ValTag,
    fuel_rem: u64,
    fs: *LoopFrameState,
) void {
    @setRuntimeSafety(false);
    const next_phys = fs.phys_ops + fs.blk_cost;
    fs.phys_ops = next_phys;
    if (take) {
        const next_blk = fs.blocks[tgt_taken];
        if (next_phys + next_blk.phys_cost > fs.phys_limit) {
            fs.deopt_tgt_pc = tgt_taken;
            @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs });
            return;
        }
        fs.blk_start = tgt_taken;
        fs.blk_cost = next_blk.phys_cost;
        const nip = fs.ops_base + tgt_taken;
        var next_fn = DISPATCH_TABLE[nip[0].op];
        if (comptime @import("builtin").target.cpu.arch == .x86_64) {
            asm volatile ("# bt_taken" : [fn_ptr] "+r" (next_fn));
        }
        @call(TAIL_MOD, next_fn, .{ nip, vals, tags, fuel_rem, fs });
        return;
    }
    const next_blk = fs.blocks[tgt_fall];
    if (next_phys + next_blk.phys_cost > fs.phys_limit) {
        fs.deopt_tgt_pc = tgt_fall;
        @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs });
        return;
    }
    fs.blk_start = tgt_fall;
    fs.blk_cost = next_blk.phys_cost;
    const nip = fs.ops_base + tgt_fall;
    var next_fn = DISPATCH_TABLE[nip[0].op];
    if (comptime @import("builtin").target.cpu.arch == .x86_64) {
        asm volatile ("# bt_fall" : [fn_ptr] "+r" (next_fn));
    }
    @call(TAIL_MOD, next_fn, .{ nip, vals, tags, fuel_rem, fs });
}

fn execGuardFnIdSlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const ins = ip[0];
    const self = fs.vm;
    if (ins.b == @intFromEnum(bc.GuardFnMode.val_tag)) {
        if (@intFromEnum(tags[ins.a]) == @as(u8, @truncate(@as(u32, @bitCast(ins.imm32))))) {
            const next_ip = ip + 1;
            @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
            return;
        }
        @call(TAIL_MOD, &execStateDeoptGuard, .{ ip, vals, tags, fuel_rem, fs });
        return;
    }
    if (self.code_version_epoch > 1) {
        @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
        return;
    }
    if (ins.b == @intFromEnum(bc.GuardFnMode.closure_fn_id)) {
        if (self.hot_dispatch_hook == null and self.code_version_epoch == 1 and tags[ins.a] == .closure) {
            if (ptrFromRaw(vals[ins.a])) |cl| if (!cl.isCompact() and cl.kind == .closure_obj and cl.aux_u32 == @as(u32, @bitCast(ins.imm32)) and cl.scalars.len >= 2 and cl.scalars[1] == @intFromPtr(fs.cur_mod)) {
                const next_ip = ip + 1;
                @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
                return;
            };
        }
        @call(TAIL_MOD, &execStateDeoptGuard, .{ ip, vals, tags, fuel_rem, fs });
        return;
    }
    @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
}

fn execMacroArithI32SlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const ins = ip[0];
    const res = helpers.evalMacroArithI32Fast(vals, ins) orelse {
        @call(TAIL_MOD, &execTrapShiftCold, .{ ip, vals, tags, fuel_rem, fs });
        return;
    };
    writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(res)));
    const next_ip = ip + 1;
    @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
}

fn execSuperSubMulImmCold(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const ins = ip[0];
    const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
    const av = rI32(vals, ins.a);
    const res = switch (s16.extra & 3) { 0 => av -% ins.imm32, 1 => ins.imm32 -% av, else => av *% ins.imm32 };
    if ((s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0 and res < 0) {
        @call(TAIL_MOD, &execStateDeoptMidBlock, .{ ip, vals, tags, fuel_rem, fs });
        return;
    }
    const out_tag: ValTag = if ((s16.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) .u32 else .i32;
    writeDyn(vals, tags, ins.dst, out_tag, @as(u32, @bitCast(res)));
    const next_ip = ip + 1;
    @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
}

fn execSuperBrIfLtI32Cold(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const ins = ip[0];
    const cond = rI32(vals, ins.a) < rI32(vals, ins.b);
    if (ins.dst != NO_REG8) writeDyn(vals, tags, ins.dst, .bool, if (cond) 1 else 0);
    dispatchCondBranch(cond, ip, @intCast(ins.imm32), vals, tags, fuel_rem, fs);
}

fn execSuperBrIfCmpCold(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem_in: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    var fuel_rem = fuel_rem_in;
    const ins = ip[0];
    const is_fuel = ins.op == @intFromEnum(Op.super_fuel_br_if_cmp);
    if (is_fuel and fs.fuel_enabled) {
        if (fuel_rem == 0) { @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
        fuel_rem -= 1;
    }
    const cur_pc = pcFromIp8(ip, fs.ops_base);
    const s16 = fs.side16_base[cur_pc];
    const kind: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xFF)));
    const cond: bool = switch (kind) {
        .lt_i32 => rI32(vals, ins.a) < rI32(vals, ins.b),
        .le_i32 => rI32(vals, ins.a) <= rI32(vals, ins.b),
        .gt_i32 => rI32(vals, ins.a) > rI32(vals, ins.b),
        .ge_i32 => rI32(vals, ins.a) >= rI32(vals, ins.b),
        .lt_u32 => rU32(vals, ins.a) < rU32(vals, ins.b),
        .le_u32 => rU32(vals, ins.a) <= rU32(vals, ins.b),
        .gt_u32 => rU32(vals, ins.a) > rU32(vals, ins.b),
        .ge_u32 => rU32(vals, ins.a) >= rU32(vals, ins.b),
        else => {
            if (is_fuel and fs.fuel_enabled) fuel_rem += 1;
            @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
    };
    if (ins.dst != NO_REG8) writeDyn(vals, tags, ins.dst, .bool, if (cond) 1 else 0);
    const take = if (((s16.extra >> 8) & 1) != 0) !cond else cond;
    dispatchCondBranch(take, ip, @intCast(ins.imm32), vals, tags, fuel_rem, fs);
}

fn execSuperBrIfEqImmCold(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const cur_pc = pcFromIp8(ip, fs.ops_base);
    const s16 = fs.side16_base[cur_pc];
    const eq = if ((s16.extra & 1) != 0)
        (tags[s16.a] == .@"null")
    else if ((s16.extra & 4) != 0)
        (tags[s16.a] == .u32 and rU32(vals, s16.a) == s16.b)
    else
        (tags[s16.a] == .i32 and rI32(vals, s16.a) == @as(i32, @as(i16, @bitCast(s16.b))));
    const take = if ((s16.extra & 2) != 0) !eq else eq;
    dispatchCondBranch(take, ip, @intCast(s16.imm32), vals, tags, fuel_rem, fs);
}

fn execSuperForIncImmCold(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem_in: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    var fuel_rem = fuel_rem_in;
    const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
    const is_u32 = ((s16.extra >> 30) & 1) != 0;
    var cont = false;
    if (is_u32) {
        const next_u = rU32(vals, s16.dst) +% @as(u32, @intCast(@as(i32, @as(i16, @bitCast(s16.b)))));
        writeDyn(vals, tags, s16.dst, .u32, next_u);
        const bound_u: u32 = s16.a;
        cont = if (((s16.extra >> 31) & 1) != 0)
            (if (((s16.extra >> 14) & 1) != 0) next_u >= bound_u else next_u > bound_u)
        else
            (if (((s16.extra >> 14) & 1) != 0) next_u <= bound_u else next_u < bound_u);
    } else {
        const next_v = rI32(vals, s16.dst) +% @as(i32, @as(i16, @bitCast(s16.b)));
        writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(next_v)));
        const bound_v: i32 = @as(i16, @bitCast(s16.a));
        cont = if (((s16.extra >> 31) & 1) != 0)
            (if (((s16.extra >> 14) & 1) != 0) next_v >= bound_v else next_v > bound_v)
        else
            (if (((s16.extra >> 14) & 1) != 0) next_v <= bound_v else next_v < bound_v);
    }
    if (fs.fuel_enabled and ((s16.extra >> 15) & 1) != 0) {
        if (fuel_rem == 0) { @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
        fuel_rem -= 1;
    }
    const next_phys = fs.phys_ops + fs.blk_cost;
    fs.phys_ops = next_phys;
    const tgt: usize = if (cont) @intCast(s16.imm32) else @intCast((s16.extra >> 16) & 0x3FFF);
    const next_blk = fs.blocks[tgt];
    if (next_phys + next_blk.phys_cost > fs.phys_limit) { fs.deopt_tgt_pc = tgt; @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs }); return; }
    fs.blk_start = tgt;
    fs.blk_cost = next_blk.phys_cost;
    const nip = fs.ops_base + tgt;
    @call(TAIL_MOD, DISPATCH_TABLE[nip[0].op], .{ nip, vals, tags, fuel_rem, fs });
}

fn execSuperForIncLtCold(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem_in: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    var fuel_rem = fuel_rem_in;
    const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
    const imm_u: u32 = @bitCast(s16.imm32);
    if ((imm_u & super_mod.STRIDE_REG_BIT) != 0) {
        @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
        return;
    }
    const body_pc: usize = @intCast(imm_u & 0x3FFF);
    const is_u32 = ((s16.extra >> 30) & 1) != 0;
    var cont = false;
    if (is_u32) {
        const tg = tags[s16.dst];
        if (tg != .u32 and tg != .i32) { @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs }); return; }
        const next_u = rU32(vals, s16.dst) +% @as(u32, @intCast(@as(i32, @as(i16, @bitCast(s16.b)))));
        writeDyn(vals, tags, s16.dst, .u32, next_u);
        const bound_u = rU32(vals, s16.a);
        cont = if (((s16.extra >> 31) & 1) != 0)
            (if (((s16.extra >> 14) & 1) != 0) next_u >= bound_u else next_u > bound_u)
        else
            (if (((s16.extra >> 14) & 1) != 0) next_u <= bound_u else next_u < bound_u);
    } else {
        const next_v = rI32(vals, s16.dst) +% @as(i16, @bitCast(s16.b));
        writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(next_v)));
        const bound_v = rI32(vals, s16.a);
        cont = if (((s16.extra >> 31) & 1) != 0)
            (if (((s16.extra >> 14) & 1) != 0) next_v >= bound_v else next_v > bound_v)
        else
            (if (((s16.extra >> 14) & 1) != 0) next_v <= bound_v else next_v < bound_v);
    }
    if (fs.fuel_enabled and ((s16.extra >> 15) & 1) != 0) {
        if (fuel_rem == 0) { @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
        fuel_rem -= 1;
    }
    const next_phys = fs.phys_ops + fs.blk_cost;
    fs.phys_ops = next_phys;
    const tgt: usize = if (cont) body_pc else @intCast((s16.extra >> 16) & 0x3FFF);
    const next_blk = fs.blocks[tgt];
    if (next_phys + next_blk.phys_cost > fs.phys_limit) { fs.deopt_tgt_pc = tgt; @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs }); return; }
    fs.blk_start = tgt;
    fs.blk_cost = next_blk.phys_cost;
    const nip = fs.ops_base + tgt;
    @call(TAIL_MOD, DISPATCH_TABLE[nip[0].op], .{ nip, vals, tags, fuel_rem, fs });
}

fn execCloneCompactLongCold(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const ins = ip[0];
    if (tags[ins.a].isManagedRef()) {
        const src_addr = vals[ins.a];
        if (src_addr != 0) {
            const sp: [*]const u64 = @ptrFromInt(src_addr);
            const w0 = sp[0];
            if ((w0 & gc_mod.COMPACT8_TAG_MASK) == gc_mod.COMPACT8_TAG_MASK) {
                const shape: u8 = @truncate(w0 >> 24);
                const words: usize = @max(@as(usize, 1), @as(usize, shape & 0x0F) + @as(usize, shape >> 4));
                const ab: usize = 8 + words * 8;
                const cur_addr = fs.nursery_cur;
                const next_addr = cur_addr + ab;
                if (next_addr <= fs.eff_nursery_limit) {
                    const dp: [*]u64 = @ptrFromInt(cur_addr);
                    dp[0] = w0 & 0xC000_0000_FF20_FFFF;
                    var wi: usize = 1;
                    while (wi <= words) : (wi += 1) dp[wi] = sp[wi];
                    fs.nursery_cur = next_addr;
                    const ylen = fs.young_len;
                    fs.young_ptr[ylen] = @ptrFromInt(cur_addr);
                    fs.young_len = ylen + 1;
                    fs.fast_alloc_count +%= 1;
                    vals[ins.dst] = cur_addr;
                    tags[ins.dst] = tags[ins.a];
                    const next_ip = ip + 1;
                    @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
                    return;
                }
            }
        }
    }
    @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
}

fn execMapGetSlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    if (helpers.execMapGetFirstBucket(vals, tags, ip[0])) {
        const next_ip = ip + 1;
        stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
        return;
    }
    @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
}

fn execSetHasSlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    if (helpers.execSetHasFirstBucket(vals, tags, ip[0])) {
        const next_ip = ip + 1;
        stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
        return;
    }
    @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
}

fn execScratchSpanGetSlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    if (helpers.execScratchSpanGetLeafMru(fs, vals, tags, fs.side16_base[pcFromIp8(ip, fs.ops_base)])) {
        const next_ip = ip + 1;
        @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
        return;
    }
    @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
}

fn execScratchSpanSetSlowTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    if (helpers.execScratchSpanSetLeafMru(fs, vals, tags, fs.side16_base[pcFromIp8(ip, fs.ops_base)])) {
        const next_ip = ip + 1;
        @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
        return;
    }
    @call(TAIL_MOD, &execScratchSpanSetExtraTail, .{ ip, vals, tags, fuel_rem, fs });
}

fn execArrayIcColdTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const ins = ip[0];
    const ok = switch (ins.op) {
        regtypes.OP_ARRAY_GET_IC => (tags[ins.b] == .i32 or tags[ins.b] == .u32) and
            helpers.execArrayGetIcLeaf(fs.array_ics, @bitCast(ins.imm32), vals, tags, ins.a, rI32(vals, ins.b), ins.dst),
        regtypes.OP_SUPER_SPAN_GET_CONST_IC => helpers.execArrayGetIcLeaf(fs.array_ics, fs.side16_base[pcFromIp8(ip, fs.ops_base)].extra, vals, tags, ins.a, ins.imm32, ins.dst),
        regtypes.OP_ARRAY_SET_IC => (tags[ins.b] == .i32 or tags[ins.b] == .u32) and
            helpers.execArraySetIcTightLeaf(&fs.vm.rt.gc, fs.array_ics, @bitCast(ins.imm32), vals, tags, ins.a, ins.b, ins.dst),
        regtypes.OP_SUPER_SPAN_GET_ADD_IC => helpers.execSuperSpanGetAddIcLeaf(fs.array_ics, vals, tags, fs.side16_base[pcFromIp8(ip, fs.ops_base)]),
        else => false,
    };
    if (ok) {
        const next_ip = ip + 1;
        @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
        return;
    }
    @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
}

fn execScratchSpanSetExtraTail(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
    if (s16.extra != 0 and helpers.execScratchSpanSetExtraMru(fs, vals, tags, s16)) {
        const next_ip = ip + 1;
        stencilOrTableFallthrough(next_ip, vals, tags, fuel_rem, fs);
        return;
    }
    @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
}

fn execCallIntraFallbackCold(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const ins = ip[0];
    const self = fs.vm;
    const imm_u: u32 = @bitCast(ins.imm32);
    const target_idx: u32 = imm_u & regtypes.CALL_IMM_TARGET_MASK;
    if (target_idx < self.mod.functions.len and self.hot_dispatch_hook == null and fs.cur_mod == self.mod and self.code_version_epoch == 1) {
        fs.callee_mod = self.mod;
        fs.callee_idx = target_idx;
        fs.hot_slot = 0xFFFF_FFFF;
        fs.arg_base = ins.a;
        fs.argc = ins.b;
        fs.dst = ins.dst;
        fs.overlap = (imm_u & regtypes.CALL_IMM_OVERLAP_BIT) != 0;
        fs.prepend_env = false;
        fs.env_obj = null;
        @call(TAIL_MOD, &execStateCallPush, .{ ip, vals, tags, fuel_rem, fs });
        return;
    }
    @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
}

fn execColdPureArm(
    ip_in: [*]const Inst8,
    vals: [*]u64,
    tags: [*]ValTag,
    fuel_rem: u64,
    fs: *LoopFrameState,
) callconv(TAIL_CC) void {
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const self = fs.vm;
    const cur_pc = pcFromIp8(ip_in, fs.ops_base);
    const s16 = fs.side16_base[cur_pc];
    switch (s16.op) {
        @intFromEnum(Op.math_binary) => {
            if (s16.imm32 == @intFromEnum(bc.MathBinaryOp.imul)) {
                writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(rI32(vals, s16.a) *% rI32(vals, s16.b))));
                const ip = ip_in + 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.int_wrap) => { helpers.execIntWrapFast(vals, tags, s16); const ip = ip_in + 1; stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.conv_scalar) => {
            if (helpers.execConvScalarFast(vals, tags, s16)) {
                const ip = ip_in + 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.bit_and) => { helpers.execBitOpFast(0, vals, tags, s16); const ip = ip_in + 1; stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.bit_or) => { helpers.execBitOpFast(1, vals, tags, s16); const ip = ip_in + 1; stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.bit_xor) => { helpers.execBitOpFast(2, vals, tags, s16); const ip = ip_in + 1; stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.bit_not) => { helpers.execBitNotFast(vals, tags, s16); const ip = ip_in + 1; stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.shl_i32), @intFromEnum(Op.shr_i32), @intFromEnum(Op.ushr_i32) => {
            const cnt = rI32(vals, s16.b);
            if (cnt >= 0 and cnt < (if (s16.imm32 > 0) s16.imm32 else 32)) {
                const sh: u5 = @intCast(cnt);
                const r: u32 = if (s16.op == @intFromEnum(Op.shl_i32))
                    @bitCast(rI32(vals, s16.a) << sh)
                else if (s16.op == @intFromEnum(Op.shr_i32))
                    @bitCast(rI32(vals, s16.a) >> sh)
                else
                    @as(u32, @truncate(vals[s16.a])) >> sh;
                writeDyn(vals, tags, s16.dst, .i32, r);
                const ip = ip_in + 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.vec_op) => {
            if (helpers.execVec2fOpFast(vals, tags, s16)) {
                const ip = ip_in + 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.vec_field_get) => {
            if (helpers.execVec2fFieldGetFast(vals, tags, s16)) {
                const ip = ip_in + 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.macro_arith_f32) => { helpers.execMacroArithF32Fast(vals, tags, s16); const ip = ip_in + 1; stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.macro_arith_f64) => { helpers.execMacroArithF64Fast(vals, tags, s16); const ip = ip_in + 1; stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.macro_vec_math) => {
            if (helpers.execMacroVecMathFast(vals, tags, s16)) {
                const ip = ip_in + 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.scratch_span_get) => {
            if (helpers.execScratchSpanGetEpochFull(self, fs.active_arena, fs.sc_epoch, vals, tags, s16)) {
                const ip = ip_in + 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            if ((s16.extra & (super_mod.SCRATCH_GET_EXTRA_CONST_IDX | super_mod.SCRATCH_GET_EXTRA_FUSED_IDX)) != 0) {
                @call(TAIL_MOD, &execStateDeoptMidBlock, .{ ip_in, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.scratch_span_set) => {
            if (helpers.execScratchSpanSetEpochFull(self, fs.active_arena, fs.sc_epoch, vals, tags, s16)) {
                const ip = ip_in + 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            if (s16.extra != 0) {
                @call(TAIL_MOD, &execStateDeoptMidBlock, .{ ip_in, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_ARRAY_GET_IC => {
            if (helpers.execArrayGetFull(self, fs.array_ics, s16.extra, vals, tags, s16.a, rI32(vals, s16.b), s16.b, s16.dst)) {
                const ip = ip_in + 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_ARRAY_SET_IC => {
            if (helpers.execArraySetFull(self, fs.array_ics, s16.extra, vals, tags, s16)) {
                const ip = ip_in + 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_SUPER_SPAN_GET_CONST_IC => {
            if (helpers.execArrayGetFull(self, fs.array_ics, s16.extra, vals, tags, s16.a, s16.imm32, null, s16.dst)) {
                const ip = ip_in + 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_SUPER_SPAN_GET_ADD_IC => {
            if (helpers.execSuperSpanGetAddFull(fs.array_ics, vals, tags, s16)) {
                const ip = ip_in + 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.array_set) => {
            if ((s16.extra & super_mod.ARRAY_SET_EXTRA_SWAP) != 0) {
                @call(TAIL_MOD, &execStateDeoptMidBlock, .{ ip_in, vals, tags, fuel_rem, fs });
                return;
            }
            if (helpers.execArraySetFull(self, null, 0, vals, tags, s16)) {
                const ip = ip_in + 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.map_get) => {
            if (helpers.execMapGetFast(&self.rt.gc, vals, tags, s16)) {
                const ip = ip_in + 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.set_has) => {
            if (helpers.execSetHasFast(&self.rt.gc, vals, tags, s16)) {
                const ip = ip_in + 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
        else => {
            @call(TAIL_MOD, &execColdDispatchArm, .{ ip_in, vals, tags, fuel_rem, fs });
            return;
        },
    }
}

fn execColdDispatchArm(
    ip_in: [*]const Inst8,
    vals: [*]u64,
    tags: [*]ValTag,
    fuel_in: u64,
    fs: *LoopFrameState,
) callconv(TAIL_CC) void {
    @branchHint(.cold);
    @setEvalBranchQuota(50_000);
    @setRuntimeSafety(false);
    const self = fs.vm;
    helpers.flushVmNurseryCursor(self, fs);
    var ip = ip_in;
    var fuel_rem = fuel_in;
    const cur_pc = pcFromIp8(ip, fs.ops_base);
    const s16 = fs.side16_base[cur_pc];

    switch (s16.op) {
        regtypes.OP_ARRAY_GET_IC => {
            if (helpers.execArrayGetFull(self, fs.array_ics, s16.extra, vals, tags, s16.a, rI32(vals, s16.b), s16.b, s16.dst)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        regtypes.OP_SUPER_SPAN_GET_CONST_IC => {
            if (helpers.execArrayGetFull(self, fs.array_ics, s16.extra, vals, tags, s16.a, s16.imm32, null, s16.dst)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        regtypes.OP_ARRAY_SET_IC => {
            if (helpers.execArraySetFull(self, fs.array_ics, s16.extra, vals, tags, s16)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        regtypes.OP_SUPER_SPAN_GET_ADD_IC => {
            if (helpers.execSuperSpanGetAddFull(fs.array_ics, vals, tags, s16)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.array_get) => {
            if (helpers.execArrayGetFull(self, null, 0, vals, tags, s16.a, rI32(vals, s16.b), s16.b, s16.dst)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.super_span_get_const) => {
            if (helpers.execArrayGetFull(self, null, 0, vals, tags, s16.a, s16.imm32, null, s16.dst)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.array_set) => {
            if ((s16.extra & super_mod.ARRAY_SET_EXTRA_SWAP) != 0) {
                @call(TAIL_MOD, &execStateDeoptMidBlock, .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            if (helpers.execArraySetFull(self, null, 0, vals, tags, s16)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.super_span_get_add) => {
            if (helpers.execSuperSpanGetAddFull(null, vals, tags, s16)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.super_field_get_ic_arith) => {
            if (helpers.execSuperFieldGetIcArithLeaf(fs.cur_mod, self.mod, vals, tags, s16)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.super_field_inc_ic) => {
            if (helpers.execSuperFieldIncIcLeaf(fs.cur_mod, self.mod, vals, tags, s16)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.super_ecs_col_get_arith) => {
            if (helpers.execSuperEcsColGetArithFast(self, vals, tags, s16)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.strict_eq) => {
            writeDyn(vals, tags, s16.dst, .bool, if (helpers.evalStrictEqRegs(vals, tags, s16.a, s16.b, s16.imm32 != 0)) 1 else 0);
            ip += 1;
            helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp) => {
            if (s16.op == @intFromEnum(Op.super_fuel_br_if_cmp) and fs.fuel_enabled) {
                if (fuel_rem == 0) {
                    @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs });
                    return;
                }
                fuel_rem -= 1;
            }
            const cond = helpers.evalCmpExtraFull(s16.extra, vals, tags, s16.a, s16.b);
            if (s16.dst != 0xFFFF) writeDyn(vals, tags, s16.dst, .bool, if (cond) 1 else 0);
            const take = if (((s16.extra >> 8) & 1) != 0) !cond else cond;
            fs.phys_ops += fs.blk_cost;
            const tgt: usize = if (take) @intCast(s16.imm32) else cur_pc + 1;
            const next_blk = fs.blocks[tgt];
            if (fs.phys_ops + next_blk.phys_cost > fs.phys_limit) {
                fs.deopt_tgt_pc = tgt;
                @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.call_vtable) => {
            if (self.hot_dispatch_hook == null and fs.cur_mod == self.mod and tags[s16.a].isManagedRef()) {
                if (ptrFromRaw(vals[s16.a])) |recv| {
                    if (fs.cur_fn_idx < self.call_frames.fn_ic_base.len) {
                        const ic_idx = self.call_frames.fn_ic_base[fs.cur_fn_idx] + s16.extra;
                        if (ic_idx < self.call_frames.vtable_ics.len) {
                            const ic = &self.call_frames.vtable_ics[ic_idx];
                            const target_idx: u32 = ic.lookupFast(self.code_version_epoch, helpers.readObjTypeIdFast(recv)) orelse
                                call_frames_mod.tryResolveVtableFast(self, fs.cur_mod, recv, @intCast(s16.imm32), ic) orelse blk: {
                                fs.scalars = vals;
                                fs.tags = tags;
                                break :blk helpers.resolveVtableMissCold(self, fs, fuel_rem, cur_pc, fs.blk_start, fs.phys_ops, recv, @intCast(s16.imm32), ic) orelse {
                                    const rv = TypedVal.undef();
                                    fs.ret_val = rv;
                                    fs.ret_nb64 = NanBox64.fromTypedVal(rv);
                                    return;
                                };
                            };
                            if (self.code_version_epoch == 1) {
                                fs.callee_mod = self.mod;
                                fs.callee_idx = target_idx;
                                fs.hot_slot = 0xFFFF_FFFF;
                                fs.arg_base = s16.a;
                                fs.argc = s16.b;
                                fs.dst = s16.dst;
                                fs.overlap = false;
                                fs.prepend_env = false;
                                fs.env_obj = null;
                                helpers.refreshVmNurseryCursor(self, fs);
                                @call(TAIL_MOD, &execStateCallPush, .{ ip, vals, tags, fuel_rem, fs });
                                return;
                            } else if (target_idx < self.hot_slots.len) {
                                const entry = self.hot_slots[target_idx].current;
                                if (entry.tier == .base_bytecode or entry.tier == .patch_bytecode) {
                                    fs.callee_mod = if (entry.tier == .base_bytecode) self.mod else entry.patch_mod.?;
                                    fs.callee_idx = if (entry.tier == .base_bytecode) target_idx else entry.patch_fn_idx;
                                    fs.hot_slot = target_idx;
                                    fs.arg_base = s16.a;
                                    fs.argc = s16.b;
                                    fs.dst = s16.dst;
                                    fs.overlap = false;
                                    fs.prepend_env = false;
                                    fs.env_obj = null;
                                    helpers.refreshVmNurseryCursor(self, fs);
                                    @call(TAIL_MOD, &execStateCallPush, .{ ip, vals, tags, fuel_rem, fs });
                                    return;
                                }
                            }
                        }
                    }
                }
            }
        },
        @intFromEnum(Op.call_hot) => {
            if (self.hot_dispatch_hook == null and fs.cur_mod == self.mod and s16.imm32 >= 0) {
                const target_idx: u32 = @intCast(s16.imm32);
                if (target_idx < self.mod.functions.len and self.code_version_epoch == 1) {
                    fs.callee_mod = self.mod;
                    fs.callee_idx = target_idx;
                    fs.hot_slot = 0xFFFF_FFFF;
                    fs.arg_base = s16.a;
                    fs.argc = s16.b;
                    fs.dst = s16.dst;
                    fs.overlap = (s16.extra & regtypes.CALL_FLAG_OVERLAP_OK) != 0;
                    fs.prepend_env = false;
                    fs.env_obj = null;
                    helpers.refreshVmNurseryCursor(self, fs);
                    @call(TAIL_MOD, &execStateCallPush, .{ ip, vals, tags, fuel_rem, fs });
                    return;
                } else if (target_idx < self.hot_slots.len) {
                    const entry = self.hot_slots[target_idx].current;
                    if (entry.tier == .base_bytecode or entry.tier == .patch_bytecode) {
                        fs.callee_mod = if (entry.tier == .base_bytecode) self.mod else entry.patch_mod.?;
                        fs.callee_idx = if (entry.tier == .base_bytecode) target_idx else entry.patch_fn_idx;
                        fs.hot_slot = target_idx;
                        fs.arg_base = s16.a;
                        fs.argc = s16.b;
                        fs.dst = s16.dst;
                        fs.overlap = (entry.tier == .base_bytecode) and ((s16.extra & regtypes.CALL_FLAG_OVERLAP_OK) != 0);
                        fs.prepend_env = false;
                        fs.env_obj = null;
                        helpers.refreshVmNurseryCursor(self, fs);
                        @call(TAIL_MOD, &execStateCallPush, .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
        },
        @intFromEnum(Op.call_indirect) => {
            if (self.hot_dispatch_hook == null and fs.cur_mod == self.mod and self.code_version_epoch == 1 and tags[s16.a] == .closure) {
                if (ptrFromRaw(vals[s16.a])) |cl_obj| {
                    if (!cl_obj.isCompact() and cl_obj.kind == .closure_obj and cl_obj.scalars.len >= 2 and cl_obj.scalars[1] == @intFromPtr(self.mod) and cl_obj.aux_u32 < self.mod.functions.len) {
                        fs.callee_mod = self.mod;
                        fs.callee_idx = cl_obj.aux_u32;
                        fs.hot_slot = 0xFFFF_FFFF;
                        fs.arg_base = s16.a + 1;
                        fs.argc = s16.b;
                        fs.dst = s16.dst;
                        fs.overlap = false;
                        fs.prepend_env = self.mod.functions[cl_obj.aux_u32].param_count == s16.b + 1;
                        fs.env_obj = if (cl_obj.edges.len > 0) cl_obj.edges[0] else null;
                        helpers.refreshVmNurseryCursor(self, fs);
                        @call(TAIL_MOD, &execStateCallPush, .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
        },
        @intFromEnum(Op.const_i32),
        @intFromEnum(Op.const_u32),
        @intFromEnum(Op.const_f32),
        @intFromEnum(Op.const_f64),
        @intFromEnum(Op.mov),
        regtypes.OP_CONST_I32_SS,
        regtypes.OP_CONST_U32_SS,
        regtypes.OP_CONST_F32_SS,
        regtypes.OP_CONST_F64_SS,
        regtypes.OP_MOV_SS,
        => {
            switch (s16.op) {
                @intFromEnum(Op.const_i32), regtypes.OP_CONST_I32_SS => writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(s16.imm32))),
                @intFromEnum(Op.const_u32), regtypes.OP_CONST_U32_SS => writeDyn(vals, tags, s16.dst, .u32, @as(u32, @bitCast(s16.imm32))),
                @intFromEnum(Op.const_f32), regtypes.OP_CONST_F32_SS => writeDyn(vals, tags, s16.dst, .f32, @as(u32, @bitCast(s16.imm32))),
                @intFromEnum(Op.const_f64), regtypes.OP_CONST_F64_SS => writeDyn(vals, tags, s16.dst, .f64, fs.const_f64[@intCast(s16.imm32)]),
                @intFromEnum(Op.mov), regtypes.OP_MOV_SS => {
                    vals[s16.dst] = vals[s16.a];
                    tags[s16.dst] = tags[s16.a];
                },
                else => unreachable,
            }
            const next_pc = cur_pc + 1;
            if (self.limits.enable_tile_simd and fs.cur_func.predecoded.has_tile_program) {
                const hdr_blk_cost: u64 = fs.blocks[next_pc].phys_cost;
                var tile_phys = fs.phys_ops;
                if (dispatch_tile_simd.tryExecArrayTileAtLoopHeader(self, fs.cur_func, next_pc, vals, tags, &fuel_rem, &tile_phys, fs.phys_limit, fs.blk_cost, fs.fuel_enabled)) |exit_pc| {
                    fs.phys_ops = tile_phys + fs.blk_cost;
                    const next_blk = fs.blocks[exit_pc];
                    fs.blk_start = exit_pc;
                    fs.blk_cost = next_blk.phys_cost;
                    ip = fs.ops_base + exit_pc;
                    helpers.refreshVmNurseryCursor(self, fs);
                    stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                    return;
                }
                if (tile_phys != fs.phys_ops) {
                    const pre_cost = fs.blk_cost -| hdr_blk_cost;
                    fs.phys_ops = tile_phys + pre_cost;
                    fs.blk_start = next_pc;
                    fs.blk_cost = hdr_blk_cost;
                    ip = fs.ops_base + next_pc;
                    helpers.refreshVmNurseryCursor(self, fs);
                    stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                    return;
                }
            }
            ip += 1;
            helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.div_i32) => {
            const b = rI32(vals, s16.b);
            if (b != 0) {
                const a = rI32(vals, s16.a);
                const res: i32 = if (a == std.math.minInt(i32) and b == -1) std.math.minInt(i32) else @divTrunc(a, b);
                writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(res)));
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.rem_i32) => {
            const b = rI32(vals, s16.b);
            if (b != 0) {
                const a = rI32(vals, s16.a);
                const res: i32 = if (a == std.math.minInt(i32) and b == -1) 0 else @rem(a, b);
                writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(res)));
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.div_u32) => {
            const b = rU32(vals, s16.b);
            if (b != 0) {
                writeDyn(vals, tags, s16.dst, .u32, rU32(vals, s16.a) / b);
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.rem_u32) => {
            const b = rU32(vals, s16.b);
            if (b != 0) {
                writeDyn(vals, tags, s16.dst, .u32, rU32(vals, s16.a) % b);
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.neg_i32) => { writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(0 -% rI32(vals, s16.a)))); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.lt_u32) => { writeDyn(vals, tags, s16.dst, .bool, if (rU32(vals, s16.a) < rU32(vals, s16.b)) 1 else 0); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.le_u32) => { writeDyn(vals, tags, s16.dst, .bool, if (rU32(vals, s16.a) <= rU32(vals, s16.b)) 1 else 0); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.gt_u32) => { writeDyn(vals, tags, s16.dst, .bool, if (rU32(vals, s16.a) > rU32(vals, s16.b)) 1 else 0); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.ge_u32) => { writeDyn(vals, tags, s16.dst, .bool, if (rU32(vals, s16.a) >= rU32(vals, s16.b)) 1 else 0); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.bit_and) => { helpers.execBitOpFast(0, vals, tags, s16); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.bit_or) => { helpers.execBitOpFast(1, vals, tags, s16); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.bit_xor) => { helpers.execBitOpFast(2, vals, tags, s16); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.bit_not) => { helpers.execBitNotFast(vals, tags, s16); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.shl_i32) => {
            const cnt = rI32(vals, s16.b);
            if (cnt >= 0 and cnt < (if (s16.imm32 > 0) s16.imm32 else 32)) {
                writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(rI32(vals, s16.a) << @as(u5, @intCast(cnt)))));
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.shr_i32) => {
            const cnt = rI32(vals, s16.b);
            if (cnt >= 0 and cnt < (if (s16.imm32 > 0) s16.imm32 else 32)) {
                writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(rI32(vals, s16.a) >> @as(u5, @intCast(cnt)))));
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.ushr_i32) => {
            const cnt = rI32(vals, s16.b);
            if (cnt >= 0 and cnt < (if (s16.imm32 > 0) s16.imm32 else 32)) {
                writeDyn(vals, tags, s16.dst, .i32, @as(u32, @truncate(vals[s16.a])) >> @as(u5, @intCast(cnt)));
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.int_wrap) => { helpers.execIntWrapFast(vals, tags, s16); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.conv_scalar) => { if (helpers.execConvScalarFast(vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.f32_round) => {
            @setFloatMode(.strict);
            const f: f32 = @floatCast(rF64(vals, tags, s16.a));
            writeDyn(vals, tags, s16.dst, .f32, if (std.math.isNan(f)) types.CANON_NAN_F32 else @as(u32, @bitCast(f)));
            ip += 1;
            helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.math_binary) => {
            if (s16.imm32 == @intFromEnum(bc.MathBinaryOp.imul)) {
                writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(rI32(vals, s16.a) *% rI32(vals, s16.b))));
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.math_unary) => { if (helpers.execMathUnaryFast(vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.add_dyn) => { if (helpers.execDynArithFast(0, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.sub_dyn) => { if (helpers.execDynArithFast(1, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.mul_dyn) => { if (helpers.execDynArithFast(2, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.div_dyn) => { if (helpers.execDynDivRemFast(false, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.rem_dyn) => { if (helpers.execDynDivRemFast(true, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.lt_dyn) => { if (helpers.execDynCmpFast(0, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.le_dyn) => { if (helpers.execDynCmpFast(1, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.gt_dyn) => { if (helpers.execDynCmpFast(2, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.ge_dyn) => { if (helpers.execDynCmpFast(3, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.neg_f32) => { writeDyn(vals, tags, s16.dst, .f32, numeric_ops.strictNegF32(rF32(vals, s16.a))); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.add_f32) => { writeDyn(vals, tags, s16.dst, .f32, numeric_ops.strictAddF32(rF32(vals, s16.a), rF32(vals, s16.b))); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.sub_f32) => { writeDyn(vals, tags, s16.dst, .f32, numeric_ops.strictSubF32(rF32(vals, s16.a), rF32(vals, s16.b))); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.mul_f32) => { writeDyn(vals, tags, s16.dst, .f32, numeric_ops.strictMulF32(rF32(vals, s16.a), rF32(vals, s16.b))); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.div_f32) => { writeDyn(vals, tags, s16.dst, .f32, numeric_ops.strictDivF32(rF32(vals, s16.a), rF32(vals, s16.b))); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.lt_f32) => { writeDyn(vals, tags, s16.dst, .bool, if (rF32(vals, s16.a) < rF32(vals, s16.b)) 1 else 0); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.le_f32) => { writeDyn(vals, tags, s16.dst, .bool, if (rF32(vals, s16.a) <= rF32(vals, s16.b)) 1 else 0); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.gt_f32) => { writeDyn(vals, tags, s16.dst, .bool, if (rF32(vals, s16.a) > rF32(vals, s16.b)) 1 else 0); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.ge_f32) => { writeDyn(vals, tags, s16.dst, .bool, if (rF32(vals, s16.a) >= rF32(vals, s16.b)) 1 else 0); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.add_f64) => { @setFloatMode(.strict); tags[s16.dst] = .f64; helpers.storeStrictF64(vals, s16.dst, rF64(vals, tags, s16.a) + rF64(vals, tags, s16.b)); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.sub_f64) => { @setFloatMode(.strict); tags[s16.dst] = .f64; helpers.storeStrictF64(vals, s16.dst, rF64(vals, tags, s16.a) - rF64(vals, tags, s16.b)); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.mul_f64) => { @setFloatMode(.strict); tags[s16.dst] = .f64; helpers.storeStrictF64(vals, s16.dst, rF64(vals, tags, s16.a) * rF64(vals, tags, s16.b)); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.div_f64) => { @setFloatMode(.strict); tags[s16.dst] = .f64; helpers.storeStrictF64(vals, s16.dst, rF64(vals, tags, s16.a) / rF64(vals, tags, s16.b)); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.neg_f64) => { writeDyn(vals, tags, s16.dst, .f64, numeric_ops.strictNegF64(rF64(vals, tags, s16.a))); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.lt_f64) => { writeDyn(vals, tags, s16.dst, .bool, if (rF64(vals, tags, s16.a) < rF64(vals, tags, s16.b)) 1 else 0); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.le_f64) => { writeDyn(vals, tags, s16.dst, .bool, if (rF64(vals, tags, s16.a) <= rF64(vals, tags, s16.b)) 1 else 0); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.gt_f64) => { writeDyn(vals, tags, s16.dst, .bool, if (rF64(vals, tags, s16.a) > rF64(vals, tags, s16.b)) 1 else 0); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.ge_f64) => { writeDyn(vals, tags, s16.dst, .bool, if (rF64(vals, tags, s16.a) >= rF64(vals, tags, s16.b)) 1 else 0); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.new_obj) => { if (helpers.execNewObjFast(self, fs.cur_mod, vals, tags, fs.cur_pure, fs.cur_mask, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.array_new) => { if (helpers.execArrayNewFast(self, vals, tags, fs.cur_pure, fs.cur_mask, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.array_push) => { if (helpers.execArrayPushFast(self, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.array_pop) => { if (helpers.execArrayPopFast(self, vals, tags, fs.cur_pure, fs.cur_mask, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.span_set) => { if (helpers.execSpanSetFast(self, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.mark_uninit) => {
            if (tags[s16.a].isManagedRef()) if (ptrFromRaw(vals[s16.a])) |obj| if (!obj.isCompact() and obj.scalars.len > 0) { obj.scalars[0] |= 1; };
            helpers.refreshVmNurseryCursor(self, fs);
            ip += 1;
            stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.mark_init) => {
            if (tags[s16.a].isManagedRef()) if (ptrFromRaw(vals[s16.a])) |obj| if (!obj.isCompact() and obj.scalars.len > 0) { obj.scalars[0] &= ~@as(u64, 1); };
            helpers.refreshVmNurseryCursor(self, fs);
            ip += 1;
            stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.check_init) => {
            if (tags[s16.a].isManagedRef()) if (ptrFromRaw(vals[s16.a])) |obj| if (obj.isCompact() or obj.scalars.len == 0 or (obj.scalars[0] & 1) == 0) {
                helpers.refreshVmNurseryCursor(self, fs);
                ip += 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            };
        },
        @intFromEnum(Op.get_type_id) => {
            if (tags[s16.a].isManagedRef()) if (ptrFromRaw(vals[s16.a])) |obj| {
                writeDyn(vals, tags, s16.dst, .i32, @as(u32, @truncate(helpers.readObjTypeIdFast(obj))));
                helpers.refreshVmNurseryCursor(self, fs);
                ip += 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            };
        },
        @intFromEnum(Op.instanceof_op) => {
            const is_inst = if (s16.imm32 == -1)
                (tags[s16.a] == .map and vals[s16.a] != 0)
            else if (s16.imm32 == -2)
                (tags[s16.a] == .set and vals[s16.a] != 0)
            else
                (tags[s16.a] == .ref and vals[s16.a] != 0 and helpers.readObjTypeIdFast(ptrFromRaw(vals[s16.a]).?) == @as(u32, @bitCast(s16.imm32)));
            writeDyn(vals, tags, s16.dst, .bool, if (is_inst) 1 else 0);
            helpers.refreshVmNurseryCursor(self, fs);
            ip += 1;
            stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.array_len) => {
            if (helpers.execScratchSpanLenFast(self, fs.active_arena, fs.sc_epoch, vals, tags, s16.a, s16.dst)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.scratch_mark) => {
            if (fs.active_arena.markGen()) |gen| {
                writeDyn(vals, tags, s16.dst, .u64, gen);
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            } else |_| {}
        },
        @intFromEnum(Op.scratch_rewind) => {
            const t = tags[s16.a];
            if (t == .u64 or t == .i64 or t == .u32 or t == .i32) {
                const gen: u64 = switch (t) {
                    .u64, .i64 => vals[s16.a],
                    .u32 => @as(u32, @truncate(vals[s16.a])),
                    else => @bitCast(@as(i64, rI32(vals, s16.a))),
                };
                if (fs.active_arena.rewindToMarkGen(gen)) |_| {
                    fs.sc_epoch = fs.active_arena.rewind_epoch ^ @intFromPtr(fs.active_arena);
                    ip += 1;
                    helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                    return;
                } else |_| {}
            }
        },
        @intFromEnum(Op.scratch_alloc_span) => {
            const lt = tags[s16.a];
            if (lt == .u32 or lt == .i32) {
                const li = rI32(vals, s16.a);
                if (lt == .u32 or li >= 0) {
                    if (fs.active_arena.allocScratchHandle(@truncate(s16.b), @bitCast(li), s16.imm32 != 0)) |handle| {
                        _ = helpers.resolveScratchFastEpoch(self, fs.active_arena, fs.sc_epoch, handle);
                        writeDyn(vals, tags, s16.dst, .scratch_span, handle);
                        ip += 1;
                        helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                        return;
                    } else |_| {}
                }
            }
        },
        @intFromEnum(Op.scratch_span_len) => {
            if (helpers.execScratchSpanLenFast(self, fs.active_arena, fs.sc_epoch, vals, tags, s16.a, s16.dst)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.scratch_span_get) => {
            if (helpers.execScratchSpanGetEpochFull(self, fs.active_arena, fs.sc_epoch, vals, tags, s16)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            if ((s16.extra & (super_mod.SCRATCH_GET_EXTRA_CONST_IDX | super_mod.SCRATCH_GET_EXTRA_FUSED_IDX)) != 0) {
                @call(TAIL_MOD, &execStateDeoptMidBlock, .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
        },
        @intFromEnum(Op.scratch_span_set) => {
            if (helpers.execScratchSpanSetEpochFull(self, fs.active_arena, fs.sc_epoch, vals, tags, s16)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
            if (s16.extra != 0) {
                @call(TAIL_MOD, &execStateDeoptMidBlock, .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
        },
        @intFromEnum(Op.vec_op) => { if (helpers.execVec2fOpFast(vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.vec_field_get) => { if (helpers.execVec2fFieldGetFast(vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.byte_op) => { if (helpers.execByteOpFast(self, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.field_get) => {
            if (helpers.execFieldGetLeafFast(fs.cur_mod, self.mod, vals, tags, .{
                .op = @intFromEnum(Op.field_get),
                .dst = @intCast(s16.dst),
                .a = @intCast(s16.a),
                .b = @intCast(s16.b),
                .imm32 = s16.imm32,
            })) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.field_set) => {
            if (helpers.execFieldSetLeafFast(&self.rt.gc, fs.cur_mod, self.mod, vals, tags, .{
                .op = @intFromEnum(Op.field_set),
                .dst = @intCast(s16.dst),
                .a = @intCast(s16.a),
                .b = @intCast(s16.b),
                .imm32 = s16.imm32,
            })) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.global_get) => {
            const slot: usize = @intCast(s16.imm32);
            if (self.shared_globals == null and self.global_init[slot]) {
                const gv = self.globals[slot];
                if (gv.tag.isManagedRef()) {
                    writeRefKeepTag(vals, tags, s16.dst, gv.tag, gv.obj_ptr);
                    ip += 1;
                    helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                    return;
                } else if (!reg_file_mod.isWideVecTag(gv.tag)) {
                    writeDyn(vals, tags, s16.dst, gv.tag, gv.payload);
                    ip += 1;
                    helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                    return;
                }
            }
        },
        @intFromEnum(Op.global_set) => {
            if (self.shared_globals == null) {
                const slot: usize = @intCast(s16.imm32);
                const tg = tags[s16.a];
                if (reg_file_mod.isWideVecTag(tg) and reg_file_mod.isInlineVregRaw(vals[s16.a])) {
                    // Fall through to execStateSlowOp to lazily materialize inline vregs into VecStore.
                } else {
                    if (tg.isManagedRef()) {
                        const p = ptrFromRaw(vals[s16.a]);
                        self.globals[slot].tag = tg;
                        self.globals[slot].payload = if (p) |o| o.getExistingStableId() else 0;
                        self.globals[slot].obj_ptr = p;
                    } else {
                        self.globals[slot].tag = tg;
                        self.globals[slot].payload = vals[s16.a];
                        self.globals[slot].obj_ptr = null;
                    }
                    self.global_init[slot] = true;
                    ip += 1;
                    helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                    return;
                }
            }
        },
        @intFromEnum(Op.str_char_code_at) => {
            if (tags[s16.a] == .string) if (ptrFromRaw(vals[s16.a])) |sobj| if (!sobj.isCompact() and sobj.kind == .string_obj and sobj.bytes.len == sobj.aux_u32) {
                const idx_i = rI32(vals, s16.b);
                if (idx_i >= 0 and @as(usize, @intCast(idx_i)) < sobj.bytes.len) {
                    writeDyn(vals, tags, s16.dst, .i32, sobj.bytes[@intCast(idx_i)]);
                    ip += 1;
                    helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                    return;
                }
            };
        },
        @intFromEnum(Op.str_view_byte_at) => {
            if (tags[s16.a] == .string) if (ptrFromRaw(vals[s16.a])) |sobj| if (!sobj.isCompact() and sobj.kind == .string_obj) {
                const idx_i = rI32(vals, s16.b);
                if (idx_i >= 0 and @as(usize, @intCast(idx_i)) < sobj.bytes.len) {
                    writeDyn(vals, tags, s16.dst, .u32, sobj.bytes[@intCast(idx_i)]);
                    ip += 1;
                    helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                    return;
                }
            };
        },
        @intFromEnum(Op.str_len) => {
            if (tags[s16.a] == .string) if (ptrFromRaw(vals[s16.a])) |sobj| if (!sobj.isCompact() and sobj.kind == .string_obj) {
                writeDyn(vals, tags, s16.dst, .i32, sobj.aux_u32);
                helpers.refreshVmNurseryCursor(self, fs);
                ip += 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            };
        },
        @intFromEnum(Op.str_concat) => {
            if (helpers.execStrConcatFast(self, vals, tags, fs.cur_pure, fs.cur_mask, s16)) {
                helpers.refreshVmNurseryCursor(self, fs);
                ip += 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.str_slice) => {
            if (helpers.execStrSliceFast(self, vals, tags, fs.cur_pure, fs.cur_mask, s16)) {
                helpers.refreshVmNurseryCursor(self, fs);
                ip += 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.str_view) => {
            if (s16.imm32 == 0 and tags[s16.a] == .string) {
                if (ptrFromRaw(vals[s16.a])) |sobj| {
                    if (!sobj.isCompact() and sobj.kind == .string_obj and (sobj.bytes.len == sobj.aux_u32 or sobj.aux_u32_2 == 1)) {
                        vals[s16.dst] = @intFromPtr(sobj);
                        tags[s16.dst] = .string;
                        helpers.refreshVmNurseryCursor(self, fs);
                        ip += 1;
                        stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                        return;
                    }
                }
            }
        },
        @intFromEnum(Op.str_view_len) => {
            if (tags[s16.a] == .string) if (ptrFromRaw(vals[s16.a])) |sobj| if (!sobj.isCompact() and sobj.kind == .string_obj) {
                writeDyn(vals, tags, s16.dst, .u32, @intCast(sobj.bytes.len));
                helpers.refreshVmNurseryCursor(self, fs);
                ip += 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            };
        },
        @intFromEnum(Op.env_new) => {
            if (helpers.execEnvNewFast(self, vals, tags, fs.cur_pure, fs.cur_mask, s16)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.env_get) => { if (helpers.execEnvGetFast(vals, tags, fs.cur_pure, fs.cur_mask, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.env_set) => { if (helpers.execEnvSetFast(self, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.const_str) => {
            if (self.limits.gc_stress_interval == 0 and !self.rt.gc.gc_stress_mode and !fs.cur_pure and fs.cur_mask.isSet(s16.dst)) {
                const units = fs.cur_mod.const_pool_str[@intCast(s16.imm32)];
                if (self.rt.allocStringU16(units)) |sobj| {
                    self.alloc_counter += 1;
                    vals[s16.dst] = @intFromPtr(sobj);
                    tags[s16.dst] = .string;
                    ip += 1;
                    helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                    return;
                } else |_| {}
            }
        },
        @intFromEnum(Op.map_new) => {
            if (self.limits.gc_stress_interval == 0 and !self.rt.gc.gc_stress_mode and !fs.cur_pure and fs.cur_mask.isSet(s16.dst)) {
                if (self.rt.allocMap()) |mobj| {
                    self.alloc_counter += 1;
                    vals[s16.dst] = @intFromPtr(mobj);
                    tags[s16.dst] = .map;
                    ip += 1;
                    helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                    return;
                } else |_| {}
            }
        },
        @intFromEnum(Op.set_new) => {
            if (self.limits.gc_stress_interval == 0 and !self.rt.gc.gc_stress_mode and !fs.cur_pure and fs.cur_mask.isSet(s16.dst)) {
                if (self.rt.allocSet()) |sobj| {
                    self.alloc_counter += 1;
                    vals[s16.dst] = @intFromPtr(sobj);
                    tags[s16.dst] = .set;
                    ip += 1;
                    helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                    return;
                } else |_| {}
            }
        },
        @intFromEnum(Op.map_get) => { if (helpers.execMapGetFast(&self.rt.gc, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.map_has) => { if (helpers.execMapHasFast(&self.rt.gc, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.map_size) => {
            if (s16.imm32 == 0 and tags[s16.a] == .map) if (ptrFromRaw(vals[s16.a])) |m| if (!m.isCompact() and m.kind == .map_obj) {
                writeDyn(vals, tags, s16.dst, .u32, m.aux_u32);
                helpers.refreshVmNurseryCursor(self, fs);
                ip += 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            };
        },
        @intFromEnum(Op.map_set) => {
            if (self.limits.gc_stress_interval == 0 and !self.rt.gc.gc_stress_mode and !fs.cur_pure and tags[s16.a] == .map) {
                if (ptrFromRaw(vals[s16.a])) |m_obj| {
                    if (!m_obj.isCompact() and m_obj.kind == .map_obj) {
                        const rf = RegFrame{ .scalars = vals, .tags = tags, .len = fs.cur_reg_count, .may_hold_ref = fs.cur_mask, .is_pure_scalar = fs.cur_pure, .vreg_file = &self.reg_file, .vreg_base = fs.cur_vreg_base, .vreg_map = fs.cur_func.predecoded.vreg_map, .vec_store = &self.rt.vec_store };
                        var m_slot: ?*gc_mod.GcObject = m_obj;
                        if (self.rt.mapSet(&m_slot, rf.toTsfgVal(s16.b), rf.toTsfgVal(s16.dst))) |_| {
                            rf.updateRefPtr(s16.a, m_slot);
                            helpers.refreshVmNurseryCursor(self, fs);
                            ip += 1;
                            stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                            return;
                        } else |_| {}
                    }
                }
            }
        },
        @intFromEnum(Op.set_has) => { if (helpers.execSetHasFast(&self.rt.gc, vals, tags, s16)) { helpers.refreshVmNurseryCursor(self, fs); ip += 1; stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.set_size) => {
            if (s16.imm32 == 0 and tags[s16.a] == .set) if (ptrFromRaw(vals[s16.a])) |s| if (!s.isCompact() and s.kind == .set_obj) {
                writeDyn(vals, tags, s16.dst, .u32, s.aux_u32);
                helpers.refreshVmNurseryCursor(self, fs);
                ip += 1;
                stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            };
        },
        @intFromEnum(Op.set_add) => {
            if (self.limits.gc_stress_interval == 0 and !self.rt.gc.gc_stress_mode and !fs.cur_pure and tags[s16.a] == .set) {
                if (ptrFromRaw(vals[s16.a])) |s_obj| {
                    if (!s_obj.isCompact() and s_obj.kind == .set_obj) {
                        const rf = RegFrame{ .scalars = vals, .tags = tags, .len = fs.cur_reg_count, .may_hold_ref = fs.cur_mask, .is_pure_scalar = fs.cur_pure, .vreg_file = &self.reg_file, .vreg_base = fs.cur_vreg_base, .vreg_map = fs.cur_func.predecoded.vreg_map, .vec_store = &self.rt.vec_store };
                        var s_slot: ?*gc_mod.GcObject = s_obj;
                        if (self.rt.setAdd(&s_slot, rf.toTsfgVal(s16.b))) |_| {
                            rf.updateRefPtr(s16.a, s_slot);
                            helpers.refreshVmNurseryCursor(self, fs);
                            ip += 1;
                            stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                            return;
                        } else |_| {}
                    }
                }
            }
        },
        @intFromEnum(Op.collection_entries) => {
            if (self.limits.gc_stress_interval == 0 and !self.rt.gc.gc_stress_mode and !fs.cur_pure and fs.cur_mask.isSet(s16.dst)) {
                const c_tag = tags[s16.a];
                if (ptrFromRaw(vals[s16.a])) |c_obj| {
                    if (!c_obj.isCompact()) {
                        const rf = RegFrame{ .scalars = vals, .tags = tags, .len = fs.cur_reg_count, .may_hold_ref = fs.cur_mask, .is_pure_scalar = fs.cur_pure };
                        var c_slot: ?*gc_mod.GcObject = c_obj;
                        const arr_opt: ?*gc_mod.GcObject = if (s16.imm32 == 1 and c_tag == .set and c_obj.kind == .set_obj)
                            (self.rt.setValuesArray(&c_slot) catch null)
                        else if (s16.imm32 != 1 and c_tag == .map and c_obj.kind == .map_obj)
                            (self.rt.mapEntriesArray(&c_slot) catch null)
                        else
                            null;
                        if (arr_opt) |arr_obj| {
                            self.alloc_counter += 1;
                            rf.updateRefPtr(s16.a, c_slot);
                            rf.writeRef(s16.dst, .array, arr_obj);
                            helpers.refreshVmNurseryCursor(self, fs);
                            ip += 1;
                            stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                            return;
                        }
                    }
                }
            }
        },
        @intFromEnum(Op.span_new), @intFromEnum(Op.span_mut_new) => {
            if (self.limits.gc_stress_interval == 0 and !self.rt.gc.gc_stress_mode and !fs.cur_pure and fs.cur_mask.isSet(s16.dst) and tags[s16.a] == .array and s16.imm32 >= 0) {
                if (ptrFromRaw(vals[s16.a])) |arr_obj| {
                    if (!arr_obj.isCompact() and arr_obj.kind == .array_backing) {
                        const st_i = rI32(vals, s16.b);
                        const ln_i = rI32(vals, @intCast(s16.imm32));
                        if (st_i >= 0 and ln_i >= 0) {
                            const rf = RegFrame{ .scalars = vals, .tags = tags, .len = fs.cur_reg_count, .may_hold_ref = fs.cur_mask, .is_pure_scalar = fs.cur_pure };
                            var arr_slot: ?*gc_mod.GcObject = arr_obj;
                            if (self.rt.allocSpan(&arr_slot, @intCast(st_i), @intCast(ln_i), s16.op == @intFromEnum(Op.span_mut_new))) |sp_obj| {
                                rf.updateRefPtr(s16.a, arr_slot);
                                if (self.active_borrows.append(self.rt.allocator, sp_obj)) |_| {
                                    self.alloc_counter += 1;
                                    rf.writeRef(s16.dst, .span, sp_obj);
                                    helpers.refreshVmNurseryCursor(self, fs);
                                    ip += 1;
                                    stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                                    return;
                                } else |_| {
                                    rt_mod.R06Runtime.spanRelease(sp_obj);
                                }
                            } else |_| {}
                        }
                    }
                }
            }
        },
        @intFromEnum(Op.span_release) => {
            if (tags[s16.a] == .span) if (ptrFromRaw(vals[s16.a])) |sp_obj| rt_mod.R06Runtime.spanRelease(sp_obj);
            ip += 1;
            stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.byte_view_new) => {
            const rf = RegFrame{ .scalars = vals, .tags = tags, .len = fs.cur_reg_count, .may_hold_ref = fs.cur_mask, .is_pure_scalar = fs.cur_pure, .vreg_file = &self.reg_file, .vreg_base = fs.cur_vreg_base, .vreg_map = fs.cur_func.predecoded.vreg_map, .vec_store = &self.rt.vec_store };
            if (rt_mod.binary_codec.byteViewNew(self.rt, rf.toTsfgVal(s16.a), s16.b != 0)) |res| {
                if (self.active_byte_views.append(self.rt.allocator, res)) |_| {
                    rf.fromTsfgVal(s16.dst, res);
                    helpers.refreshVmNurseryCursor(self, fs);
                    ip += 1;
                    stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                    return;
                } else |_| {
                    rt_mod.binary_codec.byteViewRelease(self.rt, res);
                }
            } else |_| {}
        },
        @intFromEnum(Op.byte_view_release) => {
            const tag = tags[s16.a];
            if (tag == .byte_reader or tag == .byte_writer) {
                const rf = RegFrame{ .scalars = vals, .tags = tags, .len = fs.cur_reg_count, .may_hold_ref = fs.cur_mask, .is_pure_scalar = fs.cur_pure, .vreg_file = &self.reg_file, .vreg_base = fs.cur_vreg_base, .vreg_map = fs.cur_func.predecoded.vreg_map, .vec_store = &self.rt.vec_store };
                const cv = rf.toTsfgVal(s16.a);
                rt_mod.binary_codec.byteViewRelease(self.rt, cv);
                var i = self.active_byte_views.items.len;
                while (i > 0) {
                    i -= 1;
                    if (self.active_byte_views.items[i].payload == cv.payload) {
                        _ = self.active_byte_views.swapRemove(i);
                        break;
                    }
                }
            }
            ip += 1;
            stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.throw_exc) => {
            fs.phys_ops += fs.blk_cost;
            self.exc_active = true;
            const rf = RegFrame{ .scalars = vals, .tags = tags, .len = fs.cur_reg_count, .may_hold_ref = fs.cur_mask, .is_pure_scalar = fs.cur_pure, .vreg_file = &self.reg_file, .vreg_base = fs.cur_vreg_base, .vreg_map = fs.cur_func.predecoded.vreg_map, .vec_store = &self.rt.vec_store };
            self.exc_val = rf.toTypedVal(s16.a);
            @call(TAIL_MOD, &execStateUnwind, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.catch_take) => {
            const ev = self.exc_val;
            if (ev.tag.isManagedRef()) {
                writeRefKeepTag(vals, tags, s16.dst, ev.tag, ev.obj_ptr);
            } else if (reg_file_mod.isWideVecTag(ev.tag)) {
                const rf = RegFrame{ .scalars = vals, .tags = tags, .len = fs.cur_reg_count, .may_hold_ref = fs.cur_mask, .is_pure_scalar = fs.cur_pure, .vreg_file = &self.reg_file, .vreg_base = fs.cur_vreg_base, .vreg_map = fs.cur_func.predecoded.vreg_map, .vec_store = &self.rt.vec_store };
                rf.fromTypedVal(s16.dst, ev);
            } else {
                writeDyn(vals, tags, s16.dst, ev.tag, ev.payload);
            }
            self.exc_active = false;
            self.exc_val = TypedVal.undef();
            ip += 1;
            helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.super_arith2) => { helpers.execSuperArith2Dyn(vals, tags, s16); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.super_br_if_eq_imm) => {
            const eq = if ((s16.extra & 1) != 0)
                (tags[s16.a] == .@"null")
            else if ((s16.extra & 4) != 0)
                (tags[s16.a] == .u32 and rU32(vals, s16.a) == s16.b)
            else
                (tags[s16.a] == .i32 and rI32(vals, s16.a) == @as(i32, @as(i16, @bitCast(s16.b))));
            const take = if ((s16.extra & 2) != 0) !eq else eq;
            fs.phys_ops += fs.blk_cost;
            const tgt: usize = if (take) @intCast(s16.imm32) else cur_pc + 1;
            const next_blk = fs.blocks[tgt];
            if (fs.phys_ops + next_blk.phys_cost > fs.phys_limit) {
                fs.deopt_tgt_pc = tgt;
                @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.super_for_inc_imm_backedge) => {
            const is_u32 = ((s16.extra >> 30) & 1) != 0;
            var cont = false;
            if (is_u32) {
                const next_u = rU32(vals, s16.dst) +% @as(u32, @intCast(@as(i32, @as(i16, @bitCast(s16.b)))));
                writeDyn(vals, tags, s16.dst, .u32, next_u);
                const bound_u: u32 = s16.a;
                cont = if (((s16.extra >> 31) & 1) != 0)
                    (if (((s16.extra >> 14) & 1) != 0) next_u >= bound_u else next_u > bound_u)
                else
                    (if (((s16.extra >> 14) & 1) != 0) next_u <= bound_u else next_u < bound_u);
            } else {
                const next_v = rI32(vals, s16.dst) +% @as(i32, @as(i16, @bitCast(s16.b)));
                writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(next_v)));
                const bound_v: i32 = @as(i16, @bitCast(s16.a));
                cont = if (((s16.extra >> 31) & 1) != 0)
                    (if (((s16.extra >> 14) & 1) != 0) next_v >= bound_v else next_v > bound_v)
                else
                    (if (((s16.extra >> 14) & 1) != 0) next_v <= bound_v else next_v < bound_v);
            }
            if (fs.fuel_enabled and ((s16.extra >> 15) & 1) != 0) {
                if (fuel_rem == 0) {
                    @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs });
                    return;
                }
                fuel_rem -= 1;
            }
            fs.phys_ops += fs.blk_cost;
            const tgt: usize = if (cont) @intCast(s16.imm32) else @intCast((s16.extra >> 16) & 0x3FFF);
            const next_blk = fs.blocks[tgt];
            if (fs.phys_ops + next_blk.phys_cost > fs.phys_limit) {
                fs.deopt_tgt_pc = tgt;
                @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.super_for_inc_lt_backedge) => {
            const imm_u: u32 = @bitCast(s16.imm32);
            const is_stride_reg = (imm_u & super_mod.STRIDE_REG_BIT) != 0;
            const body_pc: usize = @intCast(imm_u & 0x3FFF);
            const is_u32 = !is_stride_reg and ((s16.extra >> 30) & 1) != 0;
            var cont = false;
            var ok = true;
            if (is_u32) {
                const tg = tags[s16.dst];
                if (tg != .u32 and tg != .i32) {
                    ok = false;
                } else {
                    const next_u = rU32(vals, s16.dst) +% @as(u32, @intCast(@as(i32, @as(i16, @bitCast(s16.b)))));
                    writeDyn(vals, tags, s16.dst, .u32, next_u);
                    const bound_u = rU32(vals, s16.a);
                    cont = if (((s16.extra >> 31) & 1) != 0)
                        (if (((s16.extra >> 14) & 1) != 0) next_u >= bound_u else next_u > bound_u)
                    else
                        (if (((s16.extra >> 14) & 1) != 0) next_u <= bound_u else next_u < bound_u);
                }
            } else {
                const step_v: i32 = if (is_stride_reg) rI32(vals, s16.b) else @as(i16, @bitCast(s16.b));
                const next_v = rI32(vals, s16.dst) +% step_v;
                writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(next_v)));
                const bound_v = rI32(vals, s16.a);
                cont = if (((s16.extra >> 31) & 1) != 0)
                    (if (((s16.extra >> 14) & 1) != 0) next_v >= bound_v else next_v > bound_v)
                else
                    (if (((s16.extra >> 14) & 1) != 0) next_v <= bound_v else next_v < bound_v);
            }
            if (ok) {
                if (fs.fuel_enabled and ((s16.extra >> 15) & 1) != 0) {
                    if (fuel_rem == 0) {
                        @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                    fuel_rem -= 1;
                }
                fs.phys_ops += fs.blk_cost;
                const tgt: usize = if (cont) body_pc else @intCast((s16.extra >> 16) & 0x3FFF);
                const next_blk = fs.blocks[tgt];
                if (fs.phys_ops + next_blk.phys_cost > fs.phys_limit) {
                    fs.deopt_tgt_pc = tgt;
                    @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs });
                    return;
                }
                fs.blk_start = tgt;
                fs.blk_cost = next_blk.phys_cost;
                ip = fs.ops_base + tgt;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.macro_arith_i32) => {
            if (helpers.evalMacroArithI32Fast(vals, ip[0])) |res| {
                writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(res)));
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.macro_arith_f32) => { helpers.execMacroArithF32Fast(vals, tags, s16); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.macro_arith_f64) => { helpers.execMacroArithF64Fast(vals, tags, s16); ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; },
        @intFromEnum(Op.macro_vec_math) => { if (helpers.execMacroVecMathFast(vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.macro_field_ic) => { if (helpers.execMacroFieldIcFast(self, fs.cur_mod, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.macro_array_span) => { if (helpers.execMacroArraySpanFast(self, vals, tags, s16)) { ip += 1; helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs); return; } },
        @intFromEnum(Op.macro_branch_loop) => {
            const take = switch (@as(bc.MacroBranchLoop, @enumFromInt(bc.unpackMacroSub(s16.imm32)))) {
                .br_if_lt_i32 => rI32(vals, s16.a) < rI32(vals, s16.b),
                .br_if_le_i32 => rI32(vals, s16.a) <= rI32(vals, s16.b),
                .br_if_ge_i32 => rI32(vals, s16.a) >= rI32(vals, s16.b),
                .br_if_gt_i32 => rI32(vals, s16.a) > rI32(vals, s16.b),
                .br_if_eq_i32 => rI32(vals, s16.a) == rI32(vals, s16.b),
                .br_if_ne_i32 => rI32(vals, s16.a) != rI32(vals, s16.b),
                .br_if_lt_imm_i32 => rI32(vals, s16.a) < bc.unpackMacroImm29(s16.imm32),
                .fuel_inc_lt_br_i32 => blk: {
                    if (fs.fuel_enabled) {
                        if (fuel_rem == 0) {
                            @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                        fuel_rem -= 1;
                    }
                    const next_v = rI32(vals, s16.a) +% bc.unpackMacroImm29(s16.imm32);
                    writeDyn(vals, tags, s16.a, .i32, @as(u32, @bitCast(next_v)));
                    break :blk next_v < rI32(vals, s16.b);
                },
            };
            fs.phys_ops += fs.blk_cost;
            const tgt: usize = if (take) s16.dst else cur_pc + 1;
            const next_blk = fs.blocks[tgt];
            if (fs.phys_ops + next_blk.phys_cost > fs.phys_limit) {
                fs.deopt_tgt_pc = tgt;
                @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.ecs_col_get) => {
            if (helpers.execEcsColGetFast(self, vals, tags, s16)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.ecs_col_set) => {
            if (helpers.execEcsColSetFast(self, vals, s16)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.ecs_chunk_len) => {
            const cidx = rI32(vals, s16.a);
            if (cidx >= 0 and @as(usize, @intCast(cidx)) < self.ecs_chunks.items.len) {
                const count = self.ecs_chunks.items[@intCast(cidx)].rowCount();
                if (count <= std.math.maxInt(i32)) {
                    if (self.limits.enable_tile_simd and fs.cur_func.predecoded.has_tile_program and count >= dispatch_tile_simd.SHORT_CHUNK_THRESHOLD) {
                        var tile_phys = fs.phys_ops;
                        if (dispatch_tile_simd.tryExecTileAtChunkLen(self, fs.cur_func, cur_pc, vals, tags, &fuel_rem, &tile_phys, fs.phys_limit, fs.blk_cost, fs.fuel_enabled)) |exit_pc| {
                            fs.phys_ops = tile_phys + fs.blk_cost;
                            const next_blk = fs.blocks[exit_pc];
                            fs.blk_start = exit_pc;
                            fs.blk_cost = next_blk.phys_cost;
                            ip = fs.ops_base + exit_pc;
                            helpers.refreshVmNurseryCursor(self, fs);
                            stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                            return;
                        }
                    }
                    writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(@as(i32, @intCast(count)))));
                    ip += 1;
                    helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                    return;
                }
            }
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
            const op_e: Op = @enumFromInt(s16.op);
            if (dispatch_simd.tryExecVcolFast(self, fs.cur_func, vals, tags, s16, op_e, &fuel_rem)) {
                ip += 1;
                helpers.refreshVmNurseryCursor(self, fs); stencilOrTableFallthrough(ip, vals, tags, fuel_rem, fs);
                return;
            }
        },
        @intFromEnum(Op.call_host) => {
            helpers.flushVmNurseryCursor(self, fs);
            fs.scalars = vals;
            fs.tags = tags;
            var phys_ops = fs.phys_ops;
            const act = helpers.execCallHostInLoopCold(self, fs, &fuel_rem, &phys_ops, fs.phys_limit, fs.blk_cost, cur_pc, s16);
            fs.phys_ops = phys_ops;
            switch (act) {
                .exit => |rv| {
                    fs.ret_val = rv;
                    fs.ret_nb64 = NanBox64.fromTypedVal(rv);
                    return;
                },
                .jump_tgt => |tgt| {
                    fs.blk_start = tgt;
                    fs.blk_cost = fs.blocks[tgt].phys_cost;
                    helpers.refreshVmNurseryCursor(self, fs);
                    const next_ip = fs.ops_base + tgt;
                    stencilOrTable(next_ip, fs.scalars, fs.tags, fuel_rem, fs);
                    return;
                },
                .goto_deopt => {
                    @call(TAIL_MOD, &execStateDeoptCore, .{ ip, fs.scalars, fs.tags, fuel_rem, fs });
                    return;
                },
                .goto_unwind => |upc| {
                    @call(TAIL_MOD, &execStateUnwind, .{ fs.ops_base + upc, fs.scalars, fs.tags, fuel_rem, fs });
                    return;
                },
                else => unreachable,
            }
        },
        else => {},
    }
    @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
}

// ============================================================================
// ~76 Zero-Frame Leaf Hot Opcode Handlers (0 `callq`, 0 `push`/`pop`, ~6 KB L1i)
// ============================================================================

fn isHotDedicatedOpcode(comptime opc: u8) bool {
    return regtypes.isHotInst8Opcode(opc);
}

inline fn execHotLeafArm(
    comptime opc: u8,
    ip_in: [*]const Inst8,
    vals: [*]u64,
    tags: [*]ValTag,
    fuel_in: u64,
    fs: *LoopFrameState,
) void {
    @setRuntimeSafety(false);
    var ip = ip_in;
    var fuel_rem = fuel_in;
    switch (opc) {
        // --- Static-Scalar 8B Leaf Opcodes (Zero Tag Writes, Zero Sidecar Loads) ---
        regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS, regtypes.OP_CONST_F32_SS => {
            const ins = ip[0];
            vals[ins.dst] = @as(u32, @bitCast(ins.imm32));
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_CONST_BOOL_SS => {
            const ins = ip[0];
            vals[ins.dst] = if (ins.imm32 != 0) 1 else 0;
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_CONST_F64_SS => {
            const ins = ip[0];
            vals[ins.dst] = fs.const_f64[@intCast(ins.imm32)];
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_MOV_SS => {
            const ins = ip[0];
            vals[ins.dst] = vals[ins.a];
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_ADD_I32_SS => { const ins = ip[0]; vals[ins.dst] = @as(u32, @bitCast(rI32(vals, ins.a) +% rI32(vals, ins.b))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_SUB_I32_SS => { const ins = ip[0]; vals[ins.dst] = @as(u32, @bitCast(rI32(vals, ins.a) -% rI32(vals, ins.b))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_MUL_I32_SS => { const ins = ip[0]; vals[ins.dst] = @as(u32, @bitCast(rI32(vals, ins.a) *% rI32(vals, ins.b))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_NEG_I32_SS => { const ins = ip[0]; vals[ins.dst] = @as(u32, @bitCast(0 -% rI32(vals, ins.a))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_LT_I32_SS => { const ins = ip[0]; vals[ins.dst] = if (rI32(vals, ins.a) < rI32(vals, ins.b)) 1 else 0; ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_LE_I32_SS => { const ins = ip[0]; vals[ins.dst] = if (rI32(vals, ins.a) <= rI32(vals, ins.b)) 1 else 0; ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_GT_I32_SS => { const ins = ip[0]; vals[ins.dst] = if (rI32(vals, ins.a) > rI32(vals, ins.b)) 1 else 0; ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_GE_I32_SS => { const ins = ip[0]; vals[ins.dst] = if (rI32(vals, ins.a) >= rI32(vals, ins.b)) 1 else 0; ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_ADD_F32_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF32(vals, ins.dst, rF32(vals, ins.a) + rF32(vals, ins.b)); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_SUB_F32_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF32(vals, ins.dst, rF32(vals, ins.a) - rF32(vals, ins.b)); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_MUL_F32_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF32(vals, ins.dst, rF32(vals, ins.a) * rF32(vals, ins.b)); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_DIV_F32_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF32(vals, ins.dst, rF32(vals, ins.a) / rF32(vals, ins.b)); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_ADD_F64_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF64(vals, ins.dst, @as(f64, @bitCast(vals[ins.a])) + @as(f64, @bitCast(vals[ins.b]))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_SUB_F64_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF64(vals, ins.dst, @as(f64, @bitCast(vals[ins.a])) - @as(f64, @bitCast(vals[ins.b]))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_MUL_F64_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF64(vals, ins.dst, @as(f64, @bitCast(vals[ins.a])) * @as(f64, @bitCast(vals[ins.b]))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_DIV_F64_SS => { @setFloatMode(.strict); const ins = ip[0]; helpers.storeStrictF64(vals, ins.dst, @as(f64, @bitCast(vals[ins.a])) / @as(f64, @bitCast(vals[ins.b]))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_NEG_F64_SS => { const ins = ip[0]; vals[ins.dst] = numeric_ops.strictNegF64(@bitCast(vals[ins.a])); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_LT_F64_SS => { const ins = ip[0]; vals[ins.dst] = if (@as(f64, @bitCast(vals[ins.a])) < @as(f64, @bitCast(vals[ins.b]))) 1 else 0; ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_LE_F64_SS => { const ins = ip[0]; vals[ins.dst] = if (@as(f64, @bitCast(vals[ins.a])) <= @as(f64, @bitCast(vals[ins.b]))) 1 else 0; ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_GT_F64_SS => { const ins = ip[0]; vals[ins.dst] = if (@as(f64, @bitCast(vals[ins.a])) > @as(f64, @bitCast(vals[ins.b]))) 1 else 0; ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_GE_F64_SS => { const ins = ip[0]; vals[ins.dst] = if (@as(f64, @bitCast(vals[ins.a])) >= @as(f64, @bitCast(vals[ins.b]))) 1 else 0; ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_BOOL_NOT_SS => { const ins = ip[0]; vals[ins.dst] = if (vals[ins.a] == 0) 1 else 0; ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_BIT_AND_I32_SS => { const ins = ip[0]; vals[ins.dst] = @as(u32, @bitCast(rI32(vals, ins.a) & rI32(vals, ins.b))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_BIT_OR_I32_SS => { const ins = ip[0]; vals[ins.dst] = @as(u32, @bitCast(rI32(vals, ins.a) | rI32(vals, ins.b))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_BIT_XOR_I32_SS => { const ins = ip[0]; vals[ins.dst] = @as(u32, @bitCast(rI32(vals, ins.a) ^ rI32(vals, ins.b))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        regtypes.OP_SHL_I32_SS => {
            const ins = ip[0];
            const cnt = rI32(vals, ins.b);
            if (cnt < 0 or cnt >= (if (ins.imm32 > 0) ins.imm32 else 32)) { @call(TAIL_MOD, &execTrapShiftCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
            vals[ins.dst] = @as(u32, @bitCast(rI32(vals, ins.a) << @as(u5, @intCast(cnt))));
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_SHR_I32_SS => {
            const ins = ip[0];
            const cnt = rI32(vals, ins.b);
            if (cnt < 0 or cnt >= (if (ins.imm32 > 0) ins.imm32 else 32)) { @call(TAIL_MOD, &execTrapShiftCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
            vals[ins.dst] = @as(u32, @bitCast(rI32(vals, ins.a) >> @as(u5, @intCast(cnt))));
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_USHR_I32_SS => {
            const ins = ip[0];
            const cnt = rI32(vals, ins.b);
            if (cnt < 0 or cnt >= (if (ins.imm32 > 0) ins.imm32 else 32)) { @call(TAIL_MOD, &execTrapShiftCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
            vals[ins.dst] = @as(u32, @truncate(vals[ins.a])) >> @as(u5, @intCast(cnt));
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        // Pure 8-byte hot loop backedge (`i += 1; fuel; i < n`, zero sidecar access!)
        regtypes.OP_SUPER_FOR_INC1_LT_I32_SS => {
            const ins = ip[0];
            const next_v = rI32(vals, ins.dst) +% 1;
            vals[ins.dst] = @as(u32, @bitCast(next_v));
            const cont = next_v < rI32(vals, ins.a);
            if (fs.fuel_enabled) {
                if (fuel_rem == 0) { @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
                fuel_rem -= 1;
            }
            dispatchCondBranch(cont, ip, @intCast(ins.imm32), vals, tags, fuel_rem, fs);
            return;
        },
        regtypes.OP_SUPER_ADD_I32_IMM_SS => {
            const ins = ip[0];
            const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
            const res = rI32(vals, ins.a) +% ins.imm32;
            if ((s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0 and res < 0) { @call(TAIL_MOD, &execStateDeoptMidBlock, .{ ip, vals, tags, fuel_rem, fs }); return; }
            vals[ins.dst] = @as(u32, @bitCast(res));
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS => {
            const ins = ip[0];
            const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
            const av = rI32(vals, ins.a);
            const res = switch (s16.extra & 3) { 0 => av -% ins.imm32, 1 => ins.imm32 -% av, else => av *% ins.imm32 };
            if ((s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0 and res < 0) { @call(TAIL_MOD, &execStateDeoptMidBlock, .{ ip, vals, tags, fuel_rem, fs }); return; }
            vals[ins.dst] = @as(u32, @bitCast(res));
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_SUPER_ARITH2_SS => {
            @setFloatMode(.strict);
            const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
            const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xF)));
            const ak1: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 4) & 0xF)));
            const lhs_is_t0 = ((s16.extra >> 8) & 1) != 0;
            const both_t0 = ((s16.extra >> 9) & 1) != 0;
            const z_reg: usize = @intCast(s16.imm32);
            if (@intFromEnum(ak0) <= 2 and @intFromEnum(ak1) <= 2) {
                const a = rI32(vals, s16.a);
                const b = rI32(vals, s16.b);
                const v0: i32 = switch (ak0) { .add_i32 => a +% b, .sub_i32 => a -% b, else => a *% b };
                const l1 = if (both_t0 or lhs_is_t0) v0 else rI32(vals, z_reg);
                const r1 = if (both_t0 or !lhs_is_t0) v0 else rI32(vals, z_reg);
                const v1: i32 = switch (ak1) { .add_i32 => l1 +% r1, .sub_i32 => l1 -% r1, else => l1 *% r1 };
                vals[s16.dst] = @as(u32, @bitCast(v1));
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            if (@intFromEnum(ak0) >= 6 and @intFromEnum(ak1) >= 6) {
                const a: f64 = @bitCast(vals[s16.a]);
                const b: f64 = @bitCast(vals[s16.b]);
                const v0: f64 = switch (ak0) { .add_f64 => a + b, .sub_f64 => a - b, else => a * b };
                const l1 = if (both_t0 or lhs_is_t0) v0 else @as(f64, @bitCast(vals[z_reg]));
                const r1 = if (both_t0 or !lhs_is_t0) v0 else @as(f64, @bitCast(vals[z_reg]));
                const v1: f64 = switch (ak1) { .add_f64 => l1 + r1, .sub_f64 => l1 - r1, else => l1 * r1 };
                helpers.storeStrictF64(vals, s16.dst, v1);
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, &execSuperArith2SlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS => {
            @setFloatMode(.strict);
            const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
            const chk_u32 = (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0;
            switch (@as(ArithKind, @enumFromInt(@as(u8, @truncate(s16.extra))))) {
                .add_i32 => {
                    const res = rI32(vals, s16.a) +% rI32(vals, s16.b);
                    if (chk_u32 and res < 0) { @call(TAIL_MOD, &execStateDeoptMidBlock, .{ ip, vals, tags, fuel_rem, fs }); return; }
                    vals[s16.dst] = @as(u32, @bitCast(res));
                },
                .sub_i32 => {
                    const res = rI32(vals, s16.a) -% rI32(vals, s16.b);
                    if (chk_u32 and res < 0) { @call(TAIL_MOD, &execStateDeoptMidBlock, .{ ip, vals, tags, fuel_rem, fs }); return; }
                    vals[s16.dst] = @as(u32, @bitCast(res));
                },
                .mul_i32 => {
                    const res = rI32(vals, s16.a) *% rI32(vals, s16.b);
                    if (chk_u32 and res < 0) { @call(TAIL_MOD, &execStateDeoptMidBlock, .{ ip, vals, tags, fuel_rem, fs }); return; }
                    vals[s16.dst] = @as(u32, @bitCast(res));
                },
                .add_f32 => helpers.storeStrictF32(vals, s16.dst, rF32(vals, s16.a) + rF32(vals, s16.b)),
                .sub_f32 => helpers.storeStrictF32(vals, s16.dst, rF32(vals, s16.a) - rF32(vals, s16.b)),
                .mul_f32 => helpers.storeStrictF32(vals, s16.dst, rF32(vals, s16.a) * rF32(vals, s16.b)),
                .add_f64 => helpers.storeStrictF64(vals, s16.dst, @as(f64, @bitCast(vals[s16.a])) + @as(f64, @bitCast(vals[s16.b]))),
                .sub_f64 => helpers.storeStrictF64(vals, s16.dst, @as(f64, @bitCast(vals[s16.a])) - @as(f64, @bitCast(vals[s16.b]))),
                .mul_f64 => helpers.storeStrictF64(vals, s16.dst, @as(f64, @bitCast(vals[s16.a])) * @as(f64, @bitCast(vals[s16.b]))),
            }
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS => {
            const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
            const is_u32 = ((s16.extra >> 30) & 1) != 0;
            var cont = false;
            if (is_u32) {
                const next_u = rU32(vals, s16.dst) +% @as(u32, @intCast(@as(i32, @as(i16, @bitCast(s16.b)))));
                vals[s16.dst] = next_u;
                const bound_u = rU32(vals, s16.a);
                cont = if (((s16.extra >> 31) & 1) != 0)
                    (if (((s16.extra >> 14) & 1) != 0) next_u >= bound_u else next_u > bound_u)
                else
                    (if (((s16.extra >> 14) & 1) != 0) next_u <= bound_u else next_u < bound_u);
            } else {
                const next_v = rI32(vals, s16.dst) +% @as(i32, @as(i16, @bitCast(s16.b)));
                vals[s16.dst] = @as(u32, @bitCast(next_v));
                const bound_v = rI32(vals, s16.a);
                cont = if (((s16.extra >> 31) & 1) != 0)
                    (if (((s16.extra >> 14) & 1) != 0) next_v >= bound_v else next_v > bound_v)
                else
                    (if (((s16.extra >> 14) & 1) != 0) next_v <= bound_v else next_v < bound_v);
            }
            if (fs.fuel_enabled and ((s16.extra >> 15) & 1) != 0) {
                if (fuel_rem == 0) { @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
                fuel_rem -= 1;
            }
            dispatchCondBranchTargets(cont, ip, @intCast(s16.imm32), @intCast((s16.extra >> 16) & 0x3FFF), vals, tags, fuel_rem, fs);
            return;
        },
        regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS => {
            const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
            const is_u32 = ((s16.extra >> 30) & 1) != 0;
            var cont = false;
            if (is_u32) {
                const next_u = rU32(vals, s16.dst) +% @as(u32, @intCast(@as(i32, @as(i16, @bitCast(s16.b)))));
                vals[s16.dst] = next_u;
                const bound_u: u32 = s16.a;
                cont = if (((s16.extra >> 31) & 1) != 0)
                    (if (((s16.extra >> 14) & 1) != 0) next_u >= bound_u else next_u > bound_u)
                else
                    (if (((s16.extra >> 14) & 1) != 0) next_u <= bound_u else next_u < bound_u);
            } else {
                const next_v = rI32(vals, s16.dst) +% @as(i32, @as(i16, @bitCast(s16.b)));
                vals[s16.dst] = @as(u32, @bitCast(next_v));
                const bound_v: i32 = @as(i16, @bitCast(s16.a));
                cont = if (((s16.extra >> 31) & 1) != 0)
                    (if (((s16.extra >> 14) & 1) != 0) next_v >= bound_v else next_v > bound_v)
                else
                    (if (((s16.extra >> 14) & 1) != 0) next_v <= bound_v else next_v < bound_v);
            }
            if (fs.fuel_enabled and ((s16.extra >> 15) & 1) != 0) {
                if (fuel_rem == 0) { @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
                fuel_rem -= 1;
            }
            dispatchCondBranchTargets(cont, ip, @intCast(s16.imm32), @intCast((s16.extra >> 16) & 0x3FFF), vals, tags, fuel_rem, fs);
            return;
        },
        regtypes.OP_MACRO_ARITH_I32_SS => {
            const ins = ip[0];
            const res = helpers.evalMacroArithI32Fast(vals, ins) orelse { @call(TAIL_MOD, &execTrapShiftCold, .{ ip, vals, tags, fuel_rem, fs }); return; };
            vals[ins.dst] = @as(u32, @bitCast(res));
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },

        // --- Wave V3A Sidecar-Free Typed Array `_SS`, Packed-Ref, Swap & MRU ScratchSpan ---
        regtypes.OP_ARRAY_GET_I32_IC_SS => {
            const ins = ip[0];
            if (tags[ins.a] == .array) {
                if (ptrFromRaw(vals[ins.a])) |arr| {
                    const idx_u: u32 = @bitCast(rI32(vals, ins.b));
                    if (!arr.isCompact() and arr.kind == .array_backing and arr.aux_u64 == 6 and idx_u < arr.aux_u32) {
                        const v = std.mem.readInt(u32, (arr.bytes.ptr + @as(usize, idx_u) * 4)[0..4], .little);
                        vals[ins.dst] = v;
                        if (ins.imm32 == 0) tags[ins.dst] = .i32;
                        ip += 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
            @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_ARRAY_SET_I32_IC_SS => {
            const ins = ip[0];
            if (tags[ins.a] == .array) {
                if (ptrFromRaw(vals[ins.a])) |arr| {
                    const idx_u: u32 = @bitCast(rI32(vals, ins.b));
                    if (!arr.isCompact() and arr.kind == .array_backing and arr.aux_u64 == 6 and idx_u < arr.aux_u32) {
                        std.mem.writeInt(u32, (arr.bytes.ptr + @as(usize, idx_u) * 4)[0..4], @truncate(vals[ins.dst]), .little);
                        ip += 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
            @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_ARRAY_GET_F64_IC_SS => {
            const ins = ip[0];
            if (tags[ins.a] == .array) {
                if (ptrFromRaw(vals[ins.a])) |arr| {
                    const idx_u: u32 = @bitCast(rI32(vals, ins.b));
                    if (!arr.isCompact() and arr.kind == .array_backing and arr.aux_u64 == 11 and idx_u < arr.aux_u32) {
                        const v = std.mem.readInt(u64, (arr.bytes.ptr + @as(usize, idx_u) * 8)[0..8], .little);
                        vals[ins.dst] = v;
                        if (ins.imm32 == 0) tags[ins.dst] = .f64;
                        ip += 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
            @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_ARRAY_GET_PACKED_REF_IC => {
            const ins = ip[0];
            if (tags[ins.a] == .array) {
                if (ptrFromRaw(vals[ins.a])) |arr| {
                    const idx_u: u32 = @bitCast(rI32(vals, ins.b));
                    if (!arr.isCompact() and arr.kind == .array_backing and arr.aux_u64 == 12 and idx_u < arr.aux_u32) {
                        const elem = arr.edges.ptr[idx_u];
                        if (elem) |obj| {
                            vals[ins.dst] = @intFromPtr(obj);
                            tags[ins.dst] = .ref;
                        } else {
                            vals[ins.dst] = 0;
                            tags[ins.dst] = .@"null";
                        }
                        ip += 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
            @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_ARRAY_SWAP_I32_IC => {
            const ins = ip[0];
            if ((tags[ins.b] == .i32 or tags[ins.b] == .u32) and (tags[ins.dst] == .i32 or tags[ins.dst] == .u32)) {
                const ii: u32 = @bitCast(rI32(vals, ins.b));
                const jj: u32 = @bitCast(rI32(vals, ins.dst));
                if ((ins.imm32 == 0 or ins.imm32 == 3) and tags[ins.a] == .array) {
                    if (ptrFromRaw(vals[ins.a])) |arr| {
                        if (!arr.isCompact() and arr.kind == .array_backing and (arr.aux_u64 == 6 or arr.aux_u64 == 7) and ii < arr.aux_u32 and jj < arr.aux_u32) {
                            const pi = (arr.bytes.ptr + @as(usize, ii) * 4)[0..4];
                            const pj = (arr.bytes.ptr + @as(usize, jj) * 4)[0..4];
                            const tmp = std.mem.readInt(u32, pi, .little);
                            std.mem.writeInt(u32, pi, std.mem.readInt(u32, pj, .little), .little);
                            std.mem.writeInt(u32, pj, tmp, .little);
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                    }
                } else if (ins.imm32 == 1 and tags[ins.a] == .scratch_span) {
                    if (helpers.resolveScratchMruOrCache(fs, vals[ins.a])) |view| {
                        const ek = view.elem_kind;
                        if (view.is_mut != 0 and
                            (ek == values.SCRATCH_ELEM_I32 or ek == values.SCRATCH_ELEM_U32 or ek == values.SCRATCH_ELEM_F32) and
                            ii < view.len and jj < view.len)
                        {
                            const pi = (view.ptr + @as(usize, ii) * 4)[0..4];
                            const pj = (view.ptr + @as(usize, jj) * 4)[0..4];
                            const tmp = std.mem.readInt(u32, pi, .little);
                            std.mem.writeInt(u32, pi, std.mem.readInt(u32, pj, .little), .little);
                            std.mem.writeInt(u32, pj, tmp, .little);
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                    }
                }
            }
            @call(TAIL_MOD, &execArraySwapSlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_ARRAY_SET_F64_IC_SS => {
            const ins = ip[0];
            if (tags[ins.a] == .array) {
                if (ptrFromRaw(vals[ins.a])) |arr| {
                    const idx_u: u32 = @bitCast(rI32(vals, ins.b));
                    if (!arr.isCompact() and arr.kind == .array_backing and arr.aux_u64 == 11 and idx_u < arr.aux_u32) {
                        const raw = vals[ins.dst];
                        const d: f64 = @bitCast(raw);
                        std.mem.writeInt(u64, (arr.bytes.ptr + @as(usize, idx_u) * 8)[0..8], if (d != d) types.CANON_NAN_F64 else raw, .little);
                        ip += 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
            @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_ARRAY_GET_BOOL_IC_SS => {
            const ins = ip[0];
            if (tags[ins.a] == .array) {
                if (ptrFromRaw(vals[ins.a])) |arr| {
                    const idx_u: u32 = @bitCast(rI32(vals, ins.b));
                    if (!arr.isCompact() and arr.kind == .array_backing and arr.aux_u64 == 3 and idx_u < arr.aux_u32) {
                        vals[ins.dst] = if (arr.bytes.ptr[idx_u] != 0) 1 else 0;
                        if (ins.imm32 == 0) tags[ins.dst] = .bool;
                        ip += 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
            @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_ARRAY_SET_BOOL_IC_SS => {
            const ins = ip[0];
            if (tags[ins.a] == .array) {
                if (ptrFromRaw(vals[ins.a])) |arr| {
                    const idx_u: u32 = @bitCast(rI32(vals, ins.b));
                    if (!arr.isCompact() and arr.kind == .array_backing and arr.aux_u64 == 3 and idx_u < arr.aux_u32) {
                        arr.bytes.ptr[idx_u] = if (vals[ins.dst] != 0) 1 else 0;
                        ip += 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
            @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_BR_IF_NULL_FAST, regtypes.OP_BR_IF_NOT_NULL_FAST => {
            const ins = ip[0];
            const is_null = tags[ins.a] == .@"null";
            const take = if (opc == regtypes.OP_BR_IF_NOT_NULL_FAST) !is_null else is_null;
            dispatchCondBranch(take, ip, @intCast(ins.imm32), vals, tags, fuel_rem, fs);
            return;
        },
        regtypes.OP_SCRATCH_GET_SS => {
            const ins = ip[0];
            if (tags[ins.a] == .scratch_span) {
                if (helpers.resolveScratchLeafHit(fs.vm, fs.sc_epoch, vals[ins.a])) |view| {
                    const idx_ok = (ins.imm32 != 0) or (tags[ins.b] == .i32 or tags[ins.b] == .u32);
                    const idx_u: u32 = @bitCast(rI32(vals, ins.b));
                    if (idx_ok and idx_u < view.len) {
                        const ek = view.elem_kind;
                        const i: usize = idx_u;
                        if (ek == values.SCRATCH_ELEM_F32 or ek == values.SCRATCH_ELEM_I32 or ek == values.SCRATCH_ELEM_U32) {
                            vals[ins.dst] = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little);
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                        if (ek == values.SCRATCH_ELEM_F64 or ek == values.SCRATCH_ELEM_I64 or ek == values.SCRATCH_ELEM_U64) {
                            vals[ins.dst] = std.mem.readInt(u64, (view.ptr + i * 8)[0..8], .little);
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                        if (ek == values.SCRATCH_ELEM_U8) {
                            vals[ins.dst] = view.ptr[i];
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                        if (ek == values.SCRATCH_ELEM_BOOL) {
                            vals[ins.dst] = if (view.ptr[i] != 0) 1 else 0;
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                    }
                }
            }
            @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_SCRATCH_SET_SS => {
            const ins = ip[0];
            if (tags[ins.a] == .scratch_span) {
                if (helpers.resolveScratchLeafHit(fs.vm, fs.sc_epoch, vals[ins.a])) |view| {
                    const idx_u: u32 = @bitCast(rI32(vals, ins.b));
                    if (view.is_mut != 0 and idx_u < view.len) {
                        const i: usize = idx_u;
                        const ek = view.elem_kind;
                        const vt_b: u8 = @intCast(ins.imm32);
                        if ((ek == values.SCRATCH_ELEM_I32 or ek == values.SCRATCH_ELEM_U32) and
                            (vt_b == @intFromEnum(ValTag.i32) or vt_b == @intFromEnum(ValTag.u32)))
                        {
                            std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], @truncate(vals[ins.dst]), .little);
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                        if (ek == values.SCRATCH_ELEM_F32 and vt_b == @intFromEnum(ValTag.f32)) {
                            const raw32: u32 = @truncate(vals[ins.dst]);
                            const f: f32 = @bitCast(raw32);
                            std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], if (f != f) types.CANON_NAN_F32 else raw32, .little);
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                        if (ek == values.SCRATCH_ELEM_F64 and vt_b == @intFromEnum(ValTag.f64)) {
                            const raw = vals[ins.dst];
                            const d: f64 = @bitCast(raw);
                            std.mem.writeInt(u64, (view.ptr + i * 8)[0..8], if (d != d) types.CANON_NAN_F64 else raw, .little);
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                        if (ek == values.SCRATCH_ELEM_U8 and
                            (vt_b == @intFromEnum(ValTag.i32) or vt_b == @intFromEnum(ValTag.u32)))
                        {
                            view.ptr[i] = @truncate(vals[ins.dst]);
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                    }
                }
            }
            @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_CONV_I32_TO_U32_SS => {
            const ins = ip[0];
            const iv = rI32(vals, ins.a);
            if (iv >= 0) {
                vals[ins.dst] = @as(u32, @intCast(iv));
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },

        // --- Monomorphic Per-Site Array IC Leaf Opcodes (`.array`/`.span` typed fast path; boxed/ref/rare bail cold) ---
        regtypes.OP_ARRAY_GET_IC => {
            const ins = ip[0];
            if (tags[ins.a] == .array and (tags[ins.b] == .i32 or tags[ins.b] == .u32)) {
                if (ptrFromRaw(vals[ins.a])) |arr| {
                    const idx_u: u32 = @bitCast(rI32(vals, ins.b));
                    const cached = fs.array_ics[@as(u32, @bitCast(ins.imm32))];
                    if (!arr.isCompact() and arr.kind == .array_backing and idx_u < arr.aux_u32 and arr.aux_u64 == cached) {
                        const i: usize = idx_u;
                        if (cached == 6 or cached == 7 or cached == 8) {
                            writeDyn(vals, tags, ins.dst, if (cached == 6) .i32 else if (cached == 7) .u32 else .f32, std.mem.readInt(u32, (arr.bytes.ptr + i * 4)[0..4], .little));
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                        if (cached == 11) {
                            writeDyn(vals, tags, ins.dst, .f64, std.mem.readInt(u64, (arr.bytes.ptr + i * 8)[0..8], .little));
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                    }
                }
            }
            @call(TAIL_MOD, &execArrayIcColdTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_SUPER_SPAN_GET_CONST_IC => {
            const ins = ip[0];
            if (tags[ins.a] == .array and ins.imm32 >= 0) {
                if (ptrFromRaw(vals[ins.a])) |arr| {
                    const idx_u: u32 = @intCast(ins.imm32);
                    const cached = fs.array_ics[fs.side16_base[pcFromIp8(ip, fs.ops_base)].extra];
                    if (!arr.isCompact() and arr.kind == .array_backing and idx_u < arr.aux_u32 and arr.aux_u64 == cached) {
                        const i: usize = idx_u;
                        if (cached == 6 or cached == 7 or cached == 8) {
                            writeDyn(vals, tags, ins.dst, if (cached == 6) .i32 else if (cached == 7) .u32 else .f32, std.mem.readInt(u32, (arr.bytes.ptr + i * 4)[0..4], .little));
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                        if (cached == 11) {
                            writeDyn(vals, tags, ins.dst, .f64, std.mem.readInt(u64, (arr.bytes.ptr + i * 8)[0..8], .little));
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                    }
                }
            }
            @call(TAIL_MOD, &execArrayIcColdTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_ARRAY_SET_IC => {
            const ins = ip[0];
            if (tags[ins.a] == .array and (tags[ins.b] == .i32 or tags[ins.b] == .u32)) {
                if (ptrFromRaw(vals[ins.a])) |arr| {
                    const idx_u: u32 = @bitCast(rI32(vals, ins.b));
                    const cached = fs.array_ics[@as(u32, @bitCast(ins.imm32))];
                    if (!arr.isCompact() and arr.kind == .array_backing and idx_u < arr.aux_u32 and arr.aux_u64 == cached) {
                        const i: usize = idx_u;
                        const vt = tags[ins.dst];
                        if ((cached == 6 or cached == 7) and (vt == .i32 or vt == .u32)) {
                            std.mem.writeInt(u32, (arr.bytes.ptr + i * 4)[0..4], @truncate(vals[ins.dst]), .little);
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                        if (cached == 11 and vt == .f64) {
                            const raw = vals[ins.dst];
                            const d: f64 = @bitCast(raw);
                            std.mem.writeInt(u64, (arr.bytes.ptr + i * 8)[0..8], if (d != d) types.CANON_NAN_F64 else raw, .little);
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                    }
                }
            }
            @call(TAIL_MOD, &execArrayIcColdTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_SUPER_SPAN_GET_ADD_IC => {
            const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
            if (tags[s16.a] == .array and (tags[s16.b] == .i32 or tags[s16.b] == .u32)) {
                if (ptrFromRaw(vals[s16.a])) |arr| {
                    const idx_u: u32 = @bitCast(rI32(vals, s16.b));
                    const cached = fs.array_ics[s16.extra >> 16];
                    if (!arr.isCompact() and arr.kind == .array_backing and idx_u < arr.aux_u32 and arr.aux_u64 == cached) {
                        const i: usize = idx_u;
                        const oreg: usize = @intCast(s16.imm32);
                        const mode = s16.extra & 0xFF;
                        if (mode == 0 and cached == 6 and tags[oreg] == .i32) {
                            const ev: i32 = @bitCast(std.mem.readInt(u32, (arr.bytes.ptr + i * 4)[0..4], .little));
                            writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(ev +% rI32(vals, oreg))));
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                        if (mode == 2 and cached == 11 and tags[oreg] == .f64) {
                            @setFloatMode(.strict);
                            const ev: f64 = @bitCast(std.mem.readInt(u64, (arr.bytes.ptr + i * 8)[0..8], .little));
                            const ov: f64 = @bitCast(vals[oreg]);
                            tags[s16.dst] = .f64;
                            helpers.storeStrictF64(vals, s16.dst, ev + ov);
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                    }
                }
            }
            @call(TAIL_MOD, &execArrayIcColdTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },

        // --- Core 2-Plane Scalar, Field, Call & Control-Flow Leaf Opcodes ---
        regtypes.OP_NEW_COMPACT8_FAST => {
            const ins = ip[0];
            const desc = &fs.compact_descs[@intCast(ins.imm32)];
            const ab: usize = desc.alloc_bytes;
            const cur_addr = fs.nursery_cur;
            const next_addr = cur_addr + ab;
            if (ab <= 64 and next_addr <= fs.eff_nursery_limit) {
                const p: [*]u64 = @ptrFromInt(cur_addr);
                p[0] = desc.header_word;
                p[1] = 0;
                if (ab >= 24) p[2] = 0;
                if (ab > 24) {
                    p[3] = 0;
                    if (ab >= 40) p[4] = 0;
                    if (ab >= 48) p[5] = 0;
                    if (ab >= 56) p[6] = 0;
                    if (ab >= 64) p[7] = 0;
                }
                fs.nursery_cur = next_addr;
                const ylen = fs.young_len;
                fs.young_ptr[ylen] = @ptrFromInt(cur_addr);
                fs.young_len = ylen + 1;
                fs.fast_alloc_count +%= 1;
                vals[ins.dst] = cur_addr;
                tags[ins.dst] = .ref;
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, &execAllocCompactSlow, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_CLONE_COMPACT8_FAST => {
            @call(TAIL_MOD, &execCloneCompactLongCold, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_FIELD_GET_COMPACT_SCALAR => {
            const ins = ip[0];
            if (helpers.isManagedRefTagFast(tags[ins.a])) {
                const addr = vals[ins.a];
                if (addr != 0) {
                    const p32: [*]const u32 = @ptrFromInt(addr);
                    const imm_u: u32 = @bitCast(ins.imm32);
                    if (p32[1] >= 0xC000_0000 and (p32[0] & 0xFF00_FFFF) == (imm_u & 0xFF00_FFFF)) {
                        const p: [*]const u64 = @ptrFromInt(addr);
                        vals[ins.dst] = p[ins.b];
                        if ((imm_u & (1 << 23)) == 0) {
                            tags[ins.dst] = @enumFromInt(@as(u8, @truncate((imm_u >> 16) & 0x7F)));
                        }
                        ip += 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
            @call(TAIL_MOD, &execCompactFieldGetMissCold, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_FIELD_GET_COMPACT_REF => {
            const ins = ip[0];
            if (helpers.isManagedRefTagFast(tags[ins.a])) {
                const addr = vals[ins.a];
                if (addr != 0) {
                    const p32: [*]const u32 = @ptrFromInt(addr);
                    const imm_u: u32 = @bitCast(ins.imm32);
                    if (p32[1] >= 0xC000_0000 and (p32[0] & 0xFF00_FFFF) == (imm_u & 0xFF00_FFFF)) {
                        const p: [*]const u64 = @ptrFromInt(addr);
                        const word = p[ins.b];
                        vals[ins.dst] = word;
                        tags[ins.dst] = if (word == 0) .@"null" else @enumFromInt(@as(u8, @truncate((imm_u >> 16) & 0x7F)));
                        ip += 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
            @call(TAIL_MOD, &execCompactFieldGetMissCold, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_FIELD_SET_COMPACT_SCALAR => {
            const ins = ip[0];
            if (helpers.isManagedRefTagFast(tags[ins.a])) {
                const addr = vals[ins.a];
                if (addr != 0) {
                    const p32: [*]const u32 = @ptrFromInt(addr);
                    const imm_u: u32 = @bitCast(ins.imm32);
                    const want_tag: ValTag = @enumFromInt(@as(u8, @truncate((imm_u >> 16) & 0x7F)));
                    if (p32[1] >= 0xC000_0000 and (p32[0] & 0xFF00_FFFF) == (imm_u & 0xFF00_FFFF) and tags[ins.dst] == want_tag) {
                        const p: [*]u64 = @ptrFromInt(addr);
                        var store_val = vals[ins.dst];
                        if (want_tag == .f64) {
                            const d: f64 = @bitCast(store_val);
                            if (d != d) store_val = types.CANON_NAN_F64;
                        } else if (want_tag == .f32) {
                            const raw32: u32 = @truncate(store_val);
                            const f: f32 = @bitCast(raw32);
                            store_val = if (f != f) types.CANON_NAN_F32 else raw32;
                        }
                        p[ins.b] = store_val;
                        ip += 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
            @call(TAIL_MOD, &execCompactFieldSetMissCold, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_FIELD_SET_COMPACT_REF => {
            const ins = ip[0];
            if (helpers.isManagedRefTagFast(tags[ins.a])) {
                const addr = vals[ins.a];
                if (addr != 0) {
                    const p32: [*]const u32 = @ptrFromInt(addr);
                    const imm_u: u32 = @bitCast(ins.imm32);
                    const w0_lo = p32[0];
                    if (p32[1] >= 0xC000_0000 and (w0_lo & 0xFF00_FFFF) == (imm_u & 0xFF00_FFFF)) {
                        const child_tag = tags[ins.dst];
                        const want_tag: ValTag = @enumFromInt(@as(u8, @truncate((imm_u >> 16) & 0x7F)));
                        if (child_tag == .@"null" or child_tag == want_tag) {
                            if ((w0_lo & 0x0001_0000) == 0 and !fs.major_marking_active) {
                                const p: [*]u64 = @ptrFromInt(addr);
                                p[ins.b] = if (child_tag == .@"null") 0 else vals[ins.dst];
                                ip += 1;
                                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                                return;
                            }
                            @call(TAIL_MOD, &execCompactWriteBarrierSlow, .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                    }
                }
            }
            @call(TAIL_MOD, &execCompactFieldSetMissCold, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_CALL_INTRA_SCALAR_FAST => unreachable,
        @intFromEnum(Op.mark_init) => {
            const ins = ip[0];
            if (tags[ins.a].isManagedRef()) {
                if (ptrFromRaw(vals[ins.a])) |obj| {
                    if ((obj.id & gc_mod.COMPACT_OBJ_BIT) == 0 and obj.scalars.len > 0) {
                        obj.scalars[0] &= ~@as(u64, 1);
                    }
                }
            }
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.nop) => { ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.fuel) => {
            if (fs.fuel_enabled) {
                if (fuel_rem == 0) { @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
                fuel_rem -= 1;
            }
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.const_i32) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(ins.imm32))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.const_u32) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .u32, @as(u32, @bitCast(ins.imm32))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.const_bool) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .bool, if (ins.imm32 != 0) 1 else 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.const_undef) => { writeDyn(vals, tags, ip[0].dst, .@"undefined", 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.const_null) => { writeDyn(vals, tags, ip[0].dst, .@"null", 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.const_f64) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .f64, fs.const_f64[@intCast(ins.imm32)]); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.mov) => {
            const ins = ip[0];
            vals[ins.dst] = vals[ins.a];
            tags[ins.dst] = tags[ins.a];
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.assert_non_null) => {
            const ins = ip[0];
            const t = tags[ins.a];
            if (t == .@"undefined" or t == .@"null") { @call(TAIL_MOD, &execTrapNarrowCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
            if (reg_file_mod.isWideVecTag(t)) { @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs }); return; }
            vals[ins.dst] = vals[ins.a];
            tags[ins.dst] = t;
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.add_i32) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(rI32(vals, ins.a) +% rI32(vals, ins.b)))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.sub_i32) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(rI32(vals, ins.a) -% rI32(vals, ins.b)))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.mul_i32) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(rI32(vals, ins.a) *% rI32(vals, ins.b)))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.lt_i32) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .bool, if (rI32(vals, ins.a) < rI32(vals, ins.b)) 1 else 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.le_i32) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .bool, if (rI32(vals, ins.a) <= rI32(vals, ins.b)) 1 else 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.gt_i32) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .bool, if (rI32(vals, ins.a) > rI32(vals, ins.b)) 1 else 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.ge_i32) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .bool, if (rI32(vals, ins.a) >= rI32(vals, ins.b)) 1 else 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.bool_not) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .bool, if (vals[ins.a] == 0) 1 else 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.strict_eq) => {
            const ins = ip[0];
            if (helpers.evalStrictEqLeaf(vals, tags, ins.a, ins.b, ins.imm32 != 0)) |eq| {
                writeDyn(vals, tags, ins.dst, .bool, if (eq) 1 else 0);
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.br) => {
            const tgt: usize = @intCast(ip[0].imm32);
            const next_phys = fs.phys_ops + fs.blk_cost;
            fs.phys_ops = next_phys;
            const next_blk = fs.blocks[tgt];
            if (next_phys + next_blk.phys_cost > fs.phys_limit) { fs.deopt_tgt_pc = tgt; @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs }); return; }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.cond_br) => {
            const ins = ip[0];
            dispatchCondBranch(vals[ins.a] != 0, ip, @intCast(ins.imm32), vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.ret) => {
            const ins = ip[0];
            fs.phys_ops += fs.blk_cost;
            if (ins.a == NO_REG8) {
                fs.ret_raw = 0;
                fs.ret_tag = .@"undefined";
            } else {
                fs.ret_raw = vals[ins.a];
                fs.ret_tag = tags[ins.a];
            }
            @call(TAIL_MOD, &execStateReturn, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.field_get) => {
            const ins = ip[0];
            if (helpers.isManagedRefTagFast(tags[ins.a])) {
                if (ptrFromRaw(vals[ins.a])) |obj| {
                    const fidx: usize = ins.b;
                    if (!obj.isCompact() and obj.kind == .class_instance and 1 + 2 * fidx + 1 < obj.scalars.len) {
                        const sp = helpers.objFixedScalarsConst(obj);
                        const raw_tag: u8 = @truncate(sp[1 + 2 * fidx]);
                        const tag: ValTag = if (raw_tag <= 23) @enumFromInt(raw_tag) else .@"undefined";
                        if (!tag.isManagedRef() and !reg_file_mod.isWideVecTag(tag)) {
                            writeDyn(vals, tags, ins.dst, tag, sp[1 + 2 * fidx + 1]);
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                    }
                }
            }
            @call(TAIL_MOD, &execFieldGetSlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.field_set) => {
            const ins = ip[0];
            if (helpers.isManagedRefTagFast(tags[ins.a])) {
                if (ptrFromRaw(vals[ins.a])) |obj| {
                    const fidx: usize = ins.b;
                    const val_tag = tags[ins.dst];
                    if (!obj.isCompact() and obj.kind == .class_instance and 1 + 2 * fidx + 1 < obj.scalars.len and
                        !val_tag.isManagedRef() and !reg_file_mod.isWideVecTag(val_tag) and
                        (fidx >= obj.edges.len or obj.edges.ptr[fidx] == null))
                    {
                        const sp = helpers.objFixedScalarsMut(obj);
                        sp[1 + 2 * fidx] = @intFromEnum(val_tag);
                        sp[1 + 2 * fidx + 1] = vals[ins.dst];
                        ip += 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
            @call(TAIL_MOD, &execFieldSetSlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.array_len) => {
            const ins = ip[0];
            const t = tags[ins.a];
            if (t == .array) {
                if (ptrFromRaw(vals[ins.a])) |obj| if (!obj.isCompact() and obj.kind == .array_backing) {
                    writeDyn(vals, tags, ins.dst, .u32, obj.aux_u32);
                    ip += 1;
                    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                    return;
                };
            } else if (t == .span) {
                if (ptrFromRaw(vals[ins.a])) |sp| if (!sp.isCompact() and sp.kind == .span_obj and sp.scalars.len >= 2 and (sp.scalars[1] & 1) != 0) {
                    writeDyn(vals, tags, ins.dst, .u32, @as(u32, @truncate(sp.scalars[0] >> 32)));
                    ip += 1;
                    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                    return;
                };
            }
            @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.scratch_span_get) => {
            const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
            if (tags[s16.a] == .scratch_span and (s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) == 0 and
                (tags[s16.b] == .i32 or tags[s16.b] == .u32))
            {
                if (helpers.resolveScratchLeafHit(fs.vm, fs.sc_epoch, vals[s16.a])) |view| {
                    const idx_u: u32 = @bitCast(rI32(vals, s16.b));
                    if (idx_u < view.len) {
                        const i: usize = idx_u;
                        const ek = view.elem_kind;
                        var out_bits: u64 = 0;
                        var out_tag: ValTag = .i32;
                        if (ek == values.SCRATCH_ELEM_F64) {
                            out_bits = std.mem.readInt(u64, (view.ptr + i * 8)[0..8], .little);
                            out_tag = .f64;
                        } else if (ek == values.SCRATCH_ELEM_I32 or ek == values.SCRATCH_ELEM_U32 or ek == values.SCRATCH_ELEM_F32) {
                            out_bits = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little);
                            out_tag = if (ek == values.SCRATCH_ELEM_I32) .i32 else if (ek == values.SCRATCH_ELEM_U32) .u32 else .f32;
                        } else if (ek == values.SCRATCH_ELEM_U8) {
                            out_bits = view.ptr[i];
                            out_tag = .u32;
                        } else {
                            @call(TAIL_MOD, &execScratchSpanGetSlowTail, .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                        vals[s16.dst] = out_bits;
                        if ((s16.extra & 1) == 0) tags[s16.dst] = out_tag;
                        ip += 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
            @call(TAIL_MOD, &execScratchSpanGetSlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.scratch_span_set) => {
            const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
            if (tags[s16.a] == .scratch_span and (tags[s16.b] == .i32 or tags[s16.b] == .u32)) {
                if (helpers.resolveScratchLeafHit(fs.vm, fs.sc_epoch, vals[s16.a])) |view| {
                    const idx_u: u32 = @bitCast(rI32(vals, s16.b));
                    if (view.is_mut != 0 and idx_u < view.len) {
                        const i: usize = idx_u;
                        const ek = view.elem_kind;
                        if (s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT) {
                            const raw32: u32 = @bitCast(s16.imm32);
                            if (ek == values.SCRATCH_ELEM_U8 or ek == values.SCRATCH_ELEM_I8) {
                                view.ptr[i] = @truncate(raw32);
                                ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return;
                            }
                            if (ek == values.SCRATCH_ELEM_I32 or ek == values.SCRATCH_ELEM_U32) {
                                std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], raw32, .little);
                                ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return;
                            }
                        } else if (s16.extra == 0 or s16.extra == super_mod.SCRATCH_SET_EXTRA_FUSED_IDX) {
                            const vt = tags[s16.dst];
                            if ((ek == values.SCRATCH_ELEM_I32 or ek == values.SCRATCH_ELEM_U32) and (vt == .i32 or vt == .u32)) {
                                std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], @truncate(vals[s16.dst]), .little);
                                ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return;
                            }
                            if (ek == values.SCRATCH_ELEM_F64 and vt == .f64) {
                                const raw = vals[s16.dst];
                                const d: f64 = @bitCast(raw);
                                std.mem.writeInt(u64, (view.ptr + i * 8)[0..8], if (d != d) types.CANON_NAN_F64 else raw, .little);
                                ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return;
                            }
                            if (ek == values.SCRATCH_ELEM_U8 and (vt == .i32 or vt == .u32)) {
                                view.ptr[i] = @truncate(vals[s16.dst]);
                                ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return;
                            }
                        }
                    }
                }
            }
            @call(TAIL_MOD, &execScratchSpanSetSlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.str_char_code_at) => {
            @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.str_view_byte_at) => {
            const ins = ip[0];
            if (tags[ins.a] == .string) if (ptrFromRaw(vals[ins.a])) |sobj| if (!sobj.isCompact() and sobj.kind == .string_obj) {
                const idx_i = rI32(vals, ins.b);
                if (idx_i >= 0 and @as(usize, @intCast(idx_i)) < sobj.bytes.len) {
                    writeDyn(vals, tags, ins.dst, .u32, sobj.bytes[@intCast(idx_i)]);
                    ip += 1;
                    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                    return;
                }
            };
            @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        // --- Wave V2A Sidecar-Free `Inst8` Superinstructions & Strict Zero-FMA Float Leaf Opcodes ---
        regtypes.OP_ADD_I32_IMM_SS => {
            const ins = ip[0];
            vals[ins.dst] = @as(u32, @bitCast(rI32(vals, ins.a) +% ins.imm32));
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_SUB_I32_IMM_SS => {
            const ins = ip[0];
            const av = rI32(vals, ins.a);
            vals[ins.dst] = @as(u32, @bitCast(if (ins.b == 0) (av -% ins.imm32) else (ins.imm32 -% av)));
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_MUL_I32_IMM_SS => {
            const ins = ip[0];
            vals[ins.dst] = @as(u32, @bitCast(rI32(vals, ins.a) *% ins.imm32));
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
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
            const ins = ip[0];
            if (opc >= regtypes.OP_FUEL_BR_IF_LT_I32_FAST and fs.fuel_enabled) {
                if (fuel_rem == 0) { @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
                fuel_rem -= 1;
            }
            const av = rI32(vals, ins.a);
            const bv = rI32(vals, ins.b);
            const take = switch (opc) {
                regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_FUEL_BR_IF_LT_I32_FAST => av < bv,
                regtypes.OP_BR_IF_LE_I32_FAST, regtypes.OP_FUEL_BR_IF_LE_I32_FAST => av <= bv,
                regtypes.OP_BR_IF_EQ_I32_FAST, regtypes.OP_FUEL_BR_IF_EQ_I32_FAST => av == bv,
                else => av != bv,
            };
            dispatchCondBranch(take, ip, @intCast(ins.imm32), vals, tags, fuel_rem, fs);
            return;
        },
        regtypes.OP_FOR_INC_STRIDE_LT_I32_SS, regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS => {
            const ins = ip[0];
            const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
            const next_v = rI32(vals, ins.dst) +% rI32(vals, ins.b);
            vals[ins.dst] = @as(u32, @bitCast(next_v));
            const bound_v = rI32(vals, ins.a);
            const cont = if (((s16.extra >> 31) & 1) != 0)
                (if (((s16.extra >> 14) & 1) != 0) next_v >= bound_v else next_v > bound_v)
            else
                (if (((s16.extra >> 14) & 1) != 0) next_v <= bound_v else next_v < bound_v);
            if (opc == regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS and fs.fuel_enabled) {
                if (fuel_rem == 0) { @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
                fuel_rem -= 1;
            }
            dispatchCondBranchTargets(cont, ip, @intCast(ins.imm32), @intCast((s16.extra >> 16) & 0x3FFF), vals, tags, fuel_rem, fs);
            return;
        },
        regtypes.OP_FMUL_FADD_F64_SS, regtypes.OP_FMUL_FSUB_F64_SS => {
            @setFloatMode(.strict);
            const ins = ip[0];
            const z_u: u32 = @bitCast(ins.imm32);
            const prod: f64 = @as(f64, @bitCast(vals[ins.a])) * @as(f64, @bitCast(vals[ins.b]));
            const res: f64 = if (opc == regtypes.OP_FMUL_FADD_F64_SS)
                (if ((z_u & 0x200) != 0) prod + prod else if ((z_u & 0x100) != 0) prod + @as(f64, @bitCast(vals[z_u & 0xFF])) else @as(f64, @bitCast(vals[z_u & 0xFF])) + prod)
            else
                (if ((z_u & 0x200) != 0) prod - prod else if ((z_u & 0x100) != 0) prod - @as(f64, @bitCast(vals[z_u & 0xFF])) else @as(f64, @bitCast(vals[z_u & 0xFF])) - prod);
            helpers.storeStrictF64(vals, ins.dst, res);
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_FMUL_FADD_F32_SS, regtypes.OP_FMUL_FSUB_F32_SS => {
            @setFloatMode(.strict);
            const ins = ip[0];
            const z_u: u32 = @bitCast(ins.imm32);
            const prod: f32 = rF32(vals, ins.a) * rF32(vals, ins.b);
            const res: f32 = if (opc == regtypes.OP_FMUL_FADD_F32_SS)
                (if ((z_u & 0x200) != 0) prod + prod else if ((z_u & 0x100) != 0) prod + rF32(vals, z_u & 0xFF) else rF32(vals, z_u & 0xFF) + prod)
            else
                (if ((z_u & 0x200) != 0) prod - prod else if ((z_u & 0x100) != 0) prod - rF32(vals, z_u & 0xFF) else rF32(vals, z_u & 0xFF) - prod);
            helpers.storeStrictF32(vals, ins.dst, res);
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_BR_IF_LT_F64_SS,
        regtypes.OP_BR_IF_NLT_F64_SS,
        regtypes.OP_FUEL_BR_IF_LT_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F64_SS,
        => {
            const ins = ip[0];
            if ((opc == regtypes.OP_FUEL_BR_IF_LT_F64_SS or opc == regtypes.OP_FUEL_BR_IF_NLT_F64_SS) and fs.fuel_enabled) {
                if (fuel_rem == 0) { @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
                fuel_rem -= 1;
            }
            const lt = @as(f64, @bitCast(vals[ins.a])) < @as(f64, @bitCast(vals[ins.b]));
            const take = if (opc == regtypes.OP_BR_IF_NLT_F64_SS or opc == regtypes.OP_FUEL_BR_IF_NLT_F64_SS) !lt else lt;
            dispatchCondBranch(take, ip, @intCast(ins.imm32), vals, tags, fuel_rem, fs);
            return;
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
            const ins = ip[0];
            if ((opc == regtypes.OP_FUEL_BR_IF_LT_F32_SS or opc == regtypes.OP_FUEL_BR_IF_NLT_F32_SS or
                opc == regtypes.OP_FUEL_BR_IF_LE_F32_SS or opc == regtypes.OP_FUEL_BR_IF_NLE_F32_SS) and fs.fuel_enabled)
            {
                if (fuel_rem == 0) { @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
                fuel_rem -= 1;
            }
            const fa = rF32(vals, ins.a);
            const fb = rF32(vals, ins.b);
            const take = switch (opc) {
                regtypes.OP_BR_IF_LT_F32_SS, regtypes.OP_FUEL_BR_IF_LT_F32_SS => fa < fb,
                regtypes.OP_BR_IF_NLT_F32_SS, regtypes.OP_FUEL_BR_IF_NLT_F32_SS => !(fa < fb),
                regtypes.OP_BR_IF_LE_F32_SS, regtypes.OP_FUEL_BR_IF_LE_F32_SS => fa <= fb,
                else => !(fa <= fb),
            };
            dispatchCondBranch(take, ip, @intCast(ins.imm32), vals, tags, fuel_rem, fs);
            return;
        },
        regtypes.OP_BR_IF_LE_F64_SS,
        regtypes.OP_BR_IF_NLE_F64_SS,
        regtypes.OP_FUEL_BR_IF_LE_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F64_SS,
        => {
            const ins = ip[0];
            if ((opc == regtypes.OP_FUEL_BR_IF_LE_F64_SS or opc == regtypes.OP_FUEL_BR_IF_NLE_F64_SS) and fs.fuel_enabled) {
                if (fuel_rem == 0) { @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
                fuel_rem -= 1;
            }
            const le = @as(f64, @bitCast(vals[ins.a])) <= @as(f64, @bitCast(vals[ins.b]));
            const take = if (opc == regtypes.OP_BR_IF_NLE_F64_SS or opc == regtypes.OP_FUEL_BR_IF_NLE_F64_SS) !le else le;
            dispatchCondBranch(take, ip, @intCast(ins.imm32), vals, tags, fuel_rem, fs);
            return;
        },
        regtypes.OP_BR_IF_LT_U32_FAST,
        regtypes.OP_BR_IF_LE_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_U32_FAST,
        => {
            const ins = ip[0];
            if ((opc == regtypes.OP_FUEL_BR_IF_LT_U32_FAST or opc == regtypes.OP_FUEL_BR_IF_LE_U32_FAST) and fs.fuel_enabled) {
                if (fuel_rem == 0) { @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
                fuel_rem -= 1;
            }
            const av = rU32(vals, ins.a);
            const bv = rU32(vals, ins.b);
            const take = if (opc == regtypes.OP_BR_IF_LE_U32_FAST or opc == regtypes.OP_FUEL_BR_IF_LE_U32_FAST) av <= bv else av < bv;
            dispatchCondBranch(take, ip, @intCast(ins.imm32), vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.super_field_get_ic_arith) => {
            @call(TAIL_MOD, &execSuperFieldArithSlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.super_field_inc_ic) => {
            @call(TAIL_MOD, &execSuperFieldIncSlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.global_get) => {
            const ins = ip[0];
            const self = fs.vm;
            const slot: usize = @intCast(ins.imm32);
            if (self.shared_globals == null and self.global_init[slot]) {
                const gv = self.globals[slot];
                if (gv.tag.isManagedRef()) {
                    writeRefKeepTag(vals, tags, ins.dst, gv.tag, gv.obj_ptr);
                    ip += 1;
                    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                    return;
                } else if (!reg_file_mod.isWideVecTag(gv.tag)) {
                    writeDyn(vals, tags, ins.dst, gv.tag, gv.payload);
                    ip += 1;
                    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                    return;
                }
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.global_set) => {
            const ins = ip[0];
            const self = fs.vm;
            if (self.shared_globals == null) {
                const slot: usize = @intCast(ins.imm32);
                const tg = tags[ins.a];
                if (reg_file_mod.isWideVecTag(tg) and reg_file_mod.isInlineVregRaw(vals[ins.a])) {
                    @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
                    return;
                }
                if (tg.isManagedRef()) {
                    const p = ptrFromRaw(vals[ins.a]);
                    self.globals[slot].tag = tg;
                    self.globals[slot].payload = if (p) |o| o.getExistingStableId() else 0;
                    self.globals[slot].obj_ptr = p;
                } else {
                    self.globals[slot].tag = tg;
                    self.globals[slot].payload = vals[ins.a];
                    self.globals[slot].obj_ptr = null;
                }
                self.global_init[slot] = true;
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.call_direct), @intFromEnum(Op.call_method) => {
            const ins = ip[0];
            const self = fs.vm;
            const imm_u: u32 = @bitCast(ins.imm32);
            const target_idx: u32 = imm_u & regtypes.CALL_IMM_TARGET_MASK;
            if (self.hot_dispatch_hook == null and fs.cur_mod == self.mod and self.code_version_epoch == 1 and target_idx < self.mod.functions.len) {
                fs.callee_mod = self.mod;
                fs.callee_idx = target_idx;
                fs.hot_slot = 0xFFFF_FFFF;
                fs.arg_base = ins.a;
                fs.argc = ins.b;
                fs.dst = ins.dst;
                fs.overlap = (imm_u & regtypes.CALL_IMM_OVERLAP_BIT) != 0;
                fs.prepend_env = false;
                fs.env_obj = null;
                @call(TAIL_MOD, &execStateCallPush, .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.call_vtable) => {
            const ins = ip[0];
            const self = fs.vm;
            if (self.hot_dispatch_hook == null and fs.cur_mod == self.mod and self.code_version_epoch == 1 and ins.imm32 >= 0 and tags[ins.a].isManagedRef()) {
                if (ptrFromRaw(vals[ins.a])) |recv| {
                    const ic_idx: usize = @intCast(ins.imm32);
                    if (ic_idx < self.call_frames.vtable_ics.len) {
                        if (self.call_frames.vtable_ics[ic_idx].lookupFast(1, helpers.readObjTypeIdFast(recv))) |target_idx| {
                            fs.callee_mod = self.mod;
                            fs.callee_idx = target_idx;
                            fs.hot_slot = 0xFFFF_FFFF;
                            fs.arg_base = ins.a;
                            fs.argc = ins.b;
                            fs.dst = ins.dst;
                            fs.overlap = false;
                            fs.prepend_env = false;
                            fs.env_obj = null;
                            @call(TAIL_MOD, &execStateCallPush, .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        }
                    }
                }
            }
            @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.super_add_i32_imm), @intFromEnum(Op.super_inc_local_i32) => {
            const ins = ip[0];
            const s16 = fs.side16_base[pcFromIp8(ip, fs.ops_base)];
            const res = rI32(vals, ins.a) +% ins.imm32;
            if ((s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0 and res < 0) { @call(TAIL_MOD, &execStateDeoptMidBlock, .{ ip, vals, tags, fuel_rem, fs }); return; }
            const out_tag: ValTag = if ((s16.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) .u32 else .i32;
            writeDyn(vals, tags, ins.dst, out_tag, @as(u32, @bitCast(res)));
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.super_sub_mul_i32_imm) => {
            @call(TAIL_MOD, &execSuperSubMulImmCold, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.super_local_arith_mov) => {
            @call(TAIL_MOD, &execSuperLocalArithMovTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.super_br_if_lt_i32) => {
            @call(TAIL_MOD, &execSuperBrIfLtI32Cold, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp) => {
            @call(TAIL_MOD, &execSuperBrIfCmpCold, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.guard_fn_id) => {
            const ins = ip[0];
            const self = fs.vm;
            if (self.code_version_epoch == 1 and self.hot_dispatch_hook == null) {
                if (ins.b == @intFromEnum(bc.GuardFnMode.direct_fn_unpatched)) {
                    ip += 1;
                    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                    return;
                }
                if (ins.b == @intFromEnum(bc.GuardFnMode.vtable_type_id)) {
                    if (helpers.isManagedRefTagFast(tags[ins.a])) {
                        if (ptrFromRaw(vals[ins.a])) |obj| if (helpers.readObjTypeIdFast(obj) == @as(u64, @as(u32, @bitCast(ins.imm32)))) {
                            ip += 1;
                            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                            return;
                        };
                    }
                    @call(TAIL_MOD, &execStateDeoptGuard, .{ ip, vals, tags, fuel_rem, fs });
                    return;
                }
            }
            @call(TAIL_MOD, &execGuardFnIdSlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.guard_shape) => {
            @call(TAIL_MOD, &execStateSlowOp, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.call_hot) => {
            const ins = ip[0];
            const self = fs.vm;
            const imm_u: u32 = @bitCast(ins.imm32);
            const target_idx: u32 = imm_u & regtypes.CALL_IMM_TARGET_MASK;
            if (self.hot_dispatch_hook == null and fs.cur_mod == self.mod and self.code_version_epoch == 1 and target_idx < self.mod.functions.len) {
                fs.callee_mod = self.mod;
                fs.callee_idx = target_idx;
                fs.hot_slot = 0xFFFF_FFFF;
                fs.arg_base = ins.a;
                fs.argc = ins.b;
                fs.dst = ins.dst;
                fs.overlap = (imm_u & regtypes.CALL_IMM_OVERLAP_BIT) != 0;
                fs.prepend_env = false;
                fs.env_obj = null;
                @call(TAIL_MOD, &execStateCallPush, .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.const_f32) => {
            const ins = ip[0];
            writeDyn(vals, tags, ins.dst, .f32, @as(u32, @bitCast(ins.imm32)));
            ip += 1;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.add_f64) => { @setFloatMode(.strict); const ins = ip[0]; if (tags[ins.a] != .f64 or tags[ins.b] != .f64) { @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs }); return; } tags[ins.dst] = .f64; helpers.storeStrictF64(vals, ins.dst, @as(f64, @bitCast(vals[ins.a])) + @as(f64, @bitCast(vals[ins.b]))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.sub_f64) => { @setFloatMode(.strict); const ins = ip[0]; if (tags[ins.a] != .f64 or tags[ins.b] != .f64) { @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs }); return; } tags[ins.dst] = .f64; helpers.storeStrictF64(vals, ins.dst, @as(f64, @bitCast(vals[ins.a])) - @as(f64, @bitCast(vals[ins.b]))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.mul_f64) => { @setFloatMode(.strict); const ins = ip[0]; if (tags[ins.a] != .f64 or tags[ins.b] != .f64) { @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs }); return; } tags[ins.dst] = .f64; helpers.storeStrictF64(vals, ins.dst, @as(f64, @bitCast(vals[ins.a])) * @as(f64, @bitCast(vals[ins.b]))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.div_f64) => { @setFloatMode(.strict); const ins = ip[0]; if (tags[ins.a] != .f64 or tags[ins.b] != .f64) { @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs }); return; } tags[ins.dst] = .f64; helpers.storeStrictF64(vals, ins.dst, @as(f64, @bitCast(vals[ins.a])) / @as(f64, @bitCast(vals[ins.b]))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.neg_f64) => { const ins = ip[0]; if (tags[ins.a] != .f64) { @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs }); return; } writeDyn(vals, tags, ins.dst, .f64, numeric_ops.strictNegF64(@bitCast(vals[ins.a]))); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.lt_f64) => { const ins = ip[0]; if (tags[ins.a] != .f64 or tags[ins.b] != .f64) { @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs }); return; } writeDyn(vals, tags, ins.dst, .bool, if (@as(f64, @bitCast(vals[ins.a])) < @as(f64, @bitCast(vals[ins.b]))) 1 else 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.le_f64) => { const ins = ip[0]; if (tags[ins.a] != .f64 or tags[ins.b] != .f64) { @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs }); return; } writeDyn(vals, tags, ins.dst, .bool, if (@as(f64, @bitCast(vals[ins.a])) <= @as(f64, @bitCast(vals[ins.b]))) 1 else 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.gt_f64) => { const ins = ip[0]; if (tags[ins.a] != .f64 or tags[ins.b] != .f64) { @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs }); return; } writeDyn(vals, tags, ins.dst, .bool, if (@as(f64, @bitCast(vals[ins.a])) > @as(f64, @bitCast(vals[ins.b]))) 1 else 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.ge_f64) => { const ins = ip[0]; if (tags[ins.a] != .f64 or tags[ins.b] != .f64) { @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs }); return; } writeDyn(vals, tags, ins.dst, .bool, if (@as(f64, @bitCast(vals[ins.a])) >= @as(f64, @bitCast(vals[ins.b]))) 1 else 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.add_f32) => { @setFloatMode(.strict); const ins = ip[0]; tags[ins.dst] = .f32; helpers.storeStrictF32(vals, ins.dst, rF32(vals, ins.a) + rF32(vals, ins.b)); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.sub_f32) => { @setFloatMode(.strict); const ins = ip[0]; tags[ins.dst] = .f32; helpers.storeStrictF32(vals, ins.dst, rF32(vals, ins.a) - rF32(vals, ins.b)); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.mul_f32) => { @setFloatMode(.strict); const ins = ip[0]; tags[ins.dst] = .f32; helpers.storeStrictF32(vals, ins.dst, rF32(vals, ins.a) * rF32(vals, ins.b)); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.div_f32) => { @setFloatMode(.strict); const ins = ip[0]; tags[ins.dst] = .f32; helpers.storeStrictF32(vals, ins.dst, rF32(vals, ins.a) / rF32(vals, ins.b)); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.lt_u32) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .bool, if (rU32(vals, ins.a) < rU32(vals, ins.b)) 1 else 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.le_u32) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .bool, if (rU32(vals, ins.a) <= rU32(vals, ins.b)) 1 else 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.gt_u32) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .bool, if (rU32(vals, ins.a) > rU32(vals, ins.b)) 1 else 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.ge_u32) => { const ins = ip[0]; writeDyn(vals, tags, ins.dst, .bool, if (rU32(vals, ins.a) >= rU32(vals, ins.b)) 1 else 0); ip += 1; @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs }); return; },
        @intFromEnum(Op.int_wrap) => {
            const ins = ip[0];
            const st = tags[ins.a];
            if (st == .i32 or st == .u32) {
                const raw32: u32 = @truncate(vals[ins.a]);
                switch (ins.imm32) {
                    8 => writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(raw32)))))))),
                    -8 => writeDyn(vals, tags, ins.dst, .u32, @as(u8, @truncate(raw32))),
                    16 => writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(raw32)))))))),
                    -16 => writeDyn(vals, tags, ins.dst, .u32, @as(u16, @truncate(raw32))),
                    32 => writeDyn(vals, tags, ins.dst, .i32, raw32),
                    -32 => writeDyn(vals, tags, ins.dst, .u32, raw32),
                    else => { @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs }); return; },
                }
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.conv_scalar) => {
            const ins = ip[0];
            if (ins.imm32 == @intFromEnum(bc.ConvCode.checked_to_f32)) {
                @setFloatMode(.strict);
                const st = tags[ins.a];
                if (st == .f64) {
                    const d: f64 = @bitCast(vals[ins.a]);
                    const f: f32 = @floatCast(d);
                    if (!std.math.isNan(d) and !std.math.isInf(d) and std.math.isInf(f)) {
                        @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                    writeDyn(vals, tags, ins.dst, .f32, if (f != f) types.CANON_NAN_F32 else @as(u32, @bitCast(f)));
                    ip += 1;
                    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                    return;
                }
                if (st == .i32) {
                    const f: f32 = @floatFromInt(rI32(vals, ins.a));
                    writeDyn(vals, tags, ins.dst, .f32, @as(u32, @bitCast(f)));
                    ip += 1;
                    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                    return;
                }
            }
            if (ins.imm32 == @intFromEnum(bc.ConvCode.checked_to_u32)) {
                const st = tags[ins.a];
                if (st == .u32) {
                    writeDyn(vals, tags, ins.dst, .u32, rU32(vals, ins.a));
                    ip += 1;
                    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                    return;
                }
                if (st == .i32) {
                    const iv = rI32(vals, ins.a);
                    if (iv >= 0) {
                        writeDyn(vals, tags, ins.dst, .u32, @as(u32, @intCast(iv)));
                        ip += 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
            }
            @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.array_push) => {
            if (helpers.execArrayPushTypedLeaf(&fs.vm.rt.gc, vals, tags, ip[0])) {
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.super_br_if_eq_imm) => {
            @call(TAIL_MOD, &execSuperBrIfEqImmCold, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.super_for_inc_imm_backedge) => {
            @call(TAIL_MOD, &execSuperForIncImmCold, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.super_for_inc_lt_backedge) => {
            @call(TAIL_MOD, &execSuperForIncLtCold, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.macro_branch_loop) => {
            const cur_pc = pcFromIp8(ip, fs.ops_base);
            const s16 = fs.side16_base[cur_pc];
            const take = switch (@as(bc.MacroBranchLoop, @enumFromInt(bc.unpackMacroSub(s16.imm32)))) {
                .br_if_lt_i32 => rI32(vals, s16.a) < rI32(vals, s16.b),
                .br_if_le_i32 => rI32(vals, s16.a) <= rI32(vals, s16.b),
                .br_if_ge_i32 => rI32(vals, s16.a) >= rI32(vals, s16.b),
                .br_if_gt_i32 => rI32(vals, s16.a) > rI32(vals, s16.b),
                .br_if_eq_i32 => rI32(vals, s16.a) == rI32(vals, s16.b),
                .br_if_ne_i32 => rI32(vals, s16.a) != rI32(vals, s16.b),
                .br_if_lt_imm_i32 => rI32(vals, s16.a) < bc.unpackMacroImm29(s16.imm32),
                .fuel_inc_lt_br_i32 => blk: {
                    if (fs.fuel_enabled) {
                        if (fuel_rem == 0) { @call(TAIL_MOD, &execTrapFuelCold, .{ ip, vals, tags, fuel_rem, fs }); return; }
                        fuel_rem -= 1;
                    }
                    const next_v = rI32(vals, s16.a) +% bc.unpackMacroImm29(s16.imm32);
                    writeDyn(vals, tags, s16.a, .i32, @as(u32, @bitCast(next_v)));
                    break :blk next_v < rI32(vals, s16.b);
                },
            };
            dispatchCondBranch(take, ip, s16.dst, vals, tags, fuel_rem, fs);
            return;
        },
        @intFromEnum(Op.macro_arith_i32) => {
            @call(TAIL_MOD, &execMacroArithI32SlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.macro_arith_f32) => {
            @call(TAIL_MOD, &execMacroArithF32SlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.macro_arith_f64) => {
            @call(TAIL_MOD, &execMacroArithF64SlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.byte_op) => {
            @call(TAIL_MOD, &execByteOpTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.bit_not) => {
            const ins = ip[0];
            if (tags[ins.a] == .i32) {
                writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(~rI32(vals, ins.a))));
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.macro_vec_math) => {
            @call(TAIL_MOD, &execMacroVecMathTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.macro_field_ic) => {
            @call(TAIL_MOD, &execMacroFieldIcTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.macro_array_span) => {
            @call(TAIL_MOD, &execMacroArraySpanTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.vec_op) => {
            @setFloatMode(.strict);
            const ins = ip[0];
            const op_code: u32 = @bitCast(ins.imm32);
            const base_op: u8 = @truncate(op_code & 0xFF);
            const kind: u8 = @truncate((op_code >> 8) & 0xFF);
            const vec_math = rt_mod.vec_math;
            if ((op_code & regtypes.VEC_IMM_VREG_PACKED) != 0) {
                const extra = fs.side16_base[pcFromIp8(ip, fs.ops_base)].extra;
                const dv: u8 = @truncate(extra);
                const a0v: u8 = @truncate(extra >> 8);
                const a1v: u8 = @truncate(extra >> 16);
                if ((kind == vec_math.VEC_KIND_VEC3F or kind == vec_math.VEC_KIND_VEC4F) and
                    (base_op == vec_math.VEC_OP_ADD or base_op == vec_math.VEC_OP_SUB or base_op == vec_math.VEC_OP_MUL) and
                    ins.b >= 2 and dv != NO_REG8 and a0v != NO_REG8 and a1v != NO_REG8)
                {
                    const exp_t: ValTag = if (kind == vec_math.VEC_KIND_VEC3F) .vec3f else .vec4f;
                    if (tags[ins.a] == exp_t and tags[ins.a + 1] == exp_t and
                        reg_file_mod.isInlineVregRaw(vals[ins.a]) and reg_file_mod.isInlineVregRaw(vals[ins.a + 1]))
                    {
                        const va = fs.vregs[a0v];
                        const vb = fs.vregs[a1v];
                        const vr = switch (base_op) {
                            vec_math.VEC_OP_ADD => if (exp_t == .vec3f) vec_math.v3AddArr(va, vb) else vec_math.v4AddArr(va, vb),
                            vec_math.VEC_OP_SUB => if (exp_t == .vec3f) vec_math.v3SubArr(va, vb) else vec_math.v4SubArr(va, vb),
                            else => if (exp_t == .vec3f) vec_math.v3MulArr(va, vb) else vec_math.v4MulArr(va, vb),
                        };
                        fs.vregs[dv] = vr;
                        vals[ins.dst] = reg_file_mod.packInlineVregRaw(fs.cur_vreg_base + dv);
                        if ((op_code & regtypes.VEC_IMM_STATIC_DST) == 0) tags[ins.dst] = exp_t;
                        ip += 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                } else if (base_op == vec_math.VEC_OP_VEC3F and ins.b >= 3 and dv != NO_REG8 and
                    tags[ins.a] == .f32 and tags[ins.a + 1] == .f32 and tags[ins.a + 2] == .f32)
                {
                    const x = vec_math.canonF32(rF32(vals, ins.a));
                    const y = vec_math.canonF32(rF32(vals, ins.a + 1));
                    const z = vec_math.canonF32(rF32(vals, ins.a + 2));
                    fs.vregs[dv] = .{ x, y, z, 0.0 };
                    vals[ins.dst] = reg_file_mod.packInlineVregRaw(fs.cur_vreg_base + dv);
                    if ((op_code & regtypes.VEC_IMM_STATIC_DST) == 0) tags[ins.dst] = .vec3f;
                    ip += 1;
                    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                    return;
                } else if (base_op == vec_math.VEC_OP_VEC4F and ins.b >= 4 and dv != NO_REG8 and
                    tags[ins.a] == .f32 and tags[ins.a + 1] == .f32 and tags[ins.a + 2] == .f32 and tags[ins.a + 3] == .f32)
                {
                    const x = vec_math.canonF32(rF32(vals, ins.a));
                    const y = vec_math.canonF32(rF32(vals, ins.a + 1));
                    const z = vec_math.canonF32(rF32(vals, ins.a + 2));
                    const w = vec_math.canonF32(rF32(vals, ins.a + 3));
                    fs.vregs[dv] = .{ x, y, z, w };
                    vals[ins.dst] = reg_file_mod.packInlineVregRaw(fs.cur_vreg_base + dv);
                    if ((op_code & regtypes.VEC_IMM_STATIC_DST) == 0) tags[ins.dst] = .vec4f;
                    ip += 1;
                    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                    return;
                } else if ((kind == vec_math.VEC_KIND_VEC3F or kind == vec_math.VEC_KIND_VEC4F) and
                    base_op == vec_math.VEC_OP_DOT and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8)
                {
                    const exp_t: ValTag = if (kind == vec_math.VEC_KIND_VEC3F) .vec3f else .vec4f;
                    if (tags[ins.a] == exp_t and tags[ins.a + 1] == exp_t and
                        reg_file_mod.isInlineVregRaw(vals[ins.a]) and reg_file_mod.isInlineVregRaw(vals[ins.a + 1]))
                    {
                        const r = if (exp_t == .vec3f) vec_math.v3DotArr(fs.vregs[a0v], fs.vregs[a1v]) else vec_math.v4DotArr(fs.vregs[a0v], fs.vregs[a1v]);
                        vals[ins.dst] = vec_math.canonF32Bits(r);
                        if ((op_code & regtypes.VEC_IMM_STATIC_DST) == 0) tags[ins.dst] = .f32;
                        ip += 1;
                        @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                        return;
                    }
                }
                @call(TAIL_MOD, &execVecOpVregTail, .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            if (base_op == vec_math.VEC_OP_VEC2F and ins.b >= 2 and tags[ins.a] == .f32 and tags[ins.a + 1] == .f32) {
                const fx = rF32(vals, ins.a);
                const fy = rF32(vals, ins.a + 1);
                const bx: u64 = if (fx != fx) types.CANON_NAN_F32 else @as(u32, @bitCast(fx));
                const by: u64 = if (fy != fy) types.CANON_NAN_F32 else @as(u32, @bitCast(fy));
                writeDyn(vals, tags, ins.dst, .vec2f, bx | (by << 32));
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            if (kind == vec_math.VEC_KIND_VEC2F and ins.b >= 2 and tags[ins.a] == .vec2f and tags[ins.a + 1] == .vec2f) {
                if (base_op == vec_math.VEC_OP_ADD or base_op == vec_math.VEC_OP_SUB or base_op == vec_math.VEC_OP_MUL) {
                    const pa = vals[ins.a];
                    const pb = vals[ins.a + 1];
                    const ax: f32 = @bitCast(@as(u32, @truncate(pa)));
                    const ay: f32 = @bitCast(@as(u32, @truncate(pa >> 32)));
                    const bx: f32 = @bitCast(@as(u32, @truncate(pb)));
                    const by: f32 = @bitCast(@as(u32, @truncate(pb >> 32)));
                    const rx: f32 = if (base_op == vec_math.VEC_OP_ADD) ax + bx else if (base_op == vec_math.VEC_OP_SUB) ax - bx else ax * bx;
                    const ry: f32 = if (base_op == vec_math.VEC_OP_ADD) ay + by else if (base_op == vec_math.VEC_OP_SUB) ay - by else ay * by;
                    const ox: u64 = if (rx != rx) types.CANON_NAN_F32 else @as(u32, @bitCast(rx));
                    const oy: u64 = if (ry != ry) types.CANON_NAN_F32 else @as(u32, @bitCast(ry));
                    writeDyn(vals, tags, ins.dst, .vec2f, ox | (oy << 32));
                    ip += 1;
                    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                    return;
                }
            }
            @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.vec_field_get) => {
            const ins = ip[0];
            const imm_u: u32 = @bitCast(ins.imm32);
            if ((imm_u & regtypes.VEC_FIELD_IMM_VREG_BIT) != 0) {
                const vkind: u8 = @truncate(imm_u);
                const av: u8 = @truncate(imm_u >> 8);
                const exp_t: ValTag = @enumFromInt(17 + vkind);
                if (tags[ins.a] == exp_t and reg_file_mod.isInlineVregRaw(vals[ins.a])) {
                    const f: f32 = fs.vregs[av][ins.b];
                    vals[ins.dst] = if (f != f) types.CANON_NAN_F32 else @as(u32, @bitCast(f));
                    if ((imm_u & regtypes.VEC_FIELD_IMM_STATIC_DST) == 0) tags[ins.dst] = .f32;
                    ip += 1;
                    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                    return;
                }
            }
            if (imm_u == rt_mod.vec_math.VEC_KIND_VEC2F and tags[ins.a] == .vec2f and ins.b <= 1) {
                const raw = vals[ins.a];
                const bits32: u32 = if (ins.b == 0) @truncate(raw) else @truncate(raw >> 32);
                const f: f32 = @bitCast(bits32);
                writeDyn(vals, tags, ins.dst, .f32, if (f != f) types.CANON_NAN_F32 else bits32);
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, &execColdPureArm, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_VEC_MOV => {
            const ins = ip[0];
            const tag = tags[ins.a];
            const raw = vals[ins.a];
            if (!reg_file_mod.isWideVecTag(tag)) {
                vals[ins.dst] = raw;
                tags[ins.dst] = tag;
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            const dst_v: u16 = @truncate(@as(u32, @bitCast(ins.imm32)));
            if (dst_v != reg_file_mod.NO_VREG and reg_file_mod.isInlineVregRaw(raw) and fs.cur_vreg_stride > 0) {
                const src_abs = reg_file_mod.inlineVregAbsIdx(raw);
                if (src_abs >= fs.cur_vreg_base) {
                    const src_rel = src_abs - fs.cur_vreg_base;
                    const fv = fs.vregs;
                    fv[dst_v] = fv[src_rel];
                    if (tag == .mat4f) {
                        fv[dst_v + 1] = fv[src_rel + 1];
                        fv[dst_v + 2] = fv[src_rel + 2];
                        fv[dst_v + 3] = fv[src_rel + 3];
                    }
                    vals[ins.dst] = reg_file_mod.packInlineVregRaw(fs.cur_vreg_base + dst_v);
                    tags[ins.dst] = tag;
                    ip += 1;
                    @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                    return;
                }
            }
            @call(TAIL_MOD, &execVecMovTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        regtypes.OP_FASTCALL_BUILTIN => {
            @call(TAIL_MOD, &execFastCallBuiltinTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.math_unary) => {
            @setFloatMode(.strict);
            const ins = ip[0];
            if (ins.imm32 == @intFromEnum(bc.MathUnaryOp.sqrt) and tags[ins.a] == .f64) {
                const r = numeric_ops.detSqrtF64(@bitCast(vals[ins.a]));
                tags[ins.dst] = .f64;
                helpers.storeStrictF64(vals, ins.dst, r);
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            if (ins.imm32 == @intFromEnum(bc.MathUnaryOp.abs) and tags[ins.a] == .f64) {
                const bits: u64 = vals[ins.a] & 0x7fff_ffff_ffff_ffff;
                const d: f64 = @bitCast(bits);
                writeDyn(vals, tags, ins.dst, .f64, if (d != d) types.CANON_NAN_F64 else bits);
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            if (ins.imm32 == @intFromEnum(bc.MathUnaryOp.clz32)) {
                writeDyn(vals, tags, ins.dst, .i32, @as(u32, @clz(rU32(vals, ins.a))));
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, &execMathUnarySlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.math_binary) => {
            const ins = ip[0];
            if (ins.imm32 == @intFromEnum(bc.MathBinaryOp.imul)) {
                writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(rI32(vals, ins.a) *% rI32(vals, ins.b))));
                ip += 1;
                @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, &execMathBinarySlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.map_get) => {
            @call(TAIL_MOD, &execMapGetSlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        @intFromEnum(Op.set_has) => {
            @call(TAIL_MOD, &execSetHasSlowTail, .{ ip, vals, tags, fuel_rem, fs });
            return;
        },
        else => unreachable,
    }
}

fn execCallIntraScalarFast(
    ip_in: [*]const Inst8,
    vals: [*]u64,
    tags: [*]ValTag,
    fuel_rem: u64,
    fs: *LoopFrameState,
) callconv(TAIL_CC) void {
    @setRuntimeSafety(false);
    const ins = ip_in[0];
    const self = fs.vm;
    _ = disarmStencilInterrupt(fs);
    const imm_u: u32 = @bitCast(ins.imm32);
    const target_idx: u32 = imm_u & regtypes.CALL_IMM_TARGET_MASK;
    if (self.hot_dispatch_hook == null and
        fs.cur_mod == self.mod and
        self.code_version_epoch == 1 and
        self.total_hot_patches == 0 and
        target_idx < self.mod.functions.len and
        self.depth < fs.depth_limit and
        self.call_frames.sp < self.call_frames.frames.len)
    {
        const callee_func = &self.mod.functions[target_idx];
        const callee_reg_count: usize = callee_func.reg_count;
        const aligned_count: usize = (callee_reg_count + 1) & ~@as(usize, 1);
        const sp_before = self.reg_file.sp;
        const ac_u: usize = ins.b;
        const ab: usize = ins.a;
        var has_ref_arg = false;
        if (!fs.cur_pure and ac_u > 0) {
            var rk: usize = 0;
            while (rk < ac_u) : (rk += 1) {
                if (tags[ab + rk].isManagedRef()) {
                    has_ref_arg = true;
                    break;
                }
            }
        }
        const can_overlap = fs.cur_pure and
            ((imm_u & regtypes.CALL_IMM_OVERLAP_BIT) != 0) and
            ((ins.a & 1) == 0) and
            fs.cur_base_sp != OVERFLOW_SP and
            (fs.cur_base_sp + ins.a + aligned_count <= self.reg_file.scalars.len);
        const callee_base_sp: usize = if (can_overlap) fs.cur_base_sp + ins.a else sp_before;
        const u64_src = callee_func.predecoded.entry_tags_u64;
        if (!has_ref_arg and
            callee_func.predecoded.has_inst8 and
            callee_func.predecoded.can_elide_active_frame and
            !callee_func.predecoded.has_uninit_nonparam_scalars and
            u64_src.len * 8 >= callee_reg_count and
            callee_base_sp + aligned_count <= self.reg_file.scalars.len)
        {
            fs.phys_ops += fs.blk_cost;
            self.reg_file.sp = if (can_overlap) @max(sp_before, (callee_base_sp + callee_reg_count + 1) & ~@as(usize, 1)) else callee_base_sp + aligned_count;
            const c_vals: [*]u64 = self.reg_file.scalars.ptr + callee_base_sp;
            const c_tags: [*]ValTag = self.reg_file.tags.ptr + callee_base_sp;
            if (!can_overlap) {
                var k: usize = 0;
                while (k < ac_u) : (k += 1) {
                    c_vals[k] = vals[ab + k];
                    c_tags[k] = tags[ab + k];
                }
            }
            const et_ptr: [*]const ValTag = @ptrCast(u64_src.ptr);
            var ti: usize = ac_u;
            while (ti < callee_reg_count) : (ti += 1) c_tags[ti] = et_ptr[ti];
            const call_pc = pcFromIp8(ip_in, fs.ops_base);
            const caller_s_ret: ?[*]const u8 = if (stencilResumeFn(fs, call_pc + 1)) |sfn| @ptrCast(sfn) else null;
            const caller_s_ep: u64 = if (caller_s_ret != null) self.code_version_epoch else 0;
            self.call_frames.frames[self.call_frames.sp] = .{
                .caller_mod = fs.cur_mod,
                .caller_func = fs.cur_func,
                .caller_fn_idx = fs.cur_fn_idx,
                .return_ip = ip_in + 1,
                .call_pc = @intCast(call_pc),
                .dst_reg = ins.dst,
                .caller_base_sp = fs.cur_base_sp,
                .caller_scalars = vals,
                .caller_tags = tags,
                .caller_reg_count = fs.cur_reg_count,
                .caller_frame_idx = fs.cur_frame_idx,
                .caller_is_pure_scalar = fs.cur_pure,
                .callee_sp_restore = sp_before,
                .callee_borrow_mark = self.active_borrows.items.len,
                .callee_byte_view_mark = self.active_byte_views.items.len,
                .callee_hot_slot = 0xFFFF_FFFF,
                .was_overlapped = can_overlap,
                .pushed_active_frame = false,
                .caller_stencil_ret = caller_s_ret,
                .caller_stencil_epoch = caller_s_ep,
            };
            if (fs.vregs_ever_active) {
                self.call_frames.vreg_side[self.call_frames.sp] = .{
                    .caller_vreg_base = fs.cur_vreg_base,
                    .caller_vreg_stride = fs.cur_vreg_stride,
                    .callee_vreg_base = self.reg_file.vreg_sp,
                    .callee_vreg_stride = 0,
                    .vec_store_wm = self.rt.vec_store.mark(),
                    .vec_escaped = false,
                };
            }
            self.call_frames.sp += 1;
            self.depth += 1;
            if (target_idx != fs.cur_fn_idx) {
                fs.cur_func = callee_func;
                fs.cur_fn_idx = target_idx;
                fs.ops_base = callee_func.predecoded.inst8_stream.ptr;
                fs.side16_base = callee_func.predecoded.fused_stream.ptr;
                fs.array_ics = callee_func.predecoded.array_ics.ptr;
                fs.blocks = callee_func.predecoded.fused_blocks.ptr;
                fs.cur_reg_count = callee_func.reg_count;
            }
            fs.cur_base_sp = callee_base_sp;
            fs.cur_frame_idx = call_frames_mod.NO_ACTIVE_FRAME;
            fs.scalars = c_vals;
            fs.tags = c_tags;
            fs.cur_mask = &callee_func.predecoded.may_hold_ref;
            fs.cur_pure = true;
            const entry_blk = fs.blocks[0];
            if (fs.phys_ops + entry_blk.phys_cost > fs.phys_limit) {
                fs.deopt_orig_pc = 0;
                @call(TAIL_MOD, &execStateDeoptCore, .{ fs.ops_base, c_vals, c_tags, fuel_rem, fs });
                return;
            }
            fs.blk_start = 0;
            fs.blk_cost = entry_blk.phys_cost;
            const ip = fs.ops_base;
            if (stencilResumeFn(fs, 0)) |sfn| {
                @call(TAIL_MOD, sfn, .{ ip, c_vals, c_tags, fuel_rem, fs });
                return;
            }
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, c_vals, c_tags, fuel_rem, fs });
            return;
        }
    }
    @call(TAIL_MOD, &execCallIntraFallbackCold, .{ ip_in, vals, tags, fuel_rem, fs });
}

pub const DISPATCH_TABLE: [256]TailDispatchFn = blk: {
    @setEvalBranchQuota(500_000);
    var tab: [256]TailDispatchFn = undefined;
    for (0..256) |op_i| {
        const opc: u8 = @intCast(op_i);
        if (opc == regtypes.OP_WARM_PURE_SIDECAR) {
            tab[op_i] = &execColdPureArm;
        } else if (opc == regtypes.OP_CALL_INTRA_SCALAR_FAST) {
            tab[op_i] = &execCallIntraScalarFast;
        } else if (isHotDedicatedOpcode(opc)) {
            const HotHandler = struct {
                fn run(
                    ip: [*]const Inst8,
                    vals: [*]u64,
                    tags: [*]ValTag,
                    fuel_rem: u64,
                    fs: *LoopFrameState,
                ) callconv(TAIL_CC) void {
                    @setRuntimeSafety(false);
                    execHotLeafArm(opc, ip, vals, tags, fuel_rem, fs);
                }
            };
            tab[op_i] = &HotHandler.run;
        } else {
            tab[op_i] = &execColdDispatchArm;
        }
    }
    break :blk tab;
};

fn hasWholeKernelTileFn(mod: *const bc.VerifiedModule) bool {
    var has_whole = false;
    var non_tile: usize = 0;
    for (mod.functions) |*f| {
        if (f.predecoded.has_tile_program and f.predecoded.tile_programs.len > 0) {
            switch (f.predecoded.tile_programs[0].kind) {
                .sieve_scratch_u8, .sieve_bool_array, .spectral_eval_row, .spectral_dot_norm,
                .spectral_eval_row_scratch, .bounce_step_loop, .mandelbrot_f64, .nbody_step_loop,
                .fannkuch_loop, .byte_reader_fnv_loop, .byte_fnv1a_u8_loop, .byte_writer_record_loop,
                => has_whole = true,
                else => {},
            }
        } else if (f.predecoded.has_inst8 and f.predecoded.inst8_stream.len > 0) {
            non_tile += 1;
        }
    }
    return has_whole and non_tile <= 4;
}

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
    if (comptime !TAIL_DISPATCH_SUPPORTED) {
        return execUnfusedFrom(self, entry_mod, entry_func, entry_fctx, entry_func.predecoded.cold.origPcAt(start_pc));
    }
    if (!entry_func.predecoded.has_inst8) {
        return execUnfusedFrom(self, entry_mod, entry_func, entry_fctx, entry_func.predecoded.cold.origPcAt(start_pc));
    }

    const ops_base: [*]const Inst8 = entry_func.predecoded.inst8_stream.ptr;
    const side16_base: [*]align(16) const PredecodedInst = entry_func.predecoded.fused_stream.ptr;
    const blocks: [*]const BlockMeta = entry_func.predecoded.fused_blocks.ptr;
    const vals: [*]u64 = entry_fctx.frame.scalars;
    const tags: [*]ValTag = entry_fctx.frame.tags;
    const phys_ops: u64 = self.phys_ops;
    const fuel_rem: u64 = self.fuel;
    const blk_cost: u64 = blocks[start_pc].phys_cost;

    if (phys_ops + blk_cost > phys_limit) {
        self.phys_ops = phys_ops;
        return execUnfusedFrom(self, entry_mod, entry_func, entry_fctx, entry_func.predecoded.cold.origPcAt(start_pc));
    }

    const vregs_active = entry_func.predecoded.vreg_stride > 0 or self.rt.vec_store.alloc_count != 0;
    if (vregs_active) {
        _ = self.call_frames.ensureVregSide(self.rt.allocator) catch {
            self.phys_ops = phys_ops;
            return execUnfusedFrom(self, entry_mod, entry_func, entry_fctx, entry_func.predecoded.cold.origPcAt(start_pc));
        };
    }

    const active_arena = self.rt.activeArena();
    var fstate_storage = LoopFrameState{
        .vm = self,
        .phys_ops = phys_ops,
        .entry_fctx = entry_fctx,
        .entry_cf_sp = self.call_frames.sp,
        .entry_cs_len = self.call_stack_len,
        .depth_limit = self.limits.call_depth,
        .cur_mod = entry_mod,
        .cur_func = entry_func,
        .cur_fn_idx = entry_fn_idx,
        .const_f64 = entry_mod.const_pool_f64.ptr,
        .ops_base = ops_base,
        .side16_base = side16_base,
        .array_ics = entry_func.predecoded.array_ics.ptr,
        .blocks = blocks,
        .cur_base_sp = entry_fctx.base_sp,
        .cur_frame_idx = entry_fctx.frame_idx,
        .cur_reg_count = @intCast(entry_fctx.frame.len),
        .scalars = vals,
        .tags = tags,
        .vregs = if (self.reg_file.vregs.len > 0) self.reg_file.vregs.ptr + entry_fctx.frame.vreg_base else undefined,
        .cur_vreg_base = entry_fctx.frame.vreg_base,
        .cur_vreg_stride = entry_func.predecoded.vreg_stride,
        .vregs_ever_active = vregs_active,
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
        .compact_descs = entry_mod.compact_descs.ptr,
    };
    helpers.refreshVmNurseryCursor(self, &fstate_storage);
    const ip: [*]const Inst8 = ops_base + start_pc;
    if (self.limits.enable_stencil and
        self.total_hot_patches == 0 and
        entry_mod == self.mod and
        !entry_func.predecoded.has_tile_program and
        !(self.limits.enable_tile_simd and hasWholeKernelTileFn(entry_mod)) and
        !self.pgo_deopt.isPinnedUnfused(entry_mod, self.mod, entry_fn_idx))
    {
        const can_free_now = (self.stencil_depth == 0 and self.call_frames.sp == 0);
        const entry_sfn = self.stencil_cache.ensureModulePcFn(self.rt.allocator, self.mod, self.code_version_epoch, entry_fn_idx, start_pc, can_free_now);
        if (comptime !IS_AARCH64_TARGET) {
            if (entry_sfn == null) self.stencil_cache.recordDeferredCall(entry_fn_idx);
        }
        if (entry_sfn != null or self.stencil_cache.slabs.items.len > 0) {
            fstate_storage.prev_stencil_fs = self.active_stencil_fs;
            self.active_stencil_fs = &fstate_storage;
            self.stencil_depth += 1;
            if (entry_sfn) |sfn| {
                sfn(ip, vals, tags, fuel_rem, &fstate_storage);
            } else {
                DISPATCH_TABLE[ip[0].op](ip, vals, tags, fuel_rem, &fstate_storage);
            }
            self.stencil_depth -= 1;
            self.active_stencil_fs = fstate_storage.prev_stencil_fs;
            fstate_storage.prev_stencil_fs = null;
            fstate_storage.stencil_interrupt_armed = false;
            helpers.flushVmNurseryCursor(self, &fstate_storage);
            if (self.stencil_depth == 0 and self.call_frames.sp == 0) _ = self.stencil_cache.reclaimRetired(self.rt.allocator, true);
            return fstate_storage.ret_val;
        }
    }
    DISPATCH_TABLE[ip[0].op](ip, vals, tags, fuel_rem, &fstate_storage);
    helpers.flushVmNurseryCursor(self, &fstate_storage);
    return fstate_storage.ret_val;
}

pub fn execFusedPureScalar(self: *VmInstance, active_mod: *const bc.VerifiedModule, func: *const bc.VerifiedFunction, fctx: *FrameExecCtx) TypedVal {
    return execFusedThreaded(self, active_mod, func, self.cur_fn_idx, fctx, 0);
}

pub fn execFusedGeneralFrom(self: *VmInstance, active_mod: *const bc.VerifiedModule, func: *const bc.VerifiedFunction, fctx: *FrameExecCtx, start_pc: usize) TypedVal {
    return execFusedThreaded(self, active_mod, func, self.cur_fn_idx, fctx, start_pc);
}

/// Exact 1:1 unfused execution loop (used when `use_superinstructions == false`, `reg_count > 255`,
/// or on mid-block physical budget / guard-miss deoptimization from `execFusedThreaded`).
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

// ============================================================================
// Extracted Stencil Engine (`stencil-x64.zig` / `stencil-arm64.zig`)
// ============================================================================

const IS_AARCH64_TARGET = @import("builtin").target.cpu.arch == .aarch64;
pub const stencil_x64 = @import("stencil-x64.zig");
pub const stencil_arm64 = @import("stencil-arm64.zig");
const stencil_backend = if (IS_AARCH64_TARGET) stencil_arm64 else stencil_x64;
pub const StencilFn = stencil_backend.StencilFn;
pub const StencilResumeEntry = stencil_backend.StencilResumeEntry;
pub const StencilFnEntry = stencil_backend.StencilFnEntry;
pub const StencilSlab = stencil_backend.StencilSlab;
pub const StencilCache = stencil_backend.StencilCache;

inline fn stencilResumeEntry(fs: *LoopFrameState, pc: usize) ?StencilResumeEntry {
    return stencil_backend.resumeEntry(fs, pc);
}

inline fn stencilResumeFn(fs: *LoopFrameState, pc: usize) ?StencilFn {
    return stencil_backend.resumeFn(fs, pc);
}

fn execDispatchBridge(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @setRuntimeSafety(false);
    @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
}

pub fn islandTargets() [24]TailDispatchFn {
    return .{
        &execDispatchBridge,
        &execTrapFuelCold,
        &execTrapShiftCold,
        &execTrapNarrowCold,
        &execStateDeoptTgt,
        &execStateDeoptMidBlock,
        &execStateDeoptGuard,
        &execStateSlowOp,
        &execStateCallPush,
        &execStateReturn,
        &execAllocCompactSlow,
        &execCompactFieldGetMissCold,
        &execCompactFieldSetMissCold,
        &execCompactWriteBarrierSlow,
        &execColdPureArm,
        &execCallIntraScalarFast,
        &execVecOpVregTail,
        &execVecMovTail,
        &execFastCallBuiltinTail,
        &execMathBinarySlowTail,
        &execMathUnarySlowTail,
        &execMapGetSlowTail,
        &execSetHasSlowTail,
        &execByteOpTail,
    };
}

test {
    _ = stencil_x64;
}
