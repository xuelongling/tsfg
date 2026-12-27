// SPDX-License-Identifier: MIT
//! 2-Plane (`vals` + `tags`), 8-Byte `Inst8`, Zero-Frame Leaf Tail-Call VM Dispatch Engine (VM-4A/4B/4C).
//!
//! Architecture:
//!   - 5-GPR register-pinned signature `(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState)`
//!     mapped to SysV AMD64 `%rdi, %rsi, %rdx, %rcx, %r8`, leaving `%r9, %rax, %r10, %r11` (4 scratch GPRs) + 16 XMMs free.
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
        .caller_vreg_base = fs.cur_vreg_base,
        .caller_vreg_stride = fs.cur_vreg_stride,
        .callee_vreg_base = callee_vreg_base,
        .callee_vreg_stride = callee_vreg_stride,
        .vec_store_wm = if (!fs.vregs_ever_active) .{} else self.rt.vec_store.mark(),
        .vec_escaped = false,
    };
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
            rraw = self.reg_file.materializeInlineVecToStore(&self.rt.vec_store, rtag, rraw) catch 0;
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
        if (!frame_cf.was_overlapped and
            frame_cf.callee_vreg_stride == 0 and
            !is_wide_ret and
            !fs.vregs_ever_active and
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
        if (is_wide_ret and reg_file_mod.isInlineVregRaw(rraw)) {
            const cmap = raw_cf.caller_func.predecoded.vreg_map;
            if (raw_cf.caller_vreg_stride > 0 and raw_cf.dst_reg < cmap.len and cmap[raw_cf.dst_reg] != reg_file_mod.NO_VREG) {
                const src_abs = reg_file_mod.inlineVregAbsIdx(rraw);
                const dst_abs = raw_cf.caller_vreg_base + cmap[raw_cf.dst_reg];
                const n = reg_file_mod.vregSlotCountForTag(rtag);
                if (src_abs + n <= self.reg_file.vregs.len and dst_abs + n <= self.reg_file.vregs.len) {
                    var k: usize = 0;
                    while (k < n) : (k += 1) self.reg_file.vregs[dst_abs + k] = self.reg_file.vregs[src_abs + k];
                    rraw = reg_file_mod.packInlineVregRaw(dst_abs);
                } else {
                    rraw = self.reg_file.materializeInlineVecToStore(&self.rt.vec_store, rtag, rraw) catch 0;
                    if (next_sp > fs.entry_cf_sp) self.call_frames.frames[next_sp - 1].vec_escaped = true;
                }
            } else {
                rraw = self.reg_file.materializeInlineVecToStore(&self.rt.vec_store, rtag, rraw) catch 0;
                if (next_sp > fs.entry_cf_sp) self.call_frames.frames[next_sp - 1].vec_escaped = true;
            }
        }
        _ = helpers.popCalleeFrame(self, vals_in, tags_in, fs.cur_reg_count, fs.cur_mask, fs.cur_pure);
        break :blk &self.call_frames.frames[self.call_frames.sp];
    };
    const cf = cf_ptr;
    fs.cur_vreg_base = cf.caller_vreg_base;
    fs.cur_vreg_stride = cf.caller_vreg_stride;
    if (self.reg_file.vregs.len > 0) {
        fs.vregs = self.reg_file.vregs.ptr + cf.caller_vreg_base;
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
        if (ins.imm32 == 2 or ins.imm32 == 3) {
            if (tags[ins.a] == .array) {
                if (ptrFromRaw(vals[ins.a])) |arr| {
                    if (!arr.isCompact() and arr.kind == .array_backing and ii < arr.aux_u32 and jj < arr.aux_u32) {
                        if (ins.imm32 == 3 and (arr.aux_u64 == 6 or arr.aux_u64 == 7)) {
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
        @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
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
        @call(TAIL_MOD, DISPATCH_TABLE[next_ip[0].op], .{ next_ip, vals, tags, fuel_rem, fs });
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
        @intFromEnum(Op.const_f32) => {
            writeDyn(vals, tags, s16.dst, .f32, @as(u32, @bitCast(s16.imm32)));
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
            const next_phys = fs.phys_ops + fs.blk_cost;
            fs.phys_ops = next_phys;
            const tgt: usize = if (cont) @intCast(ins.imm32) else pcFromIp8(ip, fs.ops_base) + 1;
            const next_blk = fs.blocks[tgt];
            if (next_phys + next_blk.phys_cost > fs.phys_limit) { fs.deopt_tgt_pc = tgt; @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs }); return; }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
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
            const next_phys = fs.phys_ops + fs.blk_cost;
            fs.phys_ops = next_phys;
            const tgt: usize = if (cont) @intCast(s16.imm32) else @intCast((s16.extra >> 16) & 0x3FFF);
            const next_blk = fs.blocks[tgt];
            if (next_phys + next_blk.phys_cost > fs.phys_limit) { fs.deopt_tgt_pc = tgt; @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs }); return; }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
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
            const next_phys = fs.phys_ops + fs.blk_cost;
            fs.phys_ops = next_phys;
            const tgt: usize = if (cont) @intCast(s16.imm32) else @intCast((s16.extra >> 16) & 0x3FFF);
            const next_blk = fs.blocks[tgt];
            if (next_phys + next_blk.phys_cost > fs.phys_limit) { fs.deopt_tgt_pc = tgt; @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs }); return; }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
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
                if (ins.imm32 != 0 and ins.imm32 != 2 and ins.imm32 != 3 and tags[ins.a] == .scratch_span) {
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
            const next_phys = fs.phys_ops + fs.blk_cost;
            fs.phys_ops = next_phys;
            const tgt: usize = if (cont) @intCast(ins.imm32) else @intCast((s16.extra >> 16) & 0x3FFF);
            const next_blk = fs.blocks[tgt];
            if (next_phys + next_blk.phys_cost > fs.phys_limit) { fs.deopt_tgt_pc = tgt; @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs }); return; }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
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
            const next_phys = fs.phys_ops + fs.blk_cost;
            fs.phys_ops = next_phys;
            const tgt: usize = if (take) s16.dst else cur_pc + 1;
            const next_blk = fs.blocks[tgt];
            if (next_phys + next_blk.phys_cost > fs.phys_limit) { fs.deopt_tgt_pc = tgt; @call(TAIL_MOD, &execStateDeoptTgt, .{ ip, vals, tags, fuel_rem, fs }); return; }
            fs.blk_start = tgt;
            fs.blk_cost = next_blk.phys_cost;
            ip = fs.ops_base + tgt;
            @call(TAIL_MOD, DISPATCH_TABLE[ip[0].op], .{ ip, vals, tags, fuel_rem, fs });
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
                .caller_vreg_base = fs.cur_vreg_base,
                .caller_vreg_stride = fs.cur_vreg_stride,
                .callee_vreg_base = self.reg_file.vreg_sp,
                .callee_vreg_stride = 0,
                .vec_store_wm = if (!fs.vregs_ever_active) .{} else self.rt.vec_store.mark(),
                .vec_escaped = false,
            };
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
        .vregs_ever_active = entry_func.predecoded.vreg_stride > 0 or self.rt.vec_store.alloc_count != 0,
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
        self.hot_dispatch_hook == null and
        self.total_hot_patches == 0 and
        entry_mod == self.mod and
        !self.pgo_deopt.isPinnedUnfused(entry_mod, self.mod, entry_fn_idx))
    {
        const can_free_now = (self.stencil_depth == 0 and self.call_frames.sp == 0);
        const entry_sfn = self.stencil_cache.ensureModulePcFn(self.rt.allocator, self.mod, self.code_version_epoch, entry_fn_idx, start_pc, can_free_now);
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
// Tier-0.5 Zero-Dependency W^X Copy-and-Patch Stencil Engine (Spec Chapter 9)
// ============================================================================
// Strictly opt-in (`RequestLimits.enable_stencil == false` by default -> 0 allocations,
// 0 VirtualAlloc/mmap calls). Uses SSE2 only (`x86_64_v2`-safe, zero AVX, zero FMA,
// zero `.rodata %rip` loads, zero `push`/`pop`/`sub %rsp`, volatile `%xmm0..%xmm5` only).

pub const StencilFn = *const fn (
    [*]const Inst8,
    [*]u64,
    [*]ValTag,
    u64,
    *LoopFrameState,
) callconv(TAIL_CC) void;

pub const StencilResumeEntry = struct {
    sfn: StencilFn,
    blk_start: u16,
    blk_cost: u16,
};

inline fn stencilResumeEntry(fs: *LoopFrameState, pc: usize) ?StencilResumeEntry {
    const self = fs.vm;
    if (self.active_stencil_fs == null or
        self.hot_dispatch_hook != null or
        self.total_hot_patches != 0 or
        fs.cur_mod != self.mod or
        self.code_version_epoch != self.stencil_cache.compiled_epoch)
    {
        return null;
    }
    return self.stencil_cache.getPcEntry(fs.cur_fn_idx, pc);
}

inline fn stencilResumeFn(fs: *LoopFrameState, pc: usize) ?StencilFn {
    return if (stencilResumeEntry(fs, pc)) |re| re.sfn else null;
}

fn execDispatchBridge(ip: [*]const Inst8, vals: [*]u64, tags: [*]ValTag, fuel_rem: u64, fs: *LoopFrameState) callconv(TAIL_CC) void {
    @setRuntimeSafety(false);
    @call(TAIL_MOD, &execColdDispatchArm, .{ ip, vals, tags, fuel_rem, fs });
}

const STENCIL_ENABLED_PLATFORM = @import("builtin").target.cpu.arch == .x86_64 and
    (@import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag == .macos);

pub const StencilFnEntry = struct {
    slab_base: ?[*]const u8 = null,
    pc_offsets: []u64 = &.{},
};

pub const StencilSlab = struct {
    ptr: [*]align(4096) u8,
    size: usize,

    fn allocRw(size: usize) ?StencilSlab {
        if (comptime !STENCIL_ENABLED_PLATFORM) return null;
        const page_size: usize = 4096;
        const aligned = (size + page_size - 1) & ~(page_size - 1);
        if (@import("builtin").target.os.tag == .windows) {
            const Win = struct {
                extern "kernel32" fn VirtualAlloc(lpAddress: ?*anyopaque, dwSize: usize, flAllocationType: u32, flProtect: u32) callconv(.winapi) ?*anyopaque;
            };
            const p = Win.VirtualAlloc(null, aligned, 0x3000, 0x04) orelse return null; // MEM_COMMIT|MEM_RESERVE, PAGE_READWRITE
            return .{ .ptr = @ptrCast(@alignCast(p)), .size = aligned };
        } else {
            const slice = std.posix.mmap(
                null,
                aligned,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            ) catch return null;
            return .{ .ptr = @alignCast(slice.ptr), .size = slice.len };
        }
    }

    fn makeRx(self: *StencilSlab) bool {
        if (comptime !STENCIL_ENABLED_PLATFORM) return false;
        if (@import("builtin").target.os.tag == .windows) {
            const Win = struct {
                extern "kernel32" fn VirtualProtect(lpAddress: *anyopaque, dwSize: usize, flNewProtect: u32, lpflOldProtect: *u32) callconv(.winapi) i32;
                extern "kernel32" fn FlushInstructionCache(hProcess: *anyopaque, lpBaseAddress: ?*const anyopaque, dwSize: usize) callconv(.winapi) i32;
                extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
            };
            var old_prot: u32 = 0;
            if (Win.VirtualProtect(self.ptr, self.size, 0x20, &old_prot) == 0) return false; // PAGE_EXECUTE_READ
            _ = Win.FlushInstructionCache(Win.GetCurrentProcess(), self.ptr, self.size);
            return true;
        } else {
            const builtin = @import("builtin");
            if (builtin.link_libc) {
                return std.c.mprotect(@ptrCast(self.ptr), self.size, .{ .READ = true, .EXEC = true }) == 0;
            } else if (builtin.target.os.tag == .linux) {
                return std.posix.errno(std.os.linux.mprotect(self.ptr, self.size, .{ .READ = true, .EXEC = true })) == .SUCCESS;
            } else {
                return false;
            }
        }
    }

    fn free(self: StencilSlab) void {
        if (comptime !STENCIL_ENABLED_PLATFORM) return;
        if (@import("builtin").target.os.tag == .windows) {
            const Win = struct {
                extern "kernel32" fn VirtualFree(lpAddress: *anyopaque, dwSize: usize, dwFreeType: u32) callconv(.winapi) i32;
            };
            _ = Win.VirtualFree(self.ptr, 0, 0x8000); // MEM_RELEASE
        } else {
            const slice: []align(4096) u8 = self.ptr[0..self.size];
            std.posix.munmap(slice);
        }
    }
};

pub const StencilCache = struct {
    compiled_mod: ?*const bc.VerifiedModule = null,
    compiled_epoch: u64 = 0,
    attempted: bool = false,
    slabs: std.ArrayList(StencilSlab) = .empty,
    retired_slabs: std.ArrayList(StencilSlab) = .empty,
    entries: []StencilFnEntry = &.{},
    retired_offset_lists: std.ArrayList([]u64) = .empty,

    pub fn deinit(self: *StencilCache, allocator: std.mem.Allocator) void {
        self.releaseActiveEntries(allocator, true);
        _ = self.reclaimRetired(allocator, true);
        self.slabs.deinit(allocator);
        self.retired_slabs.deinit(allocator);
        self.retired_offset_lists.deinit(allocator);
        self.* = .{};
    }

    fn releaseActiveEntries(self: *StencilCache, allocator: std.mem.Allocator, free_now: bool) void {
        for (self.entries) |e| {
            if (e.pc_offsets.len > 0) {
                if (free_now) {
                    allocator.free(e.pc_offsets);
                } else {
                    self.retired_offset_lists.append(allocator, e.pc_offsets) catch allocator.free(e.pc_offsets);
                }
            }
        }
        if (self.entries.len > 0) allocator.free(self.entries);
        self.entries = &.{};
        for (self.slabs.items) |sl| {
            if (free_now) {
                sl.free();
            } else {
                self.retired_slabs.append(allocator, sl) catch sl.free();
            }
        }
        self.slabs.clearRetainingCapacity();
        self.compiled_mod = null;
        self.compiled_epoch = 0;
        self.attempted = false;
    }

    pub fn retireAll(self: *StencilCache, allocator: std.mem.Allocator, can_free_now: bool) void {
        if (self.entries.len == 0 and self.slabs.items.len == 0) {
            self.compiled_mod = null;
            self.compiled_epoch = 0;
            self.attempted = false;
            return;
        }
        self.releaseActiveEntries(allocator, can_free_now);
        if (can_free_now) _ = self.reclaimRetired(allocator, true);
    }

    pub fn reclaimRetired(self: *StencilCache, allocator: std.mem.Allocator, safe_to_free: bool) u64 {
        if (!safe_to_free) return 0;
        var count: u64 = 0;
        for (self.retired_slabs.items) |sl| {
            sl.free();
            count += 1;
        }
        self.retired_slabs.clearRetainingCapacity();
        for (self.retired_offset_lists.items) |ol| {
            allocator.free(ol);
        }
        self.retired_offset_lists.clearRetainingCapacity();
        return count;
    }

    pub inline fn getPcEntry(self: *const StencilCache, fn_idx: u32, pc: usize) ?StencilResumeEntry {
        if (comptime !STENCIL_ENABLED_PLATFORM) return null;
        if (fn_idx >= self.entries.len) return null;
        const e = &self.entries[fn_idx];
        const base = e.slab_base orelse return null;
        if (pc >= e.pc_offsets.len) return null;
        const packed_v = e.pc_offsets[pc];
        const off: u32 = @truncate(packed_v);
        if (off == std.math.maxInt(u32)) return null;
        return .{
            .sfn = @ptrCast(@alignCast(base + off)),
            .blk_start = @truncate(packed_v >> 48),
            .blk_cost = @truncate(packed_v >> 32),
        };
    }

    pub inline fn getPcFn(self: *const StencilCache, fn_idx: u32, pc: usize) ?StencilFn {
        return if (self.getPcEntry(fn_idx, pc)) |re| re.sfn else null;
    }

    pub fn ensureModulePcFn(
        self: *StencilCache,
        allocator: std.mem.Allocator,
        mod: *const bc.VerifiedModule,
        epoch: u64,
        fn_idx: u32,
        pc: usize,
        can_free_now: bool,
    ) ?StencilFn {
        if (comptime !STENCIL_ENABLED_PLATFORM) return null;
        if (self.compiled_mod == mod and self.compiled_epoch == epoch and self.attempted) {
            return self.getPcFn(fn_idx, pc);
        }
        if (self.entries.len > 0 or self.slabs.items.len > 0) {
            self.retireAll(allocator, can_free_now);
        }
        self.attempted = true;
        self.compiled_mod = mod;
        self.compiled_epoch = epoch;
        stencilCompileModule(self, allocator, mod, epoch) catch {
            self.releaseActiveEntries(allocator, can_free_now);
            self.attempted = true;
            self.compiled_mod = mod;
            self.compiled_epoch = epoch;
            return null;
        };
        return self.getPcFn(fn_idx, pc);
    }
};

// 320-byte Per-Slab Exit Trampoline Island slots (20 x 16B: FF 25 00 00 00 00 <u64> 90 90)
const ISLAND_BYTES: usize = 320;
const SLAB_DEFAULT_BYTES: usize = 256 * 1024;
const IslandSlot = enum(u8) {
    dispatch_bridge = 0,
    trap_fuel = 1,
    trap_shift = 2,
    trap_narrow = 3,
    deopt_tgt = 4,
    deopt_mid = 5,
    deopt_guard = 6,
    slow_op = 7,
    call_push = 8,
    ret_state = 9,
    alloc_compact_slow = 10,
    field_get_miss = 11,
    field_set_miss = 12,
    write_barrier_slow = 13,
    cold_pure = 14,
    call_intra_fast = 15,
    vec_op_vreg = 16,
    vec_mov_vreg = 17,
    fastcall_builtin = 18,
    math_binary_slow = 19,
};

fn populateSlabIsland(base: [*]u8) void {
    const fns = [20]TailDispatchFn{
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
    };
    for (fns, 0..) |f, i| {
        const off = i * 16;
        base[off + 0] = 0xFF;
        base[off + 1] = 0x25;
        base[off + 2] = 0x00;
        base[off + 3] = 0x00;
        base[off + 4] = 0x00;
        base[off + 5] = 0x00;
        std.mem.writeInt(u64, base[off + 6 ..][0..8], @intFromPtr(f), .little);
        base[off + 14] = 0x90;
        base[off + 15] = 0x90;
    }
}

// Offsets verified by Zig at compile time (zero magic numbers that could drift!).
const OFF_FS_PHYS_OPS: i32 = @offsetOf(LoopFrameState, "phys_ops");
const OFF_FS_PHYS_LIMIT: i32 = @offsetOf(LoopFrameState, "phys_limit");
const OFF_FS_VM: i32 = @offsetOf(LoopFrameState, "vm");
const OFF_FS_ENTRY_CF_SP: i32 = @offsetOf(LoopFrameState, "entry_cf_sp");
const OFF_FS_DEPTH_LIMIT: i32 = @offsetOf(LoopFrameState, "depth_limit");
const OFF_FS_CUR_MOD: i32 = @offsetOf(LoopFrameState, "cur_mod");
const OFF_FS_CUR_FUNC: i32 = @offsetOf(LoopFrameState, "cur_func");
const OFF_FS_CUR_FN_IDX: i32 = @offsetOf(LoopFrameState, "cur_fn_idx");
const OFF_FS_OPS_BASE: i32 = @offsetOf(LoopFrameState, "ops_base");
const OFF_FS_SIDE16_BASE: i32 = @offsetOf(LoopFrameState, "side16_base");
const OFF_FS_ARRAY_ICS: i32 = @offsetOf(LoopFrameState, "array_ics");
const OFF_FS_BLOCKS: i32 = @offsetOf(LoopFrameState, "blocks");
const OFF_FS_CUR_BASE_SP: i32 = @offsetOf(LoopFrameState, "cur_base_sp");
const OFF_FS_CUR_FRAME_IDX: i32 = @offsetOf(LoopFrameState, "cur_frame_idx");
const OFF_FS_CUR_REG_COUNT: i32 = @offsetOf(LoopFrameState, "cur_reg_count");
const OFF_FS_SCALARS: i32 = @offsetOf(LoopFrameState, "scalars");
const OFF_FS_TAGS: i32 = @offsetOf(LoopFrameState, "tags");
const OFF_FS_VREGS: i32 = @offsetOf(LoopFrameState, "vregs");
const OFF_FS_CUR_VREG_BASE: i32 = @offsetOf(LoopFrameState, "cur_vreg_base");
const OFF_FS_CUR_VREG_STRIDE: i32 = @offsetOf(LoopFrameState, "cur_vreg_stride");
const OFF_FS_CUR_MASK: i32 = @offsetOf(LoopFrameState, "cur_mask");
const OFF_FS_CUR_PURE: i32 = @offsetOf(LoopFrameState, "cur_pure");
const OFF_FS_BLK_START: i32 = @offsetOf(LoopFrameState, "blk_start");
const OFF_FS_BLK_COST: i32 = @offsetOf(LoopFrameState, "blk_cost");
const OFF_FS_FUEL_ENABLED: i32 = @offsetOf(LoopFrameState, "fuel_enabled");
const OFF_FS_SC_EPOCH: i32 = @offsetOf(LoopFrameState, "sc_epoch");
const OFF_FS_NURSERY_CUR: i32 = @offsetOf(LoopFrameState, "nursery_cur");
const OFF_FS_EFF_NURSERY_LIMIT: i32 = @offsetOf(LoopFrameState, "eff_nursery_limit");
const OFF_FS_YOUNG_PTR: i32 = @offsetOf(LoopFrameState, "young_ptr");
const OFF_FS_YOUNG_LEN: i32 = @offsetOf(LoopFrameState, "young_len");
const OFF_FS_FAST_ALLOC_COUNT: i32 = @offsetOf(LoopFrameState, "fast_alloc_count");
const OFF_FS_MAJOR_MARKING: i32 = @offsetOf(LoopFrameState, "major_marking_active");
const OFF_FS_DEOPT_TGT_PC: i32 = @offsetOf(LoopFrameState, "deopt_tgt_pc");
const OFF_FS_CALLEE_MOD: i32 = @offsetOf(LoopFrameState, "callee_mod");
const OFF_FS_CALLEE_IDX: i32 = @offsetOf(LoopFrameState, "callee_idx");
const OFF_FS_HOT_SLOT: i32 = @offsetOf(LoopFrameState, "hot_slot");
const OFF_FS_ARG_BASE: i32 = @offsetOf(LoopFrameState, "arg_base");
const OFF_FS_ARGC: i32 = @offsetOf(LoopFrameState, "argc");
const OFF_FS_DST: i32 = @offsetOf(LoopFrameState, "dst");
const OFF_FS_OVERLAP: i32 = @offsetOf(LoopFrameState, "overlap");
const OFF_FS_PREPEND_ENV: i32 = @offsetOf(LoopFrameState, "prepend_env");
const OFF_FS_ENV_OBJ: i32 = @offsetOf(LoopFrameState, "env_obj");
const OFF_FS_RET_RAW: i32 = @offsetOf(LoopFrameState, "ret_raw");
const OFF_FS_RET_TAG: i32 = @offsetOf(LoopFrameState, "ret_tag");

const OFF_VM_DEPTH: i32 = @offsetOf(VmInstance, "depth");
const OFF_VM_HOT_HOOK: i32 = @offsetOf(VmInstance, "hot_dispatch_hook");
const OFF_VM_CODE_EPOCH: i32 = @offsetOf(VmInstance, "code_version_epoch");
const OFF_VM_HOT_PATCHES: i32 = @offsetOf(VmInstance, "total_hot_patches");
const OFF_VM_SCRATCH_CACHE: i32 = @offsetOf(VmInstance, "scratch_cache");
const OFF_VM_REG_SCALARS_PTR: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "scalars");
const OFF_VM_REG_SCALARS_LEN: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "scalars") + 8;
const OFF_VM_REG_TAGS_PTR: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "tags");
const OFF_VM_REG_SP: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "sp");
const OFF_VM_CF_FRAMES: i32 = @offsetOf(VmInstance, "call_frames") + @offsetOf(call_frames_mod.CallFrameStack, "frames");
const OFF_VM_CF_FRAMES_LEN: i32 = @offsetOf(VmInstance, "call_frames") + @offsetOf(call_frames_mod.CallFrameStack, "frames") + 8;
const OFF_VM_CF_VT_ICS: i32 = @offsetOf(VmInstance, "call_frames") + @offsetOf(call_frames_mod.CallFrameStack, "vtable_ics");
const OFF_VM_CF_VT_ICS_LEN: i32 = @offsetOf(VmInstance, "call_frames") + @offsetOf(call_frames_mod.CallFrameStack, "vtable_ics") + 8;
const OFF_VM_CF_SP: i32 = @offsetOf(VmInstance, "call_frames") + @offsetOf(call_frames_mod.CallFrameStack, "sp");
const OFF_VT_EXP_TID: i32 = @offsetOf(call_frames_mod.VtableCallSiteIc, "expected_type_id");
const OFF_VT_EPOCH: i32 = @offsetOf(call_frames_mod.VtableCallSiteIc, "epoch");
const OFF_VT_FN_IDX: i32 = @offsetOf(call_frames_mod.VtableCallSiteIc, "resolved_fn_idx");

const HotHookCheckInfo = struct {
    off: i32,
    null_val: u8,
};

fn probeHotHookLayout() HotHookCheckInfo {
    const dummy_fn = struct {
        fn d(_: *anyopaque, _: *VmInstance, _: u32, _: ?*gc_mod.GcObject, _: []const TypedVal, _: bool) types.HotDispatchResult {
            return .{};
        }
    }.d;
    var null_v: ?types.HotDispatchHook = undefined;
    var nonnull_v: ?types.HotDispatchHook = undefined;
    @memset(std.mem.asBytes(&null_v), 0);
    @memset(std.mem.asBytes(&nonnull_v), 0);
    null_v = null;
    nonnull_v = .{ .ctx = @ptrFromInt(8), .dispatch_fn = &dummy_fn };
    const nb = std.mem.asBytes(&null_v);
    const sb = std.mem.asBytes(&nonnull_v);
    // Tag byte is guaranteed NOT to be overwritten by a different non-null field value if
    // we pick the byte outside `payload` (`@sizeOf(HotDispatchHook)..`) when sizes differ.
    if (nb.len > @sizeOf(types.HotDispatchHook)) {
        for (@sizeOf(types.HotDispatchHook)..nb.len) |i| {
            if (nb[i] != sb[i]) return .{ .off = OFF_VM_HOT_HOOK + @as(i32, @intCast(i)), .null_val = nb[i] };
        }
        for (0..nb.len - @sizeOf(types.HotDispatchHook)) |i| {
            if (nb[i] != sb[i]) return .{ .off = OFF_VM_HOT_HOOK + @as(i32, @intCast(i)), .null_val = nb[i] };
        }
    }
    return .{ .off = OFF_VM_HOT_HOOK, .null_val = 0 };
}
const OFF_VM_BORROWS_LEN: i32 = @offsetOf(VmInstance, "active_borrows") + @offsetOf(std.ArrayList(?*gc_mod.GcObject), "items") + 8;
const OFF_VM_BVS_LEN: i32 = @offsetOf(VmInstance, "active_byte_views") + @offsetOf(std.ArrayList(rt_mod.TsfgVal), "items") + 8;

const OFF_SCE_HANDLE: i32 = @offsetOf(interp.ScratchCacheEntry, "handle");
const OFF_SCE_EPOCH: i32 = @offsetOf(interp.ScratchCacheEntry, "arena_epoch");
const OFF_SCE_VIEW_PTR: i32 = @offsetOf(interp.ScratchCacheEntry, "view") + @offsetOf(values.ValueArena.FastScratchView, "ptr");
const OFF_SCE_VIEW_LEN: i32 = @offsetOf(interp.ScratchCacheEntry, "view") + @offsetOf(values.ValueArena.FastScratchView, "len");
const OFF_SCE_VIEW_KIND: i32 = @offsetOf(interp.ScratchCacheEntry, "view") + @offsetOf(values.ValueArena.FastScratchView, "elem_kind");
const OFF_SCE_VIEW_MUT: i32 = @offsetOf(interp.ScratchCacheEntry, "view") + @offsetOf(values.ValueArena.FastScratchView, "is_mut");

const OFF_CF_CALLER_MOD: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_mod");
const OFF_CF_CALLER_FUNC: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_func");
const OFF_CF_CALLER_FN_IDX: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_fn_idx");
const OFF_CF_RETURN_IP: i32 = @offsetOf(call_frames_mod.VmCallFrame, "return_ip");
const OFF_CF_CALL_PC: i32 = @offsetOf(call_frames_mod.VmCallFrame, "call_pc");
const OFF_CF_DST_REG: i32 = @offsetOf(call_frames_mod.VmCallFrame, "dst_reg");
const OFF_CF_CALLER_BASE_SP: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_base_sp");
const OFF_CF_CALLER_SCALARS: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_scalars");
const OFF_CF_CALLER_TAGS: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_tags");
const OFF_CF_CALLER_REG_CNT: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_reg_count");
const OFF_CF_CALLER_FRAME_IDX: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_frame_idx");
const OFF_CF_CALLER_PURE: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_is_pure_scalar");
const OFF_CF_SP_RESTORE: i32 = @offsetOf(call_frames_mod.VmCallFrame, "callee_sp_restore");
const OFF_CF_BORROW_MARK: i32 = @offsetOf(call_frames_mod.VmCallFrame, "callee_borrow_mark");
const OFF_CF_BV_MARK: i32 = @offsetOf(call_frames_mod.VmCallFrame, "callee_byte_view_mark");
const OFF_CF_HOT_SLOT: i32 = @offsetOf(call_frames_mod.VmCallFrame, "callee_hot_slot");
const OFF_CF_WAS_OVERLAPPED: i32 = @offsetOf(call_frames_mod.VmCallFrame, "was_overlapped");
const OFF_CF_PUSHED_AF: i32 = @offsetOf(call_frames_mod.VmCallFrame, "pushed_active_frame");
const OFF_CF_STENCIL_RET: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_stencil_ret");
const OFF_CF_STENCIL_EPOCH: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_stencil_epoch");
const OFF_CF_CALLER_VREG_BASE: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_vreg_base");
const OFF_CF_CALLER_VREG_STRIDE: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_vreg_stride");
const OFF_CF_CALLEE_VREG_BASE: i32 = @offsetOf(call_frames_mod.VmCallFrame, "callee_vreg_base");
const OFF_CF_CALLEE_VREG_STRIDE: i32 = @offsetOf(call_frames_mod.VmCallFrame, "callee_vreg_stride");
const OFF_CF_VEC_ESCAPED: i32 = @offsetOf(call_frames_mod.VmCallFrame, "vec_escaped");

const OFF_OBJ_ID: i32 = @offsetOf(gc_mod.GcObject, "id");
const OFF_OBJ_TYPE_ID: i32 = @offsetOf(gc_mod.GcObject, "type_id");
const OFF_OBJ_KIND: i32 = @offsetOf(gc_mod.GcObject, "kind");
const OFF_OBJ_AUX_U32: i32 = @offsetOf(gc_mod.GcObject, "aux_u32");
const OFF_OBJ_AUX_U64: i32 = @offsetOf(gc_mod.GcObject, "aux_u64");
const OFF_OBJ_BYTES_PTR: i32 = @offsetOf(gc_mod.GcObject, "bytes");
const OFF_OBJ_EDGES_PTR: i32 = @offsetOf(gc_mod.GcObject, "edges");

const OFF_FN_PRE: i32 = @offsetOf(bc.VerifiedFunction, "predecoded");
const OFF_FN_INST8_PTR: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "inst8_stream");
const OFF_FN_FUSED_PTR: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "fused_stream");
const OFF_FN_AIC_PTR: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "array_ics");
const OFF_FN_BLK_PTR: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "fused_blocks");
const OFF_FN_MAY_HOLD_REF: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "may_hold_ref");

comptime {
    if (STENCIL_ENABLED_PLATFORM) {
        const assertSliceLayout = struct {
            fn check(comptime SliceT: type) void {
                if (@typeInfo(SliceT).pointer.size != .slice or @sizeOf(SliceT) != 2 * @sizeOf(usize) or @sizeOf(usize) != 8) {
                    @compileError("Slice layout assumption violated (expected 16B { ptr, len } slice)");
                }
            }
        }.check;
        assertSliceLayout([]align(16) u64);
        assertSliceLayout([]call_frames_mod.VmCallFrame);
        assertSliceLayout([]call_frames_mod.VtableCallSiteIc);
        assertSliceLayout(std.ArrayList(?*gc_mod.GcObject).Slice);
        assertSliceLayout(std.ArrayList(rt_mod.TsfgVal).Slice);
        if (@sizeOf(@TypeOf((@as(gc_mod.GcObject, undefined)).id)) != 8 or @import("builtin").target.cpu.arch.endian() != .little) {
            @compileError("OFF_OBJ_ID + 4 requires little-endian u64 GcObject.id");
        }
        if (@sizeOf(predecode.PredecodedInst) != 16) {
            @compileError("side16 stride assumption violated");
        }
    }
}

inline fn next_pc_u16(next_pc: usize) u16 {
    return @intCast(next_pc);
}

const R_RAX: u8 = 0;
const R_CL_SCRATCH: u8 = 1; // %rcx / %cl free scratch (no longer holds fuel_rem)
const R_FS: u8 = 7; // %rdi (param 4)
const R_R9: u8 = 9;
const R_R10: u8 = 10;
const R_R11: u8 = 11;
const R_IP: u8 = 12; // %r12 (param 0, cold-exit ip only; needs SIB 0x24 as base)
const R_VALS: u8 = 13; // %r13 (param 1; needs Mod 01 + disp8=0 for disp=0)
const R_TAGS: u8 = 14; // %r14 (param 2)
const R_FUEL: u8 = 15; // %r15 (param 3)

const CC_E: u8 = 0x84;
const CC_NE: u8 = 0x85;
const CC_B: u8 = 0x82;
const CC_AE: u8 = 0x83;
const CC_BE: u8 = 0x86;
const CC_A: u8 = 0x87;
const CC_L: u8 = 0x8C;
const CC_GE: u8 = 0x8D;
const CC_LE: u8 = 0x8E;
const CC_G: u8 = 0x8F;

const ColdExitFixup = struct {
    patch_off: u32, // offset of rel32 inside jcc/jmp
    bc_pc: u32,
    blk_start: u16,
    blk_cost: u16,
    slot: IslandSlot,
    set_deopt_tgt: bool = false,
    deopt_tgt_pc: u32 = 0,
};

const BcJumpFixup = struct {
    patch_off: u32, // offset of rel32 inside jmp/jcc
    tgt_fn_idx: u32,
    tgt_pc: u32,
};

const SelfAddrFixup = struct {
    patch_off: u32, // offset of imm64 inside movabsq
    exact_off: u32, // offset inside slab
};

const StencilCodeBuf = struct {
    buf: []u8,
    pos: usize = 0,
    overflow: bool = false,
    cold_fixups: std.ArrayList(ColdExitFixup) = .empty,
    bc_fixups: std.ArrayList(BcJumpFixup) = .empty,
    self_fixups: std.ArrayList(SelfAddrFixup) = .empty,

    fn deinit(self: *StencilCodeBuf, alloc: std.mem.Allocator) void {
        self.cold_fixups.deinit(alloc);
        self.bc_fixups.deinit(alloc);
        self.self_fixups.deinit(alloc);
    }

    inline fn b(self: *StencilCodeBuf, v: u8) void {
        if (self.pos < self.buf.len) {
            self.buf[self.pos] = v;
        } else {
            self.overflow = true;
        }
        self.pos += 1;
    }

    inline fn i32le(self: *StencilCodeBuf, v: i32) void {
        if (self.pos + 4 <= self.buf.len) {
            std.mem.writeInt(i32, self.buf[self.pos..][0..4], v, .little);
        } else {
            self.overflow = true;
        }
        self.pos += 4;
    }

    inline fn u32le(self: *StencilCodeBuf, v: u32) void {
        if (self.pos + 4 <= self.buf.len) {
            std.mem.writeInt(u32, self.buf[self.pos..][0..4], v, .little);
        } else {
            self.overflow = true;
        }
        self.pos += 4;
    }

    inline fn u64le(self: *StencilCodeBuf, v: u64) void {
        if (self.pos + 8 <= self.buf.len) {
            std.mem.writeInt(u64, self.buf[self.pos..][0..8], v, .little);
        } else {
            self.overflow = true;
        }
        self.pos += 8;
    }

    inline fn rexOpt(self: *StencilCodeBuf, w: u1, reg: u8, idx: u8, rm: u8, force: bool) void {
        const v: u8 = 0x40 | (@as(u8, w) << 3) | ((reg >> 3) << 2) | ((idx >> 3) << 1) | (rm >> 3);
        if (force or v != 0x40) self.b(v);
    }

    inline fn modrmDisp(self: *StencilCodeBuf, reg: u8, base: u8, disp: i32) void {
        const reg_lo = reg & 7;
        const base_lo = base & 7;
        if (base_lo == 4) {
            // %rsp / %r12 require SIB byte 0x24 (scale=0, index=4 [none], base=4).
            if (disp == 0) {
                self.b((reg_lo << 3) | 4);
                self.b(0x24);
            } else if (disp >= -128 and disp <= 127) {
                self.b(0x40 | (reg_lo << 3) | 4);
                self.b(0x24);
                self.b(@bitCast(@as(i8, @intCast(disp))));
            } else {
                self.b(0x80 | (reg_lo << 3) | 4);
                self.b(0x24);
                self.i32le(disp);
            }
            return;
        }
        if (disp == 0) {
            if (base_lo == 5) {
                // %rbp / %r13 with disp=0 must use Mod 01 + disp8=0x00 (Mod 00 rm=5 is RIP-relative).
                self.b(0x40 | (reg_lo << 3) | base_lo);
                self.b(0x00);
            } else {
                self.b((reg_lo << 3) | base_lo);
            }
        } else if (disp >= -128 and disp <= 127) {
            self.b(0x40 | (reg_lo << 3) | base_lo);
            self.b(@bitCast(@as(i8, @intCast(disp))));
        } else {
            self.b(0x80 | (reg_lo << 3) | base_lo);
            self.i32le(disp);
        }
    }

    inline fn modrmSibDisp(self: *StencilCodeBuf, reg: u8, base: u8, idx: u8, scale_shift: u2, disp: i32) void {
        std.debug.assert(idx != 4);
        const reg_lo = reg & 7;
        const base_lo = base & 7;
        const sib: u8 = (@as(u8, scale_shift) << 6) | ((idx & 7) << 3) | base_lo;
        if (disp == 0) {
            if (base_lo == 5) {
                // %rbp / %r13 with disp=0 in SIB form must use Mod 01 + disp8=0x00.
                self.b(0x40 | (reg_lo << 3) | 4);
                self.b(sib);
                self.b(0x00);
            } else {
                self.b((reg_lo << 3) | 4);
                self.b(sib);
            }
        } else if (disp >= -128 and disp <= 127) {
            self.b(0x40 | (reg_lo << 3) | 4);
            self.b(sib);
            self.b(@bitCast(@as(i8, @intCast(disp))));
        } else {
            self.b(0x80 | (reg_lo << 3) | 4);
            self.b(sib);
            self.i32le(disp);
        }
    }

    inline fn modrmSib(self: *StencilCodeBuf, reg: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.modrmSibDisp(reg, base, idx, scale_shift, 0);
    }

    // GPR moves / loads / stores
    fn loadR64(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(1, dst, 0, base, true);
        self.b(0x8B);
        self.modrmDisp(dst, base, disp);
    }
    fn storeR64(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void {
        self.rexOpt(1, src, 0, base, true);
        self.b(0x89);
        self.modrmDisp(src, base, disp);
    }
    fn loadR32(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(0, dst, 0, base, false);
        self.b(0x8B);
        self.modrmDisp(dst, base, disp);
    }
    fn storeR32(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void {
        self.rexOpt(0, src, 0, base, false);
        self.b(0x89);
        self.modrmDisp(src, base, disp);
    }
    fn storeR16(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void {
        self.b(0x66);
        self.rexOpt(0, src, 0, base, false);
        self.b(0x89);
        self.modrmDisp(src, base, disp);
    }
    fn loadU8z(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(0, dst, 0, base, false);
        self.b(0x0F);
        self.b(0xB6);
        self.modrmDisp(dst, base, disp);
    }
    fn loadU16z(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(0, dst, 0, base, false);
        self.b(0x0F);
        self.b(0xB7);
        self.modrmDisp(dst, base, disp);
    }
    fn storeU8(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void {
        self.rexOpt(0, src, 0, base, src >= 4);
        self.b(0x88);
        self.modrmDisp(src, base, disp);
    }
    fn storeImm8(self: *StencilCodeBuf, base: u8, disp: i32, imm: u8) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xC6);
        self.modrmDisp(0, base, disp);
        self.b(imm);
    }
    fn storeImm16(self: *StencilCodeBuf, base: u8, disp: i32, imm: u16) void {
        self.b(0x66);
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xC7);
        self.modrmDisp(0, base, disp);
        self.b(@truncate(imm));
        self.b(@truncate(imm >> 8));
    }
    fn storeImm32_64(self: *StencilCodeBuf, base: u8, disp: i32, imm: i32) void {
        self.rexOpt(1, 0, 0, base, true);
        self.b(0xC7);
        self.modrmDisp(0, base, disp);
        self.i32le(imm);
    }
    fn storeImm32_32(self: *StencilCodeBuf, base: u8, disp: i32, imm: u32) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xC7);
        self.modrmDisp(0, base, disp);
        self.u32le(imm);
    }
    fn movImm32z(self: *StencilCodeBuf, dst: u8, imm: u32) void {
        if (imm == 0) {
            self.xorR32R32(dst, dst);
        } else {
            self.rexOpt(0, 0, 0, dst, false);
            self.b(0xB8 | (dst & 7));
            self.u32le(imm);
        }
    }
    fn movImm64(self: *StencilCodeBuf, dst: u8, imm: u64) void {
        self.rexOpt(1, 0, 0, dst, true);
        self.b(0xB8 | (dst & 7));
        self.u64le(imm);
    }
    fn movR32R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        if (dst == src) return;
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x89);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn movR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void {
        if (dst == src) return;
        self.rexOpt(1, src, 0, dst, true);
        self.b(0x89);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn leaR64(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(1, dst, 0, base, true);
        self.b(0x8D);
        self.modrmDisp(dst, base, disp);
    }
    fn loadIdxR32(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8) void {
        self.rexOpt(0, dst, idx, base, false);
        self.b(0x8B);
        self.modrmSib(dst, base, idx, 2);
    }
    fn loadIdxR64(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8) void {
        self.rexOpt(1, dst, idx, base, true);
        self.b(0x8B);
        self.modrmSib(dst, base, idx, 3);
    }
    fn loadIdxU8z(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8) void {
        self.rexOpt(0, dst, idx, base, false);
        self.b(0x0F);
        self.b(0xB6);
        self.modrmSib(dst, base, idx, 0);
    }
    fn storeIdxR32(self: *StencilCodeBuf, base: u8, idx: u8, src: u8) void {
        self.rexOpt(0, src, idx, base, false);
        self.b(0x89);
        self.modrmSib(src, base, idx, 2);
    }
    fn storeIdxR64(self: *StencilCodeBuf, base: u8, idx: u8, src: u8) void {
        self.rexOpt(1, src, idx, base, true);
        self.b(0x89);
        self.modrmSib(src, base, idx, 3);
    }
    fn storeIdxU8(self: *StencilCodeBuf, base: u8, idx: u8, src: u8) void {
        self.rexOpt(0, src, idx, base, src >= 4);
        self.b(0x88);
        self.modrmSib(src, base, idx, 0);
    }

    // ALU
    fn aluR32Mem(self: *StencilCodeBuf, op_byte: u8, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(0, dst, 0, base, false);
        self.b(op_byte);
        self.modrmDisp(dst, base, disp);
    }
    fn aluR32Imm(self: *StencilCodeBuf, ext: u8, dst: u8, imm: i32) void {
        self.rexOpt(0, 0, 0, dst, false);
        if (imm >= -128 and imm <= 127) {
            self.b(0x83);
            self.b(0xC0 | (ext << 3) | (dst & 7));
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x81);
            self.b(0xC0 | (ext << 3) | (dst & 7));
            self.i32le(imm);
        }
    }
    fn aluR64Imm(self: *StencilCodeBuf, ext: u8, dst: u8, imm: i32) void {
        self.rexOpt(1, 0, 0, dst, true);
        if (imm >= -128 and imm <= 127) {
            self.b(0x83);
            self.b(0xC0 | (ext << 3) | (dst & 7));
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x81);
            self.b(0xC0 | (ext << 3) | (dst & 7));
            self.i32le(imm);
        }
    }
    fn addR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(1, src, 0, dst, true);
        self.b(0x01);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn addR64Mem(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(1, dst, 0, base, true);
        self.b(0x03);
        self.modrmDisp(dst, base, disp);
    }
    fn subR32R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x29);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn imulR32Mem(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(0, dst, 0, base, false);
        self.b(0x0F);
        self.b(0xAF);
        self.modrmDisp(dst, base, disp);
    }
    fn imulR32Imm(self: *StencilCodeBuf, dst: u8, imm: i32) void {
        self.rexOpt(0, dst, 0, dst, false);
        if (imm >= -128 and imm <= 127) {
            self.b(0x6B);
            self.b(0xC0 | ((dst & 7) << 3) | (dst & 7));
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x69);
            self.b(0xC0 | ((dst & 7) << 3) | (dst & 7));
            self.i32le(imm);
        }
    }
    fn imulR64Imm(self: *StencilCodeBuf, dst: u8, src: u8, imm: i32) void {
        self.rexOpt(1, dst, 0, src, true);
        if (imm >= -128 and imm <= 127) {
            self.b(0x6B);
            self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x69);
            self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
            self.i32le(imm);
        }
    }
    fn negR32(self: *StencilCodeBuf, r: u8) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xF7);
        self.b(0xD8 | (r & 7));
    }
    fn xorR32R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x31);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn xorR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(1, src, 0, dst, true);
        self.b(0x31);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn andR32Imm32(self: *StencilCodeBuf, r: u8, imm: u32) void {
        self.aluR32Imm(4, r, @bitCast(imm));
    }
    fn cmpR32R32(self: *StencilCodeBuf, a: u8, b_r: u8) void {
        self.rexOpt(0, b_r, 0, a, false);
        self.b(0x39);
        self.b(0xC0 | ((b_r & 7) << 3) | (a & 7));
    }
    fn cmpR64R64(self: *StencilCodeBuf, a: u8, b_r: u8) void {
        self.rexOpt(1, b_r, 0, a, true);
        self.b(0x39);
        self.b(0xC0 | ((b_r & 7) << 3) | (a & 7));
    }
    fn cmpR64Mem(self: *StencilCodeBuf, a: u8, base: u8, disp: i32) void {
        self.rexOpt(1, a, 0, base, true);
        self.b(0x3B);
        self.modrmDisp(a, base, disp);
    }
    fn cmpR32Mem(self: *StencilCodeBuf, a: u8, base: u8, disp: i32) void {
        self.rexOpt(0, a, 0, base, false);
        self.b(0x3B);
        self.modrmDisp(a, base, disp);
    }
    fn cmpMem64Imm32(self: *StencilCodeBuf, base: u8, disp: i32, imm: i32) void {
        self.rexOpt(1, 0, 0, base, true);
        if (imm >= -128 and imm <= 127) {
            self.b(0x83);
            self.modrmDisp(7, base, disp);
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x81);
            self.modrmDisp(7, base, disp);
            self.i32le(imm);
        }
    }
    fn cmpMem32Imm32(self: *StencilCodeBuf, base: u8, disp: i32, imm: u32) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0x81);
        self.modrmDisp(7, base, disp);
        self.u32le(imm);
    }
    fn cmpMem8Imm8(self: *StencilCodeBuf, base: u8, disp: i32, imm: u8) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0x80);
        self.modrmDisp(7, base, disp);
        self.b(imm);
    }
    fn testR64R64(self: *StencilCodeBuf, a: u8, b_r: u8) void {
        self.rexOpt(1, b_r, 0, a, true);
        self.b(0x85);
        self.b(0xC0 | ((b_r & 7) << 3) | (a & 7));
    }
    fn testR32R32(self: *StencilCodeBuf, a: u8, b_r: u8) void {
        self.rexOpt(0, b_r, 0, a, false);
        self.b(0x85);
        self.b(0xC0 | ((b_r & 7) << 3) | (a & 7));
    }
    fn testMem64Imm32(self: *StencilCodeBuf, base: u8, disp: i32, imm: u32) void {
        self.rexOpt(1, 0, 0, base, true);
        self.b(0xF7);
        self.modrmDisp(0, base, disp);
        self.u32le(imm);
    }
    fn testR32Imm32(self: *StencilCodeBuf, r: u8, imm: u32) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xF7);
        self.b(0xC0 | (r & 7));
        self.u32le(imm);
    }
    fn testMem8Imm8(self: *StencilCodeBuf, base: u8, disp: i32, imm: u8) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xF6);
        self.modrmDisp(0, base, disp);
        self.b(imm);
    }
    fn btR32R32(self: *StencilCodeBuf, base_r: u8, bit_r: u8) void {
        self.rexOpt(0, bit_r, 0, base_r, false);
        self.b(0x0F);
        self.b(0xA3);
        self.b(0xC0 | ((bit_r & 7) << 3) | (base_r & 7));
    }
    fn shrR64Imm8(self: *StencilCodeBuf, r: u8, imm: u8) void {
        self.rexOpt(1, 0, 0, r, true);
        self.b(0xC1);
        self.b(0xE8 | (r & 7));
        self.b(imm);
    }
    fn shlR64Imm8(self: *StencilCodeBuf, r: u8, imm: u8) void {
        self.rexOpt(1, 0, 0, r, true);
        self.b(0xC1);
        self.b(0xE0 | (r & 7));
        self.b(imm);
    }
    fn shiftR32Cl(self: *StencilCodeBuf, ext: u8, r: u8) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xD3);
        self.b(0xC0 | (ext << 3) | (r & 7));
    }
    fn setccR8(self: *StencilCodeBuf, set_cc: u8, dst: u8) void {
        self.rexOpt(0, 0, 0, dst, dst >= 4);
        self.b(0x0F);
        self.b(set_cc);
        self.b(0xC0 | (dst & 7));
    }
    fn cmovccR32R32(self: *StencilCodeBuf, cmov_cc: u8, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(cmov_cc);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    fn jmpReg(self: *StencilCodeBuf, r: u8) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xFF);
        self.b(0xE0 | (r & 7));
    }

    // SSE2 (zero AVX, x86_64_v2-safe, xmm0..xmm5 only!)
    fn sseSdMem(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, disp: i32) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(op_byte);
        self.modrmDisp(xmm, base, disp);
    }
    fn sseSdStore(self: *StencilCodeBuf, base: u8, disp: i32, xmm: u8) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(0x11);
        self.modrmDisp(xmm, base, disp);
    }
    fn sseSdRR(self: *StencilCodeBuf, op_byte: u8, dst: u8, src: u8) void {
        self.b(0xF2);
        self.b(0x0F);
        self.b(op_byte);
        self.b(0xC0 | (dst << 3) | src);
    }
    fn ucomisdMem(self: *StencilCodeBuf, xmm: u8, base: u8, disp: i32) void {
        self.b(0x66);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(0x2E);
        self.modrmDisp(xmm, base, disp);
    }
    fn sseSsMem(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, disp: i32) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(op_byte);
        self.modrmDisp(xmm, base, disp);
    }
    fn sseSsStore(self: *StencilCodeBuf, base: u8, disp: i32, xmm: u8) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(0x11);
        self.modrmDisp(xmm, base, disp);
    }
    fn sseSsRR(self: *StencilCodeBuf, op_byte: u8, dst: u8, src: u8) void {
        self.b(0xF3);
        self.b(0x0F);
        self.b(op_byte);
        self.b(0xC0 | (dst << 3) | src);
    }
    fn ucomissMem(self: *StencilCodeBuf, xmm: u8, base: u8, disp: i32) void {
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(0x2E);
        self.modrmDisp(xmm, base, disp);
    }
    fn canonF64Xmm0AndStore(self: *StencilCodeBuf, dst_disp: i32) void {
        // ucomisd %xmm0, %xmm0; jnp +15; movabsq $CANON_NAN_F64, %rax; movq %rax, %xmm0
        self.b(0x66);
        self.b(0x0F);
        self.b(0x2E);
        self.b(0xC0);
        self.b(0x7B);
        self.b(0x0F);
        self.movImm64(R_RAX, types.CANON_NAN_F64);
        self.b(0x66);
        self.b(0x48);
        self.b(0x0F);
        self.b(0x6E);
        self.b(0xC0);
        self.sseSdStore(R_VALS, dst_disp, 0);
    }
    fn canonF32Xmm0AndStore(self: *StencilCodeBuf, dst_disp: i32) void {
        // ucomiss %xmm0, %xmm0; jnp +9; movl $CANON_NAN_F32, %eax; movd %eax, %xmm0
        self.b(0x0F);
        self.b(0x2E);
        self.b(0xC0);
        self.b(0x7B);
        self.b(0x09);
        self.movImm32z(R_RAX, types.CANON_NAN_F32);
        self.b(0x66);
        self.b(0x0F);
        self.b(0x6E);
        self.b(0xC0);
        self.sseSsStore(R_VALS, dst_disp, 0);
    }
    fn emitSseArithStepF64(self: *StencilCodeBuf, ak: ArithKind, xmm: u8, disp: i32) void {
        const opb: u8 = switch (ak) {
            .add_f64 => 0x58,
            .sub_f64 => 0x5C,
            else => 0x59,
        };
        self.sseSdMem(opb, xmm, R_VALS, disp);
    }
    fn emitSseArithStepF32(self: *StencilCodeBuf, ak: ArithKind, xmm: u8, disp: i32) void {
        const opb: u8 = switch (ak) {
            .add_f32 => 0x58,
            .sub_f32 => 0x5C,
            else => 0x59,
        };
        self.sseSsMem(opb, xmm, R_VALS, disp);
    }
    fn emitSseArithStepF64RR(self: *StencilCodeBuf, ak: ArithKind, dst: u8, src: u8) void {
        const opb: u8 = switch (ak) {
            .add_f64 => 0x58,
            .sub_f64 => 0x5C,
            else => 0x59,
        };
        self.sseSdRR(opb, dst, src);
    }
    fn emitSseArithStepF32RR(self: *StencilCodeBuf, ak: ArithKind, dst: u8, src: u8) void {
        const opb: u8 = switch (ak) {
            .add_f32 => 0x58,
            .sub_f32 => 0x5C,
            else => 0x59,
        };
        self.sseSsRR(opb, dst, src);
    }
    fn emitMovImm64SelfFixup(self: *StencilCodeBuf, alloc: std.mem.Allocator, dst: u8) !usize {
        self.rexOpt(1, 0, 0, dst, true);
        self.b(0xB8 | (dst & 7));
        const po: u32 = @intCast(self.pos);
        self.u64le(0);
        try self.self_fixups.append(alloc, .{ .patch_off = po, .exact_off = 0 });
        return self.self_fixups.items.len - 1;
    }
    fn canonF64RaxToMem(self: *StencilCodeBuf, base: u8, idx: u8) void {
        // movq %rax, %xmm0; ucomisd %xmm0, %xmm0; jnp +10; movabsq $CANON_NAN_F64, %rax
        self.b(0x66);
        self.b(0x48);
        self.b(0x0F);
        self.b(0x6E);
        self.b(0xC0);
        self.b(0x66);
        self.b(0x0F);
        self.b(0x2E);
        self.b(0xC0);
        self.b(0x7B);
        self.b(0x0A);
        self.movImm64(R_RAX, types.CANON_NAN_F64);
        self.storeIdxR64(base, idx, R_RAX);
    }
    fn canonF32EaxToMem(self: *StencilCodeBuf, base: u8, idx: u8) void {
        // movd %eax, %xmm0; ucomiss %xmm0, %xmm0; jnp +5; movl $CANON_NAN_F32, %eax
        self.b(0x66);
        self.b(0x0F);
        self.b(0x6E);
        self.b(0xC0);
        self.b(0x0F);
        self.b(0x2E);
        self.b(0xC0);
        self.b(0x7B);
        self.b(0x05);
        self.movImm32z(R_RAX, types.CANON_NAN_F32);
        self.storeIdxR32(base, idx, R_RAX);
    }

    // Branch fixup helpers
    fn jmpRel32(self: *StencilCodeBuf) u32 {
        self.b(0xE9);
        const off: u32 = @intCast(self.pos);
        self.i32le(0);
        return off;
    }
    fn jccRel32(self: *StencilCodeBuf, cc: u8) u32 {
        self.b(0x0F);
        self.b(cc);
        const off: u32 = @intCast(self.pos);
        self.i32le(0);
        return off;
    }
    fn patchRel32Here(self: *StencilCodeBuf, patch_off: u32) void {
        if (patch_off + 4 <= self.buf.len) {
            const rel: i64 = @as(i64, @intCast(self.pos)) - (@as(i64, patch_off) + 4);
            std.mem.writeInt(i32, self.buf[patch_off..][0..4], @intCast(rel), .little);
        }
    }
    fn emitColdJcc(self: *StencilCodeBuf, alloc: std.mem.Allocator, cc: u8, bc_pc: usize, blk_start: u16, blk_cost: u16, slot: IslandSlot) !void {
        const po = self.jccRel32(cc);
        try self.cold_fixups.append(alloc, .{
            .patch_off = po,
            .bc_pc = @intCast(bc_pc),
            .blk_start = blk_start,
            .blk_cost = blk_cost,
            .slot = slot,
        });
    }
    fn emitColdJmp(self: *StencilCodeBuf, alloc: std.mem.Allocator, bc_pc: usize, blk_start: u16, blk_cost: u16, slot: IslandSlot) !void {
        const po = self.jmpRel32();
        try self.cold_fixups.append(alloc, .{
            .patch_off = po,
            .bc_pc = @intCast(bc_pc),
            .blk_start = blk_start,
            .blk_cost = blk_cost,
            .slot = slot,
        });
    }
    fn emitDeoptTgtJcc(self: *StencilCodeBuf, alloc: std.mem.Allocator, cc: u8, bc_pc: usize, blk_start: u16, blk_cost: u16, tgt_pc: usize) !void {
        const po = self.jccRel32(cc);
        try self.cold_fixups.append(alloc, .{
            .patch_off = po,
            .bc_pc = @intCast(bc_pc),
            .blk_start = blk_start,
            .blk_cost = blk_cost,
            .slot = .deopt_tgt,
            .set_deopt_tgt = true,
            .deopt_tgt_pc = @intCast(tgt_pc),
        });
    }
    fn emitBcJmp(self: *StencilCodeBuf, alloc: std.mem.Allocator, fn_idx: u32, tgt_pc: usize) !void {
        const po = self.jmpRel32();
        try self.bc_fixups.append(alloc, .{ .patch_off = po, .tgt_fn_idx = fn_idx, .tgt_pc = @intCast(tgt_pc) });
    }
    fn emitBcJcc(self: *StencilCodeBuf, alloc: std.mem.Allocator, cc: u8, fn_idx: u32, tgt_pc: usize) !void {
        const po = self.jccRel32(cc);
        try self.bc_fixups.append(alloc, .{ .patch_off = po, .tgt_fn_idx = fn_idx, .tgt_pc = @intCast(tgt_pc) });
    }

    // Common guard helpers
    fn emitCheckManagedRefTagSafe(self: *StencilCodeBuf, alloc: std.mem.Allocator, tag_reg: u8, bc_pc: usize, bs: u16, bc_cost: u16, miss_slot: IslandSlot) !void {
        self.loadU8z(R_RAX, R_TAGS, @intCast(tag_reg));
        self.aluR32Imm(7, R_RAX, 15);
        try self.emitColdJcc(alloc, CC_A, bc_pc, bs, bc_cost, miss_slot);
        self.movImm32z(R_R9, 0xC3E0);
        self.btR32R32(R_R9, R_RAX);
        try self.emitColdJcc(alloc, CC_AE, bc_pc, bs, bc_cost, miss_slot); // jnc (CF==0) -> miss!
    }

    fn emitCheckCompactHeader(self: *StencilCodeBuf, alloc: std.mem.Allocator, obj_reg: u8, tid_and_shape: u32, bc_pc: usize, bs: u16, bc_cost: u16, miss_slot: IslandSlot) !void {
        self.loadR64(R_R10, R_VALS, @as(i32, obj_reg) * 8);
        self.testR64R64(R_R10, R_R10);
        try self.emitColdJcc(alloc, CC_E, bc_pc, bs, bc_cost, miss_slot);
        self.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
        try self.emitColdJcc(alloc, CC_B, bc_pc, bs, bc_cost, miss_slot);
        self.loadR32(R_RAX, R_R10, 0);
        self.andR32Imm32(R_RAX, 0xFF00_FFFF);
        self.aluR32Imm(7, R_RAX, @bitCast(tid_and_shape));
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, miss_slot);
    }

    fn emitFuelCheck(self: *StencilCodeBuf, alloc: std.mem.Allocator, bc_pc: usize, bs: u16, bc_cost: u16) !void {
        self.cmpMem8Imm8(R_FS, OFF_FS_FUEL_ENABLED, 0);
        const skip_off = self.jccRel32(CC_E);
        self.testR64R64(R_FUEL, R_FUEL);
        try self.emitColdJcc(alloc, CC_E, bc_pc, bs, bc_cost, .trap_fuel);
        self.aluR64Imm(5, R_FUEL, 1); // subq $1, %r15
        self.patchRel32Here(skip_off);
    }

    fn emitScratchLookup(self: *StencilCodeBuf, alloc: std.mem.Allocator, span_reg: u8, bc_pc: usize, bs: u16, bc_cost: u16) !void {
        // Expects tags[span_reg] == .scratch_span (16), resolves &vm.scratch_cache[way] into %r10
        self.cmpMem8Imm8(R_TAGS, @intCast(span_reg), @intFromEnum(ValTag.scratch_span));
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, .cold_pure);
        self.loadR64(R_RAX, R_VALS, @as(i32, span_reg) * 8);
        self.testR64R64(R_RAX, R_RAX);
        try self.emitColdJcc(alloc, CC_E, bc_pc, bs, bc_cost, .cold_pure);
        self.movR64R64(R_R9, R_RAX);
        self.shrR64Imm8(R_R9, 5);
        self.xorR64R64(R_R9, R_RAX);
        self.andR32Imm32(R_R9, 31);
        self.imulR64Imm(R_R9, R_R9, @sizeOf(interp.ScratchCacheEntry));
        self.loadR64(R_R10, R_FS, OFF_FS_VM);
        self.leaR64(R_R10, R_R10, OFF_VM_SCRATCH_CACHE);
        self.addR64R64(R_R10, R_R9);
        self.cmpR64Mem(R_RAX, R_R10, OFF_SCE_HANDLE);
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, .cold_pure);
        self.loadR64(R_RAX, R_FS, OFF_FS_SC_EPOCH);
        self.cmpR64Mem(R_RAX, R_R10, OFF_SCE_EPOCH);
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, .cold_pure);
    }

    fn emitBranchEnd(self: *StencilCodeBuf, alloc: std.mem.Allocator, fn_idx: u32, blocks: []const BlockMeta, bc_pc: usize, bs: u16, bc_cost: u16, tgt_pc: usize) !void {
        // addq $bc_cost, fs.phys_ops -> %rax; cmpq fs.phys_limit, %rax; ja deopt_tgt; jmp tgt_pc
        const tgt_cost: i32 = @intCast(blocks[tgt_pc].phys_cost);
        self.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
        self.aluR64Imm(0, R_RAX, @intCast(bc_cost));
        self.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
        self.aluR64Imm(0, R_RAX, tgt_cost);
        self.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
        try self.emitDeoptTgtJcc(alloc, CC_A, bc_pc, bs, bc_cost, tgt_pc);
        try self.emitBcJmp(alloc, fn_idx, tgt_pc);
    }

    fn emitCondBranch(self: *StencilCodeBuf, alloc: std.mem.Allocator, fn_idx: u32, blocks: []const BlockMeta, bc_pc: usize, bs: u16, bc_cost: u16, take_cc: u8, tgt_pc: usize) !void {
        // Assumes flags set by preceding cmp/test such that `take_cc` means take branch to tgt_pc!
        const take_off = self.jccRel32(take_cc);
        // Fallthrough -> bc_pc + 1
        const next_pc = bc_pc + 1;
        const next_cost: i32 = @intCast(blocks[next_pc].phys_cost);
        self.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
        self.aluR64Imm(0, R_RAX, @intCast(bc_cost));
        self.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
        self.aluR64Imm(0, R_RAX, next_cost);
        self.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
        try self.emitDeoptTgtJcc(alloc, CC_A, bc_pc, bs, bc_cost, next_pc);
        const ft_end = self.jmpRel32();
        self.patchRel32Here(take_off);
        try self.emitBranchEnd(alloc, fn_idx, blocks, bc_pc, bs, bc_cost, tgt_pc);
        self.patchRel32Here(ft_end);
    }

    fn emitColdTrailer(self: *StencilCodeBuf, fix: ColdExitFixup) void {
        self.storeImm32_64(R_FS, OFF_FS_BLK_START, fix.blk_start);
        self.storeImm32_64(R_FS, OFF_FS_BLK_COST, fix.blk_cost);
        if (fix.set_deopt_tgt) {
            self.storeImm32_64(R_FS, OFF_FS_DEOPT_TGT_PC, @intCast(fix.deopt_tgt_pc));
        }
        self.loadR64(R_IP, R_FS, OFF_FS_OPS_BASE);
        const disp: i32 = @intCast(fix.bc_pc * @sizeOf(Inst8));
        if (disp != 0) self.leaR64(R_IP, R_IP, disp);
        const island_off: i64 = @intCast(@as(usize, @intFromEnum(fix.slot)) * 16);
        self.b(0xE9);
        const rel: i64 = island_off - (@as(i64, @intCast(self.pos)) + 4);
        self.i32le(@intCast(rel));
    }
};

fn stencilEmitInst(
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
) !bool {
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
        // CompactObj8 inline nursery bump + young-list append + field get/set
        regtypes.OP_NEW_COMPACT8_FAST => {
            const desc = &mod.compact_descs[@intCast(ins.imm32)];
            const ab: i32 = @intCast(desc.alloc_bytes);
            if (ab <= 248 and ab >= 16) {
                cb.loadR64(R_RAX, R_FS, OFF_FS_NURSERY_CUR);
                cb.leaR64(R_R9, R_RAX, ab);
                cb.cmpR64Mem(R_R9, R_FS, OFF_FS_EFF_NURSERY_LIMIT);
                try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .alloc_compact_slow);
                cb.movImm64(R_R10, desc.header_word);
                cb.storeR64(R_RAX, 0, R_R10);
                cb.xorR32R32(R_R10, R_R10);
                if (ab <= 64) {
                    var off: i32 = 8;
                    while (off < ab) : (off += 8) {
                        cb.storeR64(R_RAX, off, R_R10);
                    }
                } else {
                    cb.leaR64(R_R11, R_RAX, 8);
                    const lp_top = cb.pos;
                    cb.storeR64(R_R11, 0, R_R10);
                    cb.aluR64Imm(0, R_R11, 8);
                    cb.cmpR64R64(R_R11, R_R9);
                    cb.b(0x72); // jb rel8
                    const rel8: i8 = @intCast(@as(isize, @intCast(lp_top)) - @as(isize, @intCast(cb.pos + 1)));
                    cb.b(@bitCast(rel8));
                }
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
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.ref));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .alloc_compact_slow);
            return true;
        },
        regtypes.OP_FIELD_GET_COMPACT_SCALAR => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
            const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
            const skip_tag = (imm_u & (1 << 23)) != 0;
            try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_get_miss);
            try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_get_miss);
            cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8);
            cb.storeR64(R_VALS, ddst, R_RAX);
            if (!skip_tag) {
                cb.storeImm8(R_TAGS, @intCast(ins.dst), tag_byte);
            }
            return false;
        },
        regtypes.OP_FIELD_GET_COMPACT_REF => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
            const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
            try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_get_miss);
            try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_get_miss);
            cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.movImm32z(R_R9, tag_byte);
            cb.movImm32z(R_R11, @intFromEnum(ValTag.@"null"));
            cb.testR64R64(R_RAX, R_RAX);
            cb.cmovccR32R32(0x44, R_R9, R_R11); // cmove
            cb.storeU8(R_TAGS, @intCast(ins.dst), R_R9);
            return false;
        },
        regtypes.OP_FIELD_SET_COMPACT_SCALAR => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
            const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
            try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_set_miss);
            try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_set_miss);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.dst), tag_byte);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss);
            if (tag_byte == @intFromEnum(ValTag.f64)) {
                cb.sseSdMem(0x10, 0, R_VALS, ddst);
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x2E);
                cb.b(0xC0); // ucomisd %xmm0, %xmm0
                const not_nan = cb.jccRel32(0x8B); // jnp
                cb.movImm64(R_RAX, types.CANON_NAN_F64);
                const nan_done = cb.jmpRel32();
                cb.patchRel32Here(not_nan);
                cb.loadR64(R_RAX, R_VALS, ddst);
                cb.patchRel32Here(nan_done);
            } else if (tag_byte == @intFromEnum(ValTag.f32)) {
                cb.sseSsMem(0x10, 0, R_VALS, ddst);
                cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                const not_nan = cb.jccRel32(0x8B); // jnp
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                const nan_done = cb.jmpRel32();
                cb.patchRel32Here(not_nan);
                cb.loadR32(R_RAX, R_VALS, ddst);
                cb.patchRel32Here(nan_done);
            } else if (tag_byte == @intFromEnum(ValTag.i32) or tag_byte == @intFromEnum(ValTag.u32)) {
                cb.loadR32(R_RAX, R_VALS, ddst);
            } else {
                cb.loadR64(R_RAX, R_VALS, ddst);
            }
            cb.storeR64(R_R10, @as(i32, ins.b) * 8, R_RAX);
            return false;
        },
        regtypes.OP_FIELD_SET_COMPACT_REF => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
            const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
            try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_set_miss);
            try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_set_miss);
            // child_tag == null or child_tag == fm.static_tag
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.dst));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
            const is_null_off = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, tag_byte);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss);
            cb.loadR64(R_R11, R_VALS, ddst);
            const have_child_off = cb.jmpRel32();
            cb.patchRel32Here(is_null_off);
            cb.xorR32R32(R_R11, R_R11);
            cb.patchRel32Here(have_child_off);
            // Write barrier check: (flags & 0x01) == 0 && !major_marking_active
            cb.testMem8Imm8(R_R10, 2, 0x01);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .write_barrier_slow);
            cb.cmpMem8Imm8(R_FS, OFF_FS_MAJOR_MARKING, 0);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .write_barrier_slow);
            cb.storeR64(R_R10, @as(i32, ins.b) * 8, R_R11);
            return false;
        },
        @intFromEnum(Op.mark_init) => {
            // On CompactObj8, mark_init is a no-op; on GcObject, exit to dispatch bridge.
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
            cb.aluR32Imm(7, R_RAX, 15);
            const not_ref1 = cb.jccRel32(CC_A);
            cb.movImm32z(R_R9, 0xC3E0);
            cb.btR32R32(R_R9, R_RAX);
            const not_ref2 = cb.jccRel32(CC_AE);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            const is_null = cb.jccRel32(CC_E);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.patchRel32Here(not_ref1);
            cb.patchRel32Here(not_ref2);
            cb.patchRel32Here(is_null);
            return false;
        },
        // Monomorphic Arrays (`i32[]`, `f64[]`, `bool[]`, packed ref `[]`)
        regtypes.OP_ARRAY_GET_I32_IC_SS, regtypes.OP_ARRAY_GET_F64_IC_SS, regtypes.OP_ARRAY_GET_BOOL_IC_SS, regtypes.OP_ARRAY_GET_PACKED_REF_IC => {
            const want_kind: u32 = switch (opc) {
                regtypes.OP_ARRAY_GET_I32_IC_SS => 6,
                regtypes.OP_ARRAY_GET_F64_IC_SS => 11,
                regtypes.OP_ARRAY_GET_BOOL_IC_SS => 3,
                else => 12,
            };
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, @intCast(want_kind));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR32(R_R9, R_VALS, db);
            cb.cmpR32Mem(R_R9, R_R10, OFF_OBJ_AUX_U32);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            if (opc == regtypes.OP_ARRAY_GET_PACKED_REF_IC) {
                cb.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
                cb.loadIdxR64(R_RAX, R_R10, R_R9);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.movImm32z(R_R9, @intFromEnum(ValTag.ref));
                cb.movImm32z(R_R11, @intFromEnum(ValTag.@"null"));
                cb.testR64R64(R_RAX, R_RAX);
                cb.cmovccR32R32(0x44, R_R9, R_R11);
                cb.storeU8(R_TAGS, @intCast(ins.dst), R_R9);
            } else {
                cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                switch (opc) {
                    regtypes.OP_ARRAY_GET_I32_IC_SS => {
                        cb.loadIdxR32(R_RAX, R_R10, R_R9);
                        cb.storeR64(R_VALS, ddst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    },
                    regtypes.OP_ARRAY_GET_F64_IC_SS => {
                        cb.loadIdxR64(R_RAX, R_R10, R_R9);
                        cb.storeR64(R_VALS, ddst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    },
                    else => {
                        cb.loadIdxU8z(R_R9, R_R10, R_R9);
                        cb.xorR32R32(R_RAX, R_RAX);
                        cb.testR32R32(R_R9, R_R9);
                        cb.setccR8(0x95, R_RAX); // setne
                        cb.storeR64(R_VALS, ddst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
                    },
                }
            }
            return false;
        },
        regtypes.OP_ARRAY_SET_I32_IC_SS, regtypes.OP_ARRAY_SET_F64_IC_SS, regtypes.OP_ARRAY_SET_BOOL_IC_SS => {
            const want_kind: u32 = switch (opc) {
                regtypes.OP_ARRAY_SET_I32_IC_SS => 6,
                regtypes.OP_ARRAY_SET_F64_IC_SS => 11,
                else => 3,
            };
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, @intCast(want_kind));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR32(R_R9, R_VALS, db);
            cb.cmpR32Mem(R_R9, R_R10, OFF_OBJ_AUX_U32);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
            switch (opc) {
                regtypes.OP_ARRAY_SET_I32_IC_SS => {
                    cb.loadR32(R_RAX, R_VALS, ddst);
                    cb.storeIdxR32(R_R10, R_R9, R_RAX);
                },
                regtypes.OP_ARRAY_SET_F64_IC_SS => {
                    cb.loadR64(R_RAX, R_VALS, ddst);
                    cb.canonF64RaxToMem(R_R10, R_R9);
                },
                else => {
                    cb.loadR64(R_R11, R_VALS, ddst);
                    cb.xorR32R32(R_RAX, R_RAX);
                    cb.testR64R64(R_R11, R_R11);
                    cb.setccR8(0x95, R_RAX);
                    cb.storeIdxU8(R_R10, R_R9, R_RAX);
                },
            }
            return false;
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
        regtypes.OP_CALL_INTRA_SCALAR_FAST => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const target_idx: u32 = imm_u & regtypes.CALL_IMM_TARGET_MASK;
            if (target_idx < mod.functions.len and target_idx < all_pc_offsets.len and fn_eligible[target_idx] and all_pc_offsets[target_idx].len > 0) {
                const callee_func = &mod.functions[target_idx];
                const u64_src = callee_func.predecoded.entry_tags_u64;
                const callee_rc: usize = callee_func.reg_count;
                const aligned_rc: i32 = @intCast((callee_rc + 1) & ~@as(usize, 1));
                const entry_blk_cost: i32 = @intCast(callee_func.predecoded.fused_blocks[0].phys_cost);
                if (callee_func.predecoded.has_inst8 and
                    callee_func.predecoded.can_elide_active_frame and
                    !callee_func.predecoded.has_uninit_nonparam_scalars and
                    u64_src.len * 8 >= callee_rc and
                    ins.b <= callee_rc)
                {
                    // Guard: hot_dispatch_hook == null, epoch == compiled_epoch, total_hot_patches == 0,
                    // fs.cur_mod == mod, depth < depth_limit, call_frames.sp < frames.len
                    cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                    cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .call_intra_fast);
                    cb.movImm64(R_RAX, @intFromPtr(mod));
                    cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_CUR_MOD);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .call_intra_fast);
                    cb.movImm64(R_RAX, epoch);
                    cb.cmpR64Mem(R_RAX, R_R10, OFF_VM_CODE_EPOCH);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .call_intra_fast);
                    cb.cmpMem64Imm32(R_R10, OFF_VM_HOT_PATCHES, 0);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .call_intra_fast);
                    cb.loadR32(R_RAX, R_R10, OFF_VM_DEPTH);
                    cb.cmpR32Mem(R_RAX, R_FS, OFF_FS_DEPTH_LIMIT);
                    try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .call_intra_fast);
                    cb.loadR64(R_RAX, R_R10, OFF_VM_CF_SP);
                    cb.cmpR64Mem(R_RAX, R_R10, OFF_VM_CF_FRAMES_LEN);
                    try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .call_intra_fast);
                    // Budget check BEFORE mutating frame stack (clean deopt!)
                    cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
                    cb.aluR64Imm(0, R_RAX, @as(i32, @intCast(bc_cost)) + entry_blk_cost);
                    cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
                    try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .call_intra_fast);
                    // Non-overlap fast path (or overlap when cur_pure & flag set & fits!)
                    const overlap_flag = (imm_u & regtypes.CALL_IMM_OVERLAP_BIT) != 0;
                    if (!overlap_flag and ins.b > 0) {
                        // Moving-GC safety: reject managed-ref args passed into pure/elided frames (e.g. id<T>(x)).
                        cb.cmpMem8Imm8(R_FS, OFF_FS_CUR_PURE, 0);
                        const pure_caller_ok = cb.jccRel32(CC_NE);
                        var ak: i32 = 0;
                        while (ak < ins.b) : (ak += 1) {
                            cb.loadU8z(R_RAX, R_TAGS, @as(i32, ins.a) + ak);
                            cb.aluR32Imm(7, R_RAX, 15);
                            const not_ref = cb.jccRel32(CC_A);
                            cb.movImm32z(R_R9, 0xC3E0);
                            cb.btR32R32(R_R9, R_RAX);
                            try cb.emitColdJcc(alloc, CC_B, pc, bs, bc_cost, .call_intra_fast);
                            cb.patchRel32Here(not_ref);
                        }
                        cb.patchRel32Here(pure_caller_ok);
                    }
                    if (overlap_flag) {
                        cb.cmpMem8Imm8(R_FS, OFF_FS_CUR_PURE, 0);
                        const no_ov1 = cb.jccRel32(CC_E);
                        cb.loadR64(R_R9, R_FS, OFF_FS_CUR_BASE_SP);
                        cb.cmpMem64Imm32(R_FS, OFF_FS_CUR_BASE_SP, -1); // OVERFLOW_SP
                        const no_ov2 = cb.jccRel32(CC_E);
                        cb.aluR64Imm(0, R_R9, @as(i32, ins.a)); // callee_base_sp
                        cb.leaR64(R_RAX, R_R9, aligned_rc);
                        cb.cmpR64Mem(R_RAX, R_R10, OFF_VM_REG_SCALARS_LEN);
                        const no_ov3 = cb.jccRel32(CC_A);
                        // Overlap OK: %r9 = callee_base_sp, sp_after = max(sp_before, callee_base_sp + aligned_rc)
                        cb.loadR64(R_R11, R_R10, OFF_VM_REG_SP); // sp_before
                        cb.cmpR64R64(R_RAX, R_R11);
                        const keep_sp = cb.jccRel32(CC_BE);
                        cb.storeR64(R_R10, OFF_VM_REG_SP, R_RAX);
                        cb.patchRel32Here(keep_sp);
                        const ov_done = cb.jmpRel32();
                        cb.patchRel32Here(no_ov1);
                        cb.patchRel32Here(no_ov2);
                        cb.patchRel32Here(no_ov3);
                        // Fallback to cold intra call if overlap check failed (rare)
                        try cb.emitColdJmp(alloc, pc, bs, bc_cost, .call_intra_fast);
                        cb.patchRel32Here(ov_done);
                        // Commit phys_ops += bc_cost
                        cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
                        cb.aluR64Imm(0, R_RAX, @intCast(bc_cost));
                        cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
                        // Save VmCallFrame (was_overlapped = 1, callee_sp_restore = %r11)
                        cb.loadR64(R_RAX, R_R10, OFF_VM_CF_SP);
                        cb.imulR64Imm(R_RAX, R_RAX, @sizeOf(call_frames_mod.VmCallFrame));
                        cb.addR64Mem(R_RAX, R_R10, OFF_VM_CF_FRAMES);
                        cb.storeR64(R_RAX, OFF_CF_SP_RESTORE, R_R11);
                        cb.storeImm8(R_RAX, OFF_CF_WAS_OVERLAPPED, 1);
                    } else {
                        cb.loadR64(R_R9, R_R10, OFF_VM_REG_SP); // callee_base_sp = sp_before
                        cb.leaR64(R_R11, R_R9, aligned_rc);
                        cb.cmpR64Mem(R_R11, R_R10, OFF_VM_REG_SCALARS_LEN);
                        try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .call_intra_fast);
                        cb.storeR64(R_R10, OFF_VM_REG_SP, R_R11);
                        // Commit phys_ops += bc_cost
                        cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
                        cb.aluR64Imm(0, R_RAX, @intCast(bc_cost));
                        cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
                        // Save VmCallFrame (was_overlapped = 0, callee_sp_restore = %r9)
                        cb.loadR64(R_RAX, R_R10, OFF_VM_CF_SP);
                        cb.imulR64Imm(R_RAX, R_RAX, @sizeOf(call_frames_mod.VmCallFrame));
                        cb.addR64Mem(R_RAX, R_R10, OFF_VM_CF_FRAMES);
                        cb.storeR64(R_RAX, OFF_CF_SP_RESTORE, R_R9);
                        cb.storeImm8(R_RAX, OFF_CF_WAS_OVERLAPPED, 0);
                    }
                    // Populate remaining VmCallFrame fields (%rax = &cf, %r9 = callee_base_sp, %r10 = vm)
                    cb.movImm64(R_R11, @intFromPtr(mod));
                    cb.storeR64(R_RAX, OFF_CF_CALLER_MOD, R_R11);
                    cb.movImm64(R_R11, @intFromPtr(func));
                    cb.storeR64(R_RAX, OFF_CF_CALLER_FUNC, R_R11);
                    cb.storeImm32_32(R_RAX, OFF_CF_CALLER_FN_IDX, fn_idx);
                    cb.movImm64(R_R11, @intFromPtr(func.predecoded.inst8_stream.ptr + pc + 1));
                    cb.storeR64(R_RAX, OFF_CF_RETURN_IP, R_R11);
                    cb.storeImm32_32(R_RAX, OFF_CF_CALL_PC, @intCast(pc));
                    cb.storeImm16(R_RAX, OFF_CF_DST_REG, ins.dst);
                    cb.loadR64(R_R11, R_FS, OFF_FS_CUR_BASE_SP);
                    cb.storeR64(R_RAX, OFF_CF_CALLER_BASE_SP, R_R11);
                    cb.storeR64(R_RAX, OFF_CF_CALLER_SCALARS, R_VALS);
                    cb.storeR64(R_RAX, OFF_CF_CALLER_TAGS, R_TAGS);
                    cb.storeImm16(R_RAX, OFF_CF_CALLER_REG_CNT, func.reg_count);
                    cb.loadR64(R_R11, R_FS, OFF_FS_CUR_FRAME_IDX);
                    cb.storeR64(R_RAX, OFF_CF_CALLER_FRAME_IDX, R_R11);
                    cb.loadU8z(R_R11, R_FS, OFF_FS_CUR_PURE);
                    cb.storeU8(R_RAX, OFF_CF_CALLER_PURE, R_R11);
                    cb.loadR64(R_R11, R_R10, OFF_VM_BORROWS_LEN);
                    cb.storeR64(R_RAX, OFF_CF_BORROW_MARK, R_R11);
                    cb.loadR64(R_R11, R_R10, OFF_VM_BVS_LEN);
                    cb.storeR64(R_RAX, OFF_CF_BV_MARK, R_R11);
                    cb.storeImm32_32(R_RAX, OFF_CF_HOT_SLOT, 0xFFFF_FFFF);
                    cb.storeImm8(R_RAX, OFF_CF_PUSHED_AF, 0);
                    cb.loadR64(R_R11, R_FS, OFF_FS_CUR_VREG_BASE);
                    cb.storeR64(R_RAX, OFF_CF_CALLER_VREG_BASE, R_R11);
                    cb.loadU16z(R_R11, R_FS, OFF_FS_CUR_VREG_STRIDE);
                    cb.storeR16(R_RAX, OFF_CF_CALLER_VREG_STRIDE, R_R11);
                    cb.storeImm32_64(R_RAX, OFF_CF_CALLEE_VREG_BASE, 0);
                    cb.storeImm16(R_RAX, OFF_CF_CALLEE_VREG_STRIDE, 0);
                    cb.storeImm8(R_RAX, OFF_CF_VEC_ESCAPED, 0);
                    const ret_fix_idx = try cb.emitMovImm64SelfFixup(alloc, R_R11);
                    cb.storeR64(R_RAX, OFF_CF_STENCIL_RET, R_R11);
                    cb.movImm64(R_R11, epoch);
                    cb.storeR64(R_RAX, OFF_CF_STENCIL_EPOCH, R_R11);
                    // Increment call_frames.sp & depth
                    cb.loadR64(R_RAX, R_R10, OFF_VM_CF_SP);
                    cb.aluR64Imm(0, R_RAX, 1);
                    cb.storeR64(R_R10, OFF_VM_CF_SP, R_RAX);
                    cb.loadR32(R_RAX, R_R10, OFF_VM_DEPTH);
                    cb.aluR32Imm(0, R_RAX, 1);
                    cb.storeR32(R_R10, OFF_VM_DEPTH, R_RAX);
                    // Compute c_vals (%r11) and c_tags (%r10)
                    cb.storeR64(R_FS, OFF_FS_CUR_BASE_SP, R_R9);
                    cb.movR64R64(R_RAX, R_R9);
                    cb.shlR64Imm8(R_RAX, 3);
                    cb.addR64Mem(R_RAX, R_R10, OFF_VM_REG_SCALARS_PTR); // c_vals
                    cb.addR64Mem(R_R9, R_R10, OFF_VM_REG_TAGS_PTR); // c_tags
                    if (!overlap_flag) {
                        var k: i32 = 0;
                        while (k < ins.b) : (k += 1) {
                            cb.loadR64(R_R11, R_VALS, (@as(i32, ins.a) + k) * 8);
                            cb.storeR64(R_RAX, k * 8, R_R11);
                            cb.loadU8z(R_R11, R_TAGS, @as(i32, ins.a) + k);
                            cb.storeU8(R_R9, k, R_R11);
                        }
                    }
                    // Seed callee entry tags[ins.b .. callee_rc - 1] directly as immediate constants!
                    const et = callee_func.predecoded.entry_tags;
                    var ti: usize = ins.b;
                    while (ti < callee_rc) : (ti += 1) {
                        const tag_byte: u8 = if (ti < et.len) @intFromEnum(et[ti]) else @intFromEnum(ValTag.@"undefined");
                        cb.storeImm8(R_R9, @intCast(ti), tag_byte);
                    }
                    // Update fs pointers (skip immutable func fields on self-recursion!)
                    cb.movR64R64(R_VALS, R_RAX);
                    cb.movR64R64(R_TAGS, R_R9);
                    cb.storeR64(R_FS, OFF_FS_SCALARS, R_VALS);
                    cb.storeR64(R_FS, OFF_FS_TAGS, R_TAGS);
                    cb.storeImm32_64(R_FS, OFF_FS_CUR_FRAME_IDX, -1); // NO_ACTIVE_FRAME
                    cb.storeImm8(R_FS, OFF_FS_CUR_PURE, 1);
                    if (target_idx != fn_idx) {
                        cb.movImm64(R_R11, @intFromPtr(callee_func));
                        cb.storeR64(R_FS, OFF_FS_CUR_FUNC, R_R11);
                        cb.storeImm32_32(R_FS, OFF_FS_CUR_FN_IDX, target_idx);
                        cb.movImm64(R_R11, @intFromPtr(callee_func.predecoded.inst8_stream.ptr));
                        cb.storeR64(R_FS, OFF_FS_OPS_BASE, R_R11);
                        cb.movImm64(R_R11, @intFromPtr(callee_func.predecoded.fused_stream.ptr));
                        cb.storeR64(R_FS, OFF_FS_SIDE16_BASE, R_R11);
                        cb.movImm64(R_R11, @intFromPtr(callee_func.predecoded.array_ics.ptr));
                        cb.storeR64(R_FS, OFF_FS_ARRAY_ICS, R_R11);
                        cb.movImm64(R_R11, @intFromPtr(callee_func.predecoded.fused_blocks.ptr));
                        cb.storeR64(R_FS, OFF_FS_BLOCKS, R_R11);
                        cb.storeImm16(R_FS, OFF_FS_CUR_REG_COUNT, callee_func.reg_count);
                        cb.movImm64(R_R11, @intFromPtr(&callee_func.predecoded.may_hold_ref));
                        cb.storeR64(R_FS, OFF_FS_CUR_MASK, R_R11);
                    }
                    try cb.emitBcJmp(alloc, target_idx, 0);
                    // Post-call return target (caller_stencil_ret points right here!)
                    cb.self_fixups.items[ret_fix_idx].exact_off = @intCast(cb.pos);
                    const next_pc = pc + 1;
                    if (next_pc < func.predecoded.inst8_stream.len) {
                        const next_blk_cost: i32 = @intCast(blocks[next_pc].phys_cost);
                        cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
                        cb.aluR64Imm(0, R_RAX, next_blk_cost);
                        cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
                        try cb.emitDeoptTgtJcc(alloc, CC_A, pc, next_pc_u16(next_pc), @intCast(blocks[next_pc].phys_cost), next_pc);
                    }
                    return true;
                }
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .call_intra_fast);
            return true;
        },
        @intFromEnum(Op.ret) => {
            cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
            cb.aluR64Imm(0, R_RAX, @intCast(bc_cost));
            cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
            if (ins.a == NO_REG8) {
                cb.xorR32R32(R_RAX, R_RAX);
                cb.storeR64(R_FS, OFF_FS_RET_RAW, R_RAX);
                cb.storeImm8(R_FS, OFF_FS_RET_TAG, @intFromEnum(ValTag.@"undefined"));
            } else {
                cb.loadR64(R_RAX, R_VALS, da);
                cb.storeR64(R_FS, OFF_FS_RET_RAW, R_RAX);
                cb.loadU8z(R_R9, R_TAGS, @intCast(ins.a));
                cb.storeU8(R_FS, OFF_FS_RET_TAG, R_R9);
                // Always exit to `.ret_state` for wide vectors (`vec3f..mat4f` = 18..21), even in
                // generic `vreg_stride == 0` passthrough callees, so caller `vregs[]` receives the copy.
                cb.aluR32Imm(7, R_R9, @intFromEnum(ValTag.vec3f));
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .ret_state);
            }
            // Fast inline pure-scalar return straight back to caller_stencil_ret (Gate B checked!)
            cb.loadR64(R_R10, R_FS, OFF_FS_VM);
            cb.loadR64(R_R9, R_R10, OFF_VM_CF_SP);
            cb.cmpR64Mem(R_R9, R_FS, OFF_FS_ENTRY_CF_SP);
            try cb.emitColdJcc(alloc, CC_BE, pc, bs, bc_cost, .ret_state);
            cb.aluR64Imm(5, R_R9, 1); // next_sp
            cb.imulR64Imm(R_RAX, R_R9, @sizeOf(call_frames_mod.VmCallFrame));
            cb.loadR64(R_R11, R_R10, OFF_VM_CF_FRAMES);
            cb.addR64R64(R_R11, R_RAX); // %r11 = &cf
            cb.cmpMem8Imm8(R_R11, OFF_CF_PUSHED_AF, 0);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .ret_state);
            cb.cmpMem32Imm32(R_R11, OFF_CF_HOT_SLOT, 0xFFFF_FFFF);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .ret_state);
            cb.cmpMem64Imm32(R_R11, OFF_CF_CALLER_FRAME_IDX, -1);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .ret_state);
            cb.loadR64(R_RAX, R_R11, OFF_CF_STENCIL_RET);
            cb.testR64R64(R_RAX, R_RAX);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .ret_state);
            cb.loadR64(R_RAX, R_R11, OFF_CF_STENCIL_EPOCH);
            cb.cmpR64Mem(R_RAX, R_R10, OFF_VM_CODE_EPOCH);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .ret_state);
            cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .ret_state);
            cb.loadR64(R_RAX, R_R11, OFF_CF_CALLER_MOD);
            cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_CUR_MOD);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .ret_state);
            cb.loadR64(R_RAX, R_R11, OFF_CF_BV_MARK);
            cb.cmpR64Mem(R_RAX, R_R10, OFF_VM_BVS_LEN);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .ret_state);
            cb.loadR64(R_RAX, R_R11, OFF_CF_BORROW_MARK);
            cb.cmpR64Mem(R_RAX, R_R10, OFF_VM_BORROWS_LEN);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .ret_state);
            // Must be non-ref return value on inline pure-scalar return
            if (ins.a != NO_REG8) {
                cb.loadU8z(R_RAX, R_FS, OFF_FS_RET_TAG);
                cb.aluR32Imm(7, R_RAX, 15);
                const nr_ok = cb.jccRel32(CC_A);
                cb.movImm32z(R_R9, 0xC3E0);
                cb.btR32R32(R_R9, R_RAX);
                try cb.emitColdJcc(alloc, CC_B, pc, bs, bc_cost, .ret_state);
                cb.patchRel32Here(nr_ok);
            }
            // Commit pop!
            cb.loadR64(R_R9, R_R10, OFF_VM_CF_SP);
            cb.aluR64Imm(5, R_R9, 1);
            cb.storeR64(R_R10, OFF_VM_CF_SP, R_R9);
            cb.loadR64(R_RAX, R_R11, OFF_CF_SP_RESTORE);
            cb.storeR64(R_R10, OFF_VM_REG_SP, R_RAX);
            cb.loadR32(R_RAX, R_R10, OFF_VM_DEPTH);
            cb.aluR32Imm(5, R_RAX, 1);
            cb.storeR32(R_R10, OFF_VM_DEPTH, R_RAX);
            // Switch %r13/%r14 to caller frame and store return value!
            cb.loadR64(R_VALS, R_R11, OFF_CF_CALLER_SCALARS);
            cb.loadR64(R_TAGS, R_R11, OFF_CF_CALLER_TAGS);
            cb.loadU16z(R_R9, R_R11, OFF_CF_DST_REG);
            cb.loadR64(R_RAX, R_FS, OFF_FS_RET_RAW);
            cb.storeIdxR64(R_VALS, R_R9, R_RAX);
            cb.loadU8z(R_RAX, R_FS, OFF_FS_RET_TAG);
            cb.storeIdxU8(R_TAGS, R_R9, R_RAX);
            // Restore fs frame pointers
            cb.storeR64(R_FS, OFF_FS_SCALARS, R_VALS);
            cb.storeR64(R_FS, OFF_FS_TAGS, R_TAGS);
            cb.loadR64(R_RAX, R_R11, OFF_CF_CALLER_BASE_SP);
            cb.storeR64(R_FS, OFF_FS_CUR_BASE_SP, R_RAX);
            cb.storeImm32_64(R_FS, OFF_FS_CUR_FRAME_IDX, -1);
            cb.storeImm8(R_FS, OFF_FS_CUR_PURE, 1);
            // Restore caller func pointers iff caller_fn_idx != cur_fn_idx
            cb.loadR32(R_R9, R_R11, OFF_CF_CALLER_FN_IDX);
            cb.cmpR32Mem(R_R9, R_FS, OFF_FS_CUR_FN_IDX);
            const same_fn_off = cb.jccRel32(CC_E);
            cb.storeR32(R_FS, OFF_FS_CUR_FN_IDX, R_R9);
            cb.loadR64(R_R10, R_R11, OFF_CF_CALLER_FUNC);
            cb.storeR64(R_FS, OFF_FS_CUR_FUNC, R_R10);
            cb.loadU16z(R_RAX, R_R11, OFF_CF_CALLER_REG_CNT);
            cb.storeR16(R_FS, OFF_FS_CUR_REG_COUNT, R_RAX);
            cb.loadR64(R_RAX, R_R10, OFF_FN_INST8_PTR);
            cb.storeR64(R_FS, OFF_FS_OPS_BASE, R_RAX);
            cb.loadR64(R_RAX, R_R10, OFF_FN_FUSED_PTR);
            cb.storeR64(R_FS, OFF_FS_SIDE16_BASE, R_RAX);
            cb.loadR64(R_RAX, R_R10, OFF_FN_AIC_PTR);
            cb.storeR64(R_FS, OFF_FS_ARRAY_ICS, R_RAX);
            cb.loadR64(R_RAX, R_R10, OFF_FN_BLK_PTR);
            cb.storeR64(R_FS, OFF_FS_BLOCKS, R_RAX);
            cb.leaR64(R_RAX, R_R10, OFF_FN_MAY_HOLD_REF);
            cb.storeR64(R_FS, OFF_FS_CUR_MASK, R_RAX);
            cb.patchRel32Here(same_fn_off);
            cb.loadR64(R_RAX, R_R11, OFF_CF_STENCIL_RET);
            cb.jmpReg(R_RAX);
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
            if (ins.imm32 == @intFromEnum(bc.MathUnaryOp.sqrt)) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.sseSdMem(0x10, 0, R_VALS, da);
                cb.b(0xF2);
                cb.b(0x0F);
                cb.b(0x51);
                cb.b(0xC0); // sqrtsd %xmm0, %xmm0 (IEEE-754 exact!)
                cb.canonF64Xmm0AndStore(ddst);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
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
        regtypes.OP_ARRAY_SWAP_I32_IC => {
            if (ins.imm32 == 1) {
                try cb.emitScratchLookup(alloc, ins.a, pc, bs, bc_cost);
                cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .deopt_mid);
                cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
                const k1 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
                const k2 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.patchRel32Here(k1);
                cb.patchRel32Here(k2);
                cb.loadR32(R_R9, R_VALS, db);
                cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid);
                cb.loadR32(R_R11, R_VALS, ddst);
                cb.cmpR32Mem(R_R11, R_R10, OFF_SCE_VIEW_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid);
                cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
                cb.loadIdxR32(R_RAX, R_R10, R_R9);
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                cb.loadIdxR32(R_RAX, R_R10, R_R11);
                cb.storeIdxR32(R_R10, R_R9, R_RAX);
                cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0); // movd %xmm0, %eax
                cb.storeIdxR32(R_R10, R_R11, R_RAX);
                return false;
            }
            if (ins.imm32 == 0 or ins.imm32 == 2 or ins.imm32 == 3) {
                // Verify index tags are i32 or u32
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const ti_ok = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.patchRel32Here(ti_ok);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.dst));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const tj_ok = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.patchRel32Here(tj_ok);
                // Verify GcArray header
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.loadR64(R_R10, R_VALS, da);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .deopt_mid);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                // Bounds check indices
                cb.loadR32(R_R9, R_VALS, db);
                cb.cmpR32Mem(R_R9, R_R10, OFF_OBJ_AUX_U32);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid);
                cb.loadR32(R_R11, R_VALS, ddst);
                cb.cmpR32Mem(R_R11, R_R10, OFF_OBJ_AUX_U32);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid);
                if (ins.imm32 == 0) {
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 6);
                    const k6 = cb.jccRel32(CC_E);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 7);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                    cb.patchRel32Here(k6);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    cb.loadIdxR32(R_RAX, R_R10, R_R9);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                    cb.loadIdxR32(R_RAX, R_R10, R_R11);
                    cb.storeIdxR32(R_R10, R_R9, R_RAX);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
                    cb.storeIdxR32(R_R10, R_R11, R_RAX);
                    return false;
                } else if (ins.imm32 == 2) {
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 11);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    cb.loadIdxR64(R_RAX, R_R10, R_R9);
                    cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                    cb.loadIdxR64(R_RAX, R_R10, R_R11);
                    cb.storeIdxR64(R_R10, R_R9, R_RAX);
                    cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
                    cb.storeIdxR64(R_R10, R_R11, R_RAX);
                    return false;
                } else {
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 11);
                    const is_f64 = cb.jccRel32(CC_E);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 6);
                    const k6 = cb.jccRel32(CC_E);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 7);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                    cb.patchRel32Here(k6);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    cb.loadIdxR32(R_RAX, R_R10, R_R9);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                    cb.loadIdxR32(R_RAX, R_R10, R_R11);
                    cb.storeIdxR32(R_R10, R_R9, R_RAX);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
                    cb.storeIdxR32(R_R10, R_R11, R_RAX);
                    const sw_done = cb.jmpRel32();
                    cb.patchRel32Here(is_f64);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    cb.loadIdxR64(R_RAX, R_R10, R_R9);
                    cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                    cb.loadIdxR64(R_RAX, R_R10, R_R11);
                    cb.storeIdxR64(R_R10, R_R9, R_RAX);
                    cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
                    cb.storeIdxR64(R_R10, R_R11, R_RAX);
                    cb.patchRel32Here(sw_done);
                    return false;
                }
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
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
            if (!static_dst or (s16.extra & super_mod.SCRATCH_GET_EXTRA_FUSED_IDX) != 0) {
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
                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const oi = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(oi);
                cb.loadR32(R_R9, R_VALS, @as(i32, s16.b) * 8);
            }
            cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
            cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
            const sdst: i32 = @as(i32, s16.dst) * 8;
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
            const k8a = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
            const k4a = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
            const k4b = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
            const k4c = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
            const k1u = cb.jccRel32(CC_E);
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
            cb.patchRel32Here(k1u);
            cb.loadIdxU8z(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, sdst, R_RAX);
            const ke1 = cb.jmpRel32();
            cb.patchRel32Here(k8a);
            cb.loadIdxR64(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, sdst, R_RAX);
            const ke2 = cb.jmpRel32();
            cb.patchRel32Here(k4a);
            cb.patchRel32Here(k4b);
            cb.patchRel32Here(k4c);
            cb.loadIdxR32(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, sdst, R_RAX);
            cb.patchRel32Here(ke1);
            cb.patchRel32Here(ke2);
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
        @intFromEnum(Op.guard_fn_id) => {
            if (ins.b == @intFromEnum(bc.GuardFnMode.direct_fn_unpatched)) {
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem64Imm32(R_R10, OFF_VM_CODE_EPOCH, 1);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                return false;
            }
            if (ins.b == @intFromEnum(bc.GuardFnMode.vtable_type_id)) {
                const want_tid: u32 = @bitCast(ins.imm32);
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem64Imm32(R_R10, OFF_VM_CODE_EPOCH, 1);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                cb.movImm32z(R_R9, 0xC3E0);
                cb.btR32R32(R_R9, R_RAX);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R10, R_VALS, da);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                const not_c8 = cb.jccRel32(CC_B);
                cb.loadR32(R_RAX, R_R10, 0);
                cb.andR32Imm32(R_RAX, 0xFFFF);
                const cmp_tid = cb.jmpRel32();
                cb.patchRel32Here(not_c8);
                cb.cmpMem32Imm32(R_R10, 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_RAX, R_R10, OFF_OBJ_TYPE_ID);
                cb.patchRel32Here(cmp_tid);
                cb.movImm32z(R_R9, want_tid);
                cb.cmpR64R64(R_RAX, R_R9);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                return false;
            }
            if (ins.b == @intFromEnum(bc.GuardFnMode.val_tag)) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @truncate(@as(u32, @bitCast(ins.imm32))));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.call_hot) => {
            const s16 = func.predecoded.fused_stream[pc];
            if (s16.imm32 >= 0 and @as(u32, @intCast(s16.imm32)) < mod.functions.len) {
                const target_idx: u32 = @intCast(s16.imm32);
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm64(R_RAX, @intFromPtr(mod));
                cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_CUR_MOD);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm64(R_RAX, epoch);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_VM_CODE_EPOCH);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem64Imm32(R_R10, OFF_VM_HOT_PATCHES, 0);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm64(R_RAX, @intFromPtr(mod));
                cb.storeR64(R_FS, OFF_FS_CALLEE_MOD, R_RAX);
                cb.storeImm32_32(R_FS, OFF_FS_CALLEE_IDX, target_idx);
                cb.storeImm32_32(R_FS, OFF_FS_HOT_SLOT, 0xFFFF_FFFF);
                cb.storeImm16(R_FS, OFF_FS_ARG_BASE, s16.a);
                cb.storeImm16(R_FS, OFF_FS_ARGC, s16.b);
                cb.storeImm16(R_FS, OFF_FS_DST, s16.dst);
                cb.storeImm8(R_FS, OFF_FS_OVERLAP, if ((s16.extra & regtypes.CALL_FLAG_OVERLAP_OK) != 0) 1 else 0);
                cb.storeImm8(R_FS, OFF_FS_PREPEND_ENV, 0);
                cb.storeImm32_64(R_FS, OFF_FS_ENV_OBJ, 0);
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .call_push);
                return true;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.call_direct), @intFromEnum(Op.call_method) => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const target_idx: u32 = imm_u & regtypes.CALL_IMM_TARGET_MASK;
            if (target_idx < mod.functions.len) {
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm64(R_RAX, @intFromPtr(mod));
                cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_CUR_MOD);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm64(R_RAX, epoch);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_VM_CODE_EPOCH);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem64Imm32(R_R10, OFF_VM_HOT_PATCHES, 0);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm64(R_RAX, @intFromPtr(mod));
                cb.storeR64(R_FS, OFF_FS_CALLEE_MOD, R_RAX);
                cb.storeImm32_32(R_FS, OFF_FS_CALLEE_IDX, target_idx);
                cb.storeImm32_32(R_FS, OFF_FS_HOT_SLOT, 0xFFFF_FFFF);
                cb.storeImm16(R_FS, OFF_FS_ARG_BASE, ins.a);
                cb.storeImm16(R_FS, OFF_FS_ARGC, ins.b);
                cb.storeImm16(R_FS, OFF_FS_DST, ins.dst);
                cb.storeImm8(R_FS, OFF_FS_OVERLAP, if ((imm_u & regtypes.CALL_IMM_OVERLAP_BIT) != 0) 1 else 0);
                cb.storeImm8(R_FS, OFF_FS_PREPEND_ENV, 0);
                cb.storeImm32_64(R_FS, OFF_FS_ENV_OBJ, 0);
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .call_push);
                return true;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.call_vtable) => {
            if (ins.imm32 >= 0) {
                const ic_idx: u32 = @intCast(ins.imm32);
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm64(R_RAX, @intFromPtr(mod));
                cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_CUR_MOD);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm64(R_RAX, epoch);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_VM_CODE_EPOCH);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem64Imm32(R_R10, OFF_VM_HOT_PATCHES, 0);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm32z(R_RAX, ic_idx);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_VM_CF_VT_ICS_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R11, R_R10, OFF_VM_CF_VT_ICS);
                if (ic_idx != 0) {
                    cb.imulR64Imm(R_RAX, R_RAX, @sizeOf(call_frames_mod.VtableCallSiteIc));
                    cb.addR64R64(R_R11, R_RAX);
                }
                // Check managed ref tag + non-null receiver
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R10, R_VALS, da);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                // Extract type_id: CompactObj8 (hi32 >= 0xC000_0000) or full GcObject (bit63 == 0)
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                const is_c8 = cb.jccRel32(CC_AE);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R9, R_R10, OFF_OBJ_TYPE_ID);
                const have_tid = cb.jmpRel32();
                cb.patchRel32Here(is_c8);
                cb.loadU16z(R_R9, R_R10, 0);
                cb.patchRel32Here(have_tid);
                // Monomorphic IC lookup (epoch == 1, expected_type_id == tid, resolved_fn_idx != 0xFFFFFFFF)
                cb.cmpMem64Imm32(R_R11, OFF_VT_EPOCH, 1);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpR64Mem(R_R9, R_R11, OFF_VT_EXP_TID);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR32(R_RAX, R_R11, OFF_VT_FN_IDX);
                cb.aluR32Imm(7, R_RAX, -1); // 0xFFFF_FFFF
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                cb.storeR32(R_FS, OFF_FS_CALLEE_IDX, R_RAX);
                cb.movImm64(R_RAX, @intFromPtr(mod));
                cb.storeR64(R_FS, OFF_FS_CALLEE_MOD, R_RAX);
                cb.storeImm32_32(R_FS, OFF_FS_HOT_SLOT, 0xFFFF_FFFF);
                cb.storeImm16(R_FS, OFF_FS_ARG_BASE, ins.a);
                cb.storeImm16(R_FS, OFF_FS_ARGC, ins.b);
                cb.storeImm16(R_FS, OFF_FS_DST, ins.dst);
                cb.storeImm8(R_FS, OFF_FS_OVERLAP, 0);
                cb.storeImm8(R_FS, OFF_FS_PREPEND_ENV, 0);
                cb.storeImm32_64(R_FS, OFF_FS_ENV_OBJ, 0);
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .call_push);
                return true;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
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
            // Index tag must be i32 or u32.
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const oi = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.patchRel32Here(oi);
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
        regtypes.OP_WARM_PURE_SIDECAR => {
            const s16 = func.predecoded.fused_stream[pc];
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const sdst: i32 = @as(i32, s16.dst) * 8;
            switch (s16.op) {
                @intFromEnum(Op.bit_and), @intFromEnum(Op.bit_or), @intFromEnum(Op.bit_xor) => {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const a_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(a_i);
                    cb.loadU8z(R_R9, R_TAGS, @intCast(s16.b));
                    cb.cmpR32R32(R_RAX, R_R9);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.storeU8(R_TAGS, @intCast(s16.dst), R_RAX);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    const opb: u8 = if (s16.op == @intFromEnum(Op.bit_and)) 0x23 else if (s16.op == @intFromEnum(Op.bit_or)) 0x0B else 0x33;
                    cb.aluR32Mem(opb, R_RAX, R_VALS, sb);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                @intFromEnum(Op.shl_i32), @intFromEnum(Op.shr_i32), @intFromEnum(Op.ushr_i32) => {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const sa_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(sa_i);
                    cb.loadU8z(R_R9, R_TAGS, @intCast(s16.b));
                    cb.aluR32Imm(7, R_R9, @intFromEnum(ValTag.i32));
                    const sb_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_R9, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(sb_i);
                    const lim: i32 = if (s16.imm32 > 0) s16.imm32 else 32;
                    cb.loadR32(R_R9, R_VALS, sb);
                    cb.aluR32Imm(7, R_R9, lim);
                    try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .trap_shift);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.movR32R32(R_CL_SCRATCH, R_R9);
                    const ext: u8 = if (s16.op == @intFromEnum(Op.shl_i32)) 4 else if (s16.op == @intFromEnum(Op.shr_i32)) 7 else 5;
                    cb.shiftR32Cl(ext, R_RAX);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                else => {
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                    return true;
                },
            }
        },
        regtypes.OP_COLD_SIDECAR => {
            const s16 = func.predecoded.fused_stream[pc];
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const sdst: i32 = @as(i32, s16.dst) * 8;
            switch (s16.op) {
                @intFromEnum(Op.neg_i32) => {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.i32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.negR32(R_RAX);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(Op.super_arith2) => {
                    const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xF)));
                    const ak1: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 4) & 0xF)));
                    const lhs_is_t0 = ((s16.extra >> 8) & 1) != 0;
                    const both_t0 = ((s16.extra >> 9) & 1) != 0;
                    const is_f64_0 = (ak0 == .add_f64 or ak0 == .sub_f64 or ak0 == .mul_f64);
                    const is_f64_1 = (ak1 == .add_f64 or ak1 == .sub_f64 or ak1 == .mul_f64);
                    if (is_f64_0 and is_f64_1) {
                        const sz: i32 = @as(i32, @intCast(s16.imm32)) * 8;
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f64));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.f64));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        if (!both_t0) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(s16.imm32), @intFromEnum(ValTag.f64));
                            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        }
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
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                        return false;
                    }
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                    return true;
                },
                @intFromEnum(Op.super_br_if_cmp_i32) => {
                    const kind: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xFF)));
                    const invert = ((s16.extra >> 8) & 1) != 0;
                    if (s16.dst == 0xFFFF and (kind == .eq_strict or kind == .ne_strict)) {
                        const want_eq = (kind == .eq_strict) != invert;
                        cb.loadU8z(R_R10, R_TAGS, @intCast(s16.a));
                        cb.loadU8z(R_R11, R_TAGS, @intCast(s16.b));
                        cb.cmpR32R32(R_R10, R_R11);
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.@"null"));
                        const is_nu = cb.jccRel32(CC_BE);
                        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.bool));
                        const is_i32_a = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.i32));
                        const is_i32_b = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.u32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        cb.patchRel32Here(is_i32_a);
                        cb.patchRel32Here(is_i32_b);
                        cb.loadR32(R_R9, R_VALS, sa);
                        cb.aluR32Mem(0x3B, R_R9, R_VALS, sb);
                        const take_cmp = cb.jccRel32(if (want_eq) CC_E else CC_NE);
                        const ft1 = cb.jmpRel32();
                        cb.patchRel32Here(is_nu);
                        const take_nu = if (want_eq) cb.jmpRel32() else 0;
                        cb.patchRel32Here(ft1);
                        // Fallthrough -> pc + 1
                        const next_pc = pc + 1;
                        cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
                        cb.aluR64Imm(0, R_RAX, @intCast(bc_cost));
                        cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
                        cb.aluR64Imm(0, R_RAX, @intCast(blocks[next_pc].phys_cost));
                        cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
                        try cb.emitDeoptTgtJcc(alloc, CC_A, pc, bs, bc_cost, next_pc);
                        const ft_end = cb.jmpRel32();
                        cb.patchRel32Here(take_cmp);
                        if (want_eq) cb.patchRel32Here(take_nu);
                        try cb.emitBranchEnd(alloc, fn_idx, blocks, pc, bs, bc_cost, @intCast(s16.imm32));
                        cb.patchRel32Here(ft_end);
                        return true;
                    }
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                    return true;
                },
                else => {
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                    return true;
                },
            }
        },
        @intFromEnum(Op.vec_field_get) => {
            const imm_u: u32 = @bitCast(ins.imm32);
            if ((imm_u & regtypes.VEC_FIELD_IMM_VREG_BIT) != 0 and ins.b <= 3) {
                const vkind: u8 = @truncate(imm_u);
                const av: i32 = @intCast((imm_u >> 8) & 0xFF);
                const exp_tag: u8 = 17 + vkind;
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), exp_tag);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
                cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                cb.sseSsMem(0x10, 0, R_R10, av * 16 + @as(i32, ins.b) * 4);
                // Canonicalize NaN -> 0x7fc00000 and zero-extend into 64-bit `vals[dst]`.
                cb.b(0x0F);
                cb.b(0x2E);
                cb.b(0xC0); // ucomiss %xmm0, %xmm0
                cb.b(0x7B);
                cb.b(0x07); // jnp +7
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                cb.b(0xEB);
                cb.b(0x04); // jmp +4
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x7E);
                cb.b(0xC0); // movd %xmm0, %eax
                cb.storeR64(R_VALS, ddst, R_RAX);
                if ((imm_u & regtypes.VEC_FIELD_IMM_STATIC_DST) == 0) {
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                }
                return false;
            }
            if (imm_u == rt_mod.vec_math.VEC_KIND_VEC2F and ins.b <= 1) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.loadR32(R_RAX, R_VALS, da + @as(i32, ins.b) * 4);
                // Canonicalize NaN -> 0x7fc00000 and zero-extend into 64-bit `vals[dst]`.
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                cb.b(0x7B); cb.b(0x05); // jnp +5
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
            return true;
        },
        @intFromEnum(Op.vec_op) => {
            const op_u: u32 = @bitCast(ins.imm32);
            const base_op: u8 = @truncate(op_u & 0xFF);
            const vkind: u8 = @truncate((op_u >> 8) & 0xFF);
            if ((op_u & regtypes.VEC_IMM_VREG_PACKED) != 0) {
                const extra = func.predecoded.fused_stream[pc].extra;
                const dv: u8 = @truncate(extra);
                const a0v: u8 = @truncate(extra >> 8);
                const a1v: u8 = @truncate(extra >> 16);
                if ((vkind == rt_mod.vec_math.VEC_KIND_VEC3F or vkind == rt_mod.vec_math.VEC_KIND_VEC4F) and
                    (base_op == rt_mod.vec_math.VEC_OP_ADD or base_op == rt_mod.vec_math.VEC_OP_SUB or base_op == rt_mod.vec_math.VEC_OP_MUL) and
                    ins.b >= 2 and dv != NO_REG8 and a0v != NO_REG8 and a1v != NO_REG8)
                {
                    const exp_tag: u8 = if (vkind == rt_mod.vec_math.VEC_KIND_VEC3F) @intFromEnum(ValTag.vec3f) else @intFromEnum(ValTag.vec4f);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), exp_tag);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), exp_tag);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                    cb.testMem64Imm32(R_VALS, (@as(i32, ins.a) + 1) * 8 + 4, 0x8000_0000);
                    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                    // SSE2 packed addps/subps/mulps on 16B-aligned `fs.vregs` (zero FMA!)
                    cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                    // movaps xmm0, [r10 + a0v*16]
                    cb.rexOpt(0, 0, 0, R_R10, false);
                    cb.b(0x0F);
                    cb.b(0x28);
                    cb.modrmDisp(0, R_R10, @as(i32, a0v) * 16);
                    // addps/subps/mulps xmm0, [r10 + a1v*16]
                    const ps_op: u8 = if (base_op == rt_mod.vec_math.VEC_OP_ADD) 0x58 else if (base_op == rt_mod.vec_math.VEC_OP_SUB) 0x5C else 0x59;
                    cb.rexOpt(0, 0, 0, R_R10, false);
                    cb.b(0x0F);
                    cb.b(ps_op);
                    cb.modrmDisp(0, R_R10, @as(i32, a1v) * 16);
                    // Canonicalize NaN lanes -> 0x7fc00000: xmm1 = (xmm0 == xmm0) mask; blend
                    cb.b(0x0F); cb.b(0x28); cb.b(0xC8); // movaps xmm1, xmm0
                    cb.b(0x0F); cb.b(0xC2); cb.b(0xC8); cb.b(0x00); // cmpps xmm1, xmm0, 0 (EQ -> all-1s if ordered)
                    cb.b(0x0F); cb.b(0x54); cb.b(0xC1); // andps xmm0, xmm1
                    cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xD0); // movd xmm2, eax
                    cb.b(0x0F); cb.b(0xC6); cb.b(0xD2); cb.b(0x00); // shufps xmm2, xmm2, 0
                    cb.b(0x0F); cb.b(0x55); cb.b(0xCA); // andnps xmm1, xmm2
                    cb.b(0x0F); cb.b(0x56); cb.b(0xC1); // orps xmm0, xmm1
                    // movaps [r10 + dv*16], xmm0
                    cb.rexOpt(0, 0, 0, R_R10, false);
                    cb.b(0x0F);
                    cb.b(0x29);
                    cb.modrmDisp(0, R_R10, @as(i32, dv) * 16);
                    if (vkind == rt_mod.vec_math.VEC_KIND_VEC3F) {
                        cb.storeImm32_32(R_R10, @as(i32, dv) * 16 + 12, 0);
                    }
                    // vals[dst] = VREG_INLINE_BIT | (fs.cur_vreg_base + dv)
                    cb.loadR64(R_RAX, R_FS, OFF_FS_CUR_VREG_BASE);
                    if (dv != 0) cb.aluR64Imm(0, R_RAX, dv);
                    cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT);
                    cb.rexOpt(1, R_R9, 0, R_RAX, true);
                    cb.b(0x09);
                    cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7)); // or rax, r9
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) {
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), exp_tag);
                    }
                    return false;
                } else if (base_op == rt_mod.vec_math.VEC_OP_VEC3F and ins.b >= 3 and dv != NO_REG8) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                    inline for (0..3) |lane| {
                        cb.loadR32(R_RAX, R_VALS, da + @as(i32, lane) * 8);
                        cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                        cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                        cb.b(0x7B); cb.b(0x05); // jnp +5
                        cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                        cb.storeR32(R_R10, @as(i32, dv) * 16 + @as(i32, lane) * 4, R_RAX);
                    }
                    cb.storeImm32_32(R_R10, @as(i32, dv) * 16 + 12, 0);
                    cb.loadR64(R_RAX, R_FS, OFF_FS_CUR_VREG_BASE);
                    if (dv != 0) cb.aluR64Imm(0, R_RAX, dv);
                    cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT);
                    cb.rexOpt(1, R_R9, 0, R_RAX, true);
                    cb.b(0x09);
                    cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7));
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) {
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec3f));
                    }
                    return false;
                } else if (base_op == rt_mod.vec_math.VEC_OP_VEC4F and ins.b >= 4 and dv != NO_REG8) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 3), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                    inline for (0..4) |lane| {
                        cb.loadR32(R_RAX, R_VALS, da + @as(i32, lane) * 8);
                        cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                        cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                        cb.b(0x7B); cb.b(0x05); // jnp +5
                        cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                        cb.storeR32(R_R10, @as(i32, dv) * 16 + @as(i32, lane) * 4, R_RAX);
                    }
                    cb.loadR64(R_RAX, R_FS, OFF_FS_CUR_VREG_BASE);
                    if (dv != 0) cb.aluR64Imm(0, R_RAX, dv);
                    cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT);
                    cb.rexOpt(1, R_R9, 0, R_RAX, true);
                    cb.b(0x09);
                    cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7));
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) {
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec4f));
                    }
                    return false;
                } else if (dv != NO_REG8 and (base_op == rt_mod.vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 or
                    base_op == rt_mod.vec_math.VEC_OP_MAT4_MUL or
                    base_op == rt_mod.vec_math.VEC_OP_QUAT_ROTATE_VEC3 or
                    base_op == rt_mod.vec_math.VEC_OP_MAT4F_TRS))
                {
                    const a2v: u8 = @truncate(extra >> 24);
                    const Sse = struct {
                        fn loadPs(c: *StencilCodeBuf, xr: u8, base: u8, disp: i32) void {
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(0x28);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn storePs(c: *StencilCodeBuf, base: u8, disp: i32, xr: u8) void {
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(0x29);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn opPsMem(c: *StencilCodeBuf, op_b: u8, xr: u8, base: u8, disp: i32) void {
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(op_b);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn opPsRR(c: *StencilCodeBuf, op_b: u8, dst_x: u8, src_x: u8) void {
                            c.b(0x0F);
                            c.b(op_b);
                            c.b(0xC0 | ((dst_x & 7) << 3) | (src_x & 7));
                        }
                        fn shuf(c: *StencilCodeBuf, dst_x: u8, src_x: u8, imm: u8) void {
                            c.b(0x0F);
                            c.b(0xC6);
                            c.b(0xC0 | ((dst_x & 7) << 3) | (src_x & 7));
                            c.b(imm);
                        }
                        fn loadSs(c: *StencilCodeBuf, xr: u8, base: u8, disp: i32) void {
                            c.b(0xF3);
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(0x10);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn storeSs(c: *StencilCodeBuf, base: u8, disp: i32, xr: u8) void {
                            c.b(0xF3);
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(0x11);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn opSsMem(c: *StencilCodeBuf, op_b: u8, xr: u8, base: u8, disp: i32) void {
                            c.b(0xF3);
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(op_b);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn opSsRR(c: *StencilCodeBuf, op_b: u8, dst_x: u8, src_x: u8) void {
                            c.b(0xF3);
                            c.b(0x0F);
                            c.b(op_b);
                            c.b(0xC0 | ((dst_x & 7) << 3) | (src_x & 7));
                        }
                        fn canonXmm0(c: *StencilCodeBuf) void {
                            opPsRR(c, 0x28, 1, 0); // movaps xmm1, xmm0
                            c.b(0x0F); c.b(0xC2); c.b(0xC8); c.b(0x00); // cmpps xmm1, xmm0, 0
                            opPsRR(c, 0x54, 0, 1); // andps xmm0, xmm1
                            c.movImm32z(R_RAX, types.CANON_NAN_F32);
                            c.b(0x66); c.b(0x0F); c.b(0x6E); c.b(0xD0); // movd xmm2, eax
                            shuf(c, 2, 2, 0x00);
                            opPsRR(c, 0x55, 1, 2); // andnps xmm1, xmm2
                            opPsRR(c, 0x56, 0, 1); // orps xmm0, xmm1
                        }
                        fn matColMulVec(c: *StencilCodeBuf, a0_off: i32, v_x: u8, out_disp: i32) void {
                            opPsRR(c, 0x28, 0, v_x);
                            shuf(c, 0, 0, 0x00);
                            opPsMem(c, 0x59, 0, R_R10, a0_off + 0);
                            opPsRR(c, 0x28, 1, v_x);
                            shuf(c, 1, 1, 0x55);
                            opPsMem(c, 0x59, 1, R_R10, a0_off + 16);
                            opPsRR(c, 0x58, 0, 1);
                            opPsRR(c, 0x28, 1, v_x);
                            shuf(c, 1, 1, 0xAA);
                            opPsMem(c, 0x59, 1, R_R10, a0_off + 32);
                            opPsRR(c, 0x28, 2, v_x);
                            shuf(c, 2, 2, 0xFF);
                            opPsMem(c, 0x59, 2, R_R10, a0_off + 48);
                            opPsRR(c, 0x58, 1, 2);
                            opPsRR(c, 0x58, 0, 1);
                            canonXmm0(c);
                            storePs(c, R_R10, out_disp, 0);
                        }
                        inline fn packDst(c: *StencilCodeBuf, d_v: u8, d_off: i32, dst_reg: u16, op_flags: u32, tag: ValTag) void {
                            c.loadR64(R_RAX, R_FS, OFF_FS_CUR_VREG_BASE);
                            if (d_v != 0) c.aluR64Imm(0, R_RAX, d_v);
                            c.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT);
                            c.rexOpt(1, R_R9, 0, R_RAX, true);
                            c.b(0x09);
                            c.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7));
                            c.storeR64(R_VALS, d_off, R_RAX);
                            if ((op_flags & regtypes.VEC_IMM_STATIC_DST) == 0) {
                                c.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(tag));
                            }
                        }
                    };
                    if (base_op == rt_mod.vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                        (dv < a0v or @as(u16, dv) >= @as(u16, a0v) + 4))
                    {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.mat4f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec4f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                        Sse.loadPs(cb, 4, R_R10, @as(i32, a1v) * 16);
                        Sse.matColMulVec(cb, @as(i32, a0v) * 16, 4, @as(i32, dv) * 16);
                        Sse.packDst(cb, dv, ddst, ins.dst, op_u, .vec4f);
                        return false;
                    } else if (base_op == rt_mod.vec_math.VEC_OP_MAT4_MUL and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                        (@as(u16, dv) + 4 <= a0v or dv >= @as(u16, a0v) + 4) and
                        (@as(u16, dv) + 4 <= a1v or dv >= @as(u16, a1v) + 4))
                    {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.mat4f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.mat4f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                        inline for (0..4) |col| {
                            Sse.loadPs(cb, 4, R_R10, @as(i32, a1v) * 16 + @as(i32, col) * 16);
                            Sse.matColMulVec(cb, @as(i32, a0v) * 16, 4, @as(i32, dv) * 16 + @as(i32, col) * 16);
                        }
                        Sse.packDst(cb, dv, ddst, ins.dst, op_u, .mat4f);
                        return false;
                    } else if (base_op == rt_mod.vec_math.VEC_OP_QUAT_ROTATE_VEC3 and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                        dv != a0v and dv != a1v)
                    {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.quatf));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec3f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                        Sse.loadPs(cb, 4, R_R10, @as(i32, a0v) * 16); // xmm4 = q
                        Sse.loadPs(cb, 5, R_R10, @as(i32, a1v) * 16); // xmm5 = v
                        // q x v -> xmm0
                        Sse.opPsRR(cb, 0x28, 0, 4); Sse.shuf(cb, 0, 0, 0xC9);
                        Sse.opPsRR(cb, 0x28, 1, 5); Sse.shuf(cb, 1, 1, 0xD2);
                        Sse.opPsRR(cb, 0x59, 0, 1);
                        Sse.opPsRR(cb, 0x28, 2, 4); Sse.shuf(cb, 2, 2, 0xD2);
                        Sse.opPsRR(cb, 0x28, 3, 5); Sse.shuf(cb, 3, 3, 0xC9);
                        Sse.opPsRR(cb, 0x59, 2, 3);
                        Sse.opPsRR(cb, 0x5C, 0, 2);
                        // t = (q x v) * 2.0, saved to dst slot
                        cb.movImm32z(R_RAX, 0x4000_0000); // 2.0f
                        cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xD8); // movd xmm3, eax
                        Sse.shuf(cb, 3, 3, 0x00);
                        Sse.opPsRR(cb, 0x59, 0, 3);
                        Sse.storePs(cb, R_R10, @as(i32, dv) * 16, 0);
                        // q x t -> xmm0 (xmm3 = t)
                        Sse.opPsRR(cb, 0x28, 3, 0);
                        Sse.opPsRR(cb, 0x28, 0, 4); Sse.shuf(cb, 0, 0, 0xC9);
                        Sse.opPsRR(cb, 0x28, 1, 3); Sse.shuf(cb, 1, 1, 0xD2);
                        Sse.opPsRR(cb, 0x59, 0, 1);
                        Sse.opPsRR(cb, 0x28, 2, 4); Sse.shuf(cb, 2, 2, 0xD2);
                        Sse.opPsRR(cb, 0x28, 1, 3); Sse.shuf(cb, 1, 1, 0xC9);
                        Sse.opPsRR(cb, 0x59, 2, 1);
                        Sse.opPsRR(cb, 0x5C, 0, 2);
                        // r = (v + t * q.w) + (q x t)
                        Sse.opPsRR(cb, 0x28, 2, 4); Sse.shuf(cb, 2, 2, 0xFF);
                        Sse.opPsRR(cb, 0x59, 3, 2);
                        Sse.opPsRR(cb, 0x58, 5, 3);
                        Sse.opPsRR(cb, 0x58, 0, 5);
                        Sse.canonXmm0(cb);
                        Sse.storePs(cb, R_R10, @as(i32, dv) * 16, 0);
                        cb.storeImm32_32(R_R10, @as(i32, dv) * 16 + 12, 0);
                        Sse.packDst(cb, dv, ddst, ins.dst, op_u, .vec3f);
                        return false;
                    } else if (base_op == rt_mod.vec_math.VEC_OP_MAT4F_TRS and ins.b >= 3 and a0v != NO_REG8 and a1v != NO_REG8 and a2v != NO_REG8 and
                        (@as(u16, dv) + 4 <= a0v or @as(u16, dv) >= @as(u16, a0v) + 1) and
                        (@as(u16, dv) + 4 <= a1v or @as(u16, dv) >= @as(u16, a1v) + 1) and
                        (@as(u16, dv) + 4 <= a2v or @as(u16, dv) >= @as(u16, a2v) + 1))
                    {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec3f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.quatf));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.vec3f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 20, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                        const tb: i32 = @as(i32, a0v) * 16;
                        const qb: i32 = @as(i32, a1v) * 16;
                        const sb: i32 = @as(i32, a2v) * 16;
                        const db_v: i32 = @as(i32, dv) * 16;
                        // xmm4 = q, xmm5 = q + q (x2, y2, z2, w2)
                        Sse.loadPs(cb, 4, R_R10, qb);
                        Sse.opPsRR(cb, 0x28, 5, 4);
                        Sse.opPsRR(cb, 0x58, 5, 4);
                        // Store q*q2 temp products in [dv+0..64] temporarily? Better: compute directly into xmm0..3!
                        // Helper: mul2(xr, q_lane, q2_lane) = q[q_lane] * (q[q2_lane] + q[q2_lane])
                        const Trs = struct {
                            inline fn mul2(c: *StencilCodeBuf, xr: u8, qbase: i32, la: i32, lb: i32) void {
                                Sse.loadSs(c, xr, R_R10, qbase + lb * 4);
                                Sse.opSsRR(c, 0x58, xr, xr);
                                Sse.opSsMem(c, 0x59, xr, R_R10, qbase + la * 4);
                            }
                            inline fn oneSubSum(c: *StencilCodeBuf, qbase: i32, a0: i32, a1: i32, b0: i32, b1: i32) void {
                                // xmm0 = 1.0 - (q[a0]*q2[a1] + q[b0]*q2[b1])
                                mul2(c, 1, qbase, a0, a1);
                                mul2(c, 2, qbase, b0, b1);
                                Sse.opSsRR(c, 0x58, 1, 2);
                                c.movImm32z(R_RAX, 0x3F80_0000);
                                c.b(0x66); c.b(0x0F); c.b(0x6E); c.b(0xC0); // movd xmm0, eax
                                Sse.opSsRR(c, 0x5C, 0, 1);
                            }
                            inline fn sumOrSub(c: *StencilCodeBuf, qbase: i32, is_sub: bool, a0: i32, a1: i32, b0: i32, b1: i32) void {
                                mul2(c, 0, qbase, a0, a1);
                                mul2(c, 1, qbase, b0, b1);
                                Sse.opSsRR(c, if (is_sub) 0x5C else 0x58, 0, 1);
                            }
                            inline fn scaleStore(c: *StencilCodeBuf, sbase: i32, slane: i32, ddisp: i32) void {
                                Sse.opSsMem(c, 0x59, 0, R_R10, sbase + slane * 4);
                                Sse.storeSs(c, R_R10, ddisp, 0);
                            }
                        };
                        // c0 = ((1-(yy+zz))*sx, (xy+wz)*sx, (xz-wy)*sx, 0)
                        Trs.oneSubSum(cb, qb, 1, 1, 2, 2); Trs.scaleStore(cb, sb, 0, db_v + 0);
                        Trs.sumOrSub(cb, qb, false, 0, 1, 3, 2); Trs.scaleStore(cb, sb, 0, db_v + 4);
                        Trs.sumOrSub(cb, qb, true, 0, 2, 3, 1); Trs.scaleStore(cb, sb, 0, db_v + 8);
                        cb.storeImm32_32(R_R10, db_v + 12, 0);
                        Sse.loadPs(cb, 0, R_R10, db_v + 0); Sse.canonXmm0(cb); Sse.storePs(cb, R_R10, db_v + 0, 0);
                        // c1 = ((xy-wz)*sy, (1-(xx+zz))*sy, (yz+wx)*sy, 0)
                        Trs.sumOrSub(cb, qb, true, 0, 1, 3, 2); Trs.scaleStore(cb, sb, 1, db_v + 16);
                        Trs.oneSubSum(cb, qb, 0, 0, 2, 2); Trs.scaleStore(cb, sb, 1, db_v + 20);
                        Trs.sumOrSub(cb, qb, false, 1, 2, 3, 0); Trs.scaleStore(cb, sb, 1, db_v + 24);
                        cb.storeImm32_32(R_R10, db_v + 28, 0);
                        Sse.loadPs(cb, 0, R_R10, db_v + 16); Sse.canonXmm0(cb); Sse.storePs(cb, R_R10, db_v + 16, 0);
                        // c2 = ((xz+wy)*sz, (yz-wx)*sz, (1-(xx+yy))*sz, 0)
                        Trs.sumOrSub(cb, qb, false, 0, 2, 3, 1); Trs.scaleStore(cb, sb, 2, db_v + 32);
                        Trs.sumOrSub(cb, qb, true, 1, 2, 3, 0); Trs.scaleStore(cb, sb, 2, db_v + 36);
                        Trs.oneSubSum(cb, qb, 0, 0, 1, 1); Trs.scaleStore(cb, sb, 2, db_v + 40);
                        cb.storeImm32_32(R_R10, db_v + 44, 0);
                        Sse.loadPs(cb, 0, R_R10, db_v + 32); Sse.canonXmm0(cb); Sse.storePs(cb, R_R10, db_v + 32, 0);
                        // c3 = (t.x, t.y, t.z, 1.0)
                        Sse.loadPs(cb, 0, R_R10, tb); Sse.canonXmm0(cb); Sse.storePs(cb, R_R10, db_v + 48, 0);
                        cb.storeImm32_32(R_R10, db_v + 60, 0x3F80_0000);
                        Sse.packDst(cb, dv, ddst, ins.dst, op_u, .mat4f);
                        return false;
                    }
                }
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .vec_op_vreg);
                return true;
            }
            if (base_op == rt_mod.vec_math.VEC_OP_VEC2F and ins.b >= 2) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.loadR32(R_RAX, R_VALS, da);
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                cb.b(0x0F); cb.b(0x2E); cb.b(0xC0);
                cb.b(0x7B); cb.b(0x05);
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                cb.movR32R32(R_R9, R_RAX);
                cb.loadR32(R_RAX, R_VALS, da + 8);
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                cb.b(0x0F); cb.b(0x2E); cb.b(0xC0);
                cb.b(0x7B); cb.b(0x05);
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                cb.storeR32(R_VALS, ddst, R_R9);
                cb.storeR32(R_VALS, ddst + 4, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                return false;
            }
            if (vkind == rt_mod.vec_math.VEC_KIND_VEC2F and ins.b >= 2 and
                (base_op == rt_mod.vec_math.VEC_OP_ADD or base_op == rt_mod.vec_math.VEC_OP_SUB or base_op == rt_mod.vec_math.VEC_OP_MUL))
            {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec2f));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                // movq xmm0, [r13 + da]; movq xmm1, [r13 + da + 8]
                cb.b(0xF3); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(0, R_VALS, da);
                cb.b(0xF3); cb.rexOpt(0, 1, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(1, R_VALS, da + 8);
                const ps_op: u8 = if (base_op == rt_mod.vec_math.VEC_OP_ADD) 0x58 else if (base_op == rt_mod.vec_math.VEC_OP_SUB) 0x5C else 0x59;
                cb.b(0x0F); cb.b(ps_op); cb.b(0xC1); // addps/subps/mulps xmm0, xmm1
                cb.b(0x0F); cb.b(0x28); cb.b(0xC8); // movaps xmm1, xmm0
                cb.b(0x0F); cb.b(0xC2); cb.b(0xC8); cb.b(0x00); // cmpps xmm1, xmm0, 0
                cb.b(0x0F); cb.b(0x54); cb.b(0xC1); // andps xmm0, xmm1
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xD0); // movd xmm2, eax
                cb.b(0x0F); cb.b(0xC6); cb.b(0xD2); cb.b(0x00); // shufps xmm2, xmm2, 0
                cb.b(0x0F); cb.b(0x55); cb.b(0xCA); // andnps xmm1, xmm2
                cb.b(0x0F); cb.b(0x56); cb.b(0xC1); // orps xmm0, xmm1
                cb.b(0x66); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0xD6); cb.modrmDisp(0, R_VALS, ddst);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
            return true;
        },
        regtypes.OP_VEC_MOV => {
            const packed_v: u32 = @bitCast(ins.imm32);
            const dv: u16 = @truncate(packed_v);
            if (dv != reg_file_mod.NO_VREG) {
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                // Check if tag in [vec3f..mat4f] (18..21); if not, do scalar copy.
                cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.vec3f));
                const sc1 = cb.jccRel32(CC_B);
                cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.mat4f));
                const sc2 = cb.jccRel32(CC_A);
                // Wide vector: must be inline vreg handle, else cold exit.
                cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_mov_vreg);
                cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                cb.loadR64(R_CL_SCRATCH, R_FS, OFF_FS_CUR_VREG_BASE);
                cb.loadR64(R_R11, R_VALS, da);
                cb.b(0x49); cb.b(0xD1); cb.b(0xE3); // shl r11, 1
                cb.b(0x49); cb.b(0xD1); cb.b(0xEB); // shr r11, 1
                cb.b(0x49); cb.b(0x29); cb.b(0xCB); // sub r11, rcx
                cb.b(0x49); cb.b(0xC1); cb.b(0xE3); cb.b(0x04); // shl r11, 4
                cb.b(0x4D); cb.b(0x01); cb.b(0xD3); // add r11, r10
                cb.rexOpt(0, 0, 0, R_R11, false); cb.b(0x0F); cb.b(0x28); cb.modrmDisp(0, R_R11, 0);
                cb.rexOpt(0, 0, 0, R_R10, false); cb.b(0x0F); cb.b(0x29); cb.modrmDisp(0, R_R10, @as(i32, dv) * 16);
                cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.mat4f));
                const not_mat4 = cb.jccRel32(CC_NE);
                inline for (1..4) |k| {
                    cb.rexOpt(0, 0, 0, R_R11, false); cb.b(0x0F); cb.b(0x28); cb.modrmDisp(0, R_R11, @as(i32, k) * 16);
                    cb.rexOpt(0, 0, 0, R_R10, false); cb.b(0x0F); cb.b(0x29); cb.modrmDisp(0, R_R10, @as(i32, dv) * 16 + @as(i32, k) * 16);
                }
                cb.patchRel32Here(not_mat4);
                if (dv != 0) cb.aluR64Imm(0, R_CL_SCRATCH, dv);
                cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT);
                cb.rexOpt(1, R_R9, 0, R_CL_SCRATCH, true);
                cb.b(0x09);
                cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_CL_SCRATCH & 7));
                cb.storeR64(R_VALS, ddst, R_CL_SCRATCH);
                cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
                const done_wide = cb.jmpRel32();
                cb.patchRel32Here(sc1);
                cb.patchRel32Here(sc2);
                cb.loadR64(R_R9, R_VALS, da);
                cb.storeR64(R_VALS, ddst, R_R9);
                cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
                cb.patchRel32Here(done_wide);
                return false;
            }
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
            cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.vec3f));
            const non_w1 = cb.jccRel32(CC_B);
            cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.mat4f));
            const non_w2 = cb.jccRel32(CC_A);
            cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_mov_vreg);
            cb.patchRel32Here(non_w1);
            cb.patchRel32Here(non_w2);
            cb.loadR64(R_R9, R_VALS, da);
            cb.storeR64(R_VALS, ddst, R_R9);
            cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
            return false;
        },
        regtypes.OP_FASTCALL_BUILTIN => {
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
        else => {
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
    }
}

fn stencilOpcodeSupported(opc: u8) bool {
    return switch (opc) {
        @intFromEnum(Op.nop),
        @intFromEnum(Op.fuel),
        regtypes.OP_CONST_I32_SS,
        regtypes.OP_CONST_U32_SS,
        regtypes.OP_CONST_F32_SS,
        regtypes.OP_CONST_BOOL_SS,
        regtypes.OP_CONST_F64_SS,
        regtypes.OP_MOV_SS,
        @intFromEnum(Op.const_i32),
        @intFromEnum(Op.const_u32),
        @intFromEnum(Op.const_bool),
        @intFromEnum(Op.const_undef),
        @intFromEnum(Op.const_null),
        @intFromEnum(Op.const_f64),
        @intFromEnum(Op.mov),
        @intFromEnum(Op.assert_non_null),
        regtypes.OP_ADD_I32_SS,
        regtypes.OP_SUB_I32_SS,
        regtypes.OP_MUL_I32_SS,
        regtypes.OP_NEG_I32_SS,
        regtypes.OP_ADD_I32_IMM_SS,
        regtypes.OP_SUB_I32_IMM_SS,
        regtypes.OP_MUL_I32_IMM_SS,
        regtypes.OP_BIT_AND_I32_SS,
        regtypes.OP_BIT_OR_I32_SS,
        regtypes.OP_BIT_XOR_I32_SS,
        regtypes.OP_SHL_I32_SS,
        regtypes.OP_SHR_I32_SS,
        regtypes.OP_USHR_I32_SS,
        regtypes.OP_CONV_I32_TO_U32_SS,
        regtypes.OP_VEC_MOV,
        regtypes.OP_FASTCALL_BUILTIN,
        regtypes.OP_BOOL_NOT_SS,
        regtypes.OP_LT_I32_SS,
        regtypes.OP_LE_I32_SS,
        regtypes.OP_GT_I32_SS,
        regtypes.OP_GE_I32_SS,
        @intFromEnum(Op.add_i32),
        @intFromEnum(Op.sub_i32),
        @intFromEnum(Op.mul_i32),
        @intFromEnum(Op.lt_i32),
        @intFromEnum(Op.le_i32),
        @intFromEnum(Op.gt_i32),
        @intFromEnum(Op.ge_i32),
        @intFromEnum(Op.bool_not),
        regtypes.OP_ADD_F64_SS,
        regtypes.OP_SUB_F64_SS,
        regtypes.OP_MUL_F64_SS,
        regtypes.OP_DIV_F64_SS,
        regtypes.OP_ADD_F32_SS,
        regtypes.OP_SUB_F32_SS,
        regtypes.OP_MUL_F32_SS,
        regtypes.OP_DIV_F32_SS,
        regtypes.OP_NEG_F64_SS,
        regtypes.OP_FMUL_FADD_F64_SS,
        regtypes.OP_FMUL_FSUB_F64_SS,
        regtypes.OP_FMUL_FADD_F32_SS,
        regtypes.OP_FMUL_FSUB_F32_SS,
        regtypes.OP_LT_F64_SS,
        regtypes.OP_LE_F64_SS,
        regtypes.OP_GT_F64_SS,
        regtypes.OP_GE_F64_SS,
        @intFromEnum(Op.const_f32),
        @intFromEnum(Op.int_wrap),
        @intFromEnum(Op.lt_u32),
        @intFromEnum(Op.add_f64),
        @intFromEnum(Op.sub_f64),
        @intFromEnum(Op.mul_f64),
        @intFromEnum(Op.div_f64),
        @intFromEnum(Op.neg_f64),
        @intFromEnum(Op.lt_f64),
        @intFromEnum(Op.le_f64),
        @intFromEnum(Op.gt_f64),
        @intFromEnum(Op.ge_f64),
        @intFromEnum(Op.add_f32),
        @intFromEnum(Op.sub_f32),
        @intFromEnum(Op.mul_f32),
        @intFromEnum(Op.div_f32),
        regtypes.OP_WARM_PURE_SIDECAR,
        @intFromEnum(Op.strict_eq),
        @intFromEnum(Op.guard_fn_id),
        @intFromEnum(Op.br),
        @intFromEnum(Op.cond_br),
        regtypes.OP_BR_IF_NULL_FAST,
        regtypes.OP_BR_IF_NOT_NULL_FAST,
        regtypes.OP_BR_IF_LT_I32_FAST,
        regtypes.OP_BR_IF_LE_I32_FAST,
        regtypes.OP_BR_IF_EQ_I32_FAST,
        regtypes.OP_BR_IF_NE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_EQ_I32_FAST,
        regtypes.OP_FUEL_BR_IF_NE_I32_FAST,
        regtypes.OP_BR_IF_LT_U32_FAST,
        regtypes.OP_BR_IF_LE_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_U32_FAST,
        regtypes.OP_BR_IF_LT_F64_SS,
        regtypes.OP_BR_IF_NLT_F64_SS,
        regtypes.OP_FUEL_BR_IF_LT_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F64_SS,
        regtypes.OP_BR_IF_LE_F64_SS,
        regtypes.OP_BR_IF_NLE_F64_SS,
        regtypes.OP_FUEL_BR_IF_LE_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F64_SS,
        regtypes.OP_BR_IF_LT_F32_SS,
        regtypes.OP_BR_IF_NLT_F32_SS,
        regtypes.OP_FUEL_BR_IF_LT_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F32_SS,
        regtypes.OP_BR_IF_LE_F32_SS,
        regtypes.OP_BR_IF_NLE_F32_SS,
        regtypes.OP_FUEL_BR_IF_LE_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F32_SS,
        regtypes.OP_SUPER_FOR_INC1_LT_I32_SS,
        regtypes.OP_FOR_INC_STRIDE_LT_I32_SS,
        regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS,
        regtypes.OP_NEW_COMPACT8_FAST,
        regtypes.OP_FIELD_GET_COMPACT_SCALAR,
        regtypes.OP_FIELD_GET_COMPACT_REF,
        regtypes.OP_FIELD_SET_COMPACT_SCALAR,
        regtypes.OP_FIELD_SET_COMPACT_REF,
        @intFromEnum(Op.mark_init),
        regtypes.OP_ARRAY_GET_I32_IC_SS,
        regtypes.OP_ARRAY_GET_F64_IC_SS,
        regtypes.OP_ARRAY_GET_BOOL_IC_SS,
        regtypes.OP_ARRAY_GET_PACKED_REF_IC,
        regtypes.OP_ARRAY_SET_I32_IC_SS,
        regtypes.OP_ARRAY_SET_F64_IC_SS,
        regtypes.OP_ARRAY_SET_BOOL_IC_SS,
        regtypes.OP_SCRATCH_GET_SS,
        regtypes.OP_SCRATCH_SET_SS,
        regtypes.OP_CALL_INTRA_SCALAR_FAST,
        @intFromEnum(Op.call_direct),
        @intFromEnum(Op.call_method),
        @intFromEnum(Op.call_hot),
        @intFromEnum(Op.call_vtable),
        @intFromEnum(Op.call_host),
        @intFromEnum(Op.ret),
        regtypes.OP_SUPER_ADD_I32_IMM_SS,
        @intFromEnum(Op.super_add_i32_imm),
        @intFromEnum(Op.super_inc_local_i32),
        regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS,
        @intFromEnum(Op.super_sub_mul_i32_imm),
        regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS,
        regtypes.OP_SUPER_ARITH2_SS,
        regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS,
        regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS,
        @intFromEnum(Op.super_br_if_lt_i32),
        @intFromEnum(Op.super_br_if_cmp_i32),
        @intFromEnum(Op.super_fuel_br_if_cmp),
        @intFromEnum(Op.vec_op),
        @intFromEnum(Op.vec_field_get),
        @intFromEnum(Op.math_unary),
        @intFromEnum(Op.math_binary),
        @intFromEnum(Op.array_len),
        regtypes.OP_MACRO_ARITH_I32_SS,
        regtypes.OP_ARRAY_SWAP_I32_IC,
        @intFromEnum(Op.conv_scalar),
        @intFromEnum(Op.super_br_if_eq_imm),
        @intFromEnum(Op.macro_branch_loop),
        @intFromEnum(Op.scratch_span_get),
        @intFromEnum(Op.scratch_span_set),
        @intFromEnum(Op.gc_safepoint),
        => true,
        else => false,
    };
}

fn inst8BranchTarget(f: *const bc.VerifiedFunction, pc: usize, ins: Inst8) ?struct { tgt: ?usize, exit_pc: ?usize, is_terminator: bool } {
    switch (ins.op) {
        @intFromEnum(Op.br),
        @intFromEnum(Op.cond_br),
        regtypes.OP_BR_IF_NULL_FAST,
        regtypes.OP_BR_IF_NOT_NULL_FAST,
        regtypes.OP_BR_IF_LT_I32_FAST,
        regtypes.OP_BR_IF_LE_I32_FAST,
        regtypes.OP_BR_IF_EQ_I32_FAST,
        regtypes.OP_BR_IF_NE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_EQ_I32_FAST,
        regtypes.OP_FUEL_BR_IF_NE_I32_FAST,
        regtypes.OP_BR_IF_LT_U32_FAST,
        regtypes.OP_BR_IF_LE_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_U32_FAST,
        regtypes.OP_BR_IF_LT_F64_SS,
        regtypes.OP_BR_IF_NLT_F64_SS,
        regtypes.OP_FUEL_BR_IF_LT_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F64_SS,
        regtypes.OP_BR_IF_LE_F64_SS,
        regtypes.OP_BR_IF_NLE_F64_SS,
        regtypes.OP_FUEL_BR_IF_LE_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F64_SS,
        regtypes.OP_BR_IF_LT_F32_SS,
        regtypes.OP_BR_IF_NLT_F32_SS,
        regtypes.OP_FUEL_BR_IF_LT_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F32_SS,
        regtypes.OP_BR_IF_LE_F32_SS,
        regtypes.OP_BR_IF_NLE_F32_SS,
        regtypes.OP_FUEL_BR_IF_LE_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F32_SS,
        regtypes.OP_SUPER_FOR_INC1_LT_I32_SS,
        @intFromEnum(Op.super_br_if_lt_i32),
        => return .{
            .tgt = if (ins.imm32 >= 0) @intCast(ins.imm32) else null,
            .exit_pc = null,
            .is_terminator = true,
        },
        regtypes.OP_FOR_INC_STRIDE_LT_I32_SS,
        regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS,
        => {
            const s16 = f.predecoded.fused_stream[pc];
            return .{
                .tgt = if (ins.imm32 >= 0) @intCast(@as(u32, @bitCast(ins.imm32)) & 0x3FFF) else null,
                .exit_pc = @intCast((s16.extra >> 16) & 0x3FFF),
                .is_terminator = true,
            };
        },
        @intFromEnum(Op.super_for_inc_lt_backedge),
        regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS,
        regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS,
        => {
            const s16 = f.predecoded.fused_stream[pc];
            return .{
                .tgt = if (s16.imm32 >= 0) @intCast(@as(u32, @bitCast(s16.imm32)) & 0x3FFF) else null,
                .exit_pc = @intCast((s16.extra >> 16) & 0x3FFF),
                .is_terminator = true,
            };
        },
        @intFromEnum(Op.super_br_if_cmp_i32),
        @intFromEnum(Op.super_fuel_br_if_cmp),
        @intFromEnum(Op.super_br_if_eq_imm),
        => {
            const s16 = f.predecoded.fused_stream[pc];
            return .{
                .tgt = if (s16.imm32 >= 0) @intCast(s16.imm32) else null,
                .exit_pc = null,
                .is_terminator = true,
            };
        },
        regtypes.OP_COLD_SIDECAR => {
            const s16 = f.predecoded.fused_stream[pc];
            return switch (s16.op) {
                @intFromEnum(Op.super_br_if_cmp_i32),
                @intFromEnum(Op.br),
                @intFromEnum(Op.cond_br),
                => .{
                    .tgt = if (s16.imm32 >= 0) @intCast(s16.imm32) else null,
                    .exit_pc = null,
                    .is_terminator = true,
                },
                @intFromEnum(Op.guard_fn_id),
                @intFromEnum(Op.guard_shape),
                => .{ .tgt = s16.dst, .exit_pc = null, .is_terminator = false },
                @intFromEnum(Op.call_host),
                @intFromEnum(Op.call_direct),
                @intFromEnum(Op.call_method),
                @intFromEnum(Op.call_hot),
                @intFromEnum(Op.call_vtable),
                @intFromEnum(Op.call_indirect),
                @intFromEnum(Op.throw_exc),
                @intFromEnum(Op.ret),
                @intFromEnum(Op.unreachable_trap),
                => .{ .tgt = null, .exit_pc = null, .is_terminator = true },
                else => null,
            };
        },
        @intFromEnum(Op.macro_branch_loop) => return .{
            .tgt = f.predecoded.fused_stream[pc].dst,
            .exit_pc = null,
            .is_terminator = true,
        },
        @intFromEnum(Op.guard_fn_id),
        @intFromEnum(Op.guard_shape),
        => return .{
            .tgt = f.predecoded.fused_stream[pc].dst,
            .exit_pc = null,
            .is_terminator = false,
        },
        @intFromEnum(Op.call_direct),
        @intFromEnum(Op.call_method),
        @intFromEnum(Op.call_hot),
        @intFromEnum(Op.call_vtable),
        @intFromEnum(Op.call_indirect),
        @intFromEnum(Op.call_host),
        regtypes.OP_CALL_INTRA_SCALAR_FAST,
        @intFromEnum(Op.ret),
        @intFromEnum(Op.throw_exc),
        => return .{ .tgt = null, .exit_pc = null, .is_terminator = true },
        else => return null,
    }
}

fn stencilFnShouldCompile(f: *const bc.VerifiedFunction) bool {
    if (!f.predecoded.has_inst8 or f.predecoded.inst8_stream.len == 0) return false;
    const ops = f.predecoded.inst8_stream;
    // Reject any function containing uncovered ops that would ping-pong through execColdDispatchArm,
    // while allowing rare cold/setup/unwind ops used by pure scratch/arithmetic benchmarks (and call_host/gc_safepoint).
    for (ops, 0..) |ins, pc| {
        if (stencilOpcodeSupported(ins.op)) continue;
        if (ins.op == regtypes.OP_COLD_SIDECAR) {
            const sop = f.predecoded.fused_stream[pc].op;
            if (stencilOpcodeSupported(sop)) continue;
            const cold_ok = switch (sop) {
                @intFromEnum(Op.bit_and),
                @intFromEnum(Op.bit_or),
                @intFromEnum(Op.bit_xor),
                @intFromEnum(Op.neg_i32),
                @intFromEnum(Op.rem_i32),
                @intFromEnum(Op.div_i32),
                @intFromEnum(Op.env_new),
                @intFromEnum(Op.super_arith2),
                @intFromEnum(Op.super_br_if_cmp_i32),
                @intFromEnum(Op.scratch_mark),
                @intFromEnum(Op.scratch_rewind),
                @intFromEnum(Op.scratch_alloc_span),
                @intFromEnum(Op.scratch_alloc_read_span),
                @intFromEnum(Op.scratch_span_len),
                @intFromEnum(Op.catch_take),
                @intFromEnum(Op.throw_exc),
                @intFromEnum(Op.unreachable_trap),
                => true,
                else => false,
            };
            if (cold_ok) continue;
        }
        return false;
    }
    return true;
}

fn stencilCompileModule(
    cache: *StencilCache,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    epoch: u64,
) !void {
    const fn_count = mod.functions.len;
    if (fn_count == 0) return;

    const fn_eligible = try alloc.alloc(bool, fn_count);
    defer alloc.free(fn_eligible);
    var any_eligible = false;
    for (mod.functions, 0..) |*f, i| {
        fn_eligible[i] = stencilFnShouldCompile(f);
        if (fn_eligible[i]) any_eligible = true;
    }
    if (!any_eligible) return;

    const entries = try alloc.alloc(StencilFnEntry, fn_count);
    errdefer alloc.free(entries);
    for (entries) |*e| e.* = .{};

    // Allocate per-function packed pc_offsets: (blk_start << 48) | (blk_cost << 32) | off_u32.
    const all_pc_offsets = try alloc.alloc([]u64, fn_count);
    defer alloc.free(all_pc_offsets);
    var total_inst_est: usize = 0;
    for (mod.functions, 0..) |f, i| {
        if (fn_eligible[i]) {
            const po = try alloc.alloc(u64, f.predecoded.inst8_stream.len);
            @memset(po, std.math.maxInt(u64));
            all_pc_offsets[i] = po;
            entries[i].pc_offsets = po;
            total_inst_est += f.predecoded.inst8_stream.len;
        } else {
            all_pc_offsets[i] = &.{};
        }
    }

    // Reserve a single RW slab (grow if needed; capped cleanly at 4 MiB).
    const slab_bytes = @max(SLAB_DEFAULT_BYTES, @min(@as(usize, 4 * 1024 * 1024), ISLAND_BYTES + total_inst_est * 160 + 8192));
    var slab = StencilSlab.allocRw(slab_bytes) orelse return error.OutOfMemory;
    var slab_owned = true;
    errdefer if (slab_owned) slab.free();

    populateSlabIsland(slab.ptr);

    var cb = StencilCodeBuf{ .buf = slab.ptr[0..slab.size], .pos = ISLAND_BYTES };
    defer cb.deinit(alloc);

    const slab_base_addr = @intFromPtr(slab.ptr);
    const hook_info = probeHotHookLayout();

    // Emit each eligible function into slab[ISLAND_BYTES..]
    for (mod.functions, 0..) |*f, fi| {
        if (!fn_eligible[fi]) continue;
        const ops = f.predecoded.inst8_stream;
        const blocks = f.predecoded.fused_blocks;
        const pc_offs = all_pc_offsets[fi];

        // Determine branch targets AND exact block leaders matching `dispatch-fast.zig`.
        const is_tgt = try alloc.alloc(bool, ops.len);
        defer alloc.free(is_tgt);
        const is_leader = try alloc.alloc(bool, ops.len);
        defer alloc.free(is_leader);
        @memset(is_tgt, false);
        @memset(is_leader, false);
        is_tgt[0] = true;
        is_leader[0] = true;
        for (f.predecoded.fused_handlers) |h| {
            if (h.handler_pc < ops.len) {
                is_tgt[h.handler_pc] = true;
                is_leader[h.handler_pc] = true;
            }
        }
        for (ops, 0..) |ins, pc_scan| {
            if (inst8BranchTarget(f, pc_scan, ins)) |info| {
                if (info.tgt) |t| {
                    if (t < ops.len) {
                        is_tgt[t] = true;
                        is_leader[t] = true;
                    }
                }
                if (info.exit_pc) |epc| {
                    if (epc < ops.len) {
                        is_tgt[epc] = true;
                        is_leader[epc] = true;
                    }
                }
                if (info.is_terminator and pc_scan + 1 < ops.len) is_leader[pc_scan + 1] = true;
            }
        }

        // Align function entry to 16 bytes for clean I-cache fetch lines.
        while ((cb.pos & 15) != 0) cb.b(0x90);
        entries[fi].slab_base = slab.ptr;

        var cur_blk_start: u16 = 0;
        var cur_blk_cost: u16 = blocks[0].phys_cost;
        var prev_ended = true;

        for (ops, 0..) |ins, pc| {
            if (!prev_ended and is_tgt[pc]) {
                // Rare fallthrough into a branch target: account only the prefix [cur_blk_start, pc)
                // so phys_ops + blocks[pc].phys_cost matches pure interpreter exactly on both paths!
                if (cur_blk_cost > blocks[pc].phys_cost) {
                    cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
                    cb.aluR64Imm(0, R_RAX, @intCast(cur_blk_cost - blocks[pc].phys_cost));
                    cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
                }
                cur_blk_start = @intCast(pc);
                cur_blk_cost = blocks[pc].phys_cost;
            } else if (is_leader[pc]) {
                cur_blk_start = @intCast(pc);
                cur_blk_cost = blocks[pc].phys_cost;
            }
            pc_offs[pc] = (@as(u64, cur_blk_start) << 48) | (@as(u64, cur_blk_cost) << 32) | @as(u64, @as(u32, @intCast(cb.pos)));
            prev_ended = try stencilEmitInst(&cb, alloc, mod, epoch, hook_info, @intCast(fi), f, pc, cur_blk_start, cur_blk_cost, ins, all_pc_offsets, fn_eligible);
            if (cb.overflow) return error.OutOfMemory;
        }
    }

    // Emit cold exit trailers for the entire slab
    const cold_count = cb.cold_fixups.items.len;
    for (cb.cold_fixups.items) |fix| {
        const trailer_pos = cb.pos;
        cb.emitColdTrailer(fix);
        if (cb.overflow) return error.OutOfMemory;
        const rel: i64 = @as(i64, @intCast(trailer_pos)) - (@as(i64, fix.patch_off) + 4);
        std.mem.writeInt(i32, cb.buf[fix.patch_off..][0..4], @intCast(rel), .little);
    }
    _ = cold_count;

    // Patch all direct bytecode branch rel32 jumps
    for (cb.bc_fixups.items) |bf| {
        const tgt_off: u32 = @truncate(all_pc_offsets[bf.tgt_fn_idx][bf.tgt_pc]);
        if (tgt_off == std.math.maxInt(u32)) return error.OutOfMemory;
        const rel: i64 = @as(i64, tgt_off) - (@as(i64, bf.patch_off) + 4);
        std.mem.writeInt(i32, cb.buf[bf.patch_off..][0..4], @intCast(rel), .little);
    }

    // Patch all self return absolute addresses
    for (cb.self_fixups.items) |sf| {
        std.mem.writeInt(u64, cb.buf[sf.patch_off..][0..8], slab_base_addr + sf.exact_off, .little);
    }

    // Phase 2 of strict W^X: transition RW -> RX (never RWX at any instant!)
    if (!slab.makeRx()) {
        return error.OutOfMemory;
    }

    try cache.slabs.append(alloc, slab);
    slab_owned = false;
    cache.entries = entries;
}

test "StencilCodeBuf modrmDisp and modrmSib encodings for preserve_none base registers" {
    var storage: [64]u8 = @splat(0);
    const expectBytes = struct {
        fn check(buf: []u8, expected: []const u8, comptime emit: fn (*StencilCodeBuf) void) !void {
            var cb = StencilCodeBuf{ .buf = buf };
            emit(&cb);
            try std.testing.expect(!cb.overflow);
            try std.testing.expectEqualSlices(u8, expected, buf[0..cb.pos]);
        }
    }.check;

    // [r12+0]: REX.WB=0x49, 8B, ModRM(00, rax, 4)=0x04, SIB=0x24
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x04, 0x24 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 12, 0); }
    }.f);
    // [r12+16]: REX.WB=0x49, 8B, ModRM(01, rax, 4)=0x44, SIB=0x24, disp8=0x10
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x44, 0x24, 0x10 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 12, 16); }
    }.f);
    // [r13+0]: REX.WB=0x49, 8B, ModRM(01, rax, 5)=0x45, disp8=0x00
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x45, 0x00 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 13, 0); }
    }.f);
    // [r13+24]: REX.WB=0x49, 8B, ModRM(01, rax, 5)=0x45, disp8=0x18
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x45, 0x18 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 13, 24); }
    }.f);
    // [r13+rax*8+0]: REX.WB=0x49, 8B, ModRM(01, rax, 4)=0x44, SIB(scale=3, idx=0, base=5)=0xC5, disp8=0x00
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x44, 0xC5, 0x00 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadIdxR64(R_RAX, 13, R_RAX); }
    }.f);
    // [rbp+0]: REX.W=0x48, 8B, ModRM(01, rax, 5)=0x45, disp8=0x00
    try expectBytes(&storage, &.{ 0x48, 0x8B, 0x45, 0x00 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 5, 0); }
    }.f);
    // [r14+rax*1]: REX.B=0x41, 0F B6, ModRM(00, rax, 4)=0x04, SIB(scale=0, idx=0, base=6)=0x06
    try expectBytes(&storage, &.{ 0x41, 0x0F, 0xB6, 0x04, 0x06 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadIdxU8z(R_RAX, 14, R_RAX); }
    }.f);
    // [r15+0]: REX.WB=0x49, 8B, ModRM(00, rax, 7)=0x07
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x07 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 15, 0); }
    }.f);
    // [rdi+32]: REX.W=0x48, 8B, ModRM(01, rax, 7)=0x47, disp8=0x20
    try expectBytes(&storage, &.{ 0x48, 0x8B, 0x47, 0x20 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 7, 32); }
    }.f);
}
