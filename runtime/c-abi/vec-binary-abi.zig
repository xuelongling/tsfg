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
const TsfgArenaMark = c_eng.TsfgArenaMark;
const TsfgScratchSpan = c_eng.TsfgScratchSpan;
const TsfgEngineStats = c_eng.TsfgEngineStats;
const unwrapEngine = c_eng.unwrapEngine;
const TRAP_NONE = c_eng.TRAP_NONE;
const TRAP_BOUNDS = c_eng.TRAP_BOUNDS;
const TRAP_SPAN_EXPIRED = c_eng.TRAP_SPAN_EXPIRED;
const TRAP_SPAN_READONLY = c_eng.TRAP_SPAN_READONLY;
const TRAP_OOM = c_eng.TRAP_OOM;
const TRAP_INVALID_HANDLE = c_eng.TRAP_INVALID_HANDLE;
const TRAP_INVALID_UTF8 = c_eng.TRAP_INVALID_UTF8;

fn mapRuntimeErrToTrap(err: anyerror) i32 {
    return switch (err) {
        error.ArenaOverflow, error.OutOfMemory => TRAP_OOM,
        error.IndexOutOfBounds => TRAP_BOUNDS,
        error.SpanExpired => TRAP_SPAN_EXPIRED,
        error.SpanReadOnly => TRAP_SPAN_READONLY,
        error.InvalidUtf8 => TRAP_INVALID_UTF8,
        else => TRAP_INVALID_HANDLE,
    };
}

pub fn gcAllocCount(handle: ?*anyopaque) u64 {
    const eng = unwrapEngine(handle) orelse return 0;
    return eng.rt.gc.next_id;
}

pub fn getStats(handle: ?*anyopaque, out_stats: ?*TsfgEngineStats) bool {
    const dst = out_stats orelse return false;
    dst.* = .{};
    const eng = unwrapEngine(handle) orelse return false;
    eng.rt.gc.flushAotNurseryAccounting();
    dst.gc_alloc_count = eng.rt.gc.next_id -| 1;
    dst.gc_heap_bytes = eng.rt.gc.stats.live_bytes;
    dst.gc_collection_count = eng.rt.gc.stats.minor_collections + eng.rt.gc.stats.major_collections;
    dst.scratch_peak_bytes = eng.rt.arena.peakBytes();
    dst.loaded_module_count = eng.loaded_module_count +| @as(u32, @intCast(eng.vm_modules.items.len));
    dst.total_fuel_consumed = eng.rt.total_fuel_consumed;
    return true;
}

pub fn exportProfileJson(handle: ?*anyopaque, out_json_ptr: ?*?[*]u8, out_json_len: ?*usize) i32 {
    const eng = unwrapEngine(handle) orelse return -1;
    const dst_ptr = out_json_ptr orelse return -1;
    const raw = eng.exportChromeTraceJsonAlloc(eng.allocator) catch return -2;
    defer eng.allocator.free(raw);
    const nul_buf = eng.allocator.alloc(u8, raw.len + 1) catch return -2;
    if (raw.len > 0) @memcpy(nul_buf[0..raw.len], raw);
    nul_buf[raw.len] = 0;
    eng.owned_c_buffers.put(eng.allocator, @intFromPtr(nul_buf.ptr), nul_buf.len) catch {
        eng.allocator.free(nul_buf);
        return -2;
    };
    dst_ptr.* = nul_buf.ptr;
    if (out_json_len) |lp| lp.* = raw.len;
    return 0;
}

pub fn freeBuffer(handle: ?*anyopaque, ptr: ?*anyopaque, len: usize) void {
    const eng = unwrapEngine(handle) orelse return;
    const raw = ptr orelse return;
    const addr = @intFromPtr(raw);
    if (eng.owned_c_buffers.fetchRemove(addr)) |kv| {
        const p: [*]u8 = @ptrFromInt(kv.key);
        eng.allocator.free(p[0..kv.value]);
        return;
    }
    if (len > 0) {
        const p: [*]u8 = @ptrCast(raw);
        eng.allocator.free(p[0..len]);
    }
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

pub fn vec4Pack(handle: ?*anyopaque, x: f32, y: f32, z: f32, w: f32) u64 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    return eng.rt.vec_store.storeVec4(.{
        .x = vec_math.canonF32(x),
        .y = vec_math.canonF32(y),
        .z = vec_math.canonF32(z),
        .w = vec_math.canonF32(w),
    }) catch |err| {
        eng.aot.setTrap(mapRuntimeErrToTrap(err));
        return 0;
    };
}

pub fn vec4Unpack(handle: ?*anyopaque, expected_tag: u32, actual_tag: u32, payload: u64, out_xyzw: ?[*]f32) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const dst = out_xyzw orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    if (actual_tag != expected_tag) {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    }
    const v4 = eng.rt.vec_store.loadVec4(payload) catch |err| {
        eng.aot.setTrap(mapRuntimeErrToTrap(err));
        return 0;
    };
    dst[0] = v4.x;
    dst[1] = v4.y;
    dst[2] = v4.z;
    dst[3] = v4.w;
    return 1;
}

pub fn mat4Pack(handle: ?*anyopaque, cols_f32x16: ?[*]const f32) u64 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const src = cols_f32x16 orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const m = vec_math.Mat4f{
        .c0 = .{ .x = vec_math.canonF32(src[0]), .y = vec_math.canonF32(src[1]), .z = vec_math.canonF32(src[2]), .w = vec_math.canonF32(src[3]) },
        .c1 = .{ .x = vec_math.canonF32(src[4]), .y = vec_math.canonF32(src[5]), .z = vec_math.canonF32(src[6]), .w = vec_math.canonF32(src[7]) },
        .c2 = .{ .x = vec_math.canonF32(src[8]), .y = vec_math.canonF32(src[9]), .z = vec_math.canonF32(src[10]), .w = vec_math.canonF32(src[11]) },
        .c3 = .{ .x = vec_math.canonF32(src[12]), .y = vec_math.canonF32(src[13]), .z = vec_math.canonF32(src[14]), .w = vec_math.canonF32(src[15]) },
    };
    return eng.rt.vec_store.storeMat4(m) catch |err| {
        eng.aot.setTrap(mapRuntimeErrToTrap(err));
        return 0;
    };
}

pub fn mat4Unpack(handle: ?*anyopaque, actual_tag: u32, payload: u64, out_f32x16: ?[*]f32) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const dst = out_f32x16 orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    if (actual_tag != values.TAG_MAT4F) {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    }
    const m = eng.rt.vec_store.loadMat4(payload) catch |err| {
        eng.aot.setTrap(mapRuntimeErrToTrap(err));
        return 0;
    };
    dst[0] = m.c0.x; dst[1] = m.c0.y; dst[2] = m.c0.z; dst[3] = m.c0.w;
    dst[4] = m.c1.x; dst[5] = m.c1.y; dst[6] = m.c1.z; dst[7] = m.c1.w;
    dst[8] = m.c2.x; dst[9] = m.c2.y; dst[10] = m.c2.z; dst[11] = m.c2.w;
    dst[12] = m.c3.x; dst[13] = m.c3.y; dst[14] = m.c3.z; dst[15] = m.c3.w;
    return 1;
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

// ============================================================================
// Epoch-Guarded Value-Plane Scratch Arena (Zero GenGc Allocation)
// ============================================================================
const INVALID_ARENA_MARK = TsfgArenaMark{
    .offset = 0,
    .slot_count = 0,
    .reserved = 0,
    .mark_gen = 0,
};

const INVALID_SCRATCH_SPAN = TsfgScratchSpan{
    .slot_index = 0,
    .len = 0,
    .born_gen = 0,
    .elem_tag = 0,
    .is_mut = 0,
    .reserved = 0,
};

pub fn arenaMark(handle: ?*anyopaque) TsfgArenaMark {
    const eng = unwrapEngine(handle) orelse return INVALID_ARENA_MARK;
    if (eng.aot.trap_code != TRAP_NONE) return INVALID_ARENA_MARK;
    return eng.rt.activeArena().mark() catch {
        eng.aot.setTrap(TRAP_OOM);
        return INVALID_ARENA_MARK;
    };
}

pub fn arenaRewind(handle: ?*anyopaque, mark: TsfgArenaMark) i32 {
    const eng = unwrapEngine(handle) orelse return TRAP_INVALID_HANDLE;
    if (eng.aot.trap_code != TRAP_NONE) return eng.aot.trap_code;
    eng.rt.activeArena().rewindToMark(mark) catch |err| {
        const tc = switch (err) {
            error.SpanExpired => TRAP_SPAN_EXPIRED,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return tc;
    };
    return TRAP_NONE;
}

pub fn arenaReset(handle: ?*anyopaque) void {
    const eng = unwrapEngine(handle) orelse return;
    eng.rt.activeArena().reset();
}

pub fn arenaUsedBytes(handle: ?*anyopaque) usize {
    const eng = unwrapEngine(handle) orelse return 0;
    return eng.rt.activeArena().usedBytes();
}

pub fn arenaPeakBytes(handle: ?*anyopaque) usize {
    const eng = unwrapEngine(handle) orelse return 0;
    return eng.rt.activeArena().peakBytes();
}

pub fn arenaAllocSpan(handle: ?*anyopaque, elem_tag: u16, len: u32, is_mut: u32) TsfgScratchSpan {
    const eng = unwrapEngine(handle) orelse return INVALID_SCRATCH_SPAN;
    if (eng.aot.trap_code != TRAP_NONE) return INVALID_SCRATCH_SPAN;
    return eng.rt.activeArena().allocScratchSpan(elem_tag, len, is_mut != 0) catch |err| {
        const tc = switch (err) {
            error.ArenaOverflow, error.OutOfMemory => TRAP_OOM,
            error.InvalidHandle => TRAP_INVALID_HANDLE,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return INVALID_SCRATCH_SPAN;
    };
}

pub fn arenaSpanGet(handle: ?*anyopaque, span: TsfgScratchSpan, idx: u32) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    return eng.rt.activeArena().scratchSpanGet(span, idx) catch |err| {
        const tc = switch (err) {
            error.SpanExpired => TRAP_SPAN_EXPIRED,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.InvalidHandle => TRAP_INVALID_HANDLE,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return TsfgVal.undef();
    };
}

pub fn arenaSpanSet(handle: ?*anyopaque, span: TsfgScratchSpan, idx: u32, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    eng.rt.activeArena().scratchSpanSet(span, idx, val) catch |err| {
        const tc = switch (err) {
            error.SpanExpired => TRAP_SPAN_EXPIRED,
            error.SpanReadOnly => TRAP_SPAN_READONLY,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.InvalidHandle => TRAP_INVALID_HANDLE,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
    };
}

pub const _force_values_ref = values.TAG_SCRATCH_SPAN;
