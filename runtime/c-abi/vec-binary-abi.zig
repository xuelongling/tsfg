// SPDX-License-Identifier: MIT
// C-ABI bridge for E1 (`withScratch` / `ScratchSpan<T>` / `ReadScratchSpan<T>`)
// and E2 (value-plane SIMD math `Vec2f..Mat4f` & explicit-endian `ByteReader`/`ByteWriter`).
// Zero GenGc heap allocations; binds worker-local ValueArena automatically via `eng.rt.activeArena()`.

const core_rt = @import("../tsfg-core-runtime.zig");
const values = core_rt.values;
const vec_math = core_rt.vec_math;
const binary_codec = core_rt.binary_codec;
const c_eng = @import("engine.zig");

const TsfgVal = c_eng.TsfgVal;
const unwrapEngine = c_eng.unwrapEngine;
const TRAP_NONE = c_eng.TRAP_NONE;
const TRAP_BOUNDS = c_eng.TRAP_BOUNDS;
const TRAP_SPAN_EXPIRED = c_eng.TRAP_SPAN_EXPIRED;
const TRAP_SPAN_READONLY = c_eng.TRAP_SPAN_READONLY;
const TRAP_OOM = c_eng.TRAP_OOM;
const TRAP_INVALID_HANDLE = c_eng.TRAP_INVALID_HANDLE;

fn mapRuntimeErrToTrap(err: anyerror) i32 {
    return switch (err) {
        error.ArenaOverflow, error.OutOfMemory => TRAP_OOM,
        error.IndexOutOfBounds => TRAP_BOUNDS,
        error.SpanExpired => TRAP_SPAN_EXPIRED,
        error.SpanReadOnly => TRAP_SPAN_READONLY,
        else => TRAP_INVALID_HANDLE,
    };
}

pub fn gcAllocCount(handle: ?*anyopaque) u64 {
    const eng = unwrapEngine(handle) orelse return 0;
    return eng.rt.gc.next_id;
}

pub fn scratchMarkGen(handle: ?*anyopaque) u64 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    return eng.rt.activeArena().markGen() catch |err| {
        eng.aot.setTrap(mapRuntimeErrToTrap(err));
        return 0;
    };
}

pub fn scratchRewindGen(handle: ?*anyopaque, mark_gen: u64) i32 {
    const eng = unwrapEngine(handle) orelse return TRAP_INVALID_HANDLE;
    // Allow rewind even while a managed exception is propagating (`has_exc == true`)!
    // Only skip if an unrecoverable trap already aborted execution.
    if (eng.aot.trap_code != TRAP_NONE) return eng.aot.trap_code;
    eng.rt.activeArena().rewindToMarkGen(mark_gen) catch |err| {
        const tc = mapRuntimeErrToTrap(err);
        eng.aot.setTrap(tc);
        return tc;
    };
    return TRAP_NONE;
}

pub fn scratchAllocSpanH(handle: ?*anyopaque, elem_kind: u32, len: u32, is_mut: u32) u64 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    if (elem_kind > 255) {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    }
    return eng.rt.activeArena().allocScratchHandle(@truncate(elem_kind), len, is_mut != 0) catch |err| {
        eng.aot.setTrap(mapRuntimeErrToTrap(err));
        return 0;
    };
}

pub fn scratchAllocReadSpanH(handle: ?*anyopaque, elem_kind: u32, src_ptr: ?*const TsfgVal) u64 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    if (elem_kind > 255 or src_ptr == null) {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    }
    return binary_codec.allocReadScratchSpanFromVal(eng.rt, @truncate(elem_kind), src_ptr.?.*) catch |err| {
        eng.aot.setTrap(mapRuntimeErrToTrap(err));
        return 0;
    };
}

pub fn scratchSpanLenH(handle: ?*anyopaque, span_h: u64) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    return eng.rt.activeArena().scratchHandleLen(span_h) catch |err| {
        eng.aot.setTrap(mapRuntimeErrToTrap(err));
        return 0;
    };
}

pub fn scratchSpanGetH(handle: ?*anyopaque, span_h: u64, idx: u32, out_val: ?*TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (out_val) |o| o.* = TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return;
    const val = eng.rt.activeArena().scratchHandleGet(span_h, idx) catch |err| {
        eng.aot.setTrap(mapRuntimeErrToTrap(err));
        return;
    };
    if (out_val) |o| o.* = val;
}

pub fn scratchSpanSetH(handle: ?*anyopaque, span_h: u64, idx: u32, val_ptr: ?*const TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    const val = if (val_ptr) |vp| vp.* else TsfgVal.undef();
    eng.rt.activeArena().scratchHandleSet(span_h, idx, val) catch |err| {
        eng.aot.setTrap(mapRuntimeErrToTrap(err));
    };
}

pub fn scratchSpanBytes(handle: ?*anyopaque, span_h: u64, out_len: ?*u32) ?[*]const u8 {
    if (out_len) |lp| lp.* = 0;
    const eng = unwrapEngine(handle) orelse return null;
    const arena = eng.rt.activeArena();
    const meta = arena.validateScratchHandle(span_h) catch return null;
    if (meta.elem_kind != values.SCRATCH_ELEM_U8) return null;
    if (out_len) |lp| lp.* = meta.len;
    return arena.buf.ptr + @as(usize, meta.byte_offset);
}

pub fn scratchWriteOp(handle: ?*anyopaque, op_code: u32, span_h: u64, offset: u32, val_ptr: ?*const TsfgVal) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const val = if (val_ptr) |vp| vp.* else TsfgVal.undef();
    return binary_codec.evalScratchWriteOp(eng.rt, op_code, span_h, offset, val) catch |err| {
        eng.aot.setTrap(mapRuntimeErrToTrap(err));
        return 0;
    };
}

pub fn vecOp(handle: ?*anyopaque, op_code: u32, args_ptr: ?[*]const TsfgVal, argc: u32, out_val: ?*TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (out_val) |o| o.* = TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return;
    const args: []const TsfgVal = if (argc > 0 and args_ptr != null) args_ptr.?[0..argc] else &.{};
    const res = vec_math.evalVecOp(&eng.rt.vec_store, op_code, args) catch |err| {
        eng.aot.setTrap(mapRuntimeErrToTrap(err));
        return;
    };
    if (out_val) |o| o.* = res;
}

pub fn vecFieldGet(handle: ?*anyopaque, vec_kind: u32, field_idx: u32, vec_ptr: ?*const TsfgVal, out_val: ?*TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (out_val) |o| o.* = TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return;
    const v = if (vec_ptr) |vp| vp.* else TsfgVal.undef();
    const res = vec_math.evalVecFieldGet(&eng.rt.vec_store, vec_kind, field_idx, v) catch |err| {
        eng.aot.setTrap(mapRuntimeErrToTrap(err));
        return;
    };
    if (out_val) |o| o.* = res;
}

pub fn byteViewNew(handle: ?*anyopaque, view_ptr: ?*const TsfgVal, is_writer: u32, out_val: ?*TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (out_val) |o| o.* = TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return;
    const v = if (view_ptr) |vp| vp.* else TsfgVal.undef();
    const res = binary_codec.byteViewNew(eng.rt, v, is_writer != 0) catch |err| {
        eng.aot.setTrap(mapRuntimeErrToTrap(err));
        return;
    };
    if (out_val) |o| o.* = res;
}

pub fn byteViewRelease(handle: ?*anyopaque, cursor_ptr: ?*const TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    const c = if (cursor_ptr) |cp| cp.* else return;
    binary_codec.byteViewRelease(eng.rt, c);
}

pub fn byteOp(handle: ?*anyopaque, op_code: u32, cursor_ptr: ?*const TsfgVal, arg_ptr: ?*const TsfgVal, out_val: ?*TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (out_val) |o| o.* = TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return;
    const cursor = if (cursor_ptr) |cp| cp.* else TsfgVal.undef();
    const arg = if (arg_ptr) |ap| ap.* else TsfgVal.undef();
    const res = binary_codec.evalByteOp(eng.rt, op_code, cursor, arg) catch |err| {
        eng.aot.setTrap(mapRuntimeErrToTrap(err));
        return;
    };
    if (out_val) |o| o.* = res;
}

pub const _force_values_ref = values.TAG_SCRATCH_SPAN;
