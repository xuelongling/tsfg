// SPDX-License-Identifier: MIT

const std = @import("std");
const gc = @import("../gen-gc.zig");
const vm = @import("../tsfg-vm.zig");
const core_rt = @import("../tsfg-core-runtime.zig");
const platform = @import("../tsfg-platform.zig");
const numeric_ops = @import("../core/numeric-ops.zig");
const engine = @import("engine.zig");

const TsfgVal = engine.TsfgVal;
const TsfgStringView = engine.TsfgStringView;
const TRAP_NONE = engine.TRAP_NONE;
const TRAP_DIVIDE_ZERO = engine.TRAP_DIVIDE_ZERO;
const TRAP_BOUNDS = engine.TRAP_BOUNDS;
const TRAP_BORROW_CONFLICT = engine.TRAP_BORROW_CONFLICT;
const TRAP_SPAN_EXPIRED = engine.TRAP_SPAN_EXPIRED;
const TRAP_SPAN_READONLY = engine.TRAP_SPAN_READONLY;
const TRAP_TDZ = engine.TRAP_TDZ;
const TRAP_OOM = engine.TRAP_OOM;
const TRAP_INVALID_HANDLE = engine.TRAP_INVALID_HANDLE;
const TRAP_REMAINDER_ZERO = engine.TRAP_REMAINDER_ZERO;
const TRAP_SHIFT_COUNT = engine.TRAP_SHIFT_COUNT;
const TRAP_INVALID_UTF8 = engine.TRAP_INVALID_UTF8;
const unwrapEngine = engine.unwrapEngine;
const unwrapObj = engine.unwrapObj;

pub fn alloc_array(handle: ?*anyopaque, initial_len: u32) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const arr = eng.rt.allocArray(initial_len, initial_len) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return arr;
}

pub fn array_len(arr_raw: ?*anyopaque) u32 {
    const arr = unwrapObj(arr_raw) orelse return 0;
    if (arr.kind == .array_backing) return core_rt.R06Runtime.arrayLen(arr);
    if (arr.kind == .span_obj) return core_rt.R06Runtime.spanLen(arr) catch 0;
    return 0;
}

pub fn array_get(handle: ?*anyopaque, arr_raw: ?*anyopaque, idx: u32) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    const arr = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
    if (arr.kind == .span_obj) {
        return core_rt.R06Runtime.spanGet(arr, idx) catch |err| {
            const tc = switch (err) {
                error.SpanExpired => TRAP_SPAN_EXPIRED,
                error.IndexOutOfBounds => TRAP_BOUNDS,
                else => TRAP_INVALID_HANDLE,
            };
            eng.aot.setTrap(tc);
            return TsfgVal.undef();
        };
    }
    return core_rt.R06Runtime.arrayGet(arr, idx) catch |err| {
        const tc = switch (err) {
            error.IndexOutOfBounds => TRAP_BOUNDS,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return TsfgVal.undef();
    };
}

pub fn array_set(handle: ?*anyopaque, arr_raw: ?*anyopaque, idx: u32, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var arr_slot: ?*gc.GcObject = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    if (arr_slot.?.kind == .span_obj) {
        eng.rt.spanSet(arr_slot.?, idx, val) catch |err| {
            const tc = switch (err) {
                error.SpanExpired => TRAP_SPAN_EXPIRED,
                error.SpanReadOnly => TRAP_SPAN_READONLY,
                error.IndexOutOfBounds => TRAP_BOUNDS,
                error.OutOfMemory => TRAP_OOM,
                else => TRAP_INVALID_HANDLE,
            };
            eng.aot.setTrap(tc);
        };
        return;
    }
    eng.rt.arraySet(&arr_slot, idx, val) catch |err| {
        const tc = switch (err) {
            error.BorrowConflict => TRAP_BORROW_CONFLICT,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
    };
}

pub fn array_push(handle: ?*anyopaque, arr_raw: ?*anyopaque, val: TsfgVal) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    var arr_slot: ?*gc.GcObject = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return eng.rt.arrayPush(&arr_slot, val) catch |err| {
        const tc = switch (err) {
            error.BorrowConflict => TRAP_BORROW_CONFLICT,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return 0;
    };
}

pub fn array_pop(handle: ?*anyopaque, arr_raw: ?*anyopaque) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    const arr = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
    return eng.rt.arrayPop(arr) catch |err| {
        const tc = switch (err) {
            error.BorrowConflict => TRAP_BORROW_CONFLICT,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return TsfgVal.undef();
    };
}

pub fn array_resize(handle: ?*anyopaque, arr_raw: ?*anyopaque, new_len: u32) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var arr_slot: ?*gc.GcObject = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.arrayResize(&arr_slot, new_len, null) catch |err| {
        const tc = switch (err) {
            error.BorrowConflict => TRAP_BORROW_CONFLICT,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
    };
}

// ----------------------------------------------------------------------------
// Managed Frame-Scoped Spans under GenGc (with Borrow Tracking)
// ----------------------------------------------------------------------------
pub fn alloc_span(handle: ?*anyopaque, arr_raw: ?*anyopaque, start: u32, len: u32, is_mut: u32) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var arr_slot: ?*gc.GcObject = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    const sp = eng.rt.allocSpan(&arr_slot, start, len, is_mut != 0) catch |err| {
        const tc = switch (err) {
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return null;
    };
    return sp;
}

pub fn span_release(handle: ?*anyopaque, span_raw: ?*anyopaque) void {
    _ = unwrapEngine(handle) orelse return;
    const sp = unwrapObj(span_raw) orelse return;
    core_rt.R06Runtime.spanRelease(sp);
}

pub fn span_len(handle: ?*anyopaque, span_raw: ?*anyopaque) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const sp = unwrapObj(span_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return core_rt.R06Runtime.spanLen(sp) catch |err| {
        eng.aot.setTrap(if (err == error.SpanExpired) TRAP_SPAN_EXPIRED else TRAP_INVALID_HANDLE);
        return 0;
    };
}

pub fn span_get(handle: ?*anyopaque, span_raw: ?*anyopaque, idx: u32) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    const sp = unwrapObj(span_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
    return core_rt.R06Runtime.spanGet(sp, idx) catch |err| {
        const tc = switch (err) {
            error.SpanExpired => TRAP_SPAN_EXPIRED,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return TsfgVal.undef();
    };
}

pub fn span_set(handle: ?*anyopaque, span_raw: ?*anyopaque, idx: u32, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    const sp = unwrapObj(span_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.spanSet(sp, idx, val) catch |err| {
        const tc = switch (err) {
            error.SpanExpired => TRAP_SPAN_EXPIRED,
            error.SpanReadOnly => TRAP_SPAN_READONLY,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
    };
}

pub fn span_is_mutable(handle: ?*anyopaque, span_raw: ?*anyopaque) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const sp = unwrapObj(span_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    if (sp.kind != .span_obj) {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    }
    if (!core_rt.R06Runtime.spanIsLive(sp)) {
        eng.aot.setTrap(TRAP_SPAN_EXPIRED);
        return 0;
    }
    return if (core_rt.R06Runtime.spanIsMutable(sp)) 1 else 0;
}

pub fn span_get_unchecked(handle: ?*anyopaque, span_raw: ?*anyopaque, idx: u32) TsfgVal {
    _ = handle;
    const sp = unwrapObj(span_raw) orelse return TsfgVal.undef();
    return core_rt.R06Runtime.spanGetUnchecked(sp, idx);
}

pub fn span_set_unchecked(handle: ?*anyopaque, span_raw: ?*anyopaque, idx: u32, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    const sp = unwrapObj(span_raw) orelse return;
    eng.rt.spanSetUnchecked(sp, idx, val) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

// ----------------------------------------------------------------------------
// Managed Canonical WTF-8 Strings under GenGc
// ----------------------------------------------------------------------------
pub fn alloc_string_u16(handle: ?*anyopaque, units: ?[*]const u16, len: u32) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const slice: []const u16 = if (len == 0 or units == null) &.{} else units.?[0..len];
    const obj = eng.rt.allocStringU16(slice) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return obj;
}

pub fn string_len(str_raw: ?*anyopaque) u32 {
    const obj = unwrapObj(str_raw) orelse return 0;
    if (obj.kind != .string_obj) return 0;
    return core_rt.stringLenU16(obj);
}

pub fn string_char_code_at(handle: ?*anyopaque, str_raw: ?*anyopaque, idx: u32) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const obj = unwrapObj(str_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const cu = core_rt.stringCharCodeAt(obj, idx) catch {
        eng.aot.setTrap(TRAP_BOUNDS);
        return 0;
    };
    return cu;
}

pub fn string_concat(handle: ?*anyopaque, a_raw: ?*anyopaque, b_raw: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var a_slot: ?*gc.GcObject = unwrapObj(a_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    var b_slot: ?*gc.GcObject = unwrapObj(b_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.stringConcat(&a_slot, &b_slot) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub fn string_slice(handle: ?*anyopaque, s_raw: ?*anyopaque, start: i32, end: i32) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var s_slot: ?*gc.GcObject = unwrapObj(s_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.stringSlice(&s_slot, start, end) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub fn string_to_case(handle: ?*anyopaque, s_raw: ?*anyopaque, to_upper: i32) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var s_slot: ?*gc.GcObject = unwrapObj(s_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.stringCaseConvert(&s_slot, to_upper != 0) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub fn console_write(handle: ?*anyopaque, str_raw: ?*anyopaque, level: i32) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    if (unwrapObj(str_raw)) |obj| {
        if (obj.kind == .string_obj) {
            platform.writeConsole(level, obj.bytes);
            platform.writeConsole(level, "\n");
            return;
        }
    }
    platform.writeConsole(level, "\n");
}

pub fn string_to_strict_view(handle: ?*anyopaque, str_raw: ?*anyopaque, out_view: ?*TsfgStringView) i32 {
    const eng = unwrapEngine(handle) orelse return TRAP_INVALID_HANDLE;
    const obj = unwrapObj(str_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TRAP_INVALID_HANDLE;
    };
    const sv = core_rt.stringToStrictView(obj) catch {
        eng.aot.setTrap(TRAP_INVALID_UTF8);
        return TRAP_INVALID_UTF8;
    };
    if (out_view) |dst| dst.* = sv;
    return TRAP_NONE;
}

pub fn string_to_lossy_view(handle: ?*anyopaque, str_raw: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var s_slot: ?*gc.GcObject = unwrapObj(str_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.stringToLossyUtf8(&s_slot) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub fn string_copy_utf8_lossy(str_raw: ?*anyopaque, out_buf: ?[*]u8, out_cap: usize) usize {
    const obj = unwrapObj(str_raw) orelse {
        if (out_buf) |dst| {
            if (out_cap > 0) dst[0] = 0;
        }
        return 0;
    };
    return core_rt.stringCopyUtf8Lossy(obj, out_buf, out_cap);
}

pub fn string_view_byte_len(handle: ?*anyopaque, str_raw: ?*anyopaque) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const obj = unwrapObj(str_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return core_rt.stringViewByteLen(obj) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
}

pub fn string_view_byte_at(handle: ?*anyopaque, str_raw: ?*anyopaque, idx: i32) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const obj = unwrapObj(str_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    if (idx < 0) {
        eng.aot.setTrap(TRAP_BOUNDS);
        return 0;
    }
    const b = core_rt.stringViewByteAt(obj, @intCast(idx)) catch |err| {
        eng.aot.setTrap(if (err == error.IndexOutOfBounds) TRAP_BOUNDS else TRAP_INVALID_HANDLE);
        return 0;
    };
    return b;
}

pub fn map_entries(handle: ?*anyopaque, map_raw: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var m_slot: ?*gc.GcObject = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.mapEntriesArray(&m_slot) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub fn set_values(handle: ?*anyopaque, set_raw: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var s_slot: ?*gc.GcObject = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.setValuesArray(&s_slot) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub fn round_f16(val: f64) f32 {
    return numeric_ops.roundF16(val);
}

pub fn f16_to_u16_bits(val: f32) u32 {
    return numeric_ops.f16ToU16Bits(val);
}

pub fn u16_bits_to_f16(bits: u32) f32 {
    return numeric_ops.u16BitsToF16(bits);
}

pub fn val_to_string_parts(handle: ?*anyopaque, tag: u16, payload: u64) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const obj = eng.rt.formatValToStringObj(.{ .tag = tag, .payload = payload }) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return obj;
}

pub fn val_to_string(handle: ?*anyopaque, val: TsfgVal) ?*anyopaque {
    return val_to_string_parts(handle, val.tag, val.payload);
}

// ----------------------------------------------------------------------------
// Managed Lexical Environments, Closures, Maps, Sets, and Globals under GenGc
// ----------------------------------------------------------------------------
pub fn alloc_env(handle: ?*anyopaque, slot_count: u32, parent_raw: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var parent_slot: ?*gc.GcObject = unwrapObj(parent_raw);
    const env = eng.rt.allocEnv(slot_count, &parent_slot) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return env;
}

pub fn alloc_closure(handle: ?*anyopaque, fn_id: u32, env_raw: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var env_slot: ?*gc.GcObject = unwrapObj(env_raw);
    const clean_id: u32 = fn_id & 0x7FFF_FFFF;
    const cl = eng.rt.allocClosure(clean_id, 0, &env_slot) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    cl.scalars[0] = @as(u64, clean_id) | 0x8000_0000;
    return cl;
}

pub fn alloc_map(handle: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    return eng.rt.allocMap() catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
}

pub fn map_get(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
    return core_rt.R06Runtime.mapGet(m, key) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
}

pub fn map_set(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var m_slot: ?*gc.GcObject = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.mapSet(&m_slot, key, val) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub fn map_has(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const found = core_rt.R06Runtime.mapHas(m, key) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (found) 1 else 0;
}

pub fn map_delete(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const removed = eng.rt.mapDelete(m, key) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (removed) 1 else 0;
}

pub fn map_size(map_raw: ?*anyopaque) u32 {
    const m = unwrapObj(map_raw) orelse return 0;
    if (m.kind != .map_obj) return 0;
    return core_rt.R06Runtime.mapSize(m);
}

pub fn map_clear(handle: ?*anyopaque, map_raw: ?*anyopaque) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.mapClear(m) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub fn alloc_set(handle: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    return eng.rt.allocSet() catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
}

pub fn set_add(handle: ?*anyopaque, set_raw: ?*anyopaque, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var s_slot: ?*gc.GcObject = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.setAdd(&s_slot, val) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub fn set_has(handle: ?*anyopaque, set_raw: ?*anyopaque, val: TsfgVal) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const s = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const found = core_rt.R06Runtime.setHas(s, val) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (found) 1 else 0;
}

pub fn set_delete(handle: ?*anyopaque, set_raw: ?*anyopaque, val: TsfgVal) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const s = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const removed = eng.rt.setDelete(s, val) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (removed) 1 else 0;
}

pub fn set_size(set_raw: ?*anyopaque) u32 {
    const s = unwrapObj(set_raw) orelse return 0;
    if (s.kind != .set_obj) return 0;
    return core_rt.R06Runtime.setSize(s);
}

pub fn set_clear(handle: ?*anyopaque, set_raw: ?*anyopaque) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    const s = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.setClear(s) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub fn global_get(handle: ?*anyopaque, slot: u32) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.hot.attached_vm) |vm_inst| {
        if (slot < vm_inst.globals.len) {
            if (slot >= vm_inst.global_init.len or !vm_inst.global_init[slot]) {
                eng.aot.setTrap(TRAP_TDZ);
                return TsfgVal.undef();
            }
            return vm_inst.globals[slot].toTsfgVal();
        }
        eng.aot.setTrap(TRAP_TDZ);
        return TsfgVal.undef();
    }
    if (slot >= eng.aot.global_init.items.len or !eng.aot.global_init.items[slot]) {
        eng.aot.setTrap(TRAP_TDZ);
        return TsfgVal.undef();
    }
    if (slot >= eng.aot.globals.items.len) {
        eng.aot.setTrap(TRAP_TDZ);
        return TsfgVal.undef();
    }
    return eng.aot.globals.items[slot];
}

pub fn global_set(handle: ?*anyopaque, slot: u32, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.hot.attached_vm) |vm_inst| {
        if (slot < vm_inst.globals.len) {
            vm_inst.globals[slot] = vm.TypedVal.fromTsfgVal(val);
            vm_inst.global_init[slot] = true;
        }
        return;
    }
    const needed: usize = @as(usize, slot) + 1;
    if (needed > eng.aot.globals.items.len) {
        const old_len = eng.aot.globals.items.len;
        eng.aot.globals.resize(eng.allocator, needed) catch {
            eng.aot.setTrap(TRAP_OOM);
            return;
        };
        @memset(eng.aot.globals.items[old_len..needed], TsfgVal.undef());
    }
    if (needed > eng.aot.global_init.items.len) {
        const old_init = eng.aot.global_init.items.len;
        eng.aot.global_init.resize(eng.allocator, needed) catch {
            eng.aot.setTrap(TRAP_OOM);
            return;
        };
        @memset(eng.aot.global_init.items[old_init..needed], false);
    }
    eng.aot.globals.items[slot] = val;
    eng.aot.global_init.items[slot] = true;
}

// ----------------------------------------------------------------------------
// Exact R01 Integer Division, Remainder, and Shift-Count Checks
// ----------------------------------------------------------------------------
pub fn div_i32(handle: ?*anyopaque, a: i32, b: i32) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    return numeric_ops.divI32(a, b) catch {
        eng.aot.setTrap(TRAP_DIVIDE_ZERO);
        return 0;
    };
}

pub fn rem_i32(handle: ?*anyopaque, a: i32, b: i32) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    return numeric_ops.remI32(a, b) catch {
        eng.aot.setTrap(TRAP_REMAINDER_ZERO);
        return 0;
    };
}

pub fn div_i64(handle: ?*anyopaque, a: i64, b: i64) i64 {
    const eng = unwrapEngine(handle) orelse return 0;
    return numeric_ops.divI64(a, b) catch {
        eng.aot.setTrap(TRAP_DIVIDE_ZERO);
        return 0;
    };
}

pub fn rem_i64(handle: ?*anyopaque, a: i64, b: i64) i64 {
    const eng = unwrapEngine(handle) orelse return 0;
    return numeric_ops.remI64(a, b) catch {
        eng.aot.setTrap(TRAP_REMAINDER_ZERO);
        return 0;
    };
}

pub fn shift_check(handle: ?*anyopaque, count: i64, bit_width: u32) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (!numeric_ops.isShiftCountValid(count, bit_width)) {
        eng.aot.setTrap(TRAP_SHIFT_COUNT);
        return 0;
    }
    return 1;
}

