// SPDX-License-Identifier: MIT

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const TypedVal = types.TypedVal;
const RequestLimits = types.RequestLimits;
const ExecutionOutcome = types.ExecutionOutcome;

// ============================================================================
// Sole Public `eval_bytecode` Execution Interface (Verified Modules Only!)
// ============================================================================
pub fn eval_bytecode_with_inits(
    rt: *rt_mod.R06Runtime,
    mod: *const bc.VerifiedModule,
    init_function_ids: []const [32]u8,
    function_id: [32]u8,
    arguments: []const TypedVal,
    capabilities: *rt_mod.CapabilityTable,
    limits: RequestLimits,
    out_str_utf8: ?*std.ArrayList(u8),
) ExecutionOutcome {
    const fn_idx = mod.findFunctionIndex(function_id) orelse {
        return .{ .status = .invalid_request, .code = "r05-request-function", .fuel_remaining = limits.semantic_fuel };
    };
    if (arguments.len != mod.functions[fn_idx].param_count) {
        return .{ .status = .invalid_request, .code = "r05-request-arity", .fuel_remaining = limits.semantic_fuel };
    }

    const inst = VmInstance.create(rt, mod, capabilities, limits) catch {
        return .{ .status = .execution_abort, .code = "r05-execution-abort-oom", .fuel_remaining = limits.semantic_fuel };
    };
    defer inst.destroy();

    for (init_function_ids) |init_id| {
        if (mod.findFunctionIndex(init_id)) |init_idx| {
            _ = inst.execFunction(init_idx, &.{});
            if (inst.failed) return inst.fail_outcome;
            if (inst.exc_active) {
                return .{
                    .status = .managed_exception,
                    .value = inst.exc_val,
                    .code = "r01-e-uncaught",
                    .fuel_remaining = inst.fuel,
                    .fuel_consumed = inst.fuel_consumed,
                    .instructions_executed = inst.phys_ops,
                };
            }
        }
    }

    const t0 = rt.trace.beginScope("vm", "eval_bytecode");
    defer rt.trace.endScope(t0, "vm", "eval_bytecode", @intCast(fn_idx));

    const rv = inst.execFunction(fn_idx, arguments);
    if (inst.failed) return inst.fail_outcome;
    if (inst.exc_active) {
        return .{
            .status = .managed_exception,
            .value = inst.exc_val,
            .code = "r01-e-uncaught",
            .fuel_remaining = inst.fuel,
            .fuel_consumed = inst.fuel_consumed,
            .instructions_executed = inst.phys_ops,
        };
    }
    if (rv.tag == .string) {
        if (out_str_utf8) |dst_buf| {
            if (VmInstance.getStringObj(rv)) |sobj| {
                const utf8 = rt_mod.stringToLossyUtf8Alloc(rt.allocator, sobj) catch null;
                if (utf8) |u8s| {
                    defer rt.allocator.free(u8s);
                    dst_buf.appendSlice(rt.allocator, u8s) catch {};
                }
            }
        }
    }
    return .{
        .status = .ok,
        .value = rv,
        .fuel_remaining = inst.fuel,
        .fuel_consumed = inst.fuel_consumed,
        .instructions_executed = inst.phys_ops,
    };
}

pub fn eval_bytecode_with_init(
    rt: *rt_mod.R06Runtime,
    mod: *const bc.VerifiedModule,
    init_function_id: ?[32]u8,
    function_id: [32]u8,
    arguments: []const TypedVal,
    capabilities: *rt_mod.CapabilityTable,
    limits: RequestLimits,
    out_str_utf8: ?*std.ArrayList(u8),
) ExecutionOutcome {
    if (init_function_id) |id| {
        const ids = [_][32]u8{id};
        return eval_bytecode_with_inits(rt, mod, &ids, function_id, arguments, capabilities, limits, out_str_utf8);
    }
    return eval_bytecode_with_inits(rt, mod, &.{}, function_id, arguments, capabilities, limits, out_str_utf8);
}

pub fn eval_bytecode(
    rt: *rt_mod.R06Runtime,
    mod: *const bc.VerifiedModule,
    function_id: [32]u8,
    arguments: []const TypedVal,
    capabilities: *rt_mod.CapabilityTable,
    limits: RequestLimits,
) ExecutionOutcome {
    return eval_bytecode_with_inits(rt, mod, &.{}, function_id, arguments, capabilities, limits, null);
}

// ============================================================================
// Bidirectional Cross-Tier Bridge (Native <-> VM with ABI Exception Isolation)
// ============================================================================
pub const TierBridgeContext = struct {
    rt: *rt_mod.R06Runtime,
    mod: *const bc.VerifiedModule,
    caps: *rt_mod.CapabilityTable,
    limits: RequestLimits,
};

pub const NativeCallBridge = struct {
    ctx: *anyopaque,
    invoke_fn: *const fn (ctx: *anyopaque, args: []const TypedVal) rt_mod.BoundaryResult,
};

pub fn callNativeFromVm(bridge: *const NativeCallBridge, args: []const TypedVal) rt_mod.BoundaryResult {
    return bridge.invoke_fn(bridge.ctx, args);
}

pub fn invokeVmFromNativeArgs(
    ctx: *const TierBridgeContext,
    function_id: [32]u8,
    args: []const TypedVal,
) rt_mod.BoundaryResult {
    const fn_idx = ctx.mod.findFunctionIndex(function_id) orelse {
        return .{ .status = .trap, .code = "r05-request-function" };
    };
    const expected = ctx.mod.functions[fn_idx].param_count;
    if (args.len < expected) {
        return .{ .status = .trap, .code = "r05-request-arity" };
    }
    const out = eval_bytecode(ctx.rt, ctx.mod, function_id, args[0..expected], ctx.caps, ctx.limits);
    return switch (out.status) {
        .ok => .{
            .status = .ok,
            .value_tag = @intFromEnum(out.value.tag),
            .value_payload = out.value.payload,
            .fuel_remaining = out.fuel_remaining,
        },
        .managed_exception => .{
            .status = .managed_exception,
            .value_tag = @intFromEnum(out.value.tag),
            .value_payload = out.value.payload,
            .code = out.code,
            .fuel_remaining = out.fuel_remaining,
        },
        .trap => .{
            .status = .trap,
            .code = out.code,
            .source_start = out.source_start,
            .source_end = out.source_end,
            .fuel_remaining = out.fuel_remaining,
        },
        .execution_abort, .invalid_request => .{
            .status = .execution_abort,
            .code = out.code,
            .source_start = out.source_start,
            .source_end = out.source_end,
            .fuel_remaining = out.fuel_remaining,
        },
    };
}

pub fn invokeVmFromNative(
    ctx: *const TierBridgeContext,
    function_id: [32]u8,
    arg0: i32,
    arg1: i32,
) rt_mod.BoundaryResult {
    const args = [_]TypedVal{ TypedVal.fromI32(arg0), TypedVal.fromI32(arg1) };
    const fn_idx = ctx.mod.findFunctionIndex(function_id) orelse {
        return .{ .status = .trap, .code = "r05-request-function" };
    };
    const count = @min(ctx.mod.functions[fn_idx].param_count, 2);
    return invokeVmFromNativeArgs(ctx, function_id, args[0..count]);
}

