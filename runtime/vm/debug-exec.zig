// SPDX-License-Identifier: MIT
// VM DebugHook unfused stepping loop, trap/abort backtrace capture, and traced call entrypoints.

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const Op = types.Op;
const TypedVal = types.TypedVal;
const DebugHook = types.DebugHook;
const DebugPauseEvent = types.DebugPauseEvent;
const DebugLocalSnapshot = types.DebugLocalSnapshot;
const RequestLimits = types.RequestLimits;
const ExecutionOutcome = types.ExecutionOutcome;

pub fn finishCallOutcome(
    self: *VmInstance,
    rv: TypedVal,
    gc_delta: ?u64,
    out_str_utf8: ?*std.ArrayList(u8),
) ExecutionOutcome {
    if (self.failed) {
        var out = self.fail_outcome;
        if (gc_delta) |d| out.gc_alloc_delta = d;
        return out;
    }
    if (self.exc_active) {
        var out = ExecutionOutcome{
            .status = .managed_exception,
            .value = self.exc_val,
            .code = "r01-e-uncaught",
            .fuel_remaining = self.fuel,
            .fuel_consumed = self.fuel_consumed,
            .instructions_executed = self.phys_ops,
        };
        if (gc_delta) |d| out.gc_alloc_delta = d;
        return out;
    }
    if (rv.tag == .string) {
        if (out_str_utf8) |dst_buf| {
            if (VmInstance.getStringObj(rv)) |sobj| {
                const utf8 = rt_mod.stringToLossyUtf8Alloc(self.rt.allocator, sobj) catch null;
                if (utf8) |u8s| {
                    defer self.rt.allocator.free(u8s);
                    dst_buf.appendSlice(self.rt.allocator, u8s) catch {};
                }
            }
        }
    }
    var out = ExecutionOutcome{
        .status = .ok,
        .value = rv,
        .fuel_remaining = self.fuel,
        .fuel_consumed = self.fuel_consumed,
        .instructions_executed = self.phys_ops,
    };
    if (gc_delta) |d| out.gc_alloc_delta = d;
    return out;
}

inline fn fnIdEq4(a: *const [32]u8, b: *const [32]u8) bool {
    const wa: *align(1) const [4]u64 = @ptrCast(a);
    const wb: *align(1) const [4]u64 = @ptrCast(b);
    return wa[0] == wb[0] and wa[1] == wb[1] and wa[2] == wb[2] and wa[3] == wb[3];
}

pub fn callFunction(
    self: *VmInstance,
    function_id: [32]u8,
    arguments: []const TypedVal,
    limits: RequestLimits,
    out_str_utf8: ?*std.ArrayList(u8),
) ExecutionOutcome {
    const fn_idx: u32 = if (self.last_call_fn_idx != 0xFFFF_FFFF and fnIdEq4(&self.last_call_fid, &function_id))
        self.last_call_fn_idx
    else blk: {
        const found = self.mod.findFunctionIndex(function_id) orelse {
            return .{ .status = .invalid_request, .code = "r05-request-function", .fuel_remaining = limits.semantic_fuel };
        };
        self.last_call_fid = function_id;
        self.last_call_fn_idx = found;
        break :blk found;
    };
    const func = &self.mod.functions[fn_idx];
    if (arguments.len != func.param_count) {
        return .{ .status = .invalid_request, .code = "r05-request-arity", .fuel_remaining = limits.semantic_fuel };
    }
    if (func.predecoded.has_tile_program and
        self.depth == 0 and
        !self.failed and
        !self.exc_active and
        limits.use_superinstructions and
        limits.enable_tile_simd and
        limits.debug_hook == null and
        limits.pgo_profiler == null and
        self.hot_dispatch_hook == null and
        self.total_hot_patches == 0 and
        (fn_idx >= self.hot_slots.len or self.hot_slots[fn_idx].current.tier == .base_bytecode) and
        !self.rt.trace.enabled)
    {
        const prog0 = &func.predecoded.tile_programs[0];
        if (interp.dispatch_tile_simd.resolveTileEntryChunk(self, prog0, arguments)) |chunk| {
            if (prog0.is_integrate_2d_f32 and prog0.int2d_scalar_reg < arguments.len and arguments[prog0.int2d_scalar_reg].tag == .f32) {
                const count = chunk.rowCount();
                const needed_fuel: u64 = @as(u64, prog0.entry_fuel_cost) + @as(u64, count) + 1;
                const phys_cost: u64 = func.predecoded.fused_blocks[0].phys_cost;
                if ((!limits.enable_fuel_metering or limits.semantic_fuel >= needed_fuel) and phys_cost <= limits.physical_instructions) {
                    if (interp.dispatch_tile_simd.tryExecIntegrate2dFast(chunk, prog0, arguments[prog0.int2d_scalar_reg].asF32())) {
                        const rem_fuel: u64 = if (limits.enable_fuel_metering) limits.semantic_fuel - needed_fuel else limits.semantic_fuel;
                        const used_fuel: u64 = if (limits.enable_fuel_metering) needed_fuel else 0;
                        if (limits.enable_fuel_metering) self.rt.total_fuel_consumed +|= needed_fuel;
                        self.fuel = rem_fuel;
                        self.fuel_consumed = used_fuel;
                        self.phys_ops = phys_cost;
                        return .{
                            .status = .ok,
                            .value = TypedVal.undef(),
                            .fuel_remaining = rem_fuel,
                            .fuel_consumed = used_fuel,
                            .instructions_executed = phys_cost,
                            .gc_alloc_delta = 0,
                        };
                    }
                }
            } else if (chunk.rowCount() >= interp.dispatch_tile_simd.SHORT_CHUNK_THRESHOLD) {
                var tile_ret = TypedVal.undef();
                var rem_fuel: u64 = limits.semantic_fuel;
                var used_fuel: u64 = 0;
                var used_phys: u64 = 0;
                if (interp.dispatch_tile_simd.tryExecTileFunctionEntryWithLimits(
                    self,
                    func,
                    prog0,
                    chunk,
                    arguments,
                    limits.semantic_fuel,
                    limits.physical_instructions,
                    limits.enable_fuel_metering,
                    &rem_fuel,
                    &used_fuel,
                    &used_phys,
                    &tile_ret,
                )) {
                    self.fuel = rem_fuel;
                    self.fuel_consumed = used_fuel;
                    self.phys_ops = used_phys;
                    return .{
                        .status = .ok,
                        .value = tile_ret,
                        .fuel_remaining = rem_fuel,
                        .fuel_consumed = used_fuel,
                        .instructions_executed = used_phys,
                        .gc_alloc_delta = 0,
                    };
                }
            }
        }
    }
    self.resetRequestBudget(limits);
    const t0 = self.rt.trace.beginScope("vm", "vm_call");
    defer self.rt.trace.endScope(t0, "vm", "vm_call", @intCast(fn_idx));

    const gc_before = self.rt.gc.next_id;
    const rv = self.execFunction(fn_idx, arguments);
    const gc_delta = self.rt.gc.next_id -| gc_before;
    return finishCallOutcome(self, rv, gc_delta, out_str_utf8);
}

/// Re-entrant VM invocation preserving active `depth`, `call_stack`, `fuel`, `fuel_consumed`,
/// `phys_ops`, and `limits` when already inside an outer VM frame (`VM -> Native Hot Cell -> VM`).
pub fn callFunctionReentrant(
    self: *VmInstance,
    function_id: [32]u8,
    arguments: []const TypedVal,
    limits: RequestLimits,
    out_str_utf8: ?*std.ArrayList(u8),
) ExecutionOutcome {
    if (self.depth == 0) {
        return callFunction(self, function_id, arguments, limits, out_str_utf8);
    }
    const fn_idx = self.mod.findFunctionIndex(function_id) orelse {
        return .{ .status = .invalid_request, .code = "r05-request-function", .fuel_remaining = self.fuel };
    };
    if (arguments.len != self.mod.functions[fn_idx].param_count) {
        return .{ .status = .invalid_request, .code = "r05-request-arity", .fuel_remaining = self.fuel };
    }
    const saved_failed = self.failed;
    const saved_fail_outcome = self.fail_outcome;
    const saved_exc_active = self.exc_active;
    const saved_exc_val = self.exc_val;
    const saved_base_stack = self.base_call_stack_len;
    self.base_call_stack_len = self.call_stack_len;
    self.failed = false;
    self.fail_outcome = .{ .status = .ok };
    self.exc_active = false;
    self.exc_val = TypedVal.undef();
    defer {
        self.base_call_stack_len = saved_base_stack;
        self.failed = saved_failed;
        self.fail_outcome = saved_fail_outcome;
        self.exc_active = saved_exc_active;
        self.exc_val = saved_exc_val;
    }

    const t0 = self.rt.trace.beginScope("vm", "vm_call_reentrant");
    defer self.rt.trace.endScope(t0, "vm", "vm_call_reentrant", @intCast(fn_idx));

    const rv = self.execFunction(fn_idx, arguments);
    return finishCallOutcome(self, rv, null, out_str_utf8);
}

/// Re-entrant invocation of a function inside a specific `VerifiedModule` (e.g. a dynamic
/// `patch_bytecode` closure cell invoked from `patch_native` via `tsfg_rt_call_hot`), sharing
/// `self.globals`, `self.rt.gc`, `self.hot_dispatch_hook`, and `self.hot_slots` on ONE VM.
pub fn callFunctionInModuleReentrant(
    self: *VmInstance,
    target_mod: *const bc.VerifiedModule,
    target_fn_idx: u32,
    arguments: []const TypedVal,
    limits: RequestLimits,
    out_str_utf8: ?*std.ArrayList(u8),
) ExecutionOutcome {
    if (target_fn_idx >= target_mod.functions.len) {
        return .{
            .status = .invalid_request,
            .code = "r05-request-function",
            .fuel_remaining = if (self.depth == 0) limits.semantic_fuel else self.fuel,
        };
    }
    if (arguments.len != target_mod.functions[target_fn_idx].param_count) {
        return .{
            .status = .invalid_request,
            .code = "r05-request-arity",
            .fuel_remaining = if (self.depth == 0) limits.semantic_fuel else self.fuel,
        };
    }
    const was_reentrant = self.depth > 0;
    const saved_failed = self.failed;
    const saved_fail_outcome = self.fail_outcome;
    const saved_exc_active = self.exc_active;
    const saved_exc_val = self.exc_val;
    const saved_base_stack = self.base_call_stack_len;
    if (!was_reentrant) {
        self.base_call_stack_len = 0;
        self.resetRequestBudget(limits);
    } else {
        self.base_call_stack_len = self.call_stack_len;
        self.failed = false;
        self.fail_outcome = .{ .status = .ok };
        self.exc_active = false;
        self.exc_val = TypedVal.undef();
    }
    defer if (was_reentrant) {
        self.base_call_stack_len = saved_base_stack;
        self.failed = saved_failed;
        self.fail_outcome = saved_fail_outcome;
        self.exc_active = saved_exc_active;
        self.exc_val = saved_exc_val;
    };

    const t0 = self.rt.trace.beginScope("vm", "vm_call_mod_reentrant");
    defer self.rt.trace.endScope(t0, "vm", "vm_call_mod_reentrant", @intCast(target_fn_idx));

    const rv = self.execFunctionInModule(target_mod, target_fn_idx, arguments);
    return finishCallOutcome(self, rv, null, out_str_utf8);
}

pub fn captureTrapFrames(self: *const VmInstance, outcome: *ExecutionOutcome) void {
    var count: usize = 0;
    const max_f = outcome.trap_frames.len;
    const base = @min(self.base_call_stack_len, self.call_stack_len);
    const top_pushed = self.cur_frame_pushed and self.call_stack_len > base;
    if (self.cur_fn_idx != 0xFFFF_FFFF and count < max_f) {
        const top_mod = if (top_pushed and self.call_stack_mods[self.call_stack_len - 1] != null)
            self.call_stack_mods[self.call_stack_len - 1]
        else
            (self.cur_mod orelse self.mod);
        outcome.trap_frames[count] = .{
            .fn_idx = self.cur_fn_idx,
            .pc = self.cur_pc,
            .mod = top_mod,
        };
        count += 1;
    }
    var idx: usize = if (top_pushed) self.call_stack_len - 1 else self.call_stack_len;
    while (idx > base and count < max_f) {
        idx -= 1;
        outcome.trap_frames[count] = .{
            .fn_idx = self.call_stack[idx],
            .pc = self.call_stack_pcs[idx],
            .mod = self.call_stack_mods[idx] orelse self.mod,
        };
        count += 1;
    }
    outcome.trap_frame_count = @intCast(count);
}

pub fn setTrap(self: *VmInstance, code: []const u8, rule: []const u8, span: bc.SourceSpan) void {
    if (!self.failed) {
        self.failed = true;
        self.fail_outcome = .{
            .status = .trap,
            .code = code,
            .rule_id = rule,
            .source_start = span.start,
            .source_end = span.end,
            .fail_pc = self.cur_pc,
            .fail_fn_idx = self.cur_fn_idx,
            .fuel_remaining = self.fuel,
            .fuel_consumed = self.fuel_consumed,
            .instructions_executed = self.phys_ops,
        };
        captureTrapFrames(self, &self.fail_outcome);
    }
}

pub fn setAbort(self: *VmInstance, code: []const u8, span: bc.SourceSpan) void {
    if (!self.failed) {
        self.failed = true;
        self.fail_outcome = .{
            .status = .execution_abort,
            .code = code,
            .source_start = span.start,
            .source_end = span.end,
            .fail_pc = self.cur_pc,
            .fail_fn_idx = self.cur_fn_idx,
            .fuel_remaining = self.fuel,
            .fuel_consumed = self.fuel_consumed,
            .instructions_executed = self.phys_ops,
        };
        captureTrapFrames(self, &self.fail_outcome);
    }
}

pub fn recordDebugPause(
    self: *VmInstance,
    hook: *DebugHook,
    fn_idx: u32,
    pc: u32,
    span: bc.SourceSpan,
    frame: @import("reg-file.zig").RegFrame,
) void {
    if (hook.events.items.len >= hook.max_events) return;
    var ev = DebugPauseEvent{
        .fn_idx = fn_idx,
        .pc = pc,
        .source_start = span.start,
        .source_end = span.end,
        .call_depth = self.depth,
        .call_stack_len = @intCast(@min(self.call_stack_len, 16)),
        .call_stack = @splat(0),
        .local_count = 0,
        .locals = undefined,
    };
    for (0..ev.call_stack_len) |ci| {
        ev.call_stack[ci] = self.call_stack[ci];
    }
    var lcnt: u8 = 0;
    const reg_file_mod = @import("reg-file.zig");
    for (0..frame.len) |ri| {
        if (lcnt >= 16) break;
        const tag = frame.tags[ri];
        if (tag != .@"undefined") {
            const raw = frame.scalars[ri];
            var snap = DebugLocalSnapshot{
                .reg = @intCast(ri),
                .tag = tag,
                .i32_val = 0,
                .payload = 0,
            };
            if (reg_file_mod.isWideVecTag(tag) and reg_file_mod.isInlineVregRaw(raw)) {
                snap.payload = raw;
                if (frame.vreg_file) |vf| {
                    const abs = reg_file_mod.inlineVregAbsIdx(raw);
                    const n = reg_file_mod.vregSlotCountForTag(tag);
                    if (abs + n <= vf.vregs.len) {
                        var k: usize = 0;
                        while (k < n) : (k += 1) snap.vec_data[k] = vf.vregs[abs + k];
                        snap.has_vec_data = true;
                    }
                }
            } else {
                const pay = frame.toTypedVal(@intCast(ri)).payload;
                snap.i32_val = @bitCast(@as(u32, @truncate(pay)));
                snap.payload = pay;
            }
            ev.locals[lcnt] = snap;
            lcnt += 1;
        }
    }
    ev.local_count = lcnt;
    hook.events.append(self.rt.allocator, ev) catch {};
}

/// Seamless DebugHook unfused 1:1 slow-path execution loop (keeps hot dispatch free of debug branches).
pub fn execUnfusedDebug(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    func: *const bc.VerifiedFunction,
    fn_idx: u32,
    fctx: *@import("dispatch-fast.zig").FrameExecCtx,
    dbg: *DebugHook,
) TypedVal {
    const TrapCtx = @import("dispatch-fast.zig").TrapCtx;
    const ops = func.predecoded.unfused_stream;
    const active_handlers = func.handlers;
    var pc: usize = 0;

    while (pc < ops.len) {
        if (self.failed) return TypedVal.undef();
        self.cur_pc = @intCast(pc);
        const ins = ops[pc];
        const dbg_span = func.cold_spans[pc];
        if (dbg.matches(fn_idx, @intCast(pc), dbg_span)) {
            recordDebugPause(self, dbg, fn_idx, @intCast(pc), dbg_span, fctx.frame);
        }
        const phys_cost: u64 = ins.phys_cost;
        if (self.phys_ops + phys_cost > self.limits.physical_instructions) {
            self.setAbort("r05-execution-abort-budget", func.predecoded.spanAt(false, pc, 0));
            return TypedVal.undef();
        }
        const op_e: Op = @enumFromInt(ins.op);
        const tctx = TrapCtx{
            .func = func,
            .use_fused = false,
            .blk_start = pc,
            .blk_base_phys = self.phys_ops,
            .cur_pc = pc,
        };
        switch (self.execBaseOp(active_mod, func, false, active_handlers, fctx, ins, op_e, tctx, 1)) {
            .next => {
                self.phys_ops += 1;
                pc += 1;
            },
            .jump => |tgt| {
                self.phys_ops += 1;
                pc = tgt;
            },
            .deopt_unfused => |tgt| {
                self.phys_ops += 1;
                pc = tgt;
            },
            .call_continue => |next_pc| {
                pc = next_pc;
            },
            .ret => |rv| return rv,
        }
    }

    return TypedVal.undef();
}
