// SPDX-License-Identifier: MIT
//! Explicit Non-Recursive `VmCallFrame` Stack, Per-Call-Site Monomorphic Vtable Inline Caches,
//! Zero-Copy Call Window Helpers, and Cold Cross-Tier Call Dispatchers.
//!
//! Eliminates host Zig recursion, per-call `defer` blocks, and wasted IC hash lookups for
//! intra-module VM-to-VM calls while preserving bit-exact `r01-t-depth` backtraces,
//! cross-frame exception unwinding, Span/ByteView borrow release, moving-GC root tracking,
//! and hot-patch IC invalidation.

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const predecode = @import("predecode.zig");
const reg_file_mod = @import("reg-file.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const dispatch_fast_helpers = @import("dispatch-fast-helpers.zig");
const spatial_builtins = @import("../ecs/spatial-builtins.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const Op = types.Op;
const ValTag = types.ValTag;
const TypedVal = types.TypedVal;
const RegFrame = reg_file_mod.RegFrame;
const VmRegFile = reg_file_mod.VmRegFile;
const RefBitSet = reg_file_mod.RefBitSet;
const TrapCtx = dispatch_fast.TrapCtx;
const FrameExecCtx = dispatch_fast.FrameExecCtx;
const StepOutcome = dispatch_fast.StepOutcome;

pub const DEFAULT_CALL_FRAMES_CAP: usize = 128;
pub const OVERFLOW_SP: usize = std.math.maxInt(usize);
pub const NO_ACTIVE_FRAME: usize = std.math.maxInt(usize);

/// Lazy per-frame side state for wide-vector `vregs[]` and `VecStore` escape watermarks.
/// Allocated and touched ONLY when `fs.vregs_ever_active` is true, keeping pure-scalar `VmCallFrame`
/// at its exact Phase 1 footprint (120 B on 64-bit, 0 extra stores/loads on scalar calls).
pub const VmVregCallSide = struct {
    caller_vreg_base: usize = 0,
    caller_vreg_stride: u16 = 0,
    callee_vreg_base: usize = 0,
    callee_vreg_stride: u16 = 0,
    vec_store_wm: rt_mod.vec_math.VecStoreWatermark = .{},
    vec_escaped: bool = false,
};

/// Saved caller state for a non-recursive VM-to-VM frame pushed inside `dispatch-fast.zig`.
pub const VmCallFrame = struct {
    caller_mod: *const bc.VerifiedModule,
    caller_func: *const bc.VerifiedFunction,
    caller_fn_idx: u32,
    return_ip: [*]const predecode.Inst8,
    call_pc: u32,
    dst_reg: u16,
    caller_base_sp: usize,
    caller_scalars: [*]u64,
    caller_tags: [*]ValTag,
    caller_reg_count: u16,
    caller_frame_idx: usize,
    caller_is_pure_scalar: bool,
    callee_sp_restore: usize,
    callee_borrow_mark: usize,
    callee_byte_view_mark: usize,
    callee_hot_slot: u32,
    was_overlapped: bool = false,
    pushed_active_frame: bool = true,
    caller_stencil_ret: ?[*]const u8 = null,
    caller_stencil_epoch: u64 = 0,
};

comptime {
    if (@sizeOf(usize) == 8 and @sizeOf(VmCallFrame) > 120) {
        @compileError("VmCallFrame exceeded Phase 1 slim footprint (120 B on 64-bit)");
    }
}

/// 8-way Polymorphic per-call-site vtable dispatch cache (fast monomorphic slot 0 + 7 polymorphic slots).
pub const VtableCallSiteIc = struct {
    expected_type_id: u64 = 0,
    epoch: u64 = 0,
    resolved_fn_idx: u32 = 0xFFFF_FFFF,
    alt_count: u8 = 0,
    next_alt: u8 = 0,
    alt_type_ids: [7]u64 = @splat(0),
    alt_fn_idxs: [7]u32 = @splat(0xFFFF_FFFF),
    hits: u64 = 0,
    misses: u64 = 0,
    invalidations: u64 = 0,

    pub inline fn lookupFast(self: *VtableCallSiteIc, epoch: u64, type_id: u64) ?u32 {
        if (self.epoch == epoch) {
            if (self.expected_type_id == type_id and self.resolved_fn_idx != 0xFFFF_FFFF) {
                if (@import("builtin").is_test) self.hits += 1;
                return self.resolved_fn_idx;
            }
            const cnt: usize = self.alt_count;
            if (cnt > 0 and self.alt_type_ids[0] == type_id) {
                if (@import("builtin").is_test) self.hits += 1;
                return self.alt_fn_idxs[0];
            }
            var i: usize = 1;
            while (i < cnt) : (i += 1) {
                if (self.alt_type_ids[i] == type_id) {
                    if (@import("builtin").is_test) self.hits += 1;
                    return self.alt_fn_idxs[i];
                }
            }
        }
        return null;
    }

    pub fn update(self: *VtableCallSiteIc, epoch: u64, type_id: u64, fn_idx: u32) void {
        if (self.epoch != epoch) {
            if (self.epoch != 0) self.invalidations += 1;
            self.misses += 1;
            self.epoch = epoch;
            self.expected_type_id = type_id;
            self.resolved_fn_idx = fn_idx;
            self.alt_count = 0;
            self.next_alt = 0;
            return;
        }
        self.misses += 1;
        if (self.resolved_fn_idx == 0xFFFF_FFFF or self.expected_type_id == type_id) {
            self.expected_type_id = type_id;
            self.resolved_fn_idx = fn_idx;
            return;
        }
        const cnt: usize = self.alt_count;
        for (0..cnt) |i| {
            if (self.alt_type_ids[i] == type_id) {
                self.alt_fn_idxs[i] = fn_idx;
                return;
            }
        }
        if (cnt < 7) {
            self.alt_type_ids[cnt] = type_id;
            self.alt_fn_idxs[cnt] = fn_idx;
            self.alt_count = @intCast(cnt + 1);
        } else {
            const vic: usize = self.next_alt;
            self.alt_type_ids[vic] = type_id;
            self.alt_fn_idxs[vic] = fn_idx;
            self.next_alt = @intCast((vic + 1) % 7);
        }
    }

    pub fn invalidate(self: *VtableCallSiteIc) void {
        if (self.epoch != 0) self.invalidations += 1;
        self.epoch = 0;
        self.resolved_fn_idx = 0xFFFF_FFFF;
        self.alt_count = 0;
        self.next_alt = 0;
    }
};

/// Persistent pre-allocated non-recursive call stack and dense per-call-site vtable IC table.
pub const CallFrameStack = struct {
    frames: []VmCallFrame = &.{},
    vreg_side: []VmVregCallSide = &.{},
    sp: usize = 0,
    vtable_ics: []VtableCallSiteIc = &.{},
    fn_ic_base: []u32 = &.{},

    pub fn init(allocator: std.mem.Allocator, mod: *const bc.VerifiedModule) !CallFrameStack {
        const frames = try allocator.alloc(VmCallFrame, DEFAULT_CALL_FRAMES_CAP);
        errdefer allocator.free(frames);

        const fn_count = mod.functions.len;
        const fn_ic_base: []u32 = if (fn_count > 0) try allocator.alloc(u32, fn_count) else &.{};
        errdefer if (fn_count > 0) allocator.free(fn_ic_base);

        var total_ics: u32 = 0;
        for (mod.functions, 0..) |f, i| {
            fn_ic_base[i] = total_ics;
            total_ics += f.predecoded.vtable_ic_count;
        }

        const vtable_ics: []VtableCallSiteIc = if (total_ics > 0) try allocator.alloc(VtableCallSiteIc, total_ics) else &.{};
        errdefer if (total_ics > 0) allocator.free(vtable_ics);
        for (vtable_ics) |*ic| ic.* = .{};

        return .{
            .frames = frames,
            .sp = 0,
            .vtable_ics = vtable_ics,
            .fn_ic_base = fn_ic_base,
        };
    }

    pub fn deinit(self: *CallFrameStack, allocator: std.mem.Allocator) void {
        if (self.frames.len > 0) allocator.free(self.frames);
        if (self.vreg_side.len > 0) allocator.free(self.vreg_side);
        if (self.vtable_ics.len > 0) allocator.free(self.vtable_ics);
        if (self.fn_ic_base.len > 0) allocator.free(self.fn_ic_base);
        self.* = .{};
    }

    pub fn ensureDepth(self: *CallFrameStack, allocator: std.mem.Allocator, needed: usize) !void {
        if (needed <= self.frames.len) return;
        const next_cap = @max(needed, self.frames.len * 2);
        self.frames = try allocator.realloc(self.frames, next_cap);
        if (self.vreg_side.len > 0) {
            const old_len = self.vreg_side.len;
            self.vreg_side = try allocator.realloc(self.vreg_side, next_cap);
            if (next_cap > old_len) @memset(self.vreg_side[old_len..], .{});
        }
    }

    pub fn ensureVregSide(self: *CallFrameStack, allocator: std.mem.Allocator) ![]VmVregCallSide {
        if (self.vreg_side.len >= self.frames.len) return self.vreg_side;
        const old_len = self.vreg_side.len;
        const next_cap = self.frames.len;
        const new_buf = try allocator.alloc(VmVregCallSide, next_cap);
        const live = @min(self.sp, old_len);
        if (live > 0) @memcpy(new_buf[0..live], self.vreg_side[0..live]);
        var k: usize = live;
        while (k < self.sp) : (k += 1) new_buf[k] = .{ .vec_escaped = true };
        if (self.sp < next_cap) @memset(new_buf[self.sp..], .{});
        if (old_len > 0) allocator.free(self.vreg_side);
        self.vreg_side = new_buf;
        return self.vreg_side;
    }

    pub fn invalidateVtableIcs(self: *CallFrameStack) void {
        for (self.vtable_ics) |*ic| ic.invalidate();
    }

    pub inline fn icBaseFor(self: *const CallFrameStack, mod: *const bc.VerifiedModule, root_mod: *const bc.VerifiedModule, fn_idx: u32) ?u32 {
        if (mod == root_mod and fn_idx < self.fn_ic_base.len) {
            return self.fn_ic_base[fn_idx];
        }
        return null;
    }
};

/// Non-trapping inline/fast vtable resolution on IC miss (skips cold stack sync when valid).
pub noinline fn tryResolveVtableFast(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    recv: *const gc_mod.GcObject,
    vslot: u32,
    ic: *VtableCallSiteIc,
) ?u32 {
    const recv_tid = recv.getTypeId();
    const te = active_mod.findTypeEntry(@intCast(recv_tid)) orelse
        self.mod.findTypeEntry(@intCast(recv_tid)) orelse return null;
    if (vslot >= te.vtable_fn_indices.len) return null;
    const resolved = te.vtable_fn_indices[vslot];
    if (resolved == 0xFFFFFFFF or resolved >= active_mod.functions.len) return null;
    ic.update(self.code_version_epoch, recv_tid, resolved);
    return resolved;
}

/// Resolve a `call_vtable` miss via `type_table` and update the dense per-call-site IC.
pub noinline fn resolveVtableMiss(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    recv: *const gc_mod.GcObject,
    vslot: u32,
    ic_opt: ?*VtableCallSiteIc,
    tctx: TrapCtx,
) ?u32 {
    const recv_tid = recv.getTypeId();
    const te = active_mod.findTypeEntry(@intCast(recv_tid)) orelse
        self.mod.findTypeEntry(@intCast(recv_tid)) orelse {
        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-references");
        return null;
    };
    if (vslot >= te.vtable_fn_indices.len) {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-references");
        return null;
    }
    const resolved = te.vtable_fn_indices[vslot];
    if (resolved == 0xFFFFFFFF or resolved >= active_mod.functions.len) {
        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-references");
        return null;
    }
    if (ic_opt) |ic| {
        ic.update(self.code_version_epoch, recv_tid, resolved);
    }
    return resolved;
}

/// Cold helper: synchronize `self.call_stack`, `self.call_stack_pcs`, `self.call_stack_mods`,
/// `self.cur_fn_idx`, `self.cur_pc`, and `self.cur_mod` from active in-loop `VmCallFrame`s
/// right before a trap, abort, deopt, or external hook call.
pub noinline fn syncVmCallStackForCold(
    self: *VmInstance,
    entry_cf_sp: usize,
    entry_call_stack_len: usize,
    cur_mod: *const bc.VerifiedModule,
    cur_func: *const bc.VerifiedFunction,
    cur_fn_idx: u32,
    cur_fused_pc: usize,
) void {
    const cf_sp = self.call_frames.sp;
    var cs_len = entry_call_stack_len;
    if (cf_sp > entry_cf_sp) {
        const first = self.call_frames.frames[entry_cf_sp];
        if (cs_len > 0 and cs_len <= self.call_stack_pcs.len) {
            self.call_stack_pcs[cs_len - 1] = first.caller_func.predecoded.origPcAt(true, first.call_pc, 0);
        }
        var k: usize = entry_cf_sp + 1;
        while (k < cf_sp) : (k += 1) {
            const cf = self.call_frames.frames[k];
            if (cs_len < self.call_stack.len) {
                self.call_stack[cs_len] = cf.caller_fn_idx;
                self.call_stack_pcs[cs_len] = cf.caller_func.predecoded.origPcAt(true, cf.call_pc, 0);
                self.call_stack_mods[cs_len] = cf.caller_mod;
                cs_len += 1;
            }
        }
        if (cs_len < self.call_stack.len) {
            self.call_stack[cs_len] = cur_fn_idx;
            self.call_stack_pcs[cs_len] = cur_func.predecoded.origPcAt(true, cur_fused_pc, 0);
            self.call_stack_mods[cs_len] = cur_mod;
            cs_len += 1;
            self.cur_frame_pushed = true;
        } else {
            self.cur_frame_pushed = false;
        }
    } else if (cs_len > 0 and cs_len <= self.call_stack_pcs.len) {
        self.call_stack_pcs[cs_len - 1] = cur_func.predecoded.origPcAt(true, cur_fused_pc, 0);
    }
    self.call_stack_len = cs_len;
    self.cur_fn_idx = cur_fn_idx;
    self.cur_pc = cur_func.predecoded.origPcAt(true, cur_fused_pc, 0);
    self.cur_mod = cur_mod;
}

/// Cold helper: unwind ALL in-loop `VmCallFrame`s down to `entry_cf_sp` on trap, abort,
/// or unhandled exception propagation, cleaning refs, borrows, byte views, hot slots, and depth.
pub noinline fn unwindAllInLoopFrames(
    self: *VmInstance,
    entry_cf_sp: usize,
    entry_call_stack_len: usize,
    cur_frame_idx_in: usize,
    cur_scalars_in: [*]u64,
    cur_tags_in: [*]ValTag,
    cur_reg_count_in: u16,
    cur_is_pure_scalar_in: bool,
) void {
    var cur_frame_idx = cur_frame_idx_in;
    var cur_scalars = cur_scalars_in;
    var cur_tags = cur_tags_in;
    var cur_reg_count = cur_reg_count_in;
    var cur_is_pure_scalar = cur_is_pure_scalar_in;

    while (self.call_frames.sp > entry_cf_sp) {
        self.call_frames.sp -= 1;
        const cf = self.call_frames.frames[self.call_frames.sp];
        if (cf.pushed_active_frame) {
            const active = self.reg_file.frames.pop().?;
            if (cf.was_overlapped and !cur_is_pure_scalar) {
                VmRegFile.clearFrameRefsOnExit(.{
                    .scalars = cur_scalars,
                    .tags = cur_tags,
                    .len = cur_reg_count,
                    .may_hold_ref = self.reg_file.maskPtrFor(&active),
                    .is_pure_scalar = false,
                });
            }
            self.reg_file.popInlineMask(active.inline_mask_idx);
        }

        self.reg_file.sp = cf.callee_sp_restore;
        if (self.call_frames.vreg_side.len > self.call_frames.sp) {
            const vs = self.call_frames.vreg_side[self.call_frames.sp];
            if (vs.callee_vreg_stride > 0) self.reg_file.vreg_sp = vs.callee_vreg_base;
            if (!vs.vec_escaped) self.rt.vec_store.rewind(vs.vec_store_wm);
        }
        self.releaseFrameByteViews(cf.callee_byte_view_mark);
        self.releaseFrameBorrows(cf.callee_borrow_mark);
        self.depth -= 1;
        if (cf.callee_hot_slot != 0xFFFF_FFFF) {
            const slot = &self.hot_slots[cf.callee_hot_slot];
            slot.active_frames -= 1;
            if (slot.active_frames == 0) _ = self.reclaimRetiredPatches();
        }

        cur_frame_idx = cf.caller_frame_idx;
        cur_scalars = cf.caller_scalars;
        cur_tags = cf.caller_tags;
        cur_reg_count = cf.caller_reg_count;
        cur_is_pure_scalar = cf.caller_is_pure_scalar;
    }
    self.call_stack_len = entry_call_stack_len;
}

/// Check if `HotDispatchHook` needs argument materialization for `cell_id`.
pub inline fn hookNeedsDispatch(hook: types.HotDispatchHook, cell_id: u32, is_explicit_hot: bool) bool {
    if (hook.is_native_cell_fn) |pred| {
        return pred(hook.ctx, cell_id, is_explicit_hot);
    }
    return true;
}

// ============================================================================
// Cold Call Dispatch Helpers (shared by `execBaseOp` in `interpreter.zig`)
// ============================================================================

pub fn execCallDirectOrMethodSlow(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    func: *const bc.VerifiedFunction,
    use_fused: bool,
    active_handlers: []const bc.ExceptionHandler,
    fctx: *FrameExecCtx,
    ins: predecode.PredecodedInst,
    tctx: TrapCtx,
    blk_cost: u64,
) StepOutcome {
    const cur_pc = tctx.cur_pc;
    const frame = fctx.frame;
    const callee_idx: u32 = @intCast(ins.imm32);
    self.phys_ops = tctx.blk_base_phys + blk_cost;
    self.cur_pc = func.predecoded.origPcAt(use_fused, cur_pc, 0);
    var rv: TypedVal = TypedVal.undef();
    var hook_handled = false;
    const live_cell_opt = self.resolveLiveCellId(active_mod, callee_idx);
    const engine_cell_opt = self.resolveEngineCellId(active_mod, callee_idx);
    if (engine_cell_opt) |live_cell| {
        if (self.hot_dispatch_hook) |hook| {
            if (hookNeedsDispatch(hook, live_cell, false)) {
                if (hook.dispatch_unboxed_fn) |ub_hook| {
                    const ur = ub_hook(hook.ctx, self, live_cell, frame, ins.a, ins.b, ins.dst, false);
                    switch (ur.status) {
                        .handled_wrote_frame => return .{ .call_continue = cur_pc + 1 },
                        .handled_value => {
                            self.storeCallResult(func, fctx, ins.dst, ur.value);
                            return .{ .call_continue = cur_pc + 1 };
                        },
                        .trapped => {
                            _ = self.applyHotDispatchResult(.{ .handled = true, .trapped = true, .trap_code = ur.trap_code }, tctx.span(0));
                            return .{ .ret = TypedVal.undef() };
                        },
                        .threw => {
                            _ = self.applyHotDispatchResult(.{ .handled = true, .threw = true, .exc_val = ur.exc_val }, tctx.span(0));
                            if (VmInstance.findHandlerInSlice(active_handlers, cur_pc)) |hpc| return .{ .call_continue = hpc };
                            return .{ .ret = TypedVal.undef() };
                        },
                        .not_handled => {},
                    }
                }
                var stack_buf: [16]TypedVal = undefined;
                var mat = frame.materializeTypedArgs(ins.a, ins.b, &stack_buf, self.rt.allocator) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
                defer mat.deinit(self.rt.allocator);
                const hr = hook.dispatch_fn(hook.ctx, self, live_cell, null, mat.slice, false);
                if (hr.handled) {
                    rv = self.applyHotDispatchResult(hr, tctx.span(0));
                    hook_handled = true;
                }
            }
        }
    }
    var used_inline_vec_ret = false;
    if (!hook_handled) {
        const prev_vrd = self.inline_vec_ret_depth;
        const prev_vra = self.inline_vec_ret_abs;
        const prev_vrc = self.inline_vec_ret_consumed;
        defer {
            self.inline_vec_ret_depth = prev_vrd;
            self.inline_vec_ret_abs = prev_vra;
            self.inline_vec_ret_consumed = prev_vrc;
        }
        if (frame.vreg_file != null and ins.dst < frame.vreg_map.len and frame.vreg_map[ins.dst] != reg_file_mod.NO_VREG) {
            self.inline_vec_ret_depth = self.depth + 1;
            self.inline_vec_ret_abs = frame.vreg_base + frame.vreg_map[ins.dst];
            self.inline_vec_ret_consumed = false;
        } else {
            self.inline_vec_ret_depth = 0;
            self.inline_vec_ret_consumed = false;
        }
        const cargs = frame.asCallArgs(ins.a, ins.b);
        rv = if (active_mod == self.mod)
            self.execFunctionArgs(callee_idx, cargs)
        else if (live_cell_opt) |base_idx| blk: {
            if (base_idx < self.hot_slots.len and self.hot_slots[base_idx].current.code_version > 1) {
                break :blk self.execFunctionArgs(base_idx, cargs);
            }
            break :blk self.execFunctionInModuleArgs(active_mod, callee_idx, cargs);
        } else self.execFunctionInModuleArgs(active_mod, callee_idx, cargs);
        used_inline_vec_ret = self.inline_vec_ret_consumed;
    }
    if (self.failed) return .{ .ret = TypedVal.undef() };
    if (self.exc_active) {
        if (VmInstance.findHandlerInSlice(active_handlers, cur_pc)) |hpc| return .{ .call_continue = hpc };
        return .{ .ret = TypedVal.undef() };
    }
    if (used_inline_vec_ret) {
        fctx.frame.scalars[ins.dst] = rv.payload;
        fctx.frame.tags[ins.dst] = rv.tag;
    } else {
        self.storeCallResult(func, fctx, ins.dst, rv);
    }
    return .{ .call_continue = cur_pc + 1 };
}

pub fn execCallHotSlow(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    func: *const bc.VerifiedFunction,
    use_fused: bool,
    active_handlers: []const bc.ExceptionHandler,
    fctx: *FrameExecCtx,
    ins: predecode.PredecodedInst,
    tctx: TrapCtx,
    blk_cost: u64,
) StepOutcome {
    const cur_pc = tctx.cur_pc;
    const frame = fctx.frame;
    const cell_id: u32 = @intCast(ins.imm32);
    self.phys_ops = tctx.blk_base_phys + blk_cost;
    self.cur_pc = func.predecoded.origPcAt(use_fused, cur_pc, 0);
    var rv: TypedVal = TypedVal.undef();
    var hook_handled = false;
    const live_cell_opt = self.resolveLiveCellId(active_mod, cell_id);
    const engine_cell_opt = self.resolveEngineCellId(active_mod, cell_id);
    if (engine_cell_opt) |live_cell| {
        if (self.hot_dispatch_hook) |hook| {
            if (hookNeedsDispatch(hook, live_cell, true)) {
                if (hook.dispatch_unboxed_fn) |ub_hook| {
                    const ur = ub_hook(hook.ctx, self, live_cell, frame, ins.a, ins.b, ins.dst, true);
                    switch (ur.status) {
                        .handled_wrote_frame => return .{ .call_continue = cur_pc + 1 },
                        .handled_value => {
                            self.storeCallResult(func, fctx, ins.dst, ur.value);
                            return .{ .call_continue = cur_pc + 1 };
                        },
                        .trapped => {
                            _ = self.applyHotDispatchResult(.{ .handled = true, .trapped = true, .trap_code = ur.trap_code }, tctx.span(0));
                            return .{ .ret = TypedVal.undef() };
                        },
                        .threw => {
                            _ = self.applyHotDispatchResult(.{ .handled = true, .threw = true, .exc_val = ur.exc_val }, tctx.span(0));
                            if (VmInstance.findHandlerInSlice(active_handlers, cur_pc)) |hpc| return .{ .call_continue = hpc };
                            return .{ .ret = TypedVal.undef() };
                        },
                        .not_handled => {},
                    }
                }
                var stack_buf: [16]TypedVal = undefined;
                var mat = frame.materializeTypedArgs(ins.a, ins.b, &stack_buf, self.rt.allocator) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
                defer mat.deinit(self.rt.allocator);
                const hr = hook.dispatch_fn(hook.ctx, self, live_cell, null, mat.slice, true);
                if (hr.handled) {
                    rv = self.applyHotDispatchResult(hr, tctx.span(0));
                    hook_handled = true;
                }
            }
        }
        if (!hook_handled) {
            const base_idx = live_cell_opt.?;
            if (base_idx >= self.mod.functions.len) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r09-hot-dispatch");
                return .{ .ret = TypedVal.undef() };
            }
            rv = self.execFunctionArgs(base_idx, frame.asCallArgs(ins.a, ins.b));
        }
    } else if (active_mod != self.mod and cell_id < active_mod.functions.len) {
        rv = self.execFunctionInModuleArgs(active_mod, cell_id, frame.asCallArgs(ins.a, ins.b));
    } else {
        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r09-hot-dispatch");
        return .{ .ret = TypedVal.undef() };
    }
    if (self.failed) return .{ .ret = TypedVal.undef() };
    if (self.exc_active) {
        if (VmInstance.findHandlerInSlice(active_handlers, cur_pc)) |hpc| return .{ .call_continue = hpc };
        return .{ .ret = TypedVal.undef() };
    }
    self.storeCallResult(func, fctx, ins.dst, rv);
    return .{ .call_continue = cur_pc + 1 };
}

pub fn execCallHostSlow(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    func: *const bc.VerifiedFunction,
    use_fused: bool,
    active_handlers: []const bc.ExceptionHandler,
    fctx: *FrameExecCtx,
    ins: predecode.PredecodedInst,
    tctx: TrapCtx,
    blk_cost: u64,
) StepOutcome {
    const cur_pc = tctx.cur_pc;
    const frame = fctx.frame;
    const str_idx: usize = @intCast(ins.imm32);
    const name_u16 = active_mod.const_pool_str[str_idx];
    self.phys_ops = tctx.blk_base_phys + blk_cost;
    self.cur_pc = func.predecoded.origPcAt(use_fused, cur_pc, 0);
    if (name_u16.len >= spatial_builtins.BuiltinPrefix.len) {
        if (self.rt.ecs_p4_destroy_fn == null) {
            self.rt.ecs_p4_destroy_fn = &spatial_builtins.destroyOpaqueState;
        }
        var stack_buf: [16]TypedVal = undefined;
        var mat = frame.materializeTypedArgs(ins.a, ins.b, &stack_buf, self.rt.allocator) catch {
            self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
            return .{ .ret = TypedVal.undef() };
        };
        defer mat.deinit(self.rt.allocator);
        var abuf: [16]rt_mod.TsfgVal = undefined;
        const n_args = @min(mat.slice.len, abuf.len);
        for (0..n_args) |i| {
            abuf[i] = .{
                .tag = @intFromEnum(mat.slice[i].tag),
                .payload = if (mat.slice[i].tag.isManagedRef()) @intFromPtr(mat.slice[i].obj_ptr) else mat.slice[i].payload,
            };
        }
        switch (spatial_builtins.tryCallBuiltinU16(self.rt, name_u16, abuf[0..n_args])) {
            .not_matched => {},
            .ok => |v| {
                self.storeCallResult(func, fctx, ins.dst, .{
                    .tag = @enumFromInt(v.tag),
                    .payload = v.payload,
                    .obj_ptr = v.asGcPtr(),
                });
                return .{ .call_continue = cur_pc + 1 };
            },
            .err => |code| {
                self.trapAt(tctx, 0, 1, if (code == 12) "r01-t-oom" else "r01-t-invalid-handle", "r05-host-call");
                return .{ .ret = TypedVal.undef() };
            },
        }
    }
    if (self.host_fn_hook) |hook| {
        var stack_buf: [16]TypedVal = undefined;
        var mat = frame.materializeTypedArgs(ins.a, ins.b, &stack_buf, self.rt.allocator) catch {
            self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
            return .{ .ret = TypedVal.undef() };
        };
        defer mat.deinit(self.rt.allocator);
        const hr = hook.call_fn(hook.ctx, self, name_u16, mat.slice);
        if (hr.handled) {
            const rv = self.applyHotDispatchResult(hr, tctx.span(0));
            if (self.failed) return .{ .ret = TypedVal.undef() };
            if (self.exc_active) {
                if (VmInstance.findHandlerInSlice(active_handlers, cur_pc)) |hpc| return .{ .call_continue = hpc };
                return .{ .ret = TypedVal.undef() };
            }
            self.storeCallResult(func, fctx, ins.dst, rv);
            return .{ .call_continue = cur_pc + 1 };
        }
    } else if (predecode.matchFastCallBuiltin(name_u16, ins.b)) |fc_id| {
        if (dispatch_fast_helpers.execFastCallBuiltinById(
            self,
            frame.vreg_base,
            frame.vreg_map,
            frame.len,
            frame.may_hold_ref,
            frame.is_pure_scalar,
            frame.scalars,
            frame.tags,
            fc_id,
            ins.dst,
            ins.a,
            ins.b,
        )) {
            return .{ .call_continue = cur_pc + 1 };
        }
    }
    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r05-host-call");
    return .{ .ret = TypedVal.undef() };
}

pub fn execCallVtableSlow(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    func: *const bc.VerifiedFunction,
    use_fused: bool,
    active_handlers: []const bc.ExceptionHandler,
    fctx: *FrameExecCtx,
    ins: predecode.PredecodedInst,
    tctx: TrapCtx,
    blk_cost: u64,
) StepOutcome {
    const cur_pc = tctx.cur_pc;
    const frame = fctx.frame;
    const vslot: u32 = @intCast(ins.imm32);
    const recv = frame.getManagedObj(ins.a) orelse {
        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-references");
        return .{ .ret = TypedVal.undef() };
    };
    const eff_ver = self.effectiveCodeVersion(active_mod);
    const cache_idx: usize = (cur_pc *% 31 +% vslot) % self.method_caches.len;
    const recv_tid = recv.getTypeId();
    const target_fn_idx: u32 = if (self.method_caches[cache_idx].lookup(eff_ver, recv_tid, vslot)) |cached|
        cached
    else blk: {
        const resolved = resolveVtableMiss(self, active_mod, recv, vslot, null, tctx) orelse return .{ .ret = TypedVal.undef() };
        self.method_caches[cache_idx].update(eff_ver, recv_tid, vslot, resolved);
        break :blk resolved;
    };
    self.phys_ops = tctx.blk_base_phys + blk_cost;
    self.cur_pc = func.predecoded.origPcAt(use_fused, cur_pc, 0);
    var rv: TypedVal = TypedVal.undef();
    var hook_handled = false;
    const live_vtable_cell = self.resolveLiveCellId(active_mod, target_fn_idx);
    const engine_vtable_cell = self.resolveEngineCellId(active_mod, target_fn_idx);
    if (engine_vtable_cell) |live_cell| {
        if (self.hot_dispatch_hook) |hook| {
            if (hookNeedsDispatch(hook, live_cell, false)) {
                var stack_buf: [16]TypedVal = undefined;
                var mat = frame.materializeTypedArgs(ins.a, ins.b, &stack_buf, self.rt.allocator) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
                defer mat.deinit(self.rt.allocator);
                const hr = hook.dispatch_fn(hook.ctx, self, live_cell, null, mat.slice, false);
                if (hr.handled) {
                    rv = self.applyHotDispatchResult(hr, tctx.span(0));
                    hook_handled = true;
                }
            }
        }
    }
    if (!hook_handled) {
        const cargs = frame.asCallArgs(ins.a, ins.b);
        rv = if (active_mod == self.mod)
            self.execFunctionArgs(target_fn_idx, cargs)
        else if (live_vtable_cell) |base_idx| blk: {
            if (base_idx < self.hot_slots.len and self.hot_slots[base_idx].current.code_version > 1) {
                break :blk self.execFunctionArgs(base_idx, cargs);
            }
            break :blk self.execFunctionInModuleArgs(active_mod, target_fn_idx, cargs);
        } else self.execFunctionInModuleArgs(active_mod, target_fn_idx, cargs);
    }
    if (self.failed) return .{ .ret = TypedVal.undef() };
    if (self.exc_active) {
        if (VmInstance.findHandlerInSlice(active_handlers, cur_pc)) |hpc| return .{ .call_continue = hpc };
        return .{ .ret = TypedVal.undef() };
    }
    self.storeCallResult(func, fctx, ins.dst, rv);
    return .{ .call_continue = cur_pc + 1 };
}

pub fn execCallIndirectSlow(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    func: *const bc.VerifiedFunction,
    use_fused: bool,
    active_handlers: []const bc.ExceptionHandler,
    fctx: *FrameExecCtx,
    ins: predecode.PredecodedInst,
    tctx: TrapCtx,
    blk_cost: u64,
) StepOutcome {
    const cur_pc = tctx.cur_pc;
    const frame = fctx.frame;
    const cl_obj = frame.getManagedObjWithTag(ins.a, .closure) orelse {
        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-closures");
        return .{ .ret = TypedVal.undef() };
    };
    if (cl_obj.isCompact() or cl_obj.kind != .closure_obj) {
        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-closures");
        return .{ .ret = TypedVal.undef() };
    }
    const cl_fn_idx: u32 = cl_obj.aux_u32;
    const has_owner_mod = cl_obj.scalars.len >= 2 and cl_obj.scalars[1] != 0;
    const cl_owner_addr: usize = if (has_owner_mod) @intCast(cl_obj.scalars[1]) else 0;
    const cl_env_obj: ?*gc_mod.GcObject = if (cl_obj.edges.len > 0) cl_obj.edges[0] else null;
    const cl_global_cid: ?u32 = if (cl_obj.scalars.len > 0 and (cl_obj.scalars[0] & 0x8000_0000) != 0) blk: {
        const cid = @as(u32, @truncate(cl_obj.scalars[0])) & 0x7FFF_FFFF;
        break :blk if (cid != 0x7FFF_FFFF) cid else null;
    } else null;
    const owner_is_local = has_owner_mod and self.isKnownLiveLocalMod(active_mod, cl_owner_addr);
    const local_owner_mod: ?*const bc.VerifiedModule = if (owner_is_local)
        @ptrFromInt(cl_owner_addr)
    else
        null;

    if (local_owner_mod == null or cl_fn_idx >= local_owner_mod.?.functions.len) {
        const dispatch_cid_opt: ?u32 = if (!has_owner_mod) (cl_global_cid orelse cl_fn_idx) else cl_global_cid;
        if (dispatch_cid_opt) |dispatch_cid| {
            if (self.hot_dispatch_hook) |hook| {
                self.phys_ops = tctx.blk_base_phys + blk_cost;
                self.cur_pc = func.predecoded.origPcAt(use_fused, cur_pc, 0);
                var stack_buf: [16]TypedVal = undefined;
                var mat = frame.materializeTypedArgs(ins.a + 1, ins.b, &stack_buf, self.rt.allocator) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
                defer mat.deinit(self.rt.allocator);
                const hr = hook.dispatch_fn(hook.ctx, self, dispatch_cid, cl_env_obj, mat.slice, false);
                if (hr.handled) {
                    const rv = self.applyHotDispatchResult(hr, tctx.span(0));
                    if (self.failed) return .{ .ret = TypedVal.undef() };
                    if (self.exc_active) {
                        if (VmInstance.findHandlerInSlice(active_handlers, cur_pc)) |hpc| return .{ .call_continue = hpc };
                        return .{ .ret = TypedVal.undef() };
                    }
                    self.storeCallResult(func, fctx, ins.dst, rv);
                    return .{ .call_continue = cur_pc + 1 };
                }
            }
        }
        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-closures");
        return .{ .ret = TypedVal.undef() };
    }
    const cl_owner_mod = local_owner_mod.?;
    self.phys_ops = tctx.blk_base_phys + blk_cost;
    self.cur_pc = func.predecoded.origPcAt(use_fused, cur_pc, 0);
    const expects_env = cl_owner_mod.functions[cl_fn_idx].param_count == ins.b + 1;
    var rv: TypedVal = TypedVal.undef();
    var hook_handled = false;
    const live_cl_cell = self.resolveLiveCellId(cl_owner_mod, cl_fn_idx);
    const dispatch_cl_cid: ?u32 = if (cl_owner_mod != self.mod and cl_global_cid != null)
        cl_global_cid
    else
        self.resolveEngineCellId(cl_owner_mod, cl_fn_idx);
    if (dispatch_cl_cid) |live_cell| {
        if (self.hot_dispatch_hook) |hook| {
            if (hookNeedsDispatch(hook, live_cell, false)) {
                var stack_buf: [16]TypedVal = undefined;
                var mat = frame.materializeTypedArgs(ins.a + 1, ins.b, &stack_buf, self.rt.allocator) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
                defer mat.deinit(self.rt.allocator);
                const hr = hook.dispatch_fn(hook.ctx, self, live_cell, cl_env_obj, mat.slice, false);
                if (hr.handled) {
                    rv = self.applyHotDispatchResult(hr, tctx.span(0));
                    hook_handled = true;
                }
            }
        }
    }
    if (!hook_handled) {
        const cargs = frame.asClosureCallArgs(ins.a + 1, ins.b, expects_env, cl_env_obj);
        rv = if (cl_owner_mod == self.mod)
            self.execFunctionArgs(cl_fn_idx, cargs)
        else if (live_cl_cell) |base_idx| blk: {
            if (base_idx < self.hot_slots.len and self.hot_slots[base_idx].current.code_version > 1 and
                self.hot_slots[base_idx].current.patch_mod != cl_owner_mod)
            {
                break :blk self.execFunctionArgs(base_idx, cargs);
            }
            break :blk self.execFunctionInModuleArgs(cl_owner_mod, cl_fn_idx, cargs);
        } else self.execFunctionInModuleArgs(cl_owner_mod, cl_fn_idx, cargs);
    }
    if (self.failed) return .{ .ret = TypedVal.undef() };
    if (self.exc_active) {
        if (VmInstance.findHandlerInSlice(active_handlers, cur_pc)) |hpc| return .{ .call_continue = hpc };
        return .{ .ret = TypedVal.undef() };
    }
    self.storeCallResult(func, fctx, ins.dst, rv);
    return .{ .call_continue = cur_pc + 1 };
}

// ============================================================================
// Phase 2 Unit Tests: 128-Frame Recursion, Cross-Frame Unwind, Vtable IC, GC, --no-fuel
// ============================================================================
const vm_eval = @import("eval-bridge.zig");

fn makeTestFnId(tag: u8) [32]u8 {
    var out: [32]u8 = @splat(0);
    out[0] = tag;
    return out;
}

test "P5 Non-Recursive VmCallFrame: 128-frame recursion, cross-frame exception unwind, and r01-t-depth parity" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 8192);
    defer rt.destroy();

    // fn 0: sumDown(n): if (n <= 0) return 0; return n + sumDown(n - 1);
    const sum_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .le_i32, .dst = 2, .a = 0, .b = 1, .start = 8, .end = 12 },
        .{ .op = .cond_br, .a = 2, .imm32 = 9, .start = 12, .end = 16 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 1, .start = 16, .end = 20 },
        .{ .op = .sub_i32, .dst = 4, .a = 0, .b = 3, .start = 20, .end = 24 },
        .{ .op = .call_direct, .dst = 5, .a = 4, .b = 1, .imm32 = 0, .start = 24, .end = 28 },
        .{ .op = .add_i32, .dst = 6, .a = 0, .b = 5, .start = 28, .end = 32 },
        .{ .op = .ret, .a = 6, .start = 32, .end = 36 },
        .{ .op = .ret, .a = 1, .start = 36, .end = 40 },
    };

    // fn 1: throwAtZero(n): if (n <= 0) throw 42; return throwAtZero(n - 1);
    const throw_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 100, .end = 104 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0, .start = 104, .end = 108 },
        .{ .op = .le_i32, .dst = 2, .a = 0, .b = 1, .start = 108, .end = 112 },
        .{ .op = .cond_br, .a = 2, .imm32 = 8, .start = 112, .end = 116 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 1, .start = 116, .end = 120 },
        .{ .op = .sub_i32, .dst = 4, .a = 0, .b = 3, .start = 120, .end = 124 },
        .{ .op = .call_direct, .dst = 5, .a = 4, .b = 1, .imm32 = 1, .start = 124, .end = 128 },
        .{ .op = .ret, .a = 5, .start = 128, .end = 132 },
        .{ .op = .const_i32, .dst = 6, .imm32 = 42, .start = 132, .end = 136 },
        .{ .op = .throw_exc, .a = 6, .start = 136, .end = 140 },
    };

    // fn 2: catchDeep(n): try { return throwAtZero(n); } catch (e) { return e + 100; }
    const catch_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 200, .end = 204 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 1, .start = 204, .end = 208 },
        .{ .op = .ret, .a = 1, .start = 208, .end = 212 },
        .{ .op = .catch_take, .dst = 2, .start = 212, .end = 216 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 100, .start = 216, .end = 220 },
        .{ .op = .add_i32, .dst = 4, .a = 2, .b = 3, .start = 220, .end = 224 },
        .{ .op = .ret, .a = 4, .start = 224, .end = 228 },
    };
    const catch_handlers = [_]bc.ExceptionHandler{.{ .try_start = 1, .try_end = 3, .handler_pc = 3, .is_finally = false }};

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xC1),
        .abi_hash = @splat(0xC2),
        .static_schema_hash = @splat(0xC3),
        .functions = &.{
            .{ .function_id = makeTestFnId(50), .param_count = 1, .reg_count = 8, .ops = &sum_ops },
            .{ .function_id = makeTestFnId(51), .param_count = 1, .reg_count = 8, .ops = &throw_ops },
            .{ .function_id = makeTestFnId(52), .param_count = 1, .reg_count = 6, .ops = &catch_ops, .handlers = &catch_handlers },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xC2)));
    defer mod.deinit();

    // 1. 128-frame deep recursion: sum(1..128) = 8256, exact parity with unfused
    const limits_deep = types.RequestLimits{ .semantic_fuel = 10_000, .call_depth = 140, .use_superinstructions = true };
    const r_fused = vm_eval.eval_bytecode(rt, &mod, makeTestFnId(50), &.{TypedVal.fromI32(128)}, &rt.capabilities, limits_deep);
    const r_unfused = vm_eval.eval_bytecode(rt, &mod, makeTestFnId(50), &.{TypedVal.fromI32(128)}, &rt.capabilities, .{ .semantic_fuel = 10_000, .call_depth = 140, .use_superinstructions = false });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_fused.status);
    try std.testing.expectEqual(@as(i32, 8256), r_fused.value.asI32());
    try std.testing.expectEqual(r_unfused.fuel_consumed, r_fused.fuel_consumed);
    try std.testing.expectEqual(r_unfused.instructions_executed, r_fused.instructions_executed);

    // 2. Cross-frame exception unwind across 64 nested non-recursive frames
    const r_exc = vm_eval.eval_bytecode(rt, &mod, makeTestFnId(52), &.{TypedVal.fromI32(64)}, &rt.capabilities, limits_deep);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_exc.status);
    try std.testing.expectEqual(@as(i32, 142), r_exc.value.asI32());

    // 3. Call-depth trap parity (`r01-t-depth`)
    const d_fused = vm_eval.eval_bytecode(rt, &mod, makeTestFnId(50), &.{TypedVal.fromI32(50)}, &rt.capabilities, .{ .semantic_fuel = 10_000, .call_depth = 8, .use_superinstructions = true });
    const d_unfused = vm_eval.eval_bytecode(rt, &mod, makeTestFnId(50), &.{TypedVal.fromI32(50)}, &rt.capabilities, .{ .semantic_fuel = 10_000, .call_depth = 8, .use_superinstructions = false });
    try std.testing.expectEqual(types.OutcomeStatus.trap, d_fused.status);
    try std.testing.expectEqualStrings("r01-t-depth", d_fused.code);
    try std.testing.expectEqual(d_unfused.trap_frame_count, d_fused.trap_frame_count);
    try std.testing.expectEqual(d_unfused.fuel_consumed, d_fused.fuel_consumed);

    // 4. `--no-fuel` (`enable_fuel_metering = false`) executes with 0 fuel consumed even with semantic_fuel = 0
    const r_nofuel = vm_eval.eval_bytecode(rt, &mod, makeTestFnId(50), &.{TypedVal.fromI32(50)}, &rt.capabilities, .{
        .semantic_fuel = 0,
        .call_depth = 64,
        .use_superinstructions = true,
        .enable_fuel_metering = false,
    });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_nofuel.status);
    try std.testing.expectEqual(@as(i32, 1275), r_nofuel.value.asI32());
    try std.testing.expectEqual(@as(u64, 0), r_nofuel.fuel_consumed);
}

test "P5 Per-Call-Site VtableCallSiteIc: monomorphic hit, polymorphic miss, and hot-patch epoch invalidation" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 8192);
    defer rt.destroy();

    // fn 0: Base.m(this) -> 10
    const fn0 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 10 },
        .{ .op = .ret, .a = 1 },
    };
    // fn 1: Sub.m(this) -> 20
    const fn1 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 20 },
        .{ .op = .ret, .a = 1 },
    };
    // fn 2: driver(tid) -> obj = new_obj_dyn(tid); return obj.vtable[0]() + obj.vtable[0]()
    const fn2 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj_dyn, .dst = 1, .a = 1, .imm32 = 0 },
        .{ .op = .call_vtable, .dst = 2, .a = 1, .b = 1, .imm32 = 0 },
        .{ .op = .call_vtable, .dst = 3, .a = 1, .b = 1, .imm32 = 0 },
        .{ .op = .add_i32, .dst = 4, .a = 2, .b = 3 },
        .{ .op = .ret, .a = 4 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xD1),
        .abi_hash = @splat(0xD2),
        .static_schema_hash = @splat(0xD3),
        .type_table = &.{
            .{ .numeric_type_id = 10, .kind = .class, .vtable_fn_indices = &.{0} },
            .{ .numeric_type_id = 20, .kind = .class, .vtable_fn_indices = &.{1} },
        },
        .functions = &.{
            .{ .function_id = makeTestFnId(60), .param_count = 1, .reg_count = 3, .ops = &fn0 },
            .{ .function_id = makeTestFnId(61), .param_count = 1, .reg_count = 3, .ops = &fn1 },
            .{ .function_id = makeTestFnId(62), .param_count = 1, .reg_count = 6, .ops = &fn2 },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xD2)));
    defer mod.deinit();

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 10_000 });
    defer inst.destroy();

    try std.testing.expectEqual(@as(usize, 2), inst.call_frames.vtable_ics.len);

    // Call 1 (Sub): 2 misses (one per call site), result 40
    const r1 = inst.callFunction(makeTestFnId(62), &.{TypedVal.fromI32(20)}, .{ .semantic_fuel = 10_000 }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r1.status);
    try std.testing.expectEqual(@as(i32, 40), r1.value.asI32());
    try std.testing.expectEqual(@as(u64, 1), inst.call_frames.vtable_ics[0].misses);
    try std.testing.expectEqual(@as(u64, 0), inst.call_frames.vtable_ics[0].hits);

    // Call 2 (Sub): 2 hits!
    const r2 = inst.callFunction(makeTestFnId(62), &.{TypedVal.fromI32(20)}, .{ .semantic_fuel = 10_000 }, null);
    try std.testing.expectEqual(@as(i32, 40), r2.value.asI32());
    try std.testing.expectEqual(@as(u64, 1), inst.call_frames.vtable_ics[0].hits);
    try std.testing.expectEqual(@as(u64, 1), inst.call_frames.vtable_ics[1].hits);

    // Hot-patch invalidation bumps code_version_epoch and invalidates all per-site ICs
    inst.invalidateInlineCaches();
    try std.testing.expectEqual(@as(u64, 1), inst.call_frames.vtable_ics[0].invalidations);

    // Call 3 (Base): misses after invalidation and resolves Base.m -> 20
    const r3 = inst.callFunction(makeTestFnId(62), &.{TypedVal.fromI32(10)}, .{ .semantic_fuel = 10_000 }, null);
    try std.testing.expectEqual(@as(i32, 20), r3.value.asI32());
    try std.testing.expectEqual(@as(u64, 2), inst.call_frames.vtable_ics[0].misses);
}

test "P4 Static Reg Tags under 70 rounds of moving GC in mixed scalar/ref frames" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 8192);
    defer rt.destroy();

    // Mixed frame: creates object with scalar field, loops 70 times triggering GC + arithmetic on static scalar regs
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .new_obj, .dst = 1, .a = 2, .b = 0, .imm32 = 1 }, // 1: r1 = obj (ref)
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, // 2: r2 = acc (static i32)
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 }, // 3: r3 = i (static i32)
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 2, .imm32 = 0 }, // 4: obj.f0 = 0
        .{ .op = .fuel, .a = 2 }, // 5: loop header
        .{ .op = .lt_i32, .dst = 4, .a = 3, .b = 0 }, // 6
        .{ .op = .bool_not, .dst = 5, .a = 4 }, // 7
        .{ .op = .cond_br, .a = 5, .imm32 = 16 }, // 8
        .{ .op = .gc_safepoint }, // 9: force moving minor GC every iteration!
        .{ .op = .field_get, .dst = 6, .a = 1, .b = 0, .imm32 = 0 }, // 10
        .{ .op = .add_i32, .dst = 2, .a = 6, .b = 3 }, // 11
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 2, .imm32 = 0 }, // 12
        .{ .op = .const_i32, .dst = 7, .imm32 = 1 }, // 13
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 7 }, // 14
        .{ .op = .br, .imm32 = 5 }, // 15
        .{ .op = .field_get, .dst = 8, .a = 1, .b = 0, .imm32 = 0 }, // 16
        .{ .op = .ret, .a = 8 }, // 17
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE5),
        .abi_hash = @splat(0xE6),
        .static_schema_hash = @splat(0xE7),
        .functions = &.{.{ .function_id = makeTestFnId(70), .param_count = 1, .reg_count = 10, .ops = &ops }},
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xE6)));
    defer mod.deinit();

    // Verify mixed frame (`!is_pure_scalar_frame`) STILL gets static scalar tags on r2, r3!
    try std.testing.expect(!mod.functions[0].predecoded.is_pure_scalar_frame);
    try std.testing.expect(mod.functions[0].predecoded.is_static_scalar.isSet(2));
    try std.testing.expect(mod.functions[0].predecoded.is_static_scalar.isSet(3));

    const r = vm_eval.eval_bytecode(rt, &mod, makeTestFnId(70), &.{TypedVal.fromI32(70)}, &rt.capabilities, .{ .semantic_fuel = 10_000 });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r.status);
    // sum(0..69) = 2415
    try std.testing.expectEqual(@as(i32, 2415), r.value.asI32());
}

test "P6 PackedArrayKind (1..11): all scalar widths, canonical NaN, resizePayload + moving GC, Span BorrowConflict, strict isPackedByteArray == 1, and VM fused/unfused parity" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 16384);
    defer rt.destroy();

    // 1. Verify ALL 11 kinds allocate zero GC edges/scalars, strict isPackedByteArray == 1,
    //    signed/unsigned/bool/f32/f64 round-trip, canonical NaN, resizePayload growth + moving GC, and Span BorrowConflict.
    for (1..12) |k_usize| {
        const k: u32 = @intCast(k_usize);
        const arr_slot: ?*gc_mod.GcObject = try rt.allocPackedArray(k, 0, 2);
        try std.testing.expectEqual(@as(usize, 0), arr_slot.?.edges.len);
        try std.testing.expectEqual(@as(usize, 0), arr_slot.?.scalars.len);
        try std.testing.expectEqual(k == 1, rt_mod.R06Runtime.isPackedByteArray(arr_slot.?));
        try std.testing.expect(rt_mod.R06Runtime.isPackedScalarArray(arr_slot.?));

        var pin = [_]gc_mod.RootSlot{.{ .kind = .live_ref, .ptr = arr_slot }};
        var rf = gc_mod.RootFrame{ .slots = &pin };
        rt.gc.pushRootFrame(&rf);
        defer rt.gc.popRootFrame(&rf);

        // Push 40 elements (triggers multiple resizePayload doublings + detached_bytes)
        for (0..40) |idx| {
            const v: rt_mod.TsfgVal = switch (k) {
                1 => rt_mod.TsfgVal.fromU32(@intCast(idx * 5)),
                2 => rt_mod.TsfgVal.fromI32(@as(i32, @intCast(idx)) - 20),
                3 => rt_mod.TsfgVal.fromBool((idx & 1) != 0),
                4 => rt_mod.TsfgVal.fromI32(@as(i32, @intCast(idx)) * -300),
                5 => rt_mod.TsfgVal.fromU32(@as(u32, @intCast(idx)) * 1000),
                6 => rt_mod.TsfgVal.fromI32(@as(i32, @intCast(idx)) * -100_000),
                7 => rt_mod.TsfgVal.fromU32(0x8000_0000 +% @as(u32, @intCast(idx))),
                8 => if (idx == 1) rt_mod.TsfgVal.fromF32Bits(0x7FC0_1234) else rt_mod.TsfgVal.fromF32Bits(@bitCast(@as(f32, @floatFromInt(idx)) * 0.25)),
                9 => rt_mod.TsfgVal.fromI64(@as(i64, @intCast(idx)) * -1_000_000_000_000),
                10 => rt_mod.TsfgVal.fromU64(0xFFFF_0000_0000_0000 +% @as(u64, idx)),
                11 => if (idx == 1) rt_mod.TsfgVal.fromF64Bits(0x7FF8_0000_0000_1234) else rt_mod.TsfgVal.fromF64Bits(@bitCast(@as(f64, @floatFromInt(idx)) * 0.125)),
                else => unreachable,
            };
            _ = try rt.arrayPush(&pin[0].ptr, v);
        }
        try rt.gc.collectMinor();
        const arr = pin[0].ptr.?;
        try std.testing.expectEqual(@as(u32, 40), rt_mod.R06Runtime.arrayLen(arr));

        // Verify values & canonical NaN after resizePayload + moving GC
        const g1 = try rt_mod.R06Runtime.arrayGet(arr, 1);
        const g39 = try rt_mod.R06Runtime.arrayGet(arr, 39);
        switch (k) {
            1 => { try std.testing.expectEqual(@as(u32, 5), g1.asU32()); try std.testing.expectEqual(@as(u32, 195), g39.asU32()); },
            2 => { try std.testing.expectEqual(@as(i32, -19), g1.asI32()); try std.testing.expectEqual(@as(i32, 19), g39.asI32()); },
            3 => { try std.testing.expectEqual(@as(u64, 1), g1.payload); try std.testing.expectEqual(@as(u64, 1), g39.payload); },
            4 => { try std.testing.expectEqual(@as(i32, -300), g1.asI32()); try std.testing.expectEqual(@as(i32, -11700), g39.asI32()); },
            5 => { try std.testing.expectEqual(@as(u32, 1000), g1.asU32()); try std.testing.expectEqual(@as(u32, 39000), g39.asU32()); },
            6 => { try std.testing.expectEqual(@as(i32, -100_000), g1.asI32()); try std.testing.expectEqual(@as(i32, -3_900_000), g39.asI32()); },
            7 => { try std.testing.expectEqual(@as(u32, 0x8000_0001), g1.asU32()); try std.testing.expectEqual(@as(u32, 0x8000_0027), g39.asU32()); },
            8 => { try std.testing.expectEqual(@as(u64, types.CANON_NAN_F32), g1.payload); try std.testing.expectEqual(@as(f32, 9.75), g39.asF32()); },
            9 => { try std.testing.expectEqual(@as(i64, -1_000_000_000_000), g1.asI64()); try std.testing.expectEqual(@as(i64, -39_000_000_000_000), g39.asI64()); },
            10 => { try std.testing.expectEqual(@as(u64, 0xFFFF_0000_0000_0001), g1.payload); try std.testing.expectEqual(@as(u64, 0xFFFF_0000_0000_0027), g39.payload); },
            11 => { try std.testing.expectEqual(@as(u64, types.CANON_NAN_F64), g1.payload); try std.testing.expectEqual(@as(f64, 4.875), g39.asF64()); },
            else => unreachable,
        }

        // Verify Span<T> read/write & BorrowConflict on push while borrowed
        const sp = try rt.allocSpan(&pin[0].ptr, 2, 10, true);
        try std.testing.expectError(error.BorrowConflict, rt.arrayPush(&pin[0].ptr, rt_mod.TsfgVal.fromI32(0)));
        const sp_v0 = try rt_mod.R06Runtime.spanGet(sp, 0);
        const arr_v2 = try rt_mod.R06Runtime.arrayGet(pin[0].ptr.?, 2);
        try std.testing.expectEqual(arr_v2.payload, sp_v0.payload);
        rt_mod.R06Runtime.spanRelease(sp);
        _ = try rt.arrayPop(pin[0].ptr.?);
        try std.testing.expectEqual(@as(u32, 39), rt_mod.R06Runtime.arrayLen(pin[0].ptr.?));
    }

    // 2. VM bytecode OP_ARRAY_NEW imm32 = 6 (i32) & imm32 = 3 (bool) + Span<i32> fused === unfused
    const vm_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = -42 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 100 },
        .{ .op = .array_new, .dst = 2, .a = 0, .b = 2, .imm32 = 6 }, // packed i32[2]
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 2 },
        .{ .op = .span_mut_new, .dst = 5, .a = 2, .b = 3, .imm32 = 4 },
        .{ .op = .const_i32, .dst = 6, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 7, .imm32 = 999 },
        .{ .op = .span_set, .dst = 7, .a = 5, .b = 6 },
        .{ .op = .array_get, .dst = 8, .a = 5, .b = 3 }, // -42
        .{ .op = .array_get, .dst = 9, .a = 2, .b = 6 }, // 999
        .{ .op = .add_i32, .dst = 10, .a = 8, .b = 9 }, // 957
        .{ .op = .ret, .a = 10 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xF1),
        .abi_hash = @splat(0xF2),
        .static_schema_hash = @splat(0xF3),
        .functions = &.{.{ .function_id = makeTestFnId(80), .param_count = 0, .reg_count = 12, .ops = &vm_ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();

    const rf_res = vm_eval.eval_bytecode(rt, &mod, makeTestFnId(80), &.{}, &rt.capabilities, .{ .use_superinstructions = true });
    const ru_res = vm_eval.eval_bytecode(rt, &mod, makeTestFnId(80), &.{}, &rt.capabilities, .{ .use_superinstructions = false });
    try std.testing.expectEqual(types.OutcomeStatus.ok, rf_res.status);
    try std.testing.expectEqual(@as(i32, 957), rf_res.value.asI32());
    try std.testing.expectEqual(ru_res.value.asI32(), rf_res.value.asI32());
    try std.testing.expectEqual(ru_res.fuel_consumed, rf_res.fuel_consumed);
}

