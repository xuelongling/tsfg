// SPDX-License-Identifier: MIT
//! Frame-Driven Stackless Coroutine ABI Constants, 12 B `YieldWait`, 8 B `CoroFrameHeader`,
//! and SoA/AoS ECS Coroutine Batch Scheduler (`runtime/ecs/coro-scheduler.zig`).
//!
//! Matches `w1-coro-ir` / `pkg-tmeta-coroutines.zig` / `contracts/tmeta.schema.json` 1.4.0 verbatim:
//!   - `YieldWait` (12 B, align 4): `kind: u8` @0, `_pad: [3]u8` @1..3, `arg_u32: u32` @4..7,
//!     `arg_f32: f32` @8..11 (`WaitTicksOrSignal` bit-preserves `signalMask: u32` inside `arg_f32`).
//!   - `CoroFrameHeader` (8 B, align 4): `state: u16` @0, `wait_kind: u8` @2, `coro_flags: u8` @3,
//!     `wake_param: u32` @4 (`header_u32_0 = state | (wait_kind << 16) | (coro_flags << 24)` LE).
//!   - Wrap-safe two's-complement SIMD wake pre-filter:
//!     `@as(i32, @bitCast(wake_param -% current_tick)) > 0` means still sleeping.
const std = @import("std");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");

// ============================================================================
// Coroutine State, Action, and Header Flag Constants (tmeta 1.4.0 locked)
// ============================================================================
pub const STATE_CREATED: u16 = 0;
pub const MAX_SUSPEND_STATE: u16 = 65531;
pub const STATE_RUNNING: u16 = 65532;
pub const STATE_CANCELLED: u16 = 65533;
pub const STATE_COMPLETED: u16 = 65534;
pub const STATE_DONE: u16 = STATE_COMPLETED;
pub const STATE_FAULTED: u16 = 65535;

pub const ACTION_RESUME: u8 = 0;
pub const ACTION_CANCEL: u8 = 1;

pub const CORO_FLAG_HAS_REF_SLOTS: u8 = 1 << 0;
pub const CORO_FLAG_IN_FINALLY: u8 = 1 << 1;
pub const CORO_FLAG_HAS_SIGNAL_MASK: u8 = 1 << 2;

pub const SIGNAL_MASK_SLOT_NAME: []const u8 = "__coro_signal_mask";

pub const MAX_COMPACT_OBJ8_REFS: u16 = 15;
pub const MAX_COMPACT_OBJ8_VAL_WORDS_8B: u32 = 15;
pub const MAX_WRAP_SAFE_TICK_DELTA: u32 = 0x7FFF_FFFF;

pub const CoroSchedulerError = error{
    BorrowConflict,
    InvalidRow,
    InvalidState,
    InvalidWaitKind,
    CapacityExceeded,
    OutOfMemory,
};

pub inline fn isTerminalState(state: u16) bool {
    return state >= STATE_CANCELLED;
}

pub inline fn isSuspendedState(state: u16) bool {
    return state >= 1 and state <= MAX_SUSPEND_STATE;
}

// ============================================================================
// YieldWait (12 B), CoroFrameHeader (8 B), CoroFrameLayout, CoroStep<Y, R>
// ============================================================================
pub const WaitKind = enum(u8) {
    next_tick = 0,
    wait_ticks = 1,
    wait_fixed_sec = 2,
    wait_signal = 3,
    sub_coro_done = 4,
    wait_ticks_or_signal = 5,
};

/// Frozen 12-byte pure-value suspension token shared with Core IR, VM, and LLVM AOT.
/// For `wait_ticks_or_signal`, `arg_f32` carries raw bit-preserved `signal_mask: u32`;
/// never apply float canonicalization or arithmetic to it.
pub const YieldWait = extern struct {
    kind: u8 = @intFromEnum(WaitKind.next_tick),
    _pad: [3]u8 = .{ 0, 0, 0 },
    arg_u32: u32 = 0,
    arg_f32: f32 = 0.0,

    pub inline fn nextTick() YieldWait {
        return .{ .kind = @intFromEnum(WaitKind.next_tick) };
    }

    pub inline fn waitTicks(ticks: u32) YieldWait {
        return .{ .kind = @intFromEnum(WaitKind.wait_ticks), .arg_u32 = ticks };
    }

    pub inline fn waitFixedSeconds(sec: f32) YieldWait {
        return .{ .kind = @intFromEnum(WaitKind.wait_fixed_sec), .arg_f32 = sec };
    }

    pub inline fn waitSignal(signal_id: u32) YieldWait {
        return .{ .kind = @intFromEnum(WaitKind.wait_signal), .arg_u32 = signal_id };
    }

    pub inline fn subCoroDone(sub_id: u32) YieldWait {
        return .{ .kind = @intFromEnum(WaitKind.sub_coro_done), .arg_u32 = sub_id };
    }

    pub inline fn waitTicksOrSignal(ticks: u32, signal_mask: u32) YieldWait {
        return .{
            .kind = @intFromEnum(WaitKind.wait_ticks_or_signal),
            .arg_u32 = ticks,
            .arg_f32 = @bitCast(signal_mask),
        };
    }

    pub inline fn signalMask(self: YieldWait) u32 {
        return @bitCast(self.arg_f32);
    }

    pub inline fn waitKind(self: YieldWait) ?WaitKind {
        return std.enums.fromInt(WaitKind, self.kind);
    }
};

/// Frozen 8-byte coroutine frame scheduling header.
/// Little-endian word 0 packs `state | (wait_kind << 16) | (coro_flags << 24)`.
pub const CoroFrameHeader = extern struct {
    state: u16 = STATE_CREATED,
    wait_kind: u8 = @intFromEnum(WaitKind.next_tick),
    coro_flags: u8 = 0,
    wake_param: u32 = 0,

    pub inline fn packHeaderU32(self: CoroFrameHeader) u32 {
        return @as(u32, self.state) |
            (@as(u32, self.wait_kind) << 16) |
            (@as(u32, self.coro_flags) << 24);
    }

    pub inline fn unpackHeaderU32(header_u32_0: u32, wake_param: u32) CoroFrameHeader {
        return .{
            .state = @truncate(header_u32_0),
            .wait_kind = @truncate(header_u32_0 >> 16),
            .coro_flags = @truncate(header_u32_0 >> 24),
            .wake_param = wake_param,
        };
    }

    pub inline fn isDone(self: CoroFrameHeader) bool {
        return isTerminalState(self.state);
    }

    pub inline fn isRunning(self: CoroFrameHeader) bool {
        return self.state == STATE_RUNNING;
    }

    pub inline fn hasRefSlots(self: CoroFrameHeader) bool {
        return (self.coro_flags & CORO_FLAG_HAS_REF_SLOTS) != 0;
    }

    pub inline fn inFinally(self: CoroFrameHeader) bool {
        return (self.coro_flags & CORO_FLAG_IN_FINALLY) != 0;
    }

    pub inline fn hasSignalMask(self: CoroFrameHeader) bool {
        return (self.coro_flags & CORO_FLAG_HAS_SIGNAL_MASK) != 0;
    }

    pub fn writeLe(self: CoroFrameHeader, dst: []u8) void {
        std.mem.writeInt(u32, dst[0..4], self.packHeaderU32(), .little);
        std.mem.writeInt(u32, dst[4..8], self.wake_param, .little);
    }

    pub fn readLe(src: []const u8) CoroFrameHeader {
        const w0 = std.mem.readInt(u32, src[0..4], .little);
        const w1 = std.mem.readInt(u32, src[4..8], .little);
        return unpackHeaderU32(w0, w1);
    }
};

pub const CoroFrameLayout = struct {
    ref_slot_count: u16 = 0,
    val_bytes: u32 = 0,
    val_align: u16 = 1,
    has_signal_mask: bool = false,
    signal_mask_offset: u32 = 0,

    pub inline fn refSlotsOffset(_: CoroFrameLayout) u32 {
        return @sizeOf(CoroFrameHeader);
    }

    pub inline fn valSlotsOffset(self: CoroFrameLayout) u32 {
        return @sizeOf(CoroFrameHeader) + @as(u32, self.ref_slot_count) * 8;
    }

    pub inline fn valWords8b(self: CoroFrameLayout) u32 {
        return (self.val_bytes + 7) / 8;
    }

    pub inline fn usesCompactObj8(self: CoroFrameLayout) bool {
        return self.ref_slot_count <= MAX_COMPACT_OBJ8_REFS and
            self.valWords8b() <= MAX_COMPACT_OBJ8_VAL_WORDS_8B;
    }

    pub inline fn totalFrameBytes(self: CoroFrameLayout) u32 {
        const raw = self.valSlotsOffset() + self.val_bytes;
        const a: u32 = @max(@as(u32, self.val_align), 8);
        return (raw + a - 1) & ~(a - 1);
    }
};

pub fn CoroStep(comptime Y: type, comptime R: type) type {
    return struct {
        done: bool = false,
        yielded: Y = undefined,
        returned: R = undefined,
    };
}

comptime {
    if (@sizeOf(YieldWait) != 12) @compileError("YieldWait must be exactly 12 bytes");
    if (@alignOf(YieldWait) != 4) @compileError("YieldWait alignment must be 4 bytes");
    if (@offsetOf(YieldWait, "kind") != 0) @compileError("YieldWait.kind offset must be 0");
    if (@offsetOf(YieldWait, "arg_u32") != 4) @compileError("YieldWait.arg_u32 offset must be 4");
    if (@offsetOf(YieldWait, "arg_f32") != 8) @compileError("YieldWait.arg_f32 offset must be 8");
    if (@sizeOf(CoroFrameHeader) != 8) @compileError("CoroFrameHeader must be exactly 8 bytes");
    if (@offsetOf(CoroFrameHeader, "state") != 0) @compileError("CoroFrameHeader.state offset must be 0");
    if (@offsetOf(CoroFrameHeader, "wait_kind") != 2) @compileError("CoroFrameHeader.wait_kind offset must be 2");
    if (@offsetOf(CoroFrameHeader, "coro_flags") != 3) @compileError("CoroFrameHeader.coro_flags offset must be 3");
    if (@offsetOf(CoroFrameHeader, "wake_param") != 4) @compileError("CoroFrameHeader.wake_param offset must be 4");
}

// ============================================================================
// Wrap-Safe Tick Comparison, Signal Events, and Fixed-Seconds Conversion
// ============================================================================
/// Returns true iff `wake_tick` is strictly in the future relative to `current_tick`
/// using wrap-safe two's-complement 32-bit subtraction.
pub inline fn isTickPending(wake_tick: u32, current_tick: u32) bool {
    return @as(i32, @bitCast(wake_tick -% current_tick)) > 0;
}

/// Returns true iff `wake_tick` has been reached or passed relative to `current_tick`.
pub inline fn isTickReady(wake_tick: u32, current_tick: u32) bool {
    return !isTickPending(wake_tick, current_tick);
}

/// Compute wrapped target tick (`wait_ticks == 0` advances by 1 tick per spec Ch. 7.1).
pub inline fn computeWakeTick(current_tick: u32, wait_ticks: u32) u32 {
    const step: u32 = if (wait_ticks == 0) 1 else @min(wait_ticks, MAX_WRAP_SAFE_TICK_DELTA);
    return current_tick +% step;
}

/// Deterministic zero-drift conversion of `waitFixedSeconds(sec)` to discrete ticks,
/// carrying sub-tick remainder in `rem_sec` (`f64` intermediate, zero FMA).
pub fn fixedSecondsToTicks(sec: f32, fixed_dt_sec: f32, rem_sec: *f32) u32 {
    if (!std.math.isFinite(sec) or sec <= 0.0) return 1;
    if (!std.math.isFinite(fixed_dt_sec) or fixed_dt_sec <= 0.0) return 1;

    const dt64: f64 = @floatCast(fixed_dt_sec);
    const prev_rem: f64 = if (std.math.isFinite(rem_sec.*) and rem_sec.* > 0.0) @floatCast(rem_sec.*) else 0.0;
    const total: f64 = prev_rem + @as(f64, @floatCast(sec));
    const ratio: f64 = total / dt64;
    const max_ticks_f: f64 = @floatFromInt(MAX_WRAP_SAFE_TICK_DELTA);
    if (!std.math.isFinite(ratio) or ratio >= max_ticks_f) {
        rem_sec.* = 0.0;
        return MAX_WRAP_SAFE_TICK_DELTA;
    }

    const snap_eps: f64 = 1e-6;
    const whole_f: f64 = @floor(ratio + snap_eps);
    if (whole_f >= max_ticks_f) {
        rem_sec.* = 0.0;
        return MAX_WRAP_SAFE_TICK_DELTA;
    }
    const whole_u32: u32 = if (whole_f < 1.0) 1 else @intFromFloat(whole_f);
    const consumed: f64 = @as(f64, @floatFromInt(whole_u32)) * dt64;
    const leftover: f64 = if (total > consumed) total - consumed else 0.0;
    rem_sec.* = @floatCast(leftover);
    return whole_u32;
}

pub const SignalEvent = struct {
    /// Exact integer signal ID for `waitSignal(signal_id)` (`null` means no exact ID fired).
    signal_id: ?u32 = null,
    /// Bitmask of fired signal flags for `waitTicksOrSignal` / masked `waitSignal`.
    signal_mask: u32 = 0,
};

pub const CancelHook = struct {
    ctx: ?*anyopaque = null,
    cancel_fn: *const fn (ctx: ?*anyopaque, row: usize) void,
};

pub const StepOutcome = struct {
    next_state: u16,
    wait: YieldWait = YieldWait.nextTick(),
    coro_flags_override: ?u8 = null,
    faulted: bool = false,
};

pub const StepFn = *const fn (
    ctx: ?*anyopaque,
    row: usize,
    prev_header: CoroFrameHeader,
    action: u8,
    input_u32: u32,
) StepOutcome;

pub const BatchStepStats = struct {
    scanned_rows: usize = 0,
    ready_rows: usize = 0,
    stepped_rows: usize = 0,
    completed_rows: usize = 0,
    cancelled_rows: usize = 0,
    faulted_rows: usize = 0,
    reentrancy_traps: u64 = 0,
};

// ============================================================================
// Wrap-Safe 8-Lane SIMD Wake Pre-Filter (Shared by CoroBatch & DynamicChunk)
// ============================================================================
inline fn scalarRowReady(
    header_u32_0: u32,
    wake_param: u32,
    row_signal_mask: u32,
    current_tick: u32,
    ev: SignalEvent,
) bool {
    const state: u16 = @truncate(header_u32_0);
    if (state >= STATE_RUNNING) return false;
    if (state == STATE_CREATED) return true;

    const wk: u8 = @truncate(header_u32_0 >> 16);
    return switch (wk) {
        @intFromEnum(WaitKind.next_tick),
        @intFromEnum(WaitKind.wait_ticks),
        @intFromEnum(WaitKind.wait_fixed_sec),
        => isTickReady(wake_param, current_tick),
        @intFromEnum(WaitKind.wait_signal) => (ev.signal_id != null and wake_param == ev.signal_id.?) or
            (ev.signal_mask != 0 and row_signal_mask != 0 and (row_signal_mask & ev.signal_mask) != 0),
        @intFromEnum(WaitKind.sub_coro_done) => false,
        @intFromEnum(WaitKind.wait_ticks_or_signal) => isTickReady(wake_param, current_tick) or
            (ev.signal_mask != 0 and (row_signal_mask & ev.signal_mask) != 0),
        else => false,
    };
}

/// Filter ready coroutine row indices using 8-lane SIMD wrap-safe two's-complement tick math
/// (`@as(i32, @bitCast(wake_param -% current_tick)) > 0`) plus signal ID/mask matching.
pub fn prefilterReadyRows(
    headers: []const u32,
    wake_params: []const u32,
    signal_masks: ?[]const u32,
    row_count: usize,
    current_tick: u32,
    ev: SignalEvent,
    out_rows: []usize,
) usize {
    var n = @min(row_count, @min(headers.len, wake_params.len));
    if (signal_masks) |sms| n = @min(n, sms.len);
    if (n == 0 or out_rows.len == 0) return 0;

    const V8u = @Vector(8, u32);
    const V8i = @Vector(8, i32);
    const V8s = @Vector(8, u5);

    const cur_v: V8u = @splat(current_tick);
    const zero_i: V8i = @splat(0);
    const zero_u: V8u = @splat(0);
    const mask_u16: V8u = @splat(0xFFFF);
    const mask_u8: V8u = @splat(0xFF);
    const shift_16: V8s = @splat(16);
    const running_v: V8u = @splat(STATE_RUNNING);
    const created_v: V8u = @splat(STATE_CREATED);
    const wk_ticks_max: V8u = @splat(@intFromEnum(WaitKind.wait_fixed_sec));
    const wk_sig_v: V8u = @splat(@intFromEnum(WaitKind.wait_signal));
    const wk_tos_v: V8u = @splat(@intFromEnum(WaitKind.wait_ticks_or_signal));
    const has_sig_id = ev.signal_id != null;
    const sig_id_v: V8u = @splat(ev.signal_id orelse 0);
    const has_sig_mask = ev.signal_mask != 0 and signal_masks != null;
    const sig_mask_v: V8u = @splat(ev.signal_mask);

    var out_count: usize = 0;
    var i: usize = 0;

    while (i + 8 <= n and out_count < out_rows.len) : (i += 8) {
        const hv: V8u = headers[i..][0..8].*;
        const wv: V8u = wake_params[i..][0..8].*;
        const state_v: V8u = hv & mask_u16;
        const wk_v: V8u = (hv >> shift_16) & mask_u8;

        const active_m: u8 = @bitCast(state_v < running_v);
        if (active_m == 0) continue;

        const created_m: u8 = @bitCast(state_v == created_v);
        const diff_i: V8i = @bitCast(wv -% cur_v);
        const pending_m: u8 = @bitCast(diff_i > zero_i);
        const time_ready_m: u8 = ~pending_m;
        const time_kind_m: u8 = @bitCast(wk_v <= wk_ticks_max);
        const tos_kind_m: u8 = @bitCast(wk_v == wk_tos_v);

        var ready_m: u8 = created_m | ((time_kind_m | tos_kind_m) & time_ready_m);

        if (has_sig_id) {
            const sig_kind_m: u8 = @bitCast(wk_v == wk_sig_v);
            const sig_eq_m: u8 = @bitCast(wv == sig_id_v);
            ready_m |= sig_kind_m & sig_eq_m;
        }
        if (has_sig_mask) {
            const sig_kind_m: u8 = @bitCast(wk_v == wk_sig_v);
            const sm_v: V8u = signal_masks.?[i..][0..8].*;
            const sm_hit_m: u8 = @bitCast((sm_v & sig_mask_v) != zero_u);
            ready_m |= (sig_kind_m | tos_kind_m) & sm_hit_m;
        }

        var mask: u8 = active_m & ready_m;
        while (mask != 0) {
            const lane: usize = @ctz(mask);
            mask &= mask - 1;
            if (out_count >= out_rows.len) return out_count;
            out_rows[out_count] = i + lane;
            out_count += 1;
        }
    }

    while (i < n and out_count < out_rows.len) : (i += 1) {
        const sm: u32 = if (signal_masks) |sms| sms[i] else 0;
        if (scalarRowReady(headers[i], wake_params[i], sm, current_tick, ev)) {
            out_rows[out_count] = i;
            out_count += 1;
        }
    }

    return out_count;
}

/// Bridge helper for Form B `@coroutine @component` columns stored in a `DynamicChunk`
/// (zero edits required in `runtime/ecs/archetype-storage.zig`).
pub fn prefilterDynamicChunk(
    header_col: *storage.DynamicColumn,
    header_field_idx: usize,
    wake_col: *storage.DynamicColumn,
    wake_field_idx: usize,
    signal_mask_col: ?*storage.DynamicColumn,
    signal_mask_field_idx: usize,
    row_count: usize,
    current_tick: u32,
    ev: SignalEvent,
    out_rows: []usize,
) legacy.EcsError!usize {
    const headers = try header_col.fieldSliceU32(header_field_idx, row_count);
    const wakes = try wake_col.fieldSliceU32(wake_field_idx, row_count);
    const sm_opt: ?[]u32 = if (signal_mask_col) |smc|
        try smc.fieldSliceU32(signal_mask_field_idx, row_count)
    else
        null;
    return prefilterReadyRows(headers, wakes, sm_opt, row_count, current_tick, ev, out_rows);
}

/// Sync stepped dirty rows from a `DynamicColumn` SoA layer back to its AoS `data` view
/// and clear the caller's `aos_dirty` flag.
pub fn syncDynamicChunkDirtyRows(col: *storage.DynamicColumn, dirty_rows: []const usize, aos_dirty: *bool) void {
    if (!aos_dirty.*) return;
    for (dirty_rows) |row| {
        col.syncRowToPacked(row);
    }
    aos_dirty.* = false;
}

// ============================================================================
// SoA/AoS Coroutine Batch Scheduler (`CoroBatch`)
// ============================================================================
pub const CoroBatch = struct {
    allocator: std.mem.Allocator,
    capacity: usize,
    len: usize = 0,
    payload_stride: usize,
    row_stride: usize,
    header_u32_0: []align(16) u32,
    wake_param: []align(16) u32,
    signal_mask: []align(16) u32,
    sec_remainder: []align(16) f32,
    aos_data: []u8,
    row_dirty_mask: []u64,
    aos_dirty: bool = false,
    reentrancy_trap_count: u64 = 0,
    cancel_hook: ?CancelHook = null,

    pub fn init(allocator: std.mem.Allocator, capacity: usize, payload_stride: usize) CoroSchedulerError!CoroBatch {
        const cap_words = if (capacity == 0) 0 else (capacity + 63) / 64;
        const row_stride = @sizeOf(CoroFrameHeader) + payload_stride;

        const headers = allocator.alignedAlloc(u32, .@"16", capacity) catch return error.OutOfMemory;
        errdefer allocator.free(headers);
        const wakes = allocator.alignedAlloc(u32, .@"16", capacity) catch return error.OutOfMemory;
        errdefer allocator.free(wakes);
        const smasks = allocator.alignedAlloc(u32, .@"16", capacity) catch return error.OutOfMemory;
        errdefer allocator.free(smasks);
        const rems = allocator.alignedAlloc(f32, .@"16", capacity) catch return error.OutOfMemory;
        errdefer allocator.free(rems);
        const aos = allocator.alloc(u8, capacity * row_stride) catch return error.OutOfMemory;
        errdefer allocator.free(aos);
        const dmask = allocator.alloc(u64, cap_words) catch return error.OutOfMemory;

        @memset(headers, 0);
        @memset(wakes, 0);
        @memset(smasks, 0);
        @memset(rems, 0.0);
        @memset(aos, 0);
        @memset(dmask, 0);

        return .{
            .allocator = allocator,
            .capacity = capacity,
            .payload_stride = payload_stride,
            .row_stride = row_stride,
            .header_u32_0 = headers,
            .wake_param = wakes,
            .signal_mask = smasks,
            .sec_remainder = rems,
            .aos_data = aos,
            .row_dirty_mask = dmask,
        };
    }

    pub fn deinit(self: *CoroBatch) void {
        self.allocator.free(self.header_u32_0);
        self.allocator.free(self.wake_param);
        self.allocator.free(self.signal_mask);
        self.allocator.free(self.sec_remainder);
        self.allocator.free(self.aos_data);
        self.allocator.free(self.row_dirty_mask);
        self.* = undefined;
    }

    pub fn spawn(self: *CoroBatch, initial_flags: u8, payload: []const u8) CoroSchedulerError!usize {
        if (self.len >= self.capacity) return error.CapacityExceeded;
        const row = self.len;
        self.len += 1;
        const hdr = CoroFrameHeader{
            .state = STATE_CREATED,
            .wait_kind = @intFromEnum(WaitKind.next_tick),
            .coro_flags = initial_flags,
            .wake_param = 0,
        };
        self.header_u32_0[row] = hdr.packHeaderU32();
        self.wake_param[row] = 0;
        self.signal_mask[row] = 0;
        self.sec_remainder[row] = 0.0;
        const base = row * self.row_stride;
        hdr.writeLe(self.aos_data[base .. base + 8]);
        if (self.payload_stride > 0) {
            const pslice = self.aos_data[base + 8 .. base + self.row_stride];
            @memset(pslice, 0);
            const copy_len = @min(payload.len, self.payload_stride);
            if (copy_len > 0) @memcpy(pslice[0..copy_len], payload[0..copy_len]);
        }
        return row;
    }

    pub fn getHeader(self: *const CoroBatch, row: usize) CoroSchedulerError!CoroFrameHeader {
        if (row >= self.len) return error.InvalidRow;
        return CoroFrameHeader.unpackHeaderU32(self.header_u32_0[row], self.wake_param[row]);
    }

    pub fn getAosHeader(self: *const CoroBatch, row: usize) CoroSchedulerError!CoroFrameHeader {
        if (row >= self.len) return error.InvalidRow;
        const base = row * self.row_stride;
        return CoroFrameHeader.readLe(self.aos_data[base .. base + 8]);
    }

    pub fn rowPayload(self: *CoroBatch, row: usize) CoroSchedulerError![]u8 {
        if (row >= self.len) return error.InvalidRow;
        const base = row * self.row_stride;
        return self.aos_data[base + 8 .. base + self.row_stride];
    }

    pub inline fn isRowDirty(self: *const CoroBatch, row: usize) bool {
        if (row >= self.len) return false;
        return (self.row_dirty_mask[row >> 6] & (@as(u64, 1) << @intCast(row & 63))) != 0;
    }

    pub inline fn markRowDirty(self: *CoroBatch, row: usize) void {
        self.row_dirty_mask[row >> 6] |= (@as(u64, 1) << @intCast(row & 63));
        self.aos_dirty = true;
    }

    inline fn clearRowDirty(self: *CoroBatch, row: usize) void {
        self.row_dirty_mask[row >> 6] &= ~(@as(u64, 1) << @intCast(row & 63));
    }

    pub fn syncRowToPacked(self: *CoroBatch, row: usize) void {
        if (row >= self.len) return;
        const base = row * self.row_stride;
        std.mem.writeInt(u32, self.aos_data[base..][0..4], self.header_u32_0[row], .little);
        std.mem.writeInt(u32, self.aos_data[base + 4 ..][0..4], self.wake_param[row], .little);
        self.clearRowDirty(row);
    }

    pub fn syncDirtyToPacked(self: *CoroBatch) usize {
        if (!self.aos_dirty) return 0;
        var synced: usize = 0;
        for (self.row_dirty_mask, 0..) |word, wi| {
            var m = word;
            while (m != 0) {
                const bit: usize = @ctz(m);
                m &= m - 1;
                const row = (wi << 6) + bit;
                if (row < self.len) {
                    self.syncRowToPacked(row);
                    synced += 1;
                }
            }
            self.row_dirty_mask[wi] = 0;
        }
        self.aos_dirty = false;
        return synced;
    }

    pub fn syncAllToPacked(self: *CoroBatch) void {
        for (0..self.len) |row| self.syncRowToPacked(row);
        @memset(self.row_dirty_mask, 0);
        self.aos_dirty = false;
    }

    pub fn scatterRowFromPacked(self: *CoroBatch, row: usize) CoroSchedulerError!void {
        if (row >= self.len) return error.InvalidRow;
        const base = row * self.row_stride;
        self.header_u32_0[row] = std.mem.readInt(u32, self.aos_data[base..][0..4], .little);
        self.wake_param[row] = std.mem.readInt(u32, self.aos_data[base + 4 ..][0..4], .little);
        self.clearRowDirty(row);
    }

    pub fn applyYieldWait(
        self: *CoroBatch,
        row: usize,
        state: u16,
        wait: YieldWait,
        current_tick: u32,
        fixed_dt_sec: f32,
        flags_override: ?u8,
    ) CoroSchedulerError!void {
        if (row >= self.len) return error.InvalidRow;
        const kind = wait.waitKind() orelse return error.InvalidWaitKind;
        const prev = CoroFrameHeader.unpackHeaderU32(self.header_u32_0[row], self.wake_param[row]);
        var flags: u8 = flags_override orelse prev.coro_flags;
        var wake: u32 = 0;
        var smask: u32 = 0;

        switch (kind) {
            .next_tick => wake = computeWakeTick(current_tick, 1),
            .wait_ticks => wake = computeWakeTick(current_tick, wait.arg_u32),
            .wait_fixed_sec => {
                const ticks = fixedSecondsToTicks(wait.arg_f32, fixed_dt_sec, &self.sec_remainder[row]);
                wake = computeWakeTick(current_tick, ticks);
            },
            .wait_signal => {
                wake = wait.arg_u32;
                smask = self.signal_mask[row];
            },
            .sub_coro_done => wake = wait.arg_u32,
            .wait_ticks_or_signal => {
                wake = computeWakeTick(current_tick, wait.arg_u32);
                smask = wait.signalMask();
            },
        }
        if (smask != 0) {
            flags |= CORO_FLAG_HAS_SIGNAL_MASK;
        } else {
            flags &= ~@as(u8, CORO_FLAG_HAS_SIGNAL_MASK);
        }

        const next_hdr = CoroFrameHeader{
            .state = state,
            .wait_kind = wait.kind,
            .coro_flags = flags,
            .wake_param = wake,
        };
        self.header_u32_0[row] = next_hdr.packHeaderU32();
        self.wake_param[row] = wake;
        self.signal_mask[row] = smask;
        self.markRowDirty(row);
    }

    pub fn setRowSignalMask(self: *CoroBatch, row: usize, mask: u32) CoroSchedulerError!void {
        if (row >= self.len) return error.InvalidRow;
        self.signal_mask[row] = mask;
        const flag_bit: u32 = @as(u32, CORO_FLAG_HAS_SIGNAL_MASK) << 24;
        if (mask != 0) {
            self.header_u32_0[row] |= flag_bit;
        } else {
            self.header_u32_0[row] &= ~flag_bit;
        }
        self.markRowDirty(row);
    }

    pub fn wakeSubCoroDone(self: *CoroBatch, row: usize, current_tick: u32) CoroSchedulerError!void {
        if (row >= self.len) return error.InvalidRow;
        const hdr = CoroFrameHeader.unpackHeaderU32(self.header_u32_0[row], self.wake_param[row]);
        if (hdr.wait_kind != @intFromEnum(WaitKind.sub_coro_done) or isTerminalState(hdr.state)) return;
        const next_hdr = CoroFrameHeader{
            .state = hdr.state,
            .wait_kind = @intFromEnum(WaitKind.next_tick),
            .coro_flags = hdr.coro_flags,
            .wake_param = current_tick,
        };
        self.header_u32_0[row] = next_hdr.packHeaderU32();
        self.wake_param[row] = current_tick;
        self.markRowDirty(row);
    }

    pub fn collectReadyRows(
        self: *const CoroBatch,
        current_tick: u32,
        ev: SignalEvent,
        out_rows: []usize,
    ) usize {
        return prefilterReadyRows(
            self.header_u32_0[0..self.len],
            self.wake_param[0..self.len],
            self.signal_mask[0..self.len],
            self.len,
            current_tick,
            ev,
            out_rows,
        );
    }

    /// Enter a single row with `STATE_RUNNING` re-entrancy self-lock guard (returns
    /// `error.BorrowConflict` on recursive entry, matching `TSFG_TRAP_BORROW_CONFLICT = 5`).
    pub fn stepRow(
        self: *CoroBatch,
        row: usize,
        current_tick: u32,
        fixed_dt_sec: f32,
        input_u32: u32,
        step_ctx: ?*anyopaque,
        step_fn: StepFn,
    ) CoroSchedulerError!StepOutcome {
        if (row >= self.len) return error.InvalidRow;
        const prev = CoroFrameHeader.unpackHeaderU32(self.header_u32_0[row], self.wake_param[row]);
        if (prev.state == STATE_RUNNING) {
            self.reentrancy_trap_count += 1;
            return error.BorrowConflict;
        }
        if (prev.state == STATE_FAULTED) return error.InvalidState;
        if (isTerminalState(prev.state)) return .{ .next_state = prev.state };

        const running_hdr = CoroFrameHeader{
            .state = STATE_RUNNING,
            .wait_kind = prev.wait_kind,
            .coro_flags = prev.coro_flags,
            .wake_param = prev.wake_param,
        };
        self.header_u32_0[row] = running_hdr.packHeaderU32();

        const outcome = step_fn(step_ctx, row, prev, ACTION_RESUME, input_u32);
        if (outcome.faulted or outcome.next_state == STATE_FAULTED) {
            const fault_hdr = CoroFrameHeader{
                .state = STATE_FAULTED,
                .wait_kind = 0,
                .coro_flags = outcome.coro_flags_override orelse prev.coro_flags,
                .wake_param = 0,
            };
            self.header_u32_0[row] = fault_hdr.packHeaderU32();
            self.wake_param[row] = 0;
            self.signal_mask[row] = 0;
            self.markRowDirty(row);
            return .{ .next_state = STATE_FAULTED, .faulted = true };
        }
        if (isTerminalState(outcome.next_state)) {
            const done_hdr = CoroFrameHeader{
                .state = outcome.next_state,
                .wait_kind = 0,
                .coro_flags = outcome.coro_flags_override orelse prev.coro_flags,
                .wake_param = 0,
            };
            self.header_u32_0[row] = done_hdr.packHeaderU32();
            self.wake_param[row] = 0;
            self.signal_mask[row] = 0;
            self.markRowDirty(row);
            return outcome;
        }

        self.applyYieldWait(row, outcome.next_state, outcome.wait, current_tick, fixed_dt_sec, outcome.coro_flags_override) catch |err| {
            const fault_hdr = CoroFrameHeader{
                .state = STATE_FAULTED,
                .wait_kind = 0,
                .coro_flags = prev.coro_flags,
                .wake_param = 0,
            };
            self.header_u32_0[row] = fault_hdr.packHeaderU32();
            self.wake_param[row] = 0;
            self.signal_mask[row] = 0;
            self.markRowDirty(row);
            return err;
        };
        return outcome;
    }

    pub fn stepReadyRows(
        self: *CoroBatch,
        current_tick: u32,
        fixed_dt_sec: f32,
        ev: SignalEvent,
        input_u32: u32,
        scratch_ready: []usize,
        step_ctx: ?*anyopaque,
        step_fn: StepFn,
    ) CoroSchedulerError!BatchStepStats {
        const ready_n = self.collectReadyRows(current_tick, ev, scratch_ready);
        var stats = BatchStepStats{
            .scanned_rows = self.len,
            .ready_rows = ready_n,
        };
        for (scratch_ready[0..ready_n]) |row| {
            const out = self.stepRow(row, current_tick, fixed_dt_sec, input_u32, step_ctx, step_fn) catch |err| {
                if (err == error.BorrowConflict) stats.reentrancy_traps += 1;
                return err;
            };
            stats.stepped_rows += 1;
            if (out.faulted or out.next_state == STATE_FAULTED) {
                stats.faulted_rows += 1;
            } else if (out.next_state == STATE_CANCELLED) {
                stats.cancelled_rows += 1;
            } else if (out.next_state == STATE_COMPLETED) {
                stats.completed_rows += 1;
            }
        }
        return stats;
    }

    /// Cancel a single row, propagating to `cancel_hook` (e.g. reverse-order `yield*` unwind)
    /// while holding `STATE_RUNNING` re-entrancy guard. Idempotent on terminal rows (0 fuel).
    pub fn cancelRow(self: *CoroBatch, row: usize) CoroSchedulerError!bool {
        if (row >= self.len) return error.InvalidRow;
        const prev = CoroFrameHeader.unpackHeaderU32(self.header_u32_0[row], self.wake_param[row]);
        if (prev.state == STATE_RUNNING) {
            self.reentrancy_trap_count += 1;
            return error.BorrowConflict;
        }
        if (isTerminalState(prev.state)) return false;

        const running_hdr = CoroFrameHeader{
            .state = STATE_RUNNING,
            .wait_kind = prev.wait_kind,
            .coro_flags = prev.coro_flags | CORO_FLAG_IN_FINALLY,
            .wake_param = prev.wake_param,
        };
        self.header_u32_0[row] = running_hdr.packHeaderU32();
        if (self.cancel_hook) |hook| {
            hook.cancel_fn(hook.ctx, row);
        }

        const cancelled_hdr = CoroFrameHeader{
            .state = STATE_CANCELLED,
            .wait_kind = 0,
            .coro_flags = prev.coro_flags & ~@as(u8, CORO_FLAG_IN_FINALLY),
            .wake_param = 0,
        };
        self.header_u32_0[row] = cancelled_hdr.packHeaderU32();
        self.wake_param[row] = 0;
        self.signal_mask[row] = 0;
        self.markRowDirty(row);
        return true;
    }

    pub fn hasRunningRows(self: *const CoroBatch) bool {
        for (self.header_u32_0[0..self.len]) |h| {
            if (@as(u16, @truncate(h)) == STATE_RUNNING) return true;
        }
        return false;
    }
};

// ============================================================================
// Unit Tests
// ============================================================================
test "coro-scheduler layout invariants match locked 12B YieldWait and 8B CoroFrameHeader" {
    const w = YieldWait.waitTicksOrSignal(6, 0xA5A5_0001);
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(YieldWait));
    try std.testing.expectEqual(@as(u8, 5), w.kind);
    try std.testing.expectEqual(@as(u32, 6), w.arg_u32);
    try std.testing.expectEqual(@as(u32, 0xA5A5_0001), w.signalMask());

    const hdr = CoroFrameHeader{
        .state = 42,
        .wait_kind = @intFromEnum(WaitKind.wait_ticks_or_signal),
        .coro_flags = CORO_FLAG_HAS_REF_SLOTS | CORO_FLAG_HAS_SIGNAL_MASK,
        .wake_param = 0x1234_5678,
    };
    const packed_w0 = hdr.packHeaderU32();
    const unpacked = CoroFrameHeader.unpackHeaderU32(packed_w0, 0x1234_5678);
    try std.testing.expectEqual(hdr, unpacked);
    try std.testing.expect(unpacked.hasRefSlots());
    try std.testing.expect(unpacked.hasSignalMask());
    try std.testing.expect(!unpacked.inFinally());
    try std.testing.expect(!unpacked.isDone());
    try std.testing.expectEqual(@as(u16, 65532), STATE_RUNNING);
    try std.testing.expectEqual(STATE_DONE, STATE_COMPLETED);

    const compact = CoroFrameLayout{ .ref_slot_count = 15, .val_bytes = 120, .val_align = 8 };
    try std.testing.expect(compact.usesCompactObj8());
    const overflow_refs = CoroFrameLayout{ .ref_slot_count = 16, .val_bytes = 0, .val_align = 8 };
    try std.testing.expect(!overflow_refs.usesCompactObj8());
    const overflow_vals = CoroFrameLayout{ .ref_slot_count = 1, .val_bytes = 128, .val_align = 16 };
    try std.testing.expect(!overflow_vals.usesCompactObj8());
}

test "coro-scheduler wrap-safe u32 tick pre-filter across 0xFFFF_FFF0 -> 0x0000_0020" {
    const start: u32 = 0xFFFF_FFF0;
    const wake_soon: u32 = start +% 0x10; // 0x0000_0000
    const wake_later: u32 = start +% 0x30; // 0x0000_0020
    try std.testing.expect(isTickPending(wake_soon, start));
    try std.testing.expect(isTickPending(wake_later, 0x0000_001F));
    try std.testing.expect(isTickReady(wake_soon, 0x0000_0000));
    try std.testing.expect(isTickReady(wake_soon, 0x0000_0020));
    try std.testing.expect(isTickReady(wake_later, 0x0000_0020));
    try std.testing.expect(isTickReady(wake_later, 0x0000_0050));

    var batch = try CoroBatch.init(std.testing.allocator, 4, 8);
    defer batch.deinit();
    const r0 = try batch.spawn(0, &.{});
    const r1 = try batch.spawn(0, &.{});
    const r2 = try batch.spawn(0, &.{});
    try batch.applyYieldWait(r0, 1, YieldWait.waitTicks(16), start, 1.0 / 60.0, null); // 0x0000_0000
    try batch.applyYieldWait(r1, 1, YieldWait.waitTicks(48), start, 1.0 / 60.0, null); // 0x0000_0020
    try batch.applyYieldWait(r2, 1, YieldWait.waitTicks(0), start, 1.0 / 60.0, null); // 0xFFFF_FFF1

    var ready: [4]usize = undefined;
    try std.testing.expectEqual(@as(usize, 0), batch.collectReadyRows(start, .{}, &ready));
    const n1 = batch.collectReadyRows(0xFFFF_FFF1, .{}, &ready);
    try std.testing.expectEqualSlices(usize, &.{r2}, ready[0..n1]);
    const n2 = batch.collectReadyRows(0x0000_0000, .{}, &ready);
    try std.testing.expectEqualSlices(usize, &.{ r0, r2 }, ready[0..n2]);
    const n3 = batch.collectReadyRows(0x0000_0020, .{}, &ready);
    try std.testing.expectEqualSlices(usize, &.{ r0, r1, r2 }, ready[0..n3]);
}

test "coro-scheduler SIMD lane boundaries 1, 7, 8, 15, 16, 65 rows" {
    const counts = [_]usize{ 0, 1, 7, 8, 15, 16, 65 };
    var ready_buf: [65]usize = undefined;
    var expected: [65]usize = undefined;

    for (counts) |cnt| {
        var batch = try CoroBatch.init(std.testing.allocator, cnt, 0);
        defer batch.deinit();
        var exp_len: usize = 0;
        const cur: u32 = 0xFFFF_FFFC;
        for (0..cnt) |row| {
            _ = try batch.spawn(0, &.{});
            if (row % 3 == 0) {
                // Created row at high wrapped tick must still be ready immediately!
                expected[exp_len] = row;
                exp_len += 1;
            } else if (row % 3 == 1) {
                try batch.applyYieldWait(row, 1, YieldWait.waitTicks(4), cur, 1.0 / 60.0, null); // wraps to 0
                expected[exp_len] = row;
                exp_len += 1;
            } else {
                try batch.applyYieldWait(row, 1, YieldWait.waitTicks(12), cur, 1.0 / 60.0, null); // wraps to 8
            }
        }
        const got_n = batch.collectReadyRows(0x0000_0002, .{}, &ready_buf);
        try std.testing.expectEqualSlices(usize, expected[0..exp_len], ready_buf[0..got_n]);
    }
}

test "coro-scheduler signal wake, ticks_or_signal, fixed_seconds, aos_dirty/syncRowToPacked, cancel" {
    var batch = try CoroBatch.init(std.testing.allocator, 8, 8);
    defer batch.deinit();
    const dt: f32 = 1.0 / 60.0;

    const r_sig = try batch.spawn(0, &.{});
    const r_tos = try batch.spawn(0, &.{});
    const r_sec = try batch.spawn(0, &.{});
    const r_sub = try batch.spawn(0, &.{});

    try batch.applyYieldWait(r_sig, 1, YieldWait.waitSignal(77), 100, dt, null);
    try batch.applyYieldWait(r_tos, 2, YieldWait.waitTicksOrSignal(10, 0x05), 100, dt, null);
    try batch.applyYieldWait(r_sec, 3, YieldWait.waitFixedSeconds(0.1), 100, dt, null);
    try batch.applyYieldWait(r_sub, 4, YieldWait.subCoroDone(9), 100, dt, null);
    try std.testing.expectEqual(@as(u32, 106), (try batch.getHeader(r_sec)).wake_param);
    try std.testing.expect(batch.aos_dirty);
    try std.testing.expect(batch.isRowDirty(r_sig));
    try std.testing.expectEqual(@as(u16, 0), (try batch.getAosHeader(r_sig)).state);

    // Sub-tick accumulation carries remainder across yields cleanly.
    var rem: f32 = 0.0;
    try std.testing.expectEqual(@as(u32, 1), fixedSecondsToTicks(0.025, dt, &rem));
    try std.testing.expectEqual(@as(u32, 2), fixedSecondsToTicks(0.025, dt, &rem));

    // Sync single row to packed AoS, leaving remaining rows dirty.
    batch.syncRowToPacked(r_sig);
    try std.testing.expect(!batch.isRowDirty(r_sig));
    try std.testing.expectEqual(@as(u16, 1), (try batch.getAosHeader(r_sig)).state);
    try std.testing.expect(batch.isRowDirty(r_tos));

    const synced_rest = batch.syncDirtyToPacked();
    try std.testing.expectEqual(@as(usize, 3), synced_rest);
    try std.testing.expect(!batch.aos_dirty);
    try std.testing.expectEqual(@as(u32, 110), (try batch.getAosHeader(r_tos)).wake_param);

    var ready: [8]usize = undefined;
    // Exact signal ID wakes wait_signal only.
    try std.testing.expectEqualSlices(usize, &.{r_sig}, ready[0..batch.collectReadyRows(101, .{ .signal_id = 77 }, &ready)]);
    // Bitmask hit wakes wait_ticks_or_signal early (before tick 110).
    try std.testing.expectEqualSlices(usize, &.{r_tos}, ready[0..batch.collectReadyRows(101, .{ .signal_mask = 0x04 }, &ready)]);
    // Timeout wakes r_sec at 106 and r_tos at 110; sub_coro_done stays asleep until woken.
    try std.testing.expectEqualSlices(usize, &.{r_sec}, ready[0..batch.collectReadyRows(106, .{}, &ready)]);
    try std.testing.expectEqualSlices(usize, &.{ r_tos, r_sec }, ready[0..batch.collectReadyRows(110, .{}, &ready)]);
    try batch.wakeSubCoroDone(r_sub, 110);
    try std.testing.expectEqualSlices(usize, &.{ r_tos, r_sec, r_sub }, ready[0..batch.collectReadyRows(110, .{}, &ready)]);

    // Cancel propagation hook & re-entrancy guard.
    var cancel_order = [_]usize{ 99, 99 };
    var cancel_len: usize = 0;
    const CancelCtx = struct {
        b: *CoroBatch,
        order: *[2]usize,
        n: *usize,
        fn onCancel(raw: ?*anyopaque, row: usize) void {
            const c: *@This() = @ptrCast(@alignCast(raw.?));
            c.order[c.n.*] = row;
            c.n.* += 1;
            // Re-entering cancel on the same RUNNING row must fail closed with BorrowConflict!
            std.testing.expectError(error.BorrowConflict, c.b.cancelRow(row)) catch unreachable;
        }
    };
    var cctx = CancelCtx{ .b = &batch, .order = &cancel_order, .n = &cancel_len };
    batch.cancel_hook = .{ .ctx = &cctx, .cancel_fn = &CancelCtx.onCancel };
    try std.testing.expect(try batch.cancelRow(r_sub));
    try std.testing.expectEqual(@as(usize, 1), cancel_len);
    try std.testing.expectEqual(r_sub, cancel_order[0]);
    try std.testing.expectEqual(@as(u64, 1), batch.reentrancy_trap_count);
    try std.testing.expectEqual(STATE_CANCELLED, (try batch.getHeader(r_sub)).state);
    try std.testing.expect(!try batch.cancelRow(r_sub)); // idempotent

    // Step driver & DynamicChunk bridge check.
    const StepCtx = struct {
        fn step(_: ?*anyopaque, _: usize, prev: CoroFrameHeader, action: u8, input: u32) !StepOutcome {
            try std.testing.expectEqual(ACTION_RESUME, action);
            if (prev.state == 2 and input == 9) return .{ .next_state = STATE_COMPLETED };
            return .{ .next_state = prev.state + 1, .wait = YieldWait.waitTicks(2) };
        }
    };
    const st = try batch.stepReadyRows(101, dt, .{ .signal_mask = 0x01 }, 9, &ready, null, struct {
        fn s(c: ?*anyopaque, r: usize, p: CoroFrameHeader, a: u8, inp: u32) StepOutcome {
            return StepCtx.step(c, r, p, a, inp) catch .{ .next_state = STATE_FAULTED, .faulted = true };
        }
    }.s);
    try std.testing.expectEqual(@as(usize, 1), st.stepped_rows);
    try std.testing.expectEqual(@as(usize, 1), st.completed_rows);
    try std.testing.expect(batch.isRowDirty(r_tos));
    _ = batch.syncDirtyToPacked();
    try std.testing.expectEqual(STATE_DONE, (try batch.getAosHeader(r_tos)).state);

    var world = storage.DynamicEcsWorld.init(std.testing.allocator);
    defer world.deinit();
    const cid = try world.registerComponentSchema("PatrolCoro", &.{
        .{ .name = "header_u32_0", .kind = .u32 },
        .{ .name = "wake_param", .kind = .u32 },
        .{ .name = "signal_mask", .kind = .u32 },
    });
    const e0 = try world.spawn(storage.DynamicEcsWorld.maskFor(cid));
    try world.setFieldU32(e0, cid, 0, (CoroFrameHeader{
        .state = 1,
        .wait_kind = @intFromEnum(WaitKind.wait_ticks_or_signal),
        .coro_flags = CORO_FLAG_HAS_SIGNAL_MASK,
        .wake_param = 200,
    }).packHeaderU32());
    try world.setFieldU32(e0, cid, 1, 200);
    try world.setFieldU32(e0, cid, 2, 0x08);
    const chunk = world.archetypes.items[0].chunks.items[0];
    const col = chunk.findColumn(cid).?;
    const dyn_n = try prefilterDynamicChunk(col, 0, col, 1, col, 2, chunk.len, 100, .{ .signal_mask = 0x08 }, &ready);
    try std.testing.expectEqual(@as(usize, 1), dyn_n);
    var dirty = true;
    syncDynamicChunkDirtyRows(col, ready[0..dyn_n], &dirty);
    try std.testing.expect(!dirty);

    // fixedSecondsToTicks uses unscaled snap_eps (no premature round-up on large ratios) and clamps overflow.
    var rem_big: f32 = 0.0;
    try std.testing.expectEqual(@as(u32, 9999), fixedSecondsToTicks(9999.999, 1.0, &rem_big));
    try std.testing.expectEqual(MAX_WRAP_SAFE_TICK_DELTA, fixedSecondsToTicks(1.0e12, dt, &rem_big));
    try std.testing.expectEqual(@as(f32, 0.0), rem_big);

    // prefilterReadyRows clamps row_count to signal_masks.len when non-null.
    const short_hdrs: [10]u32 = @splat(0);
    const short_wakes: [10]u32 = @splat(0);
    const short_smasks: [4]u32 = @splat(0);
    var short_out: [10]usize = undefined;
    try std.testing.expectEqual(@as(usize, 4), prefilterReadyRows(&short_hdrs, &short_wakes, &short_smasks, 10, 0, .{ .signal_mask = 1 }, &short_out));

    // setRowSignalMask and applyYieldWait(.wait_signal) preserve mask and sync CORO_FLAG_HAS_SIGNAL_MASK.
    const r_mask = try batch.spawn(0, &.{});
    try batch.setRowSignalMask(r_mask, 0x0A);
    try std.testing.expect((try batch.getHeader(r_mask)).hasSignalMask());
    try batch.applyYieldWait(r_mask, 5, YieldWait.waitSignal(33), 100, dt, null);
    try std.testing.expectEqual(@as(u32, 0x0A), batch.signal_mask[r_mask]);
    try std.testing.expect((try batch.getHeader(r_mask)).hasSignalMask());
    try batch.setRowSignalMask(r_mask, 0);
    try std.testing.expect(!(try batch.getHeader(r_mask)).hasSignalMask());
    try std.testing.expect(batch.isRowDirty(r_mask));
}
