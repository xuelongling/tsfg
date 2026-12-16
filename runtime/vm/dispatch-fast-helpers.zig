// SPDX-License-Identifier: MIT
//! Inline Hot-Path Helpers & Cold Out-of-Line Handlers for `dispatch-fast.zig`.
//!
//! Keeps `dispatch-fast.zig` compact (< 700 LOC) and icache-friendly by placing inline
//! field/array/super-field/super-span/frame helpers alongside `noinline` trap, deopt,
//! and slow-opcode handlers in a dedicated module.

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const numeric_ops = @import("../core/numeric-ops.zig");
const predecode = @import("predecode.zig");
const super_mod = @import("superinstructions.zig");
const reg_file_mod = @import("reg-file.zig");
const call_frames_mod = @import("call-frames.zig");
const dispatch_simd = @import("dispatch-simd.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const Op = types.Op;
const ValTag = types.ValTag;
const TypedVal = types.TypedVal;
const VmRegFile = reg_file_mod.VmRegFile;
const RefBitSet = reg_file_mod.RefBitSet;
const ArithKind = super_mod.ArithKind;
const CmpKind = super_mod.CmpKind;
const PredecodedInst = predecode.PredecodedInst;
const VmCallFrame = call_frames_mod.VmCallFrame;
const TrapCtx = dispatch_fast.TrapCtx;
const FrameExecCtx = dispatch_fast.FrameExecCtx;
const StepOutcome = dispatch_fast.StepOutcome;

pub inline fn rI32(scalars: [*]align(16) u64, r: u16) i32 {
    return @bitCast(@as(u32, @truncate(scalars[r])));
}
pub inline fn rU32(scalars: [*]align(16) u64, r: u16) u32 {
    return @truncate(scalars[r]);
}
pub inline fn rF32(scalars: [*]align(16) u64, r: u16) f32 {
    return @bitCast(@as(u32, @truncate(scalars[r])));
}
pub inline fn rF64(scalars: [*]align(16) u64, tags: [*]ValTag, r: u16) f64 {
    const raw = scalars[r];
    if (tags[r] == .f64) return @bitCast(raw);
    return switch (tags[r]) {
        .f32 => @floatCast(@as(f32, @bitCast(@as(u32, @truncate(raw))))),
        .i64 => @floatFromInt(@as(i64, @bitCast(raw))),
        .u64 => @floatFromInt(raw),
        .u32 => @floatFromInt(@as(u32, @truncate(raw))),
        else => @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(raw))))),
    };
}
pub inline fn evalCmp(kind: CmpKind, scalars: [*]align(16) u64, a: u16, b: u16) bool {
    return switch (kind) {
        .lt_i32 => rI32(scalars, a) < rI32(scalars, b),
        .le_i32 => rI32(scalars, a) <= rI32(scalars, b),
        .gt_i32 => rI32(scalars, a) > rI32(scalars, b),
        .ge_i32 => rI32(scalars, a) >= rI32(scalars, b),
        .lt_u32 => rU32(scalars, a) < rU32(scalars, b),
        .le_u32 => rU32(scalars, a) <= rU32(scalars, b),
        .gt_u32 => rU32(scalars, a) > rU32(scalars, b),
        .ge_u32 => rU32(scalars, a) >= rU32(scalars, b),
    };
}
pub inline fn syncFuel(self: *VmInstance, fuel_snap: *u64, fuel_rem: u64) void {
    const delta = fuel_snap.* - fuel_rem;
    if (delta != 0) {
        self.fuel = fuel_rem;
        self.fuel_consumed += delta;
        self.rt.total_fuel_consumed +|= delta;
        fuel_snap.* = fuel_rem;
    }
}
pub inline fn pcFromIp(ip: [*]align(16) const PredecodedInst, base: [*]align(16) const PredecodedInst) usize {
    return (@intFromPtr(ip) - @intFromPtr(base)) >> 4;
}
pub inline fn writeDyn(scalars: [*]align(16) u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, is_pure: bool, mask: *const RefBitSet, dst: u16, tag: ValTag, bits: u64) void {
    scalars[dst] = bits;
    tags[dst] = tag;
    if (!is_pure and mask.isSet(dst)) refs[dst] = null;
}
pub inline fn toTypedInline(scalars: [*]align(16) u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, slot: u16) TypedVal {
    const tag = tags[slot];
    if (tag.isManagedRef()) {
        const p = refs[slot];
        return .{ .tag = tag, .payload = if (p) |o| o.id else 0, .obj_ptr = p };
    }
    return .{ .tag = tag, .payload = scalars[slot], .obj_ptr = null };
}

/// Inline fast path for `field_get`. Returns `false` if slow/trap path is needed.
pub inline fn execFieldGetFast(scalars: [*]align(16) u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    if (!tags[ins.a].isManagedRef()) return false;
    const obj = refs[ins.a] orelse return false;
    const fidx: usize = ins.b;
    if (fidx >= obj.edges.len or 1 + 2 * fidx + 1 >= obj.scalars.len) {
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .@"undefined", 0);
        return true;
    }
    const raw_tag: u8 = @truncate(obj.scalars[1 + 2 * fidx]);
    const tag: ValTag = if (raw_tag <= 23) @enumFromInt(raw_tag) else .@"undefined";
    if (tag.isManagedRef()) {
        if (obj.edges[fidx]) |child| {
            scalars[ins.dst] = child.id;
            refs[ins.dst] = child;
            tags[ins.dst] = tag;
        } else {
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .@"null", 0);
        }
    } else {
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, tag, obj.scalars[1 + 2 * fidx + 1]);
    }
    return true;
}

/// Inline fast path for `field_set`. Returns `false` if slow/trap path is needed.
pub inline fn execFieldSetFast(self: *VmInstance, scalars: [*]align(16) u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, ins: PredecodedInst) bool {
    if (!tags[ins.a].isManagedRef()) return false;
    const obj = refs[ins.a] orelse return false;
    const fidx: usize = ins.b;
    if (fidx >= obj.edges.len or 1 + 2 * fidx + 1 >= obj.scalars.len) return false;
    const val_tag = tags[ins.dst];
    obj.scalars[1 + 2 * fidx] = @intFromEnum(val_tag);
    obj.scalars[1 + 2 * fidx + 1] = scalars[ins.dst];
    if (val_tag.isManagedRef()) {
        self.rt.gc.writeEdge(obj, fidx, refs[ins.dst]) catch return false;
    } else if (obj.edges[fidx] != null) {
        self.rt.gc.writeEdge(obj, fidx, null) catch return false;
    }
    return true;
}

/// Inline fast path for `array_get` covering BOTH `.array` and `.span` (`Span<T>` / `ReadSpan<T>`)
/// across generic boxed (`kind == 0`) AND all 11 packed scalar array kinds (`kind == 1..11`).
pub inline fn execArrayGetFast(scalars: [*]align(16) u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, recv_reg: u16, idx_i: i32, dst: u16) bool {
    const rtag = tags[recv_reg];
    const obj = refs[recv_reg] orelse return false;
    var arr: *const gc_mod.GcObject = undefined;
    var idx: usize = undefined;
    if (rtag == .array) {
        if (obj.kind != .array_backing or idx_i < 0 or @as(u32, @intCast(idx_i)) >= obj.aux_u32) return false;
        arr = obj;
        idx = @intCast(idx_i);
    } else if (rtag == .span) {
        if (obj.kind != .span_obj or obj.scalars.len < 2 or (obj.scalars[1] & 1) == 0) return false;
        const sp_len: u32 = @truncate(obj.scalars[0] >> 32);
        if (idx_i < 0 or @as(u32, @intCast(idx_i)) >= sp_len) return false;
        arr = obj.edges[0] orelse return false;
        const abs_idx: u32 = @as(u32, @truncate(obj.scalars[0])) + @as(u32, @intCast(idx_i));
        if (arr.kind != .array_backing or abs_idx >= arr.aux_u32) return false;
        idx = abs_idx;
    } else return false;

    const kind = arr.aux_u64;
    if (kind != 0) {
        switch (kind) {
            1 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .u32, arr.bytes[idx]),
            2 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .i32, @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(arr.bytes[idx])))))),
            3 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .bool, if (arr.bytes[idx] != 0) 1 else 0),
            4 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .i32, @as(u32, @bitCast(@as(i32, std.mem.readInt(i16, arr.bytes[idx * 2 ..][0..2], .little))))),
            5 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .u32, std.mem.readInt(u16, arr.bytes[idx * 2 ..][0..2], .little)),
            6 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .i32, std.mem.readInt(u32, arr.bytes[idx * 4 ..][0..4], .little)),
            7 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .u32, std.mem.readInt(u32, arr.bytes[idx * 4 ..][0..4], .little)),
            8 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .f32, std.mem.readInt(u32, arr.bytes[idx * 4 ..][0..4], .little)),
            9 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .i64, std.mem.readInt(u64, arr.bytes[idx * 8 ..][0..8], .little)),
            10 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .u64, std.mem.readInt(u64, arr.bytes[idx * 8 ..][0..8], .little)),
            11 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .f64, std.mem.readInt(u64, arr.bytes[idx * 8 ..][0..8], .little)),
            else => return false,
        }
        return true;
    }
    const raw_tag: u16 = @truncate(arr.scalars[2 * idx]);
    const tag: ValTag = if (raw_tag <= 23) @enumFromInt(@as(u8, @intCast(raw_tag))) else .@"undefined";
    if (tag.isManagedRef()) {
        if (arr.edges[idx]) |child| {
            scalars[dst] = child.id;
            refs[dst] = child;
            tags[dst] = tag;
        } else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, tag, 0);
    } else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, tag, arr.scalars[2 * idx + 1]);
    return true;
}

inline fn writeArrayBackingElem(self: *VmInstance, arr: *gc_mod.GcObject, idx: usize, val_tag: ValTag, val_raw: u64, val_ref: ?*gc_mod.GcObject) bool {
    const kind = arr.aux_u64;
    if (kind != 0) {
        switch (kind) {
            1, 2 => {
                if (val_tag == .f32 or val_tag == .f64) return false;
                arr.bytes[idx] = @truncate(val_raw);
            },
            3 => arr.bytes[idx] = if (val_raw != 0) 1 else 0,
            4, 5 => {
                if (val_tag == .f32 or val_tag == .f64) return false;
                std.mem.writeInt(u16, arr.bytes[idx * 2 ..][0..2], @truncate(val_raw), .little);
            },
            6, 7 => {
                if (val_tag == .f32 or val_tag == .f64) return false;
                std.mem.writeInt(u32, arr.bytes[idx * 4 ..][0..4], @truncate(val_raw), .little);
            },
            8 => {
                if (val_tag != .f32) return false;
                const f: f32 = @bitCast(@as(u32, @truncate(val_raw)));
                const bits: u32 = if (std.math.isNan(f)) types.CANON_NAN_F32 else @truncate(val_raw);
                std.mem.writeInt(u32, arr.bytes[idx * 4 ..][0..4], bits, .little);
            },
            9, 10 => {
                if (val_tag != .i64 and val_tag != .u64) return false;
                std.mem.writeInt(u64, arr.bytes[idx * 8 ..][0..8], val_raw, .little);
            },
            11 => {
                if (val_tag != .f64) return false;
                const d: f64 = @bitCast(val_raw);
                const bits: u64 = if (std.math.isNan(d)) types.CANON_NAN_F64 else val_raw;
                std.mem.writeInt(u64, arr.bytes[idx * 8 ..][0..8], bits, .little);
            },
            else => return false,
        }
        return true;
    }
    if (val_tag.isManagedRef()) {
        arr.scalars[2 * idx] = @as(u64, @intFromEnum(val_tag)) | ((if (val_ref) |c| @as(u64, c.aux_u32) else 0) << 32);
        arr.scalars[2 * idx + 1] = if (val_ref) |c| c.id else 0;
        self.rt.gc.writeEdge(arr, idx, val_ref) catch return false;
    } else {
        arr.scalars[2 * idx] = @intFromEnum(val_tag);
        arr.scalars[2 * idx + 1] = val_raw;
        if (arr.edges[idx] != null) self.rt.gc.writeEdge(arr, idx, null) catch return false;
    }
    return true;
}

/// Inline fast path for `array_set` on `.array` backing (in-bounds overwrite).
pub inline fn execArraySetFast(self: *VmInstance, scalars: [*]align(16) u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, ins: PredecodedInst) bool {
    if (tags[ins.a] != .array) return false;
    const arr = refs[ins.a] orelse return false;
    const idx_i = rI32(scalars, ins.b);
    if (arr.kind != .array_backing or idx_i < 0 or @as(u32, @intCast(idx_i)) >= arr.aux_u32) return false;
    return writeArrayBackingElem(self, arr, @intCast(idx_i), tags[ins.dst], scalars[ins.dst], refs[ins.dst]);
}

/// Inline fast path for `span_set` on live mutable `.span` (`Span<T>`).
pub inline fn execSpanSetFast(self: *VmInstance, scalars: [*]align(16) u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, ins: PredecodedInst) bool {
    if (tags[ins.a] != .span) return false;
    const sp = refs[ins.a] orelse return false;
    if (sp.kind != .span_obj or sp.scalars.len < 2 or (sp.scalars[1] & 3) != 3) return false;
    const idx_i = rI32(scalars, ins.b);
    const sp_len: u32 = @truncate(sp.scalars[0] >> 32);
    if (idx_i < 0 or @as(u32, @intCast(idx_i)) >= sp_len) return false;
    const arr = sp.edges[0] orelse return false;
    const abs_idx: u32 = @as(u32, @truncate(sp.scalars[0])) + @as(u32, @intCast(idx_i));
    if (arr.kind != .array_backing or abs_idx >= arr.aux_u32) return false;
    return writeArrayBackingElem(self, arr, abs_idx, tags[ins.dst], scalars[ins.dst], refs[ins.dst]);
}

/// Inline fast path for `bit_and` (0), `bit_or` (1), `bit_xor` (2).
pub inline fn execBitOpFast(comptime kind: u2, scalars: [*]align(16) u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) void {
    const ta = tags[ins.a];
    const tb = tags[ins.b];
    if (ta == .u64 or tb == .u64) {
        const av = scalars[ins.a];
        const bv = scalars[ins.b];
        const res = switch (kind) { 0 => av & bv, 1 => av | bv, else => av ^ bv };
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u64, res);
    } else if (ta == .i64 or tb == .i64) {
        const av: u64 = if (ta == .i64) scalars[ins.a] else @bitCast(@as(i64, rI32(scalars, ins.a)));
        const bv: u64 = if (tb == .i64) scalars[ins.b] else @bitCast(@as(i64, rI32(scalars, ins.b)));
        const res = switch (kind) { 0 => av & bv, 1 => av | bv, else => av ^ bv };
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i64, res);
    } else if (ta == .u32 or tb == .u32) {
        const av = rU32(scalars, ins.a);
        const bv = rU32(scalars, ins.b);
        const res: u32 = switch (kind) { 0 => av & bv, 1 => av | bv, else => av ^ bv };
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, res);
    } else {
        const av = rI32(scalars, ins.a);
        const bv = rI32(scalars, ins.b);
        const res: i32 = switch (kind) { 0 => av & bv, 1 => av | bv, else => av ^ bv };
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(res)));
    }
}

/// Inline fast path for `bit_not`.
pub inline fn execBitNotFast(scalars: [*]align(16) u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) void {
    const ta = tags[ins.a];
    if (ta == .u64) {
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u64, ~scalars[ins.a]);
    } else if (ta == .i64) {
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i64, ~scalars[ins.a]);
    } else if (ta == .u32) {
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, ~rU32(scalars, ins.a));
    } else {
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(~rI32(scalars, ins.a))));
    }
}

/// Inline fast path for `int_wrap`.
pub inline fn execIntWrapFast(scalars: [*]align(16) u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) void {
    const raw = scalars[ins.a];
    switch (ins.imm32) {
        8 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(raw)))))))),
        -8 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, @as(u8, @truncate(raw))),
        16 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(raw)))))))),
        -16 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, @as(u16, @truncate(raw))),
        -32 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, @as(u32, @truncate(raw))),
        -64 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u64, raw),
        64 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i64, raw),
        else => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @truncate(raw))),
    }
}

/// Inline fast path for `conv_scalar` covering all common `wrap_*`, `bits_*`, `checked_to_f32/f64`,
/// and in-range `checked_to_i32/u32` conversions. Returns `false` on narrow trap / exotic case.
pub inline fn execConvScalarFast(scalars: [*]align(16) u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    @setFloatMode(.strict);
    const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(ins.imm32)));
    const st = tags[ins.a];
    const raw = scalars[ins.a];
    switch (conv) {
        .wrap_to_i8 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(raw)))))))),
        .wrap_to_i16 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(raw)))))))),
        .wrap_to_i32 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @truncate(raw))),
        .wrap_to_u8 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, @as(u8, @truncate(raw))),
        .wrap_to_u16 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, @as(u16, @truncate(raw))),
        .wrap_to_u32, .bits_f32_to_u32 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, @as(u32, @truncate(raw))),
        .bits_u32_to_f32, .bits_i32_to_f32 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, @as(u32, @truncate(raw))),
        .bits_f32_to_i32 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @truncate(raw))),
        .checked_to_f32 => {
            if (st == .f32) {
                const f = rF32(scalars, ins.a);
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, if (std.math.isNan(f)) types.CANON_NAN_F32 else @as(u32, @bitCast(f)));
            } else if (st == .i32) {
                const f: f32 = @floatFromInt(rI32(scalars, ins.a));
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, @as(u32, @bitCast(f)));
            } else if (st == .u32) {
                const f: f32 = @floatFromInt(rU32(scalars, ins.a));
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, @as(u32, @bitCast(f)));
            } else return false;
        },
        .checked_to_f64 => {
            const d = rF64(scalars, tags, ins.a);
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, if (std.math.isNan(d)) types.CANON_NAN_F64 else @as(u64, @bitCast(d)));
        },
        .checked_to_i32 => {
            if (st == .i32) {
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @truncate(raw)));
            } else if (st == .u32) {
                const u = rU32(scalars, ins.a);
                if (u > 2147483647) return false;
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, u);
            } else if (st == .f32) {
                const f = rF32(scalars, ins.a);
                if (!std.math.isFinite(f)) return false;
                const t = @trunc(f);
                if (t < -2147483648.0 or t >= 2147483648.0) return false;
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(@as(i32, @intFromFloat(t)))));
            } else return false;
        },
        .checked_to_u32 => {
            if (st == .u32) {
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, @as(u32, @truncate(raw)));
            } else if (st == .i32) {
                const iv = rI32(scalars, ins.a);
                if (iv < 0) return false;
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, @as(u32, @intCast(iv)));
            } else return false;
        },
        else => return false,
    }
    return true;
}

/// Inline fast path for `add_dyn` (0), `sub_dyn` (1), `mul_dyn` (2). Returns `false` for string concat.
pub inline fn execDynArithFast(comptime kind: u2, scalars: [*]align(16) u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    const tl = tags[ins.a];
    const tr = tags[ins.b];
    if (kind == 0 and tl == .string and tr == .string) return false;
    if (tl == .u32 or tr == .u32) {
        if (tl != .f64 and tr != .f64 and tl != .f32 and tr != .f32 and tl != .u64 and tr != .u64 and tl != .i64 and tr != .i64) {
            const av = rU32(scalars, ins.a);
            const bv = rU32(scalars, ins.b);
            const res: u32 = switch (kind) { 0 => av +% bv, 1 => av -% bv, else => av *% bv };
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, res);
            return true;
        }
    }
    if (tl == .i32 and tr == .i32) {
        const av = rI32(scalars, ins.a);
        const bv = rI32(scalars, ins.b);
        const res: i32 = switch (kind) { 0 => av +% bv, 1 => av -% bv, else => av *% bv };
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(res)));
        return true;
    }
    if (tl == .f32 and tr == .f32) {
        const av = rF32(scalars, ins.a);
        const bv = rF32(scalars, ins.b);
        const bits = switch (kind) { 0 => numeric_ops.strictAddF32(av, bv), 1 => numeric_ops.strictSubF32(av, bv), else => numeric_ops.strictMulF32(av, bv) };
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, bits);
        return true;
    }
    if (tl == .f64 or tr == .f64) {
        const av = rF64(scalars, tags, ins.a);
        const bv = rF64(scalars, tags, ins.b);
        const bits = switch (kind) { 0 => numeric_ops.strictAddF64(av, bv), 1 => numeric_ops.strictSubF64(av, bv), else => numeric_ops.strictMulF64(av, bv) };
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, bits);
        return true;
    }
    return false;
}

/// Inline fast path for `strict_eq` (`===` / `!==`).
pub inline fn evalStrictEqFast(scalars: [*]align(16) u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, ins: PredecodedInst) bool {
    const tl = tags[ins.a];
    const tr = tags[ins.b];
    const eq = if (tl != tr) false else switch (tl) {
        .@"undefined", .@"null" => true,
        .f32 => rF32(scalars, ins.a) == rF32(scalars, ins.b),
        .f64 => @as(f64, @bitCast(scalars[ins.a])) == @as(f64, @bitCast(scalars[ins.b])),
        .string => blk: {
            const sl = refs[ins.a] orelse break :blk false;
            const sr = refs[ins.b] orelse break :blk false;
            break :blk sl.kind == .string_obj and sr.kind == .string_obj and rt_mod.stringEquals(sl, sr);
        },
        .ref, .closure, .array, .span, .map, .set => blk: {
            const lo = refs[ins.a];
            const ro = refs[ins.b];
            break :blk if (lo != null and ro != null) lo.?.id == ro.?.id else lo == ro;
        },
        else => scalars[ins.a] == scalars[ins.b],
    };
    return if (ins.imm32 != 0) !eq else eq;
}

/// Inline fast path for `macro_arith_i32` (returns `null` on invalid shift count trap).
pub inline fn evalMacroArithI32Fast(scalars: [*]align(16) u64, ins: PredecodedInst) ?i32 {
    const av = rI32(scalars, ins.a);
    const bv = rI32(scalars, ins.b);
    return switch (@as(bc.MacroArithI32, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
        .madd_i32 => (av *% bv) +% rI32(scalars, bc.unpackMacroRegC(ins.imm32)),
        .msub_i32 => (av *% bv) -% rI32(scalars, bc.unpackMacroRegC(ins.imm32)),
        .add_mul_imm_i32 => (av +% bv) *% bc.unpackMacroImm29(ins.imm32),
        .mul_add_imm_i32 => (av *% bv) +% bc.unpackMacroImm29(ins.imm32),
        .scale_add_i32 => (av *% bc.unpackMacroImm29(ins.imm32)) +% bv,
        .scale_sub_i32 => (av *% bc.unpackMacroImm29(ins.imm32)) -% bv,
        .shl_add_i32 => if (bv < 0 or bv >= 32) null else (av << @as(u5, @intCast(bv))) +% rI32(scalars, bc.unpackMacroRegC(ins.imm32)),
        .clamp_i32 => blk: {
            const hi = rI32(scalars, bc.unpackMacroRegC(ins.imm32));
            const lo_c = if (av < bv) bv else av;
            break :blk if (lo_c > hi) hi else lo_c;
        },
    };
}

/// Inline fast path for `super_local_arith_mov` (dynamic variant).
pub inline fn execSuperLocalArithMovDyn(scalars: [*]align(16) u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) void {
    switch (@as(ArithKind, @enumFromInt(@as(u8, @truncate(ins.extra))))) {
        .add_i32 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) +% rI32(scalars, ins.b)))),
        .sub_i32 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) -% rI32(scalars, ins.b)))),
        .mul_i32 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.a) *% rI32(scalars, ins.b)))),
        .add_f32 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictAddF32(rF32(scalars, ins.a), rF32(scalars, ins.b))),
        .sub_f32 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictSubF32(rF32(scalars, ins.a), rF32(scalars, ins.b))),
        .mul_f32 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictMulF32(rF32(scalars, ins.a), rF32(scalars, ins.b))),
        .add_f64 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, numeric_ops.strictAddF64(rF64(scalars, tags, ins.a), rF64(scalars, tags, ins.b))),
        .sub_f64 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, numeric_ops.strictSubF64(rF64(scalars, tags, ins.a), rF64(scalars, tags, ins.b))),
        .mul_f64 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, numeric_ops.strictMulF64(rF64(scalars, tags, ins.a), rF64(scalars, tags, ins.b))),
    }
}

/// Pop top in-loop callee frame, releasing refs, inline mask, borrows, byte views, hot slot, and depth.
pub inline fn popCalleeFrame(
    self: *VmInstance,
    scalars: [*]align(16) u64,
    refs: [*]?*gc_mod.GcObject,
    tags: [*]ValTag,
    reg_count: u16,
    mask: *const RefBitSet,
    is_pure: bool,
) VmCallFrame {
    if (!is_pure) {
        VmRegFile.clearFrameRefsOnExit(.{ .scalars = scalars, .refs = refs, .tags = tags, .len = reg_count, .may_hold_ref = mask, .is_pure_scalar = false });
    }
    const popped_af = self.reg_file.frames.pop().?;
    if (popped_af.inline_mask_idx != 0xFFFF) self.reg_file.popInlineMask(popped_af.inline_mask_idx);
    self.call_frames.sp -= 1;
    const cf = self.call_frames.frames[self.call_frames.sp];
    self.reg_file.sp = cf.callee_sp_restore;
    if (self.active_byte_views.items.len > cf.callee_byte_view_mark) self.releaseFrameByteViews(cf.callee_byte_view_mark);
    if (self.active_borrows.items.len > cf.callee_borrow_mark) self.releaseFrameBorrows(cf.callee_borrow_mark);
    self.depth -= 1;
    if (cf.callee_hot_slot != 0xFFFF_FFFF) {
        const slot = &self.hot_slots[cf.callee_hot_slot];
        slot.active_frames -= 1;
        if (slot.active_frames == 0) _ = self.reclaimRetiredPatches();
    }
    return cf;
}

/// Cold helper: merge dynamic entry ref mask when a callee receives a ref in a non-static slot.
pub noinline fn buildCalleeInlineMask(
    self: *VmInstance,
    callee_func: *const bc.VerifiedFunction,
    c_tags: [*]ValTag,
    c_refs: [*]?*gc_mod.GcObject,
    copied: usize,
    entry_ref_mask: u64,
    has_high_ref: bool,
) !u16 {
    var needs_merge = has_high_ref;
    if (!needs_merge) {
        var m = entry_ref_mask;
        while (m != 0) {
            const bit: usize = @ctz(m);
            m &= m - 1;
            if (bit < bc.MAX_REGS and !callee_func.predecoded.may_hold_ref.isSet(bit)) {
                needs_merge = true;
                break;
            }
        }
    }
    if (!needs_merge) return 0xFFFF;
    var merged = callee_func.predecoded.may_hold_ref;
    var m = entry_ref_mask;
    while (m != 0) {
        const bit: usize = @ctz(m);
        m &= m - 1;
        if (bit < bc.MAX_REGS) merged.set(bit);
    }
    if (has_high_ref) {
        for (64..copied) |hi| {
            if (hi < bc.MAX_REGS and c_tags[hi].isManagedRef() and c_refs[hi] != null) merged.set(hi);
        }
    }
    predecode.propagateRefClosure(callee_func.unfused_ops, &merged);
    return self.reg_file.pushInlineMask(self.rt.allocator, merged);
}

/// Cold trap + full in-loop unwind helper (keeps cold trap code completely off hot icache).
pub noinline fn trapAndUnwind(
    self: *VmInstance,
    fuel_snap: *u64,
    fuel_rem: u64,
    entry_cf_sp: usize,
    entry_cs_len: usize,
    cur_mod: *const bc.VerifiedModule,
    cur_func: *const bc.VerifiedFunction,
    cur_fn_idx: u32,
    cur_pc: usize,
    blk_start: usize,
    phys_ops: u64,
    cur_frame_idx: usize,
    scalars: [*]align(16) u64,
    refs: [*]?*gc_mod.GcObject,
    tags: [*]ValTag,
    cur_reg_count: u16,
    cur_is_pure: bool,
    orig_pc_override: ?usize,
    trap_cost: u64,
    code: []const u8,
    rule: []const u8,
) TypedVal {
    syncFuel(self, fuel_snap, fuel_rem);
    call_frames_mod.syncVmCallStackForCold(self, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, cur_pc);
    const tctx = TrapCtx{ .func = cur_func, .use_fused = true, .blk_start = blk_start, .blk_base_phys = phys_ops, .cur_pc = cur_pc };
    if (orig_pc_override) |opc| {
        self.trapAtOrigPc(tctx, opc, trap_cost, code, rule);
    } else {
        self.trapAt(tctx, 0, trap_cost, code, rule);
    }
    call_frames_mod.unwindAllInLoopFrames(self, entry_cf_sp, entry_cs_len, cur_frame_idx, scalars, refs, tags, cur_reg_count, cur_is_pure);
    return TypedVal.undef();
}

inline fn slowOpNeedsCallStackSync(op_e: Op) bool {
    return switch (op_e) {
        .call_direct, .call_method, .call_hot, .call_vtable, .call_indirect, .call_host, .host_call => true,
        else => false,
    };
}

/// Cold out-of-line slow opcode executor (skips `syncVmCallStackForCold` on non-call top-frame ops!).
pub noinline fn execSlowStepCold(
    self: *VmInstance,
    entry_cf_sp: usize,
    entry_cs_len: usize,
    cur_mod: *const bc.VerifiedModule,
    cur_func: *const bc.VerifiedFunction,
    cur_fn_idx: u32,
    cur_pc: usize,
    blk_start: usize,
    blk_cost: u64,
    phys_ops: u64,
    cur_base_sp: usize,
    cur_frame_idx: usize,
    scalars: [*]align(16) u64,
    refs: [*]?*gc_mod.GcObject,
    tags: [*]ValTag,
    cur_reg_count: u16,
    cur_mask: *const RefBitSet,
    cur_pure: bool,
    ins: PredecodedInst,
) StepOutcome {
    const op_e: Op = @enumFromInt(ins.op);
    if (self.call_frames.sp > entry_cf_sp or slowOpNeedsCallStackSync(op_e)) {
        call_frames_mod.syncVmCallStackForCold(self, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, cur_pc);
    } else {
        self.cur_fn_idx = cur_fn_idx;
        self.cur_mod = cur_mod;
    }
    const tctx = TrapCtx{ .func = cur_func, .use_fused = true, .blk_start = blk_start, .blk_base_phys = phys_ops, .cur_pc = cur_pc };
    var dummy_mask: RefBitSet = undefined;
    var tmp_fctx = FrameExecCtx{
        .frame = .{ .scalars = scalars, .refs = refs, .tags = tags, .len = cur_reg_count, .may_hold_ref = cur_mask, .is_pure_scalar = cur_pure },
        .frame_idx = cur_frame_idx,
        .eff_mask = &dummy_mask,
        .base_sp = cur_base_sp,
    };
    const step: StepOutcome = if (ins.op >= 200)
        super_mod.execSuperOp(self, cur_mod, cur_func, tmp_fctx.frame, ins, op_e, tctx)
    else if (ins.op >= 184 and ins.op <= 195)
        dispatch_simd.execSimdOp(self, tmp_fctx.frame, ins, op_e, tctx)
    else
        self.execBaseOp(cur_mod, cur_func, true, cur_func.predecoded.fused_handlers, &tmp_fctx, ins, op_e, tctx, blk_cost);
    self.call_stack_len = entry_cs_len;
    return step;
}

/// Cold out-of-line unfused fallback for mid-block physical budget / guard miss.
pub noinline fn execDeoptCold(
    self: *VmInstance,
    entry_cf_sp: usize,
    entry_cs_len: usize,
    cur_mod: *const bc.VerifiedModule,
    cur_func: *const bc.VerifiedFunction,
    cur_fn_idx: u32,
    cur_pc: usize,
    cur_base_sp: usize,
    cur_frame_idx: usize,
    scalars: [*]align(16) u64,
    refs: [*]?*gc_mod.GcObject,
    tags: [*]ValTag,
    cur_reg_count: u16,
    cur_mask: *const RefBitSet,
    cur_pure: bool,
    deopt_orig_pc: usize,
) TypedVal {
    call_frames_mod.syncVmCallStackForCold(self, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, cur_pc);
    var dummy_mask: RefBitSet = undefined;
    var tmp_fctx = FrameExecCtx{
        .frame = .{ .scalars = scalars, .refs = refs, .tags = tags, .len = cur_reg_count, .may_hold_ref = cur_mask, .is_pure_scalar = cur_pure },
        .frame_idx = cur_frame_idx,
        .eff_mask = &dummy_mask,
        .base_sp = cur_base_sp,
    };
    const rv = dispatch_fast.execUnfusedFrom(self, cur_mod, cur_func, &tmp_fctx, deopt_orig_pc);
    self.call_stack_len = entry_cs_len;
    return rv;
}
