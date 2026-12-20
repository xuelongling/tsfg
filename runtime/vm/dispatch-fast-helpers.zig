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
const regtypes = @import("predecode-regtypes.zig");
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

pub inline fn rI32(scalars: [*]u64, r: u16) i32 {
    @setRuntimeSafety(false);
    return @bitCast(@as(u32, @truncate(scalars[r])));
}
pub inline fn rU32(scalars: [*]u64, r: u16) u32 {
    return @truncate(scalars[r]);
}
pub inline fn rF32(scalars: [*]u64, r: u16) f32 {
    return @bitCast(@as(u32, @truncate(scalars[r])));
}
pub inline fn storeStrictF64(scalars: [*]u64, dst: u16, res: f64) void {
    @setFloatMode(.strict);
    if (res != res) {
        @branchHint(.unlikely);
        scalars[dst] = types.CANON_NAN_F64;
        return;
    }
    @as(*f64, @ptrCast(scalars + dst)).* = res;
}
pub inline fn storeStrictF32(scalars: [*]u64, dst: u16, res: f32) void {
    @setFloatMode(.strict);
    if (res != res) {
        @branchHint(.unlikely);
        scalars[dst] = types.CANON_NAN_F32;
        return;
    }
    scalars[dst] = @as(u32, @bitCast(res));
}
pub inline fn rF64(scalars: [*]u64, tags: [*]ValTag, r: u16) f64 {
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
pub inline fn evalStrictEqRegs(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, a: u16, b: u16, is_ne: bool) bool {
    const tl = tags[a];
    const tr = tags[b];
    const eq = if (tl != tr) false else switch (tl) {
        .@"undefined", .@"null" => true,
        .f32 => rF32(scalars, a) == rF32(scalars, b),
        .f64 => @as(f64, @bitCast(scalars[a])) == @as(f64, @bitCast(scalars[b])),
        .string => blk: {
            const sl = refs[a] orelse break :blk false;
            const sr = refs[b] orelse break :blk false;
            break :blk sl.kind == .string_obj and sr.kind == .string_obj and rt_mod.stringEquals(sl, sr);
        },
        .ref, .closure, .array, .span, .map, .set => blk: {
            const lo = refs[a];
            const ro = refs[b];
            break :blk if (lo != null and ro != null) lo.?.id == ro.?.id else lo == ro;
        },
        else => scalars[a] == scalars[b],
    };
    return if (is_ne) !eq else eq;
}

pub inline fn evalCmpExtra(extra: u32, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, a: u16, b: u16) bool {
    const kind: CmpKind = @enumFromInt(@as(u8, @truncate(extra & 0xFF)));
    if ((extra & regtypes.CMP_EXTRA_STATIC_F64) != 0) {
        const fa: f64 = @bitCast(scalars[a]);
        const fb: f64 = @bitCast(scalars[b]);
        return switch (kind) {
            .lt_f64 => fa < fb,
            .le_f64 => fa <= fb,
            .gt_f64 => fa > fb,
            .ge_f64 => fa >= fb,
            else => evalCmp(kind, scalars, refs, tags, a, b),
        };
    }
    return evalCmp(kind, scalars, refs, tags, a, b);
}

pub inline fn evalCmp(kind: CmpKind, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, a: u16, b: u16) bool {
    return switch (kind) {
        .lt_i32 => rI32(scalars, a) < rI32(scalars, b),
        .le_i32 => rI32(scalars, a) <= rI32(scalars, b),
        .gt_i32 => rI32(scalars, a) > rI32(scalars, b),
        .ge_i32 => rI32(scalars, a) >= rI32(scalars, b),
        .lt_u32 => rU32(scalars, a) < rU32(scalars, b),
        .le_u32 => rU32(scalars, a) <= rU32(scalars, b),
        .gt_u32 => rU32(scalars, a) > rU32(scalars, b),
        .ge_u32 => rU32(scalars, a) >= rU32(scalars, b),
        .lt_f64 => rF64(scalars, tags, a) < rF64(scalars, tags, b),
        .le_f64 => rF64(scalars, tags, a) <= rF64(scalars, tags, b),
        .gt_f64 => rF64(scalars, tags, a) > rF64(scalars, tags, b),
        .ge_f64 => rF64(scalars, tags, a) >= rF64(scalars, tags, b),
        .lt_f32 => rF32(scalars, a) < rF32(scalars, b),
        .le_f32 => rF32(scalars, a) <= rF32(scalars, b),
        .gt_f32 => rF32(scalars, a) > rF32(scalars, b),
        .ge_f32 => rF32(scalars, a) >= rF32(scalars, b),
        .eq_strict => evalStrictEqRegs(scalars, refs, tags, a, b, false),
        .ne_strict => evalStrictEqRegs(scalars, refs, tags, a, b, true),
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
pub inline fn writeDyn(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, is_pure: bool, mask: *const RefBitSet, dst: u16, tag: ValTag, bits: u64) void {
    scalars[dst] = bits;
    tags[dst] = tag;
    if (!is_pure and mask.isSet(dst)) refs[dst] = null;
}
pub inline fn toTypedInline(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, slot: u16) TypedVal {
    const tag = tags[slot];
    if (tag.isManagedRef()) {
        const p = refs[slot];
        return .{ .tag = tag, .payload = if (p) |o| o.id else 0, .obj_ptr = p };
    }
    return .{ .tag = tag, .payload = scalars[slot], .obj_ptr = null };
}

/// Inline fast path for `field_get`. Returns `false` if slow/trap path is needed.

/// Branchless inline scalar base pointer (`obj + 112`) for fixed-payload GcObjects
/// (`.class_instance`, `.closure_env`, `.closure_obj`, `.value_box`, `.span_obj`),
/// which never call `resizePayload` and always store `scalars` inline immediately after the 112-byte header.
pub inline fn objFixedScalarsConst(obj: *const gc_mod.GcObject) [*]const u64 {
    @setRuntimeSafety(false);
    return @ptrCast(@alignCast(@as([*]const u8, @ptrCast(obj)) + 112));
}
pub inline fn objFixedScalarsMut(obj: *gc_mod.GcObject) [*]u64 {
    @setRuntimeSafety(false);
    return @ptrCast(@alignCast(@as([*]u8, @ptrCast(obj)) + 112));
}

pub inline fn execFieldGetFast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    if (!tags[ins.a].isManagedRef()) return false;
    const obj = refs[ins.a] orelse return false;
    const fidx: usize = ins.b;
    if (obj.kind == .class_instance) {
        if (1 + 2 * fidx + 1 >= obj.scalars.len) {
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .@"undefined", 0);
            return true;
        }
        const sp = objFixedScalarsConst(obj);
        const raw_tag: u8 = @truncate(sp[1 + 2 * fidx]);
        const tag: ValTag = if (raw_tag <= 23) @enumFromInt(raw_tag) else .@"undefined";
        if (tag.isManagedRef()) {
            if (fidx < obj.edges.len) {
                if (obj.edges.ptr[fidx]) |child| {
                    scalars[ins.dst] = child.id;
                    refs[ins.dst] = child;
                    tags[ins.dst] = tag;
                } else {
                    writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .@"null", 0);
                }
            } else {
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .@"null", 0);
            }
        } else {
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, tag, sp[1 + 2 * fidx + 1]);
        }
        return true;
    }
    if (1 + 2 * fidx + 1 >= obj.scalars.len) {
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .@"undefined", 0);
        return true;
    }
    const raw_tag: u8 = @truncate(obj.scalars[1 + 2 * fidx]);
    const tag: ValTag = if (raw_tag <= 23) @enumFromInt(raw_tag) else .@"undefined";
    if (tag.isManagedRef()) {
        if (fidx < obj.edges.len) {
            if (obj.edges[fidx]) |child| {
                scalars[ins.dst] = child.id;
                refs[ins.dst] = child;
                tags[ins.dst] = tag;
            } else {
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .@"null", 0);
            }
        } else {
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .@"null", 0);
        }
    } else {
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, tag, obj.scalars[1 + 2 * fidx + 1]);
    }
    return true;
}

/// Inline fast path for `field_set`. Returns `false` if slow/trap path is needed.
pub inline fn execFieldSetFast(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    if (!tags[ins.a].isManagedRef()) return false;
    const obj = refs[ins.a] orelse return false;
    const fidx: usize = ins.b;
    if (obj.kind == .class_instance) {
        if (1 + 2 * fidx + 1 >= obj.scalars.len) return false;
        const sp = objFixedScalarsMut(obj);
        const val_tag = tags[ins.dst];
        if (val_tag.isManagedRef() and fidx >= obj.edges.len) return false;
        sp[1 + 2 * fidx] = @intFromEnum(val_tag);
        sp[1 + 2 * fidx + 1] = scalars[ins.dst];
        if (val_tag.isManagedRef()) {
            if (!self.rt.gc.writeEdgeFast(obj, fidx, refs[ins.dst])) return false;
        } else if (fidx < obj.edges.len and obj.edges.ptr[fidx] != null) {
            if (!self.rt.gc.writeEdgeFast(obj, fidx, null)) return false;
        }
        return true;
    }
    if (1 + 2 * fidx + 1 >= obj.scalars.len) return false;
    const val_tag = tags[ins.dst];
    if (val_tag.isManagedRef() and fidx >= obj.edges.len) return false;
    obj.scalars[1 + 2 * fidx] = @intFromEnum(val_tag);
    obj.scalars[1 + 2 * fidx + 1] = scalars[ins.dst];
    if (val_tag.isManagedRef()) {
        if (!self.rt.gc.writeEdgeFast(obj, fidx, refs[ins.dst])) return false;
    } else if (fidx < obj.edges.len and obj.edges[fidx] != null) {
        if (!self.rt.gc.writeEdgeFast(obj, fidx, null)) return false;
    }
    return true;
}

/// Inline fast path for `array_get` covering BOTH `.array` and `.span` (`Span<T>` / `ReadSpan<T>`)
/// across generic boxed (`kind == 0`) AND all 11 packed scalar array kinds (`kind == 1..11`).
inline fn readScratchIdxFast(scalars: [*]u64, tags: [*]ValTag, idx_reg: u16) ?u32 {
    return switch (tags[idx_reg]) {
        .i32 => blk: {
            const iv = rI32(scalars, idx_reg);
            if (iv < 0) break :blk null;
            break :blk @intCast(iv);
        },
        .u32 => rU32(scalars, idx_reg),
        .i64 => blk: {
            const iv: i64 = @bitCast(scalars[idx_reg]);
            if (iv < 0 or iv > 0xFFFF_FFFF) break :blk null;
            break :blk @intCast(iv);
        },
        .u64 => blk: {
            const uv = scalars[idx_reg];
            if (uv > 0xFFFF_FFFF) break :blk null;
            break :blk @intCast(uv);
        },
        else => null,
    };
}

pub inline fn resolveScratchFastEpoch(self: *VmInstance, arena: *const rt_mod.values.ValueArena, sc_epoch: u64, handle: u64) ?rt_mod.values.ValueArena.FastScratchView {
    @setRuntimeSafety(false);
    const way: usize = @as(u2, @truncate(handle));
    const ce = &self.scratch_cache[way];
    if (ce.handle == handle and ce.arena_epoch == sc_epoch and handle != 0) {
        return ce.view;
    }
    const v = arena.resolveScratchFast(handle) orelse return null;
    ce.* = .{ .handle = handle, .arena_epoch = sc_epoch, .view = v };
    return v;
}

pub inline fn resolveScratchCached(self: *VmInstance, arena: *const rt_mod.values.ValueArena, handle: u64) ?rt_mod.values.ValueArena.FastScratchView {
    return resolveScratchFastEpoch(self, arena, arena.rewind_epoch ^ @intFromPtr(arena), handle);
}

pub inline fn execScratchSpanLenFast(self: *VmInstance, arena: *const rt_mod.values.ValueArena, sc_epoch: u64, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, recv_reg: u16, dst: u16) bool {
    @setRuntimeSafety(false);
    if (tags[recv_reg] != .scratch_span) return false;
    const view = resolveScratchFastEpoch(self, arena, sc_epoch, scalars[recv_reg]) orelse return false;
    writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .u32, view.len);
    return true;
}

inline fn writeScratchElemOut(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, dst: u16, static_dst: bool, tag: ValTag, bits: u64) void {
    if (static_dst) {
        scalars[dst] = bits;
    } else {
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, tag, bits);
    }
}

pub inline fn execScratchSpanGetEpochFast(self: *VmInstance, arena: *const rt_mod.values.ValueArena, sc_epoch: u64, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    const recv_reg = ins.a;
    const dst = ins.dst;
    const static_dst = (ins.extra & 1) != 0;
    const const_idx = (ins.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0;
    const fused_idx = (ins.extra & super_mod.SCRATCH_GET_EXTRA_FUSED_IDX) != 0;
    if (tags[recv_reg] != .scratch_span) return false;
    var idx: u32 = 0;
    var have_idx = false;
    if (const_idx) {
        idx = @bitCast(ins.imm32);
        have_idx = true;
    } else {
        const itag = tags[ins.b];
        if (itag == .i32 or itag == .u32) {
            const idx_i = rI32(scalars, ins.b);
            if (itag == .i32 and idx_i < 0) return false;
            idx = @bitCast(idx_i);
            have_idx = true;
        }
    }
    if (have_idx) {
        const view = resolveScratchFastEpoch(self, arena, sc_epoch, scalars[recv_reg]) orelse return false;
        if (idx >= view.len) return false;
        const i: usize = idx;
        const values = rt_mod.values;
        switch (view.elem_kind) {
            values.SCRATCH_ELEM_F64 => {
                const bits = std.mem.readInt(u64, (view.ptr + i * 8)[0..8], .little);
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .f64, bits);
                return true;
            },
            values.SCRATCH_ELEM_F32 => {
                const bits = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little);
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .f32, bits);
                return true;
            },
            values.SCRATCH_ELEM_I32 => {
                const bits = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little);
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .i32, bits);
                return true;
            },
            values.SCRATCH_ELEM_U32 => {
                const bits = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little);
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .u32, bits);
                return true;
            },
            values.SCRATCH_ELEM_U8 => {
                const bits: u32 = view.ptr[i];
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .u32, bits);
                return true;
            },
            values.SCRATCH_ELEM_I8 => {
                const bits: u32 = @bitCast(@as(i32, @as(i8, @bitCast(view.ptr[i]))));
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .i32, bits);
                return true;
            },
            values.SCRATCH_ELEM_U16 => {
                const bits: u32 = std.mem.readInt(u16, (view.ptr + i * 2)[0..2], .little);
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .u32, bits);
                return true;
            },
            values.SCRATCH_ELEM_I16 => {
                const raw16 = std.mem.readInt(u16, (view.ptr + i * 2)[0..2], .little);
                const bits: u32 = @bitCast(@as(i32, @as(i16, @bitCast(raw16))));
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .i32, bits);
                return true;
            },
            values.SCRATCH_ELEM_BOOL => {
                const bits: u64 = if (view.ptr[i] != 0) 1 else 0;
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .bool, bits);
                return true;
            },
            else => {},
        }
    }
    if (const_idx or fused_idx) return false;
    return execScratchSpanGetCold(self, arena, scalars, refs, tags, cur_pure, cur_mask, recv_reg, ins.b, dst, static_dst);
}

pub inline fn execScratchSpanSetEpochFast(self: *VmInstance, arena: *const rt_mod.values.ValueArena, sc_epoch: u64, scalars: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    const values = rt_mod.values;
    if (ins.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT) {
        if (tags[ins.a] != .scratch_span) return false;
        const itag = tags[ins.b];
        if (itag != .i32 and itag != .u32) return false;
        const idx_i = rI32(scalars, ins.b);
        if (itag == .i32 and idx_i < 0) return false;
        const idx: u32 = @bitCast(idx_i);
        const view = resolveScratchFastEpoch(self, arena, sc_epoch, scalars[ins.a]) orelse return false;
        if (view.is_mut == 0 or idx >= view.len) return false;
        const i: usize = idx;
        const raw32: u32 = @bitCast(ins.imm32);
        switch (view.elem_kind) {
            values.SCRATCH_ELEM_U8, values.SCRATCH_ELEM_I8 => {
                view.ptr[i] = @truncate(raw32);
                return true;
            },
            values.SCRATCH_ELEM_I32, values.SCRATCH_ELEM_U32 => {
                std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], raw32, .little);
                return true;
            },
            values.SCRATCH_ELEM_I16, values.SCRATCH_ELEM_U16 => {
                std.mem.writeInt(u16, (view.ptr + i * 2)[0..2], @truncate(raw32), .little);
                return true;
            },
            else => return false,
        }
    }
    if (ins.extra == super_mod.SCRATCH_SET_EXTRA_COPY_SPAN) {
        const src_span_reg = ins.dst;
        const src_idx_reg: u16 = @intCast(ins.imm32);
        const sitag = tags[src_idx_reg];
        const ditag = tags[ins.b];
        if ((sitag != .i32 and sitag != .u32) or (ditag != .i32 and ditag != .u32)) return false;
        const sidx_i = rI32(scalars, src_idx_reg);
        const didx_i = rI32(scalars, ins.b);
        if ((sitag == .i32 and sidx_i < 0) or (ditag == .i32 and didx_i < 0)) return false;
        const sidx: u32 = @bitCast(sidx_i);
        const didx: u32 = @bitCast(didx_i);
        if (src_span_reg == ins.a) {
            if (tags[ins.a] != .scratch_span) return false;
            const view = resolveScratchFastEpoch(self, arena, sc_epoch, scalars[ins.a]) orelse return false;
            if (view.is_mut == 0 or sidx >= view.len or didx >= view.len) return false;
            const si: usize = sidx;
            const di: usize = didx;
            switch (view.elem_kind) {
                values.SCRATCH_ELEM_U8, values.SCRATCH_ELEM_I8, values.SCRATCH_ELEM_BOOL => {
                    view.ptr[di] = view.ptr[si];
                    return true;
                },
                values.SCRATCH_ELEM_I32, values.SCRATCH_ELEM_U32, values.SCRATCH_ELEM_F32 => {
                    const v32 = std.mem.readInt(u32, (view.ptr + si * 4)[0..4], .little);
                    std.mem.writeInt(u32, (view.ptr + di * 4)[0..4], v32, .little);
                    return true;
                },
                values.SCRATCH_ELEM_F64, values.SCRATCH_ELEM_I64, values.SCRATCH_ELEM_U64, values.SCRATCH_ELEM_ISIZE, values.SCRATCH_ELEM_USIZE => {
                    const v64 = std.mem.readInt(u64, (view.ptr + si * 8)[0..8], .little);
                    std.mem.writeInt(u64, (view.ptr + di * 8)[0..8], v64, .little);
                    return true;
                },
                values.SCRATCH_ELEM_I16, values.SCRATCH_ELEM_U16 => {
                    const v16 = std.mem.readInt(u16, (view.ptr + si * 2)[0..2], .little);
                    std.mem.writeInt(u16, (view.ptr + di * 2)[0..2], v16, .little);
                    return true;
                },
                else => return false,
            }
        }
        if (tags[src_span_reg] != .scratch_span or tags[ins.a] != .scratch_span) return false;
        const sh = scalars[src_span_reg];
        const dh = scalars[ins.a];
        const sview = resolveScratchFastEpoch(self, arena, sc_epoch, sh) orelse return false;
        if (sidx >= sview.len) return false;
        const dview = if (dh == sh) sview else (resolveScratchFastEpoch(self, arena, sc_epoch, dh) orelse return false);
        if (dview.is_mut == 0 or didx >= dview.len or sview.elem_kind != dview.elem_kind) return false;
        const si: usize = sidx;
        const di: usize = didx;
        switch (dview.elem_kind) {
            values.SCRATCH_ELEM_I32, values.SCRATCH_ELEM_U32, values.SCRATCH_ELEM_F32 => {
                const v32 = std.mem.readInt(u32, (sview.ptr + si * 4)[0..4], .little);
                std.mem.writeInt(u32, (dview.ptr + di * 4)[0..4], v32, .little);
                return true;
            },
            values.SCRATCH_ELEM_U8, values.SCRATCH_ELEM_I8, values.SCRATCH_ELEM_BOOL => {
                dview.ptr[di] = sview.ptr[si];
                return true;
            },
            values.SCRATCH_ELEM_F64, values.SCRATCH_ELEM_I64, values.SCRATCH_ELEM_U64, values.SCRATCH_ELEM_ISIZE, values.SCRATCH_ELEM_USIZE => {
                const v64 = std.mem.readInt(u64, (sview.ptr + si * 8)[0..8], .little);
                std.mem.writeInt(u64, (dview.ptr + di * 8)[0..8], v64, .little);
                return true;
            },
            values.SCRATCH_ELEM_I16, values.SCRATCH_ELEM_U16 => {
                const v16 = std.mem.readInt(u16, (sview.ptr + si * 2)[0..2], .little);
                std.mem.writeInt(u16, (dview.ptr + di * 2)[0..2], v16, .little);
                return true;
            },
            else => return false,
        }
    }
    if (tags[ins.a] != .scratch_span) return false;
    const itag = tags[ins.b];
    if (itag == .i32 or itag == .u32) {
        const idx_i = rI32(scalars, ins.b);
        if (itag == .i32 and idx_i < 0) return false;
        const idx: u32 = @bitCast(idx_i);
        const view = resolveScratchFastEpoch(self, arena, sc_epoch, scalars[ins.a]) orelse return false;
        if (view.is_mut == 0 or idx >= view.len) return false;
        const vt = tags[ins.dst];
        const raw = scalars[ins.dst];
        const i: usize = idx;
        switch (view.elem_kind) {
            values.SCRATCH_ELEM_I32, values.SCRATCH_ELEM_U32 => {
                if (vt == .i32 or vt == .u32) {
                    std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], @truncate(raw), .little);
                    return true;
                }
            },
            values.SCRATCH_ELEM_U8, values.SCRATCH_ELEM_I8 => {
                if (vt == .u32 or vt == .i32) {
                    view.ptr[i] = @truncate(raw);
                    return true;
                }
            },
            values.SCRATCH_ELEM_F32 => {
                if (vt == .f32) {
                    const f: f32 = @bitCast(@as(u32, @truncate(raw)));
                    const bits: u32 = if (std.math.isNan(f)) types.CANON_NAN_F32 else @bitCast(f);
                    std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], bits, .little);
                    return true;
                }
            },
            values.SCRATCH_ELEM_F64 => {
                if (vt == .f64) {
                    const d: f64 = @bitCast(raw);
                    const bits: u64 = if (std.math.isNan(d)) types.CANON_NAN_F64 else @bitCast(d);
                    std.mem.writeInt(u64, (view.ptr + i * 8)[0..8], bits, .little);
                    return true;
                }
            },
            values.SCRATCH_ELEM_BOOL => {
                if (vt == .bool) {
                    view.ptr[i] = if (raw != 0) 1 else 0;
                    return true;
                }
            },
            else => {},
        }
    }
    return execScratchSpanSetCold(self, scalars, tags, ins.a, ins.b, ins.dst);
}

pub inline fn execScratchSpanGetFast(self: *VmInstance, arena: *const rt_mod.values.ValueArena, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, recv_reg: u16, idx_reg: u16, dst: u16, static_dst: bool) bool {
    @setRuntimeSafety(false);
    if (tags[recv_reg] != .scratch_span) return false;
    const itag = tags[idx_reg];
    if (itag == .i32 or itag == .u32) {
        const idx_i = rI32(scalars, idx_reg);
        if (itag == .i32 and idx_i < 0) return false;
        const idx: u32 = @bitCast(idx_i);
        const view = resolveScratchCached(self, arena, scalars[recv_reg]) orelse return false;
        if (idx >= view.len) return false;
        const i: usize = idx;
        const values = rt_mod.values;
        switch (view.elem_kind) {
            values.SCRATCH_ELEM_F64 => {
                const bits = std.mem.readInt(u64, (view.ptr + i * 8)[0..8], .little);
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .f64, bits);
                return true;
            },
            values.SCRATCH_ELEM_F32 => {
                const bits = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little);
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .f32, bits);
                return true;
            },
            values.SCRATCH_ELEM_I32 => {
                const bits = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little);
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .i32, bits);
                return true;
            },
            values.SCRATCH_ELEM_U32 => {
                const bits = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little);
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .u32, bits);
                return true;
            },
            values.SCRATCH_ELEM_U8 => {
                const bits: u32 = view.ptr[i];
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .u32, bits);
                return true;
            },
            values.SCRATCH_ELEM_I8 => {
                const bits: u32 = @bitCast(@as(i32, @as(i8, @bitCast(view.ptr[i]))));
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .i32, bits);
                return true;
            },
            values.SCRATCH_ELEM_BOOL => {
                const bits: u64 = if (view.ptr[i] != 0) 1 else 0;
                if (static_dst) scalars[dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .bool, bits);
                return true;
            },
            else => {},
        }
    }
    return execScratchSpanGetCold(self, arena, scalars, refs, tags, cur_pure, cur_mask, recv_reg, idx_reg, dst, static_dst);
}

pub noinline fn execScratchSpanGetCold(self: *VmInstance, arena: *const rt_mod.values.ValueArena, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, recv_reg: u16, idx_reg: u16, dst: u16, static_dst: bool) bool {
    if (tags[recv_reg] != .scratch_span) return false;
    const idx = readScratchIdxFast(scalars, tags, idx_reg) orelse return false;
    const view = resolveScratchCached(self, arena, scalars[recv_reg]) orelse return false;
    if (idx >= view.len) return false;
    const i: usize = idx;
    const values = rt_mod.values;
    switch (view.elem_kind) {
        values.SCRATCH_ELEM_BOOL => writeScratchElemOut(scalars, refs, tags, cur_pure, cur_mask, dst, static_dst, .bool, if (view.ptr[i] != 0) 1 else 0),
        values.SCRATCH_ELEM_I8 => writeScratchElemOut(scalars, refs, tags, cur_pure, cur_mask, dst, static_dst, .i32, @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(view.ptr[i])))))),
        values.SCRATCH_ELEM_U8 => writeScratchElemOut(scalars, refs, tags, cur_pure, cur_mask, dst, static_dst, .u32, view.ptr[i]),
        values.SCRATCH_ELEM_I16 => writeScratchElemOut(scalars, refs, tags, cur_pure, cur_mask, dst, static_dst, .i32, @as(u32, @bitCast(@as(i32, std.mem.readInt(i16, (view.ptr + i * 2)[0..2], .little))))),
        values.SCRATCH_ELEM_U16 => writeScratchElemOut(scalars, refs, tags, cur_pure, cur_mask, dst, static_dst, .u32, std.mem.readInt(u16, (view.ptr + i * 2)[0..2], .little)),
        values.SCRATCH_ELEM_I32 => writeScratchElemOut(scalars, refs, tags, cur_pure, cur_mask, dst, static_dst, .i32, std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little)),
        values.SCRATCH_ELEM_U32 => writeScratchElemOut(scalars, refs, tags, cur_pure, cur_mask, dst, static_dst, .u32, std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little)),
        values.SCRATCH_ELEM_F32 => writeScratchElemOut(scalars, refs, tags, cur_pure, cur_mask, dst, static_dst, .f32, std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little)),
        values.SCRATCH_ELEM_I64, values.SCRATCH_ELEM_ISIZE => writeScratchElemOut(scalars, refs, tags, cur_pure, cur_mask, dst, static_dst, .i64, std.mem.readInt(u64, (view.ptr + i * 8)[0..8], .little)),
        values.SCRATCH_ELEM_U64, values.SCRATCH_ELEM_USIZE => writeScratchElemOut(scalars, refs, tags, cur_pure, cur_mask, dst, static_dst, .u64, std.mem.readInt(u64, (view.ptr + i * 8)[0..8], .little)),
        values.SCRATCH_ELEM_F64 => writeScratchElemOut(scalars, refs, tags, cur_pure, cur_mask, dst, static_dst, .f64, std.mem.readInt(u64, (view.ptr + i * 8)[0..8], .little)),
        else => return false,
    }
    return true;
}

pub inline fn execScratchSpanSetFast(self: *VmInstance, arena: *const rt_mod.values.ValueArena, scalars: [*]u64, tags: [*]ValTag, recv_reg: u16, idx_reg: u16, val_reg: u16) bool {
    @setRuntimeSafety(false);
    if (tags[recv_reg] != .scratch_span) return false;
    const itag = tags[idx_reg];
    if (itag == .i32 or itag == .u32) {
        const idx_i = rI32(scalars, idx_reg);
        if (itag == .i32 and idx_i < 0) return false;
        const idx: u32 = @bitCast(idx_i);
        const view = resolveScratchCached(self, arena, scalars[recv_reg]) orelse return false;
        if (view.is_mut == 0 or idx >= view.len) return false;
        const vt = tags[val_reg];
        const raw = scalars[val_reg];
        const i: usize = idx;
        const values = rt_mod.values;
        switch (view.elem_kind) {
            values.SCRATCH_ELEM_I32, values.SCRATCH_ELEM_U32 => {
                if (vt == .i32 or vt == .u32) {
                    std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], @truncate(raw), .little);
                    return true;
                }
            },
            values.SCRATCH_ELEM_U8, values.SCRATCH_ELEM_I8 => {
                if (vt == .u32 or vt == .i32) {
                    view.ptr[i] = @truncate(raw);
                    return true;
                }
            },
            values.SCRATCH_ELEM_F32 => {
                if (vt == .f32) {
                    const f: f32 = @bitCast(@as(u32, @truncate(raw)));
                    const bits: u32 = if (std.math.isNan(f)) types.CANON_NAN_F32 else @bitCast(f);
                    std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], bits, .little);
                    return true;
                }
            },
            values.SCRATCH_ELEM_F64 => {
                if (vt == .f64) {
                    const d: f64 = @bitCast(raw);
                    const bits: u64 = if (std.math.isNan(d)) types.CANON_NAN_F64 else @bitCast(d);
                    std.mem.writeInt(u64, (view.ptr + i * 8)[0..8], bits, .little);
                    return true;
                }
            },
            values.SCRATCH_ELEM_BOOL => {
                if (vt == .bool) {
                    view.ptr[i] = if (raw != 0) 1 else 0;
                    return true;
                }
            },
            else => {},
        }
    }
    return execScratchSpanSetCold(self, scalars, tags, recv_reg, idx_reg, val_reg);
}

pub noinline fn execScratchSpanSetCold(self: *VmInstance, scalars: [*]u64, tags: [*]ValTag, recv_reg: u16, idx_reg: u16, val_reg: u16) bool {
    @setRuntimeSafety(false);
    if (tags[recv_reg] != .scratch_span) return false;
    const idx = readScratchIdxFast(scalars, tags, idx_reg) orelse return false;
    const view = self.rt.activeArena().resolveScratchFast(scalars[recv_reg]) orelse return false;
    if (view.is_mut == 0 or idx >= view.len) return false;
    const vt = tags[val_reg];
    if (vt.isManagedRef()) return false;
    const raw = scalars[val_reg];
    const i: usize = idx;
    const values = rt_mod.values;
    const is_int = (vt == .i32 or vt == .u32 or vt == .i64 or vt == .u64);
    switch (view.elem_kind) {
        values.SCRATCH_ELEM_BOOL => {
            if (vt != .bool) return false;
            view.ptr[i] = if (raw != 0) 1 else 0;
        },
        values.SCRATCH_ELEM_I8, values.SCRATCH_ELEM_U8 => {
            if (!is_int) return false;
            view.ptr[i] = @truncate(raw);
        },
        values.SCRATCH_ELEM_I16, values.SCRATCH_ELEM_U16 => {
            if (!is_int) return false;
            std.mem.writeInt(u16, (view.ptr + i * 2)[0..2], @truncate(raw), .little);
        },
        values.SCRATCH_ELEM_I32, values.SCRATCH_ELEM_U32 => {
            if (!is_int) return false;
            std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], @truncate(raw), .little);
        },
        values.SCRATCH_ELEM_F32 => {
            @setFloatMode(.strict);
            const f: f32 = if (vt == .f32) @bitCast(@as(u32, @truncate(raw))) else if (vt == .f64) @floatCast(@as(f64, @bitCast(raw))) else return false;
            const bits: u32 = if (std.math.isNan(f)) types.CANON_NAN_F32 else @bitCast(f);
            std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], bits, .little);
        },
        values.SCRATCH_ELEM_I64, values.SCRATCH_ELEM_ISIZE, values.SCRATCH_ELEM_U64, values.SCRATCH_ELEM_USIZE => {
            if (!is_int) return false;
            const v64: u64 = switch (vt) {
                .i64, .u64 => raw,
                .u32 => @as(u32, @truncate(raw)),
                else => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(raw)))))),
            };
            std.mem.writeInt(u64, (view.ptr + i * 8)[0..8], v64, .little);
        },
        values.SCRATCH_ELEM_F64 => {
            @setFloatMode(.strict);
            const d: f64 = if (vt == .f64) @bitCast(raw) else if (vt == .f32) @floatCast(@as(f32, @bitCast(@as(u32, @truncate(raw))))) else return false;
            const bits: u64 = if (std.math.isNan(d)) types.CANON_NAN_F64 else @bitCast(d);
            std.mem.writeInt(u64, (view.ptr + i * 8)[0..8], bits, .little);
        },
        else => return false,
    }
    return true;
}

pub inline fn execArrayGetFast(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, recv_reg: u16, idx_i: i32, idx_reg_opt: ?u16, dst: u16) bool {
    @setRuntimeSafety(false);
    if (tags[recv_reg] == .array) {
        const arr = refs[recv_reg] orelse return false;
        if (arr.kind != .array_backing or idx_i < 0 or @as(u32, @intCast(idx_i)) >= arr.aux_u32) return false;
        const idx: usize = @intCast(idx_i);
        const bp = arr.bytes.ptr;
        switch (arr.aux_u64) {
            0 => {
                const sp = arr.scalars.ptr;
                const raw_tag: u16 = @truncate(sp[2 * idx]);
                const tag: ValTag = if (raw_tag <= 23) @enumFromInt(@as(u8, @intCast(raw_tag))) else .@"undefined";
                if (tag.isManagedRef()) {
                    if (arr.edges.ptr[idx]) |child| {
                        scalars[dst] = child.id;
                        refs[dst] = child;
                        tags[dst] = tag;
                    } else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, tag, 0);
                } else writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, tag, sp[2 * idx + 1]);
                return true;
            },
            1 => {
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .u32, bp[idx]);
                return true;
            },
            3 => {
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .bool, if (bp[idx] != 0) 1 else 0);
                return true;
            },
            6 => {
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .i32, std.mem.readInt(u32, (bp + idx * 4)[0..4], .little));
                return true;
            },
            7 => {
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .u32, std.mem.readInt(u32, (bp + idx * 4)[0..4], .little));
                return true;
            },
            8 => {
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .f32, std.mem.readInt(u32, (bp + idx * 4)[0..4], .little));
                return true;
            },
            11 => {
                writeDyn(scalars, refs, tags, cur_pure, cur_mask, dst, .f64, std.mem.readInt(u64, (bp + idx * 8)[0..8], .little));
                return true;
            },
            else => {},
        }
    }
    return execArrayGetCold(self, scalars, refs, tags, cur_pure, cur_mask, recv_reg, idx_i, idx_reg_opt, dst);
}

pub noinline fn execArrayGetCold(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, recv_reg: u16, idx_i: i32, idx_reg_opt: ?u16, dst: u16) bool {
    const rtag = tags[recv_reg];
    var arr: *const gc_mod.GcObject = undefined;
    var idx: usize = undefined;
    if (rtag == .array) {
        const obj = refs[recv_reg] orelse return false;
        if (obj.kind != .array_backing or idx_i < 0 or @as(u32, @intCast(idx_i)) >= obj.aux_u32) return false;
        arr = obj;
        idx = @intCast(idx_i);
    } else if (rtag == .span) {
        const obj = refs[recv_reg] orelse return false;
        if (obj.kind != .span_obj or obj.scalars.len < 2 or (obj.scalars[1] & 1) == 0) return false;
        const sp_len: u32 = @truncate(obj.scalars[0] >> 32);
        if (idx_i < 0 or @as(u32, @intCast(idx_i)) >= sp_len) return false;
        arr = obj.edges[0] orelse return false;
        const abs_idx: u32 = @as(u32, @truncate(obj.scalars[0])) + @as(u32, @intCast(idx_i));
        if (arr.kind != .array_backing or abs_idx >= arr.aux_u32) return false;
        idx = abs_idx;
    } else if (rtag == .scratch_span) {
        if (idx_reg_opt) |ireg| return execScratchSpanGetFast(self, self.rt.activeArena(), scalars, refs, tags, cur_pure, cur_mask, recv_reg, ireg, dst, false);
        return false;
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
        if (!self.rt.gc.writeEdgeFast(arr, idx, val_ref)) return false;
    } else {
        arr.scalars[2 * idx] = @intFromEnum(val_tag);
        arr.scalars[2 * idx + 1] = val_raw;
        if (arr.edges[idx] != null and !self.rt.gc.writeEdgeFast(arr, idx, null)) return false;
    }
    return true;
}

/// Inline fast path for `array_set` on `.array` backing (in-bounds overwrite) or mutable `.scratch_span` / `.span`.
pub inline fn execArraySetFast(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    if (tags[ins.a] == .array) {
        const arr = refs[ins.a] orelse return false;
        const idx_i = rI32(scalars, ins.b);
        if (arr.kind != .array_backing or idx_i < 0 or @as(u32, @intCast(idx_i)) >= arr.aux_u32) return false;
        const idx: usize = @intCast(idx_i);
        const vt = tags[ins.dst];
        const bp = arr.bytes.ptr;
        switch (arr.aux_u64) {
            0 => {
                const sp = arr.scalars.ptr;
                if (vt.isManagedRef()) {
                    const vr = refs[ins.dst];
                    sp[2 * idx] = @as(u64, @intFromEnum(vt)) | ((if (vr) |c| @as(u64, c.aux_u32) else 0) << 32);
                    sp[2 * idx + 1] = if (vr) |c| c.id else 0;
                    if (!self.rt.gc.writeEdgeFast(arr, idx, vr)) return false;
                } else {
                    sp[2 * idx] = @intFromEnum(vt);
                    sp[2 * idx + 1] = scalars[ins.dst];
                    if (arr.edges.ptr[idx] != null and !self.rt.gc.writeEdgeFast(arr, idx, null)) return false;
                }
                return true;
            },
            1, 2 => if (vt != .f32 and vt != .f64) {
                bp[idx] = @truncate(scalars[ins.dst]);
                return true;
            },
            3 => {
                bp[idx] = if (scalars[ins.dst] != 0) 1 else 0;
                return true;
            },
            6, 7 => if (vt != .f32 and vt != .f64) {
                std.mem.writeInt(u32, (bp + idx * 4)[0..4], @truncate(scalars[ins.dst]), .little);
                return true;
            },
            8 => if (vt == .f32) {
                const raw32: u32 = @truncate(scalars[ins.dst]);
                const f: f32 = @bitCast(raw32);
                const bits: u32 = if (f != f) types.CANON_NAN_F32 else raw32;
                std.mem.writeInt(u32, (bp + idx * 4)[0..4], bits, .little);
                return true;
            },
            11 => if (vt == .f64) {
                const raw = scalars[ins.dst];
                const d: f64 = @bitCast(raw);
                const bits: u64 = if (d != d) types.CANON_NAN_F64 else raw;
                std.mem.writeInt(u64, (bp + idx * 8)[0..8], bits, .little);
                return true;
            },
            else => {},
        }
    }
    return execArraySetCold(self, scalars, refs, tags, ins);
}

pub noinline fn execArraySetCold(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, ins: PredecodedInst) bool {
    const rtag = tags[ins.a];
    if (rtag == .scratch_span) return execScratchSpanSetFast(self, self.rt.activeArena(), scalars, tags, ins.a, ins.b, ins.dst);
    if (rtag == .span) return execSpanSetFast(self, scalars, refs, tags, ins);
    if (rtag != .array) return false;
    const arr = refs[ins.a] orelse return false;
    const idx_i = rI32(scalars, ins.b);
    if (arr.kind != .array_backing or idx_i < 0 or @as(u32, @intCast(idx_i)) >= arr.aux_u32) return false;
    return writeArrayBackingElem(self, arr, @intCast(idx_i), tags[ins.dst], scalars[ins.dst], refs[ins.dst]);
}

/// Inline fast path for `span_set` on live mutable `.span` (`Span<T>`).
pub noinline fn execSpanSetFast(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, ins: PredecodedInst) bool {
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
pub noinline fn execBitOpFast(comptime kind: u2, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) void {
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
pub noinline fn execBitNotFast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) void {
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
pub noinline fn execIntWrapFast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) void {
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
pub noinline fn execConvScalarFast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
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
pub noinline fn execDynArithFast(comptime kind: u2, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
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
pub inline fn evalStrictEqFast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, ins: PredecodedInst) bool {
    return evalStrictEqRegs(scalars, refs, tags, ins.a, ins.b, ins.imm32 != 0);
}

inline fn strictClampF32BitsFast(x: f32, lo: f32, hi: f32) u32 {
    @setFloatMode(.strict);
    if (x != x or lo != lo or hi != hi) return types.CANON_NAN_F32;
    if (x < lo) return @bitCast(lo);
    if (x > hi) return @bitCast(hi);
    return @bitCast(x);
}

inline fn strictClampF64BitsFast(x: f64, lo: f64, hi: f64) u64 {
    @setFloatMode(.strict);
    if (x != x or lo != lo or hi != hi) return types.CANON_NAN_F64;
    if (x < lo) return @bitCast(lo);
    if (x > hi) return @bitCast(hi);
    return @bitCast(x);
}

/// Inline fast path for `macro_arith_f32` (strict 0-FMA IEEE-754 + optional zero-tag-write).
pub inline fn execMacroArithF32Fast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) void {
    @setFloatMode(.strict);
    const av = rF32(scalars, ins.a);
    const bv = rF32(scalars, ins.b);
    const sub: bc.MacroArithF32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
    const bits: u32 = switch (sub) {
        .madd_f32 => numeric_ops.strictAddF32(@bitCast(numeric_ops.strictMulF32(av, bv)), rF32(scalars, bc.unpackMacroRegC(ins.imm32))),
        .msub_f32 => numeric_ops.strictSubF32(@bitCast(numeric_ops.strictMulF32(av, bv)), rF32(scalars, bc.unpackMacroRegC(ins.imm32))),
        .nmadd_f32 => numeric_ops.strictSubF32(rF32(scalars, bc.unpackMacroRegC(ins.imm32)), @bitCast(numeric_ops.strictMulF32(av, bv))),
        .lerp_f32 => blk: {
            const tv = rF32(scalars, bc.unpackMacroRegC(ins.imm32));
            const diff: f32 = @bitCast(numeric_ops.strictSubF32(bv, av));
            break :blk numeric_ops.strictAddF32(av, @bitCast(numeric_ops.strictMulF32(diff, tv)));
        },
        .clamp_f32 => strictClampF32BitsFast(av, bv, rF32(scalars, bc.unpackMacroRegC(ins.imm32))),
        .clamp_lerp_f32 => blk: {
            const t_clamped: f32 = @bitCast(strictClampF32BitsFast(rF32(scalars, bc.unpackMacroRegC(ins.imm32)), 0.0, 1.0));
            const diff: f32 = @bitCast(numeric_ops.strictSubF32(bv, av));
            break :blk numeric_ops.strictAddF32(av, @bitCast(numeric_ops.strictMulF32(diff, t_clamped)));
        },
        .step_damp_f32 => blk: {
            const dt = rF32(scalars, bc.unpackMacroRegC(ins.imm32));
            const damp = rF32(scalars, bc.unpackMacroRegD(ins.imm32));
            const v_next: f32 = @bitCast(numeric_ops.strictAddF32(av, @bitCast(numeric_ops.strictMulF32(bv, dt))));
            break :blk numeric_ops.strictMulF32(v_next, damp);
        },
        .square_add_f32 => numeric_ops.strictAddF32(@bitCast(numeric_ops.strictMulF32(av, av)), @bitCast(numeric_ops.strictMulF32(bv, bv))),
    };
    if ((ins.extra & regtypes.MACRO_EXTRA_STATIC_DST) != 0) {
        scalars[ins.dst] = bits;
    } else {
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, bits);
    }
}

/// Inline fast path for `macro_arith_f64` (pure-XMM zero-tag-check/write fast path + strict 0-FMA IEEE-754).
pub inline fn execMacroArithF64Fast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) void {
    @setFloatMode(.strict);
    const sub: bc.MacroArithF64 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
    if ((ins.extra & regtypes.MACRO_EXTRA_STATIC_F64_ALL) != 0) {
        const av: f64 = @bitCast(scalars[ins.a]);
        const bv: f64 = @bitCast(scalars[ins.b]);
        switch (sub) {
            .madd_f64 => storeStrictF64(scalars, ins.dst, (av * bv) + @as(f64, @bitCast(scalars[bc.unpackMacroRegC(ins.imm32)]))),
            .msub_f64 => storeStrictF64(scalars, ins.dst, (av * bv) - @as(f64, @bitCast(scalars[bc.unpackMacroRegC(ins.imm32)]))),
            .nmadd_f64 => storeStrictF64(scalars, ins.dst, @as(f64, @bitCast(scalars[bc.unpackMacroRegC(ins.imm32)])) - (av * bv)),
            .lerp_f64 => {
                const tv: f64 = @bitCast(scalars[bc.unpackMacroRegC(ins.imm32)]);
                storeStrictF64(scalars, ins.dst, av + ((bv - av) * tv));
            },
            .clamp_f64 => scalars[ins.dst] = strictClampF64BitsFast(av, bv, @bitCast(scalars[bc.unpackMacroRegC(ins.imm32)])),
            .square_add_f64 => storeStrictF64(scalars, ins.dst, (av * av) + (bv * bv)),
            .madd_i64, .add_imm_i64 => unreachable,
        }
        return;
    }
    switch (sub) {
        .madd_i64 => {
            const readI64 = struct {
                inline fn f(sc: [*]u64, tg: [*]ValTag, r: u16) i64 {
                    return if (tg[r] == .i64 or tg[r] == .u64) @bitCast(sc[r]) else if (tg[r] == .u32) @intCast(@as(u32, @truncate(sc[r]))) else @intCast(@as(i32, @bitCast(@as(u32, @truncate(sc[r])))));
                }
            }.f;
            const res: u64 = @bitCast((readI64(scalars, tags, ins.a) *% readI64(scalars, tags, ins.b)) +% readI64(scalars, tags, bc.unpackMacroRegC(ins.imm32)));
            if ((ins.extra & regtypes.MACRO_EXTRA_STATIC_DST) != 0) scalars[ins.dst] = res else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i64, res);
            return;
        },
        .add_imm_i64 => {
            const av64: i64 = if (tags[ins.a] == .i64 or tags[ins.a] == .u64) @bitCast(scalars[ins.a]) else if (tags[ins.a] == .u32) @intCast(rU32(scalars, ins.a)) else @intCast(rI32(scalars, ins.a));
            const res: u64 = @bitCast(av64 +% @as(i64, bc.unpackMacroImm29(ins.imm32)));
            if ((ins.extra & regtypes.MACRO_EXTRA_STATIC_DST) != 0) scalars[ins.dst] = res else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i64, res);
            return;
        },
        else => {},
    }
    const av = rF64(scalars, tags, ins.a);
    const bv = rF64(scalars, tags, ins.b);
    const bits: u64 = switch (sub) {
        .madd_f64 => numeric_ops.strictAddF64(@bitCast(numeric_ops.strictMulF64(av, bv)), rF64(scalars, tags, bc.unpackMacroRegC(ins.imm32))),
        .msub_f64 => numeric_ops.strictSubF64(@bitCast(numeric_ops.strictMulF64(av, bv)), rF64(scalars, tags, bc.unpackMacroRegC(ins.imm32))),
        .nmadd_f64 => numeric_ops.strictSubF64(rF64(scalars, tags, bc.unpackMacroRegC(ins.imm32)), @bitCast(numeric_ops.strictMulF64(av, bv))),
        .lerp_f64 => blk: {
            const tv = rF64(scalars, tags, bc.unpackMacroRegC(ins.imm32));
            const diff: f64 = @bitCast(numeric_ops.strictSubF64(bv, av));
            break :blk numeric_ops.strictAddF64(av, @bitCast(numeric_ops.strictMulF64(diff, tv)));
        },
        .clamp_f64 => strictClampF64BitsFast(av, bv, rF64(scalars, tags, bc.unpackMacroRegC(ins.imm32))),
        .square_add_f64 => numeric_ops.strictAddF64(@bitCast(numeric_ops.strictMulF64(av, av)), @bitCast(numeric_ops.strictMulF64(bv, bv))),
        .madd_i64, .add_imm_i64 => unreachable,
    };
    if ((ins.extra & regtypes.MACRO_EXTRA_STATIC_DST) != 0) {
        scalars[ins.dst] = bits;
    } else {
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, bits);
    }
}

/// Inline fast path for `macro_vec_math` (returns `false` on tag mismatch trap).
pub inline fn execMacroVecMathFast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    @setFloatMode(.strict);
    const sub: bc.MacroVecMath = @enumFromInt(bc.unpackMacroSub(ins.imm32));
    switch (sub) {
        .vec2_dot_regs => {
            const p0: f32 = @bitCast(numeric_ops.strictMulF32(rF32(scalars, ins.a), rF32(scalars, ins.b)));
            const p1: f32 = @bitCast(numeric_ops.strictMulF32(rF32(scalars, ins.a + 1), rF32(scalars, ins.b + 1)));
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictAddF32(p0, p1));
        },
        .vec3_dot_regs => {
            const p0: f32 = @bitCast(numeric_ops.strictMulF32(rF32(scalars, ins.a), rF32(scalars, ins.b)));
            const p1: f32 = @bitCast(numeric_ops.strictMulF32(rF32(scalars, ins.a + 1), rF32(scalars, ins.b + 1)));
            const p2: f32 = @bitCast(numeric_ops.strictMulF32(rF32(scalars, ins.a + 2), rF32(scalars, ins.b + 2)));
            const p01: f32 = @bitCast(numeric_ops.strictAddF32(p0, p1));
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictAddF32(p01, p2));
        },
        .vec2_madd_regs => {
            const s = rF32(scalars, bc.unpackMacroRegC(ins.imm32));
            const r0 = numeric_ops.strictAddF32(rF32(scalars, ins.a), @bitCast(numeric_ops.strictMulF32(rF32(scalars, ins.b), s)));
            const r1 = numeric_ops.strictAddF32(rF32(scalars, ins.a + 1), @bitCast(numeric_ops.strictMulF32(rF32(scalars, ins.b + 1), s)));
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, r0);
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst + 1, .f32, r1);
        },
        .vec3_madd_regs => {
            const s = rF32(scalars, bc.unpackMacroRegC(ins.imm32));
            const r0 = numeric_ops.strictAddF32(rF32(scalars, ins.a), @bitCast(numeric_ops.strictMulF32(rF32(scalars, ins.b), s)));
            const r1 = numeric_ops.strictAddF32(rF32(scalars, ins.a + 1), @bitCast(numeric_ops.strictMulF32(rF32(scalars, ins.b + 1), s)));
            const r2 = numeric_ops.strictAddF32(rF32(scalars, ins.a + 2), @bitCast(numeric_ops.strictMulF32(rF32(scalars, ins.b + 2), s)));
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, r0);
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst + 1, .f32, r1);
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst + 2, .f32, r2);
        },
        .vec2_dist_sq_regs => {
            const dx: f32 = @bitCast(numeric_ops.strictSubF32(rF32(scalars, ins.a), rF32(scalars, ins.b)));
            const dy: f32 = @bitCast(numeric_ops.strictSubF32(rF32(scalars, ins.a + 1), rF32(scalars, ins.b + 1)));
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictAddF32(@bitCast(numeric_ops.strictMulF32(dx, dx)), @bitCast(numeric_ops.strictMulF32(dy, dy))));
        },
        .vec3_dist_sq_regs => {
            const dx: f32 = @bitCast(numeric_ops.strictSubF32(rF32(scalars, ins.a), rF32(scalars, ins.b)));
            const dy: f32 = @bitCast(numeric_ops.strictSubF32(rF32(scalars, ins.a + 1), rF32(scalars, ins.b + 1)));
            const dz: f32 = @bitCast(numeric_ops.strictSubF32(rF32(scalars, ins.a + 2), rF32(scalars, ins.b + 2)));
            const dxy: f32 = @bitCast(numeric_ops.strictAddF32(@bitCast(numeric_ops.strictMulF32(dx, dx)), @bitCast(numeric_ops.strictMulF32(dy, dy))));
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictAddF32(dxy, @bitCast(numeric_ops.strictMulF32(dz, dz))));
        },
        .vec2_val_dot => {
            if (tags[ins.a] != .vec2f or tags[ins.b] != .vec2f) return false;
            const va = rt_mod.vec_math.unpackVec2f(scalars[ins.a]);
            const vb = rt_mod.vec_math.unpackVec2f(scalars[ins.b]);
            const p0: f32 = @bitCast(numeric_ops.strictMulF32(va.x, vb.x));
            const p1: f32 = @bitCast(numeric_ops.strictMulF32(va.y, vb.y));
            const bits = numeric_ops.strictAddF32(p0, p1);
            if (ins.extra != 0) scalars[ins.dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, bits);
        },
        .vec2_val_madd => {
            if (tags[ins.a] != .vec2f or tags[ins.b] != .vec2f) return false;
            const va = rt_mod.vec_math.unpackVec2f(scalars[ins.a]);
            const vb = rt_mod.vec_math.unpackVec2f(scalars[ins.b]);
            const s = rF32(scalars, bc.unpackMacroRegC(ins.imm32));
            const rx: f32 = @bitCast(numeric_ops.strictAddF32(va.x, @bitCast(numeric_ops.strictMulF32(vb.x, s))));
            const ry: f32 = @bitCast(numeric_ops.strictAddF32(va.y, @bitCast(numeric_ops.strictMulF32(vb.y, s))));
            const bits = rt_mod.vec_math.packVec2f(.{ .x = rx, .y = ry });
            if (ins.extra != 0) scalars[ins.dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .vec2f, bits);
        },
    }
    return true;
}

inline fn readObjScalarFast(obj: *gc_mod.GcObject, fidx: usize) ?TypedVal {
    if (1 + 2 * fidx + 1 >= obj.scalars.len) return TypedVal.undef();
    const sp: [*]const u64 = if (obj.kind == .class_instance) objFixedScalarsConst(obj) else obj.scalars.ptr;
    const raw_tag: u8 = @truncate(sp[1 + 2 * fidx]);
    const tag: ValTag = if (raw_tag <= 23) @enumFromInt(raw_tag) else .@"undefined";
    if (tag.isManagedRef()) return null;
    return .{ .tag = tag, .payload = sp[1 + 2 * fidx + 1] };
}

/// Inline fast path for `macro_field_ic` using single-block `(obj + 112)` direct scalar addressing!
pub inline fn execMacroFieldIcFast(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    if (!tags[ins.a].isManagedRef()) return false;
    const obj = refs[ins.a] orelse return false;
    const sub: bc.MacroFieldIc = @enumFromInt(bc.unpackMacroSub(ins.imm32));
    switch (sub) {
        .field_get_i32_add => {
            const f0 = readObjScalarFast(obj, bc.unpackMacroRegC(ins.imm32)) orelse return false;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(f0.asI32() +% rI32(scalars, ins.b))));
        },
        .field_get_f32_add => {
            const f0 = readObjScalarFast(obj, bc.unpackMacroRegC(ins.imm32)) orelse return false;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictAddF32(f0.asF32(), rF32(scalars, ins.b)));
        },
        .field_get_f64_add => {
            const f0 = readObjScalarFast(obj, bc.unpackMacroRegC(ins.imm32)) orelse return false;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, numeric_ops.strictAddF64(f0.asF64(), rF64(scalars, tags, ins.b)));
        },
        .field_add_i32_store => {
            const fidx: usize = bc.unpackMacroRegC(ins.imm32);
            if (1 + 2 * fidx + 1 >= obj.scalars.len) return false;
            const f0 = readObjScalarFast(obj, fidx) orelse return false;
            const next_v = f0.asI32() +% rI32(scalars, ins.b);
            const sp: [*]u64 = if (obj.kind == .class_instance) objFixedScalarsMut(obj) else obj.scalars.ptr;
            sp[1 + 2 * fidx] = @intFromEnum(ValTag.i32);
            sp[1 + 2 * fidx + 1] = @as(u32, @bitCast(next_v));
            if (fidx < obj.edges.len and obj.edges.ptr[fidx] != null) {
                if (!self.rt.gc.writeEdgeFast(obj, fidx, null)) return false;
            }
            if (ins.dst != 0xFFFF) writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(next_v)));
        },
        .field_add_f32_store => {
            const fidx: usize = bc.unpackMacroRegC(ins.imm32);
            if (1 + 2 * fidx + 1 >= obj.scalars.len) return false;
            const f0 = readObjScalarFast(obj, fidx) orelse return false;
            const next_bits = numeric_ops.strictAddF32(f0.asF32(), rF32(scalars, ins.b));
            const sp: [*]u64 = if (obj.kind == .class_instance) objFixedScalarsMut(obj) else obj.scalars.ptr;
            sp[1 + 2 * fidx] = @intFromEnum(ValTag.f32);
            sp[1 + 2 * fidx + 1] = next_bits;
            if (fidx < obj.edges.len and obj.edges.ptr[fidx] != null) {
                if (!self.rt.gc.writeEdgeFast(obj, fidx, null)) return false;
            }
            if (ins.dst != 0xFFFF) writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, next_bits);
        },
        .field_get2_add_i32 => {
            const f0 = readObjScalarFast(obj, ins.b) orelse return false;
            const f1 = readObjScalarFast(obj, bc.unpackMacroRegC(ins.imm32)) orelse return false;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(f0.asI32() +% f1.asI32())));
        },
        .field_get2_madd_f32 => {
            const f0 = readObjScalarFast(obj, ins.b) orelse return false;
            const f1 = readObjScalarFast(obj, bc.unpackMacroRegC(ins.imm32)) orelse return false;
            const mul_v = rF32(scalars, bc.unpackMacroRegD(ins.imm32));
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictAddF32(@bitCast(numeric_ops.strictMulF32(f0.asF32(), mul_v)), f1.asF32()));
        },
        .field_get_mul_add_i32 => {
            const f0 = readObjScalarFast(obj, bc.unpackMacroRegC(ins.imm32)) orelse return false;
            const f1 = readObjScalarFast(obj, bc.unpackMacroRegD(ins.imm32)) orelse return false;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast((f0.asI32() *% rI32(scalars, ins.b)) +% f1.asI32())));
        },
    }
    return true;
}

inline fn readMacroContainerScalarFast(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, recv_reg: u16, idx_i: i64) ?TypedVal {
    if (idx_i < 0 or idx_i > 0x7FFF_FFFF) return null;
    const idx_u32: u32 = @intCast(idx_i);
    const rtag = tags[recv_reg];
    if (rtag == .array) {
        const arr = refs[recv_reg] orelse return null;
        if (arr.kind != .array_backing or idx_u32 >= arr.aux_u32) return null;
        const idx: usize = idx_u32;
        const kind = arr.aux_u64;
        if (kind != 0) {
            return switch (kind) {
                1 => .{ .tag = .u32, .payload = arr.bytes[idx] },
                2 => .{ .tag = .i32, .payload = @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(arr.bytes[idx]))))) },
                3 => .{ .tag = .bool, .payload = if (arr.bytes[idx] != 0) 1 else 0 },
                4 => .{ .tag = .i32, .payload = @as(u32, @bitCast(@as(i32, std.mem.readInt(i16, arr.bytes[idx * 2 ..][0..2], .little)))) },
                5 => .{ .tag = .u32, .payload = std.mem.readInt(u16, arr.bytes[idx * 2 ..][0..2], .little) },
                6 => .{ .tag = .i32, .payload = std.mem.readInt(u32, arr.bytes[idx * 4 ..][0..4], .little) },
                7 => .{ .tag = .u32, .payload = std.mem.readInt(u32, arr.bytes[idx * 4 ..][0..4], .little) },
                8 => .{ .tag = .f32, .payload = std.mem.readInt(u32, arr.bytes[idx * 4 ..][0..4], .little) },
                9 => .{ .tag = .i64, .payload = std.mem.readInt(u64, arr.bytes[idx * 8 ..][0..8], .little) },
                10 => .{ .tag = .u64, .payload = std.mem.readInt(u64, arr.bytes[idx * 8 ..][0..8], .little) },
                11 => .{ .tag = .f64, .payload = std.mem.readInt(u64, arr.bytes[idx * 8 ..][0..8], .little) },
                else => null,
            };
        }
        const raw_tag: u16 = @truncate(arr.scalars[2 * idx]);
        const etag: ValTag = if (raw_tag <= 23) @enumFromInt(@as(u8, @intCast(raw_tag))) else .@"undefined";
        if (etag.isManagedRef()) return null;
        return .{ .tag = etag, .payload = arr.scalars[2 * idx + 1] };
    }
    if (rtag == .span) {
        const sp = refs[recv_reg] orelse return null;
        if (sp.kind != .span_obj or sp.scalars.len < 2 or (sp.scalars[1] & 1) == 0) return null;
        const sp_len: u32 = @truncate(sp.scalars[0] >> 32);
        if (idx_u32 >= sp_len) return null;
        const arr = sp.edges[0] orelse return null;
        const abs_idx: usize = @as(u32, @truncate(sp.scalars[0])) + idx_u32;
        if (arr.kind != .array_backing or abs_idx >= arr.aux_u32) return null;
        const kind = arr.aux_u64;
        if (kind != 0) {
            return switch (kind) {
                1 => .{ .tag = .u32, .payload = arr.bytes[abs_idx] },
                2 => .{ .tag = .i32, .payload = @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(arr.bytes[abs_idx]))))) },
                3 => .{ .tag = .bool, .payload = if (arr.bytes[abs_idx] != 0) 1 else 0 },
                4 => .{ .tag = .i32, .payload = @as(u32, @bitCast(@as(i32, std.mem.readInt(i16, arr.bytes[abs_idx * 2 ..][0..2], .little)))) },
                5 => .{ .tag = .u32, .payload = std.mem.readInt(u16, arr.bytes[abs_idx * 2 ..][0..2], .little) },
                6 => .{ .tag = .i32, .payload = std.mem.readInt(u32, arr.bytes[abs_idx * 4 ..][0..4], .little) },
                7 => .{ .tag = .u32, .payload = std.mem.readInt(u32, arr.bytes[abs_idx * 4 ..][0..4], .little) },
                8 => .{ .tag = .f32, .payload = std.mem.readInt(u32, arr.bytes[abs_idx * 4 ..][0..4], .little) },
                9 => .{ .tag = .i64, .payload = std.mem.readInt(u64, arr.bytes[abs_idx * 8 ..][0..8], .little) },
                10 => .{ .tag = .u64, .payload = std.mem.readInt(u64, arr.bytes[abs_idx * 8 ..][0..8], .little) },
                11 => .{ .tag = .f64, .payload = std.mem.readInt(u64, arr.bytes[abs_idx * 8 ..][0..8], .little) },
                else => null,
            };
        }
        const raw_tag: u16 = @truncate(arr.scalars[2 * abs_idx]);
        const etag: ValTag = if (raw_tag <= 23) @enumFromInt(@as(u8, @intCast(raw_tag))) else .@"undefined";
        if (etag.isManagedRef()) return null;
        return .{ .tag = etag, .payload = arr.scalars[2 * abs_idx + 1] };
    }
    if (rtag == .scratch_span) {
        const tv = self.rt.activeArena().scratchHandleGet(scalars[recv_reg], idx_u32) catch return null;
        return TypedVal.fromTsfgVal(tv);
    }
    return null;
}

/// Inline fast path for `macro_array_span` covering packed arrays, boxed arrays, Spans, and ScratchSpans!
pub inline fn execMacroArraySpanFast(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    const sub: bc.MacroArraySpan = @enumFromInt(bc.unpackMacroSub(ins.imm32));
    const readIdxI64 = struct {
        inline fn f(sc: [*]u64, tg: [*]ValTag, r: u16) i64 {
            return switch (tg[r]) {
                .i64, .u64 => @bitCast(sc[r]),
                .u32 => @intCast(@as(u32, @truncate(sc[r]))),
                else => @intCast(@as(i32, @bitCast(@as(u32, @truncate(sc[r]))))),
            };
        }
    }.f;
    switch (sub) {
        .arr_get_add_i32 => {
            const elem = readMacroContainerScalarFast(self, scalars, refs, tags, ins.a, readIdxI64(scalars, tags, ins.b)) orelse return false;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, bc.unpackMacroRegC(ins.imm32)) +% elem.asI32())));
        },
        .arr_get_add_f32 => {
            const elem = readMacroContainerScalarFast(self, scalars, refs, tags, ins.a, readIdxI64(scalars, tags, ins.b)) orelse return false;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictAddF32(rF32(scalars, bc.unpackMacroRegC(ins.imm32)), elem.asF32()));
        },
        .arr_get_add_f64 => {
            const elem = readMacroContainerScalarFast(self, scalars, refs, tags, ins.a, readIdxI64(scalars, tags, ins.b)) orelse return false;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, numeric_ops.strictAddF64(rF64(scalars, tags, bc.unpackMacroRegC(ins.imm32)), elem.asF64()));
        },
        .arr_get_madd_f32 => {
            const elem = readMacroContainerScalarFast(self, scalars, refs, tags, ins.a, readIdxI64(scalars, tags, ins.b)) orelse return false;
            const acc = rF32(scalars, bc.unpackMacroRegC(ins.imm32));
            const w = rF32(scalars, bc.unpackMacroRegD(ins.imm32));
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictAddF32(acc, @bitCast(numeric_ops.strictMulF32(elem.asF32(), w))));
        },
        .arr_get_madd_i32 => {
            const elem = readMacroContainerScalarFast(self, scalars, refs, tags, ins.a, readIdxI64(scalars, tags, ins.b)) orelse return false;
            const acc = rI32(scalars, bc.unpackMacroRegC(ins.imm32));
            const w = rI32(scalars, bc.unpackMacroRegD(ins.imm32));
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(acc +% (elem.asI32() *% w))));
        },
        .arr_add_store_i32 => {
            const idx_i = readIdxI64(scalars, tags, ins.b);
            const old_elem = readMacroContainerScalarFast(self, scalars, refs, tags, ins.a, idx_i) orelse return false;
            const next_v = old_elem.asI32() +% rI32(scalars, bc.unpackMacroRegC(ins.imm32));
            const next_bits: u64 = @as(u32, @bitCast(next_v));
            const idx_u32: u32 = @intCast(idx_i);
            const rtag = tags[ins.a];
            if (rtag == .array) {
                const arr = refs[ins.a] orelse return false;
                if (arr.kind != .array_backing or arr.aux_u32_2 > 0 or idx_u32 >= arr.aux_u32) return false;
                if (!writeArrayBackingElem(self, arr, idx_u32, .i32, next_bits, null)) return false;
            } else if (rtag == .span) {
                const sp = refs[ins.a] orelse return false;
                if (sp.kind != .span_obj or sp.scalars.len < 2 or (sp.scalars[1] & 3) != 3) return false;
                const sp_len: u32 = @truncate(sp.scalars[0] >> 32);
                if (idx_u32 >= sp_len) return false;
                const arr = sp.edges[0] orelse return false;
                const abs_idx: usize = @as(u32, @truncate(sp.scalars[0])) + idx_u32;
                if (arr.kind != .array_backing or abs_idx >= arr.aux_u32) return false;
                if (!writeArrayBackingElem(self, arr, abs_idx, .i32, next_bits, null)) return false;
            } else if (rtag == .scratch_span) {
                self.rt.activeArena().scratchHandleSet(scalars[ins.a], idx_u32, rt_mod.TsfgVal.fromI32(next_v)) catch return false;
            } else return false;
            if (ins.dst != 0xFFFF) writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, next_bits);
        },
        .arr_get_const_add_i32 => {
            const elem = readMacroContainerScalarFast(self, scalars, refs, tags, ins.a, bc.unpackMacroImm29(ins.imm32)) orelse return false;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(rI32(scalars, ins.b) +% elem.asI32())));
        },
        .arr_get_const_add_f32 => {
            const elem = readMacroContainerScalarFast(self, scalars, refs, tags, ins.a, bc.unpackMacroImm29(ins.imm32)) orelse return false;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictAddF32(rF32(scalars, ins.b), elem.asF32()));
        },
    }
    return true;
}

/// Inline fast paths for VM `map_get` / `map_has` / `set_has` (i32, string, and managed object-ref keys).
pub inline fn execMapGetFast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    if (tags[ins.a] != .map) return false;
    const m = refs[ins.a] orelse return false;
    if (m.kind != .map_obj) return false;
    const ktag = tags[ins.b];
    const tv: rt_mod.TsfgVal = if (ktag == .i32)
        (rt_mod.R06Runtime.mapGetI32(m, rI32(scalars, ins.b)) catch return false)
    else if (ktag != .string and ktag.isManagedRef())
        (rt_mod.R06Runtime.mapGetRef(m, @intFromEnum(ktag), refs[ins.b]) catch return false)
    else
        (rt_mod.R06Runtime.mapGet(m, toTypedInline(scalars, refs, tags, ins.b).toTsfgVal()) catch return false);
    const rtv = TypedVal.fromTsfgVal(tv);
    if (rtv.tag.isManagedRef()) {
        if (rtv.obj_ptr) |child| {
            scalars[ins.dst] = child.id;
            refs[ins.dst] = child;
            tags[ins.dst] = rtv.tag;
        } else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, rtv.tag, 0);
    } else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, rtv.tag, rtv.payload);
    return true;
}

pub inline fn execMapHasFast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    if (tags[ins.a] != .map) return false;
    const m = refs[ins.a] orelse return false;
    if (m.kind != .map_obj) return false;
    const ktag = tags[ins.b];
    const found: bool = if (ktag == .i32)
        (rt_mod.R06Runtime.mapHasI32(m, rI32(scalars, ins.b)) catch return false)
    else if (ktag != .string and ktag.isManagedRef())
        (rt_mod.R06Runtime.mapHasRef(m, @intFromEnum(ktag), refs[ins.b]) catch return false)
    else
        (rt_mod.R06Runtime.mapHas(m, toTypedInline(scalars, refs, tags, ins.b).toTsfgVal()) catch return false);
    writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (found) 1 else 0);
    return true;
}

pub inline fn execSetHasFast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    if (tags[ins.a] != .set) return false;
    const s = refs[ins.a] orelse return false;
    if (s.kind != .set_obj) return false;
    const ktag = tags[ins.b];
    const found: bool = if (ktag == .i32)
        (rt_mod.R06Runtime.setHasI32(s, rI32(scalars, ins.b)) catch return false)
    else if (ktag != .string and ktag.isManagedRef())
        (rt_mod.R06Runtime.setHasRef(s, @intFromEnum(ktag), refs[ins.b]) catch return false)
    else
        (rt_mod.R06Runtime.setHas(s, toTypedInline(scalars, refs, tags, ins.b).toTsfgVal()) catch return false);
    writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (found) 1 else 0);
    return true;
}

/// Inline fast path for `macro_arith_i32` (returns `null` on invalid shift count trap).
pub inline fn evalMacroArithI32Fast(scalars: [*]u64, ins: PredecodedInst) ?i32 {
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

inline fn stepI32(ak: ArithKind, l: i32, r: i32) i32 {
    return switch (ak) {
        .add_i32 => l +% r,
        .sub_i32 => l -% r,
        else => l *% r,
    };
}
inline fn stepF32Raw(ak: ArithKind, l: f32, r: f32) f32 {
    @setFloatMode(.strict);
    return switch (ak) {
        .add_f32 => l + r,
        .sub_f32 => l - r,
        else => l * r,
    };
}
inline fn stepF64Raw(ak: ArithKind, l: f64, r: f64) f64 {
    @setFloatMode(.strict);
    return switch (ak) {
        .add_f64 => l + r,
        .sub_f64 => l - r,
        else => l * r,
    };
}
inline fn stepF32(ak: ArithKind, l: f32, r: f32) f32 {
    return switch (ak) {
        .add_f32 => @bitCast(numeric_ops.strictAddF32(l, r)),
        .sub_f32 => @bitCast(numeric_ops.strictSubF32(l, r)),
        else => @bitCast(numeric_ops.strictMulF32(l, r)),
    };
}
inline fn stepF64(ak: ArithKind, l: f64, r: f64) f64 {
    return switch (ak) {
        .add_f64 => @bitCast(numeric_ops.strictAddF64(l, r)),
        .sub_f64 => @bitCast(numeric_ops.strictSubF64(l, r)),
        else => @bitCast(numeric_ops.strictMulF64(l, r)),
    };
}

/// Pure-XMM inline fast path for `OP_SUPER_ARITH2_SS` (zero intermediate movq, strict zero-FMA).
pub inline fn storeSuperArith2SS(scalars: [*]u64, ins: PredecodedInst) void {
    @setFloatMode(.strict);
    const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xF)));
    const ak1: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 4) & 0xF)));
    const lhs_is_t0 = ((ins.extra >> 8) & 1) != 0;
    const both_t0 = ((ins.extra >> 9) & 1) != 0;
    const z_reg: u16 = @intCast(ins.imm32);
    switch (ak0) {
        .add_i32, .sub_i32, .mul_i32 => {
            const v0 = stepI32(ak0, rI32(scalars, ins.a), rI32(scalars, ins.b));
            const v1 = if (both_t0) stepI32(ak1, v0, v0) else if (lhs_is_t0) stepI32(ak1, v0, rI32(scalars, z_reg)) else stepI32(ak1, rI32(scalars, z_reg), v0);
            scalars[ins.dst] = @as(u32, @bitCast(v1));
        },
        .add_f32, .sub_f32, .mul_f32 => {
            const v0 = stepF32Raw(ak0, rF32(scalars, ins.a), rF32(scalars, ins.b));
            const v1 = if (both_t0) stepF32Raw(ak1, v0, v0) else if (lhs_is_t0) stepF32Raw(ak1, v0, rF32(scalars, z_reg)) else stepF32Raw(ak1, rF32(scalars, z_reg), v0);
            storeStrictF32(scalars, ins.dst, v1);
        },
        .add_f64, .sub_f64, .mul_f64 => {
            const v0 = stepF64Raw(ak0, @bitCast(scalars[ins.a]), @bitCast(scalars[ins.b]));
            const v1 = if (both_t0)
                stepF64Raw(ak1, v0, v0)
            else if (lhs_is_t0)
                stepF64Raw(ak1, v0, @bitCast(scalars[z_reg]))
            else
                stepF64Raw(ak1, @bitCast(scalars[z_reg]), v0);
            storeStrictF64(scalars, ins.dst, v1);
        },
    }
}

/// Inline fast path for `Op.super_arith2` (dynamic-tag 2-stage arithmetic chain).
pub noinline fn execSuperArith2Dyn(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) void {
    const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xF)));
    const ak1: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 4) & 0xF)));
    const lhs_is_t0 = ((ins.extra >> 8) & 1) != 0;
    const both_t0 = ((ins.extra >> 9) & 1) != 0;
    const z_reg: u16 = @intCast(ins.imm32);
    switch (ak0) {
        .add_i32, .sub_i32, .mul_i32 => {
            const v0 = stepI32(ak0, rI32(scalars, ins.a), rI32(scalars, ins.b));
            const v1 = if (both_t0) stepI32(ak1, v0, v0) else if (lhs_is_t0) stepI32(ak1, v0, rI32(scalars, z_reg)) else stepI32(ak1, rI32(scalars, z_reg), v0);
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(v1)));
        },
        .add_f32, .sub_f32, .mul_f32 => {
            const v0 = stepF32(ak0, rF32(scalars, ins.a), rF32(scalars, ins.b));
            const v1 = if (both_t0) stepF32(ak1, v0, v0) else if (lhs_is_t0) stepF32(ak1, v0, rF32(scalars, z_reg)) else stepF32(ak1, rF32(scalars, z_reg), v0);
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, @as(u32, @bitCast(v1)));
        },
        .add_f64, .sub_f64, .mul_f64 => {
            const v0 = stepF64(ak0, rF64(scalars, tags, ins.a), rF64(scalars, tags, ins.b));
            const v1 = if (both_t0)
                stepF64(ak1, v0, v0)
            else if (lhs_is_t0)
                stepF64(ak1, v0, rF64(scalars, tags, z_reg))
            else
                stepF64(ak1, rF64(scalars, tags, z_reg), v0);
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, @as(u64, @bitCast(v1)));
        },
    }
}

/// Inline fast path for `super_local_arith_mov` (dynamic variant).
pub inline fn execSuperLocalArithMovDyn(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    const chk_u32 = (ins.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0;
    const int_tag: ValTag = if ((ins.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) .u32 else .i32;
    switch (@as(ArithKind, @enumFromInt(@as(u8, @truncate(ins.extra))))) {
        .add_i32 => {
            const res = rI32(scalars, ins.a) +% rI32(scalars, ins.b);
            if (chk_u32 and res < 0) return false;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, int_tag, @as(u32, @bitCast(res)));
        },
        .sub_i32 => {
            const res = rI32(scalars, ins.a) -% rI32(scalars, ins.b);
            if (chk_u32 and res < 0) return false;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, int_tag, @as(u32, @bitCast(res)));
        },
        .mul_i32 => {
            const res = rI32(scalars, ins.a) *% rI32(scalars, ins.b);
            if (chk_u32 and res < 0) return false;
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, int_tag, @as(u32, @bitCast(res)));
        },
        .add_f32 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictAddF32(rF32(scalars, ins.a), rF32(scalars, ins.b))),
        .sub_f32 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictSubF32(rF32(scalars, ins.a), rF32(scalars, ins.b))),
        .mul_f32 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, numeric_ops.strictMulF32(rF32(scalars, ins.a), rF32(scalars, ins.b))),
        .add_f64 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, numeric_ops.strictAddF64(rF64(scalars, tags, ins.a), rF64(scalars, tags, ins.b))),
        .sub_f64 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, numeric_ops.strictSubF64(rF64(scalars, tags, ins.a), rF64(scalars, tags, ins.b))),
        .mul_f64 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, numeric_ops.strictMulF64(rF64(scalars, tags, ins.a), rF64(scalars, tags, ins.b))),
    }
    return true;
}

inline fn evalSuperArithBits(ak: ArithKind, ltag: ValTag, lraw: u64, rtag: ValTag, rraw: u64) struct { tag: ValTag, bits: u64 } {
    const asI32 = struct {
        inline fn f(t: ValTag, v: u64) i32 {
            return (TypedVal{ .tag = t, .payload = v }).asI32();
        }
    }.f;
    const asF32 = struct {
        inline fn f(t: ValTag, v: u64) f32 {
            return switch (t) {
                .f32 => @bitCast(@as(u32, @truncate(v))),
                .f64 => @floatCast(@as(f64, @bitCast(v))),
                .i64 => @floatFromInt(@as(i64, @bitCast(v))),
                .u64 => @floatFromInt(v),
                .u32 => @floatFromInt(@as(u32, @truncate(v))),
                else => @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(v))))),
            };
        }
    }.f;
    const asF64 = struct {
        inline fn f(t: ValTag, v: u64) f64 {
            return switch (t) {
                .f64 => @bitCast(v),
                .f32 => @floatCast(@as(f32, @bitCast(@as(u32, @truncate(v))))),
                .i64 => @floatFromInt(@as(i64, @bitCast(v))),
                .u64 => @floatFromInt(v),
                .u32 => @floatFromInt(@as(u32, @truncate(v))),
                else => @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(v))))),
            };
        }
    }.f;
    return switch (ak) {
        .add_i32 => .{ .tag = .i32, .bits = @as(u32, @bitCast(asI32(ltag, lraw) +% asI32(rtag, rraw))) },
        .sub_i32 => .{ .tag = .i32, .bits = @as(u32, @bitCast(asI32(ltag, lraw) -% asI32(rtag, rraw))) },
        .mul_i32 => .{ .tag = .i32, .bits = @as(u32, @bitCast(asI32(ltag, lraw) *% asI32(rtag, rraw))) },
        .add_f32 => .{ .tag = .f32, .bits = numeric_ops.strictAddF32(asF32(ltag, lraw), asF32(rtag, rraw)) },
        .sub_f32 => .{ .tag = .f32, .bits = numeric_ops.strictSubF32(asF32(ltag, lraw), asF32(rtag, rraw)) },
        .mul_f32 => .{ .tag = .f32, .bits = numeric_ops.strictMulF32(asF32(ltag, lraw), asF32(rtag, rraw)) },
        .add_f64 => .{ .tag = .f64, .bits = numeric_ops.strictAddF64(asF64(ltag, lraw), asF64(rtag, rraw)) },
        .sub_f64 => .{ .tag = .f64, .bits = numeric_ops.strictSubF64(asF64(ltag, lraw), asF64(rtag, rraw)) },
        .mul_f64 => .{ .tag = .f64, .bits = numeric_ops.strictMulF64(asF64(ltag, lraw), asF64(rtag, rraw)) },
    };
}

/// Inline fast path for `super_span_get_add` (209).
pub noinline fn execSuperSpanGetAddFast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    const rtag = tags[ins.a];
    const obj = refs[ins.a] orelse return false;
    const idx_i = rI32(scalars, ins.b);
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

    var etag: ValTag = undefined;
    var eraw: u64 = undefined;
    const kind = arr.aux_u64;
    if (kind != 0) {
        switch (kind) {
            1 => { etag = .u32; eraw = arr.bytes[idx]; },
            2 => { etag = .i32; eraw = @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(arr.bytes[idx]))))); },
            3 => { etag = .bool; eraw = if (arr.bytes[idx] != 0) 1 else 0; },
            4 => { etag = .i32; eraw = @as(u32, @bitCast(@as(i32, std.mem.readInt(i16, arr.bytes[idx * 2 ..][0..2], .little)))); },
            5 => { etag = .u32; eraw = std.mem.readInt(u16, arr.bytes[idx * 2 ..][0..2], .little); },
            6 => { etag = .i32; eraw = std.mem.readInt(u32, arr.bytes[idx * 4 ..][0..4], .little); },
            7 => { etag = .u32; eraw = std.mem.readInt(u32, arr.bytes[idx * 4 ..][0..4], .little); },
            8 => { etag = .f32; eraw = std.mem.readInt(u32, arr.bytes[idx * 4 ..][0..4], .little); },
            9 => { etag = .i64; eraw = std.mem.readInt(u64, arr.bytes[idx * 8 ..][0..8], .little); },
            10 => { etag = .u64; eraw = std.mem.readInt(u64, arr.bytes[idx * 8 ..][0..8], .little); },
            11 => { etag = .f64; eraw = std.mem.readInt(u64, arr.bytes[idx * 8 ..][0..8], .little); },
            else => return false,
        }
    } else {
        const raw_t: u16 = @truncate(arr.scalars[2 * idx]);
        etag = if (raw_t <= 23) @enumFromInt(@as(u8, @intCast(raw_t))) else .@"undefined";
        if (etag.isManagedRef()) return false;
        eraw = arr.scalars[2 * idx + 1];
    }

    const oreg: u16 = @intCast(ins.imm32);
    const otag = tags[oreg];
    if (otag.isManagedRef()) return false;
    const oraw = scalars[oreg];
    const lhs_is_elem = ((ins.extra >> 8) & 1) != 0;
    const ak: ArithKind = switch (ins.extra & 0xFF) {
        0 => .add_i32,
        1 => .add_f32,
        else => .add_f64,
    };
    const res = if (lhs_is_elem) evalSuperArithBits(ak, etag, eraw, otag, oraw) else evalSuperArithBits(ak, otag, oraw, etag, eraw);
    writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, res.tag, res.bits);
    return true;
}

/// Inline fast path for `super_field_get_ic_arith` (210) with zero-call `.i32`/`.f64` hot path.
pub inline fn execSuperFieldGetIcArithFast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    if (tags[ins.a].isManagedRef()) {
        if (refs[ins.a]) |obj| {
            const fidx: usize = @intCast(ins.imm32);
            if (obj.kind == .class_instance and 1 + 2 * fidx + 1 < obj.scalars.len) {
                const sp = objFixedScalarsMut(obj);
                const rt: u8 = @truncate(sp[1 + 2 * fidx]);
                const fraw = sp[1 + 2 * fidx + 1];
                const has_imm = ((ins.extra >> 24) & 1) != 0;
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 8) & 0xFF)));
                const lhs_is_field = ((ins.extra >> 16) & 1) != 0;
                if (has_imm) {
                    if (rt == @intFromEnum(ValTag.i32)) {
                        const fv: i32 = @bitCast(@as(u32, @truncate(fraw)));
                        const ov: i32 = @as(i16, @bitCast(ins.b));
                        const res: i32 = if (ak == .sub_i32) (fv -% ov) else (fv +% ov);
                        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(res)));
                        return true;
                    }
                } else {
                    const otag = tags[ins.b];
                    if (rt == @intFromEnum(ValTag.f64) and otag == .f64) {
                        @setFloatMode(.strict);
                        const fv: f64 = @bitCast(fraw);
                        const ov: f64 = @bitCast(scalars[ins.b]);
                        const l = if (lhs_is_field) fv else ov;
                        const r = if (lhs_is_field) ov else fv;
                        const res: f64 = switch (ak) { .add_f64 => l + r, .sub_f64 => l - r, .mul_f64 => l * r, else => return execSuperFieldGetIcArithCold(scalars, refs, tags, cur_pure, cur_mask, ins) };
                        tags[ins.dst] = .f64;
                        if (!cur_pure and cur_mask.isSet(ins.dst)) refs[ins.dst] = null;
                        storeStrictF64(scalars, ins.dst, res);
                        return true;
                    } else if (rt == @intFromEnum(ValTag.i32) and otag == .i32) {
                        const fv: i32 = @bitCast(@as(u32, @truncate(fraw)));
                        const ov = rI32(scalars, ins.b);
                        const l = if (lhs_is_field) fv else ov;
                        const r = if (lhs_is_field) ov else fv;
                        const res: i32 = switch (ak) { .add_i32 => l +% r, .sub_i32 => l -% r, .mul_i32 => l *% r, else => return execSuperFieldGetIcArithCold(scalars, refs, tags, cur_pure, cur_mask, ins) };
                        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(res)));
                        return true;
                    }
                }
            }
        }
    }
    return execSuperFieldGetIcArithCold(scalars, refs, tags, cur_pure, cur_mask, ins);
}

pub noinline fn execSuperFieldGetIcArithCold(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    if (!tags[ins.a].isManagedRef()) return false;
    const obj = refs[ins.a] orelse return false;
    const fidx: usize = @intCast(ins.imm32);
    var ftag: ValTag = .@"undefined";
    var fraw: u64 = 0;
    if (1 + 2 * fidx + 1 < obj.scalars.len) {
        const rt: u8 = @truncate(obj.scalars[1 + 2 * fidx]);
        ftag = if (rt <= 23) @enumFromInt(rt) else .@"undefined";
        if (ftag.isManagedRef()) return false;
        fraw = obj.scalars[1 + 2 * fidx + 1];
    }
    const has_imm = ((ins.extra >> 24) & 1) != 0;
    const otag: ValTag = if (has_imm) .i32 else tags[ins.b];
    if (otag.isManagedRef()) return false;
    const oraw: u64 = if (has_imm) @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(ins.b))))) else scalars[ins.b];
    const ak: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 8) & 0xFF)));
    const lhs_is_field = ((ins.extra >> 16) & 1) != 0;
    const res = if (lhs_is_field) evalSuperArithBits(ak, ftag, fraw, otag, oraw) else evalSuperArithBits(ak, otag, oraw, ftag, fraw);
    writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, res.tag, res.bits);
    return true;
}

/// Inline fast path for `super_field_inc_ic` (211) with zero-call `.i32`/`.f64` hot path.
pub inline fn execSuperFieldIncIcFast(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    if (tags[ins.a].isManagedRef()) {
        if (refs[ins.a]) |obj| {
            const fidx: usize = @intCast(ins.imm32);
            if (obj.kind == .class_instance and 1 + 2 * fidx + 1 < obj.scalars.len) {
                const sp = objFixedScalarsMut(obj);
                const rt: u8 = @truncate(sp[1 + 2 * fidx]);
                const fraw = sp[1 + 2 * fidx + 1];
                const has_imm = ((ins.extra >> 24) & 1) != 0;
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 16) & 0xFF)));
                if (has_imm) {
                    if (rt == @intFromEnum(ValTag.i32)) {
                        const fv: i32 = @bitCast(@as(u32, @truncate(fraw)));
                        const ov: i32 = @as(i16, @bitCast(ins.b));
                        const res: i32 = if (ak == .sub_i32) (fv -% ov) else (fv +% ov);
                        const bits: u64 = @as(u32, @bitCast(res));
                        if (ins.dst != 0xFFFF) writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, bits);
                        sp[1 + 2 * fidx + 1] = bits;
                        return true;
                    }
                } else {
                    const otag = tags[ins.b];
                    if (rt == @intFromEnum(ValTag.i32) and otag == .i32) {
                        const fv: i32 = @bitCast(@as(u32, @truncate(fraw)));
                        const ov = rI32(scalars, ins.b);
                        const res: i32 = switch (ak) { .add_i32 => fv +% ov, .sub_i32 => fv -% ov, .mul_i32 => fv *% ov, else => return execSuperFieldIncIcCold(self, scalars, refs, tags, cur_pure, cur_mask, ins) };
                        const bits: u64 = @as(u32, @bitCast(res));
                        if (ins.dst != 0xFFFF) writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, bits);
                        sp[1 + 2 * fidx + 1] = bits;
                        return true;
                    } else if (rt == @intFromEnum(ValTag.f64) and otag == .f64) {
                        @setFloatMode(.strict);
                        const fv: f64 = @bitCast(fraw);
                        const ov: f64 = @bitCast(scalars[ins.b]);
                        const res: f64 = switch (ak) { .add_f64 => fv + ov, .sub_f64 => fv - ov, .mul_f64 => fv * ov, else => return execSuperFieldIncIcCold(self, scalars, refs, tags, cur_pure, cur_mask, ins) };
                        const bits: u64 = if (res != res) types.CANON_NAN_F64 else @bitCast(res);
                        if (ins.dst != 0xFFFF) writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, bits);
                        sp[1 + 2 * fidx + 1] = bits;
                        return true;
                    }
                }
            }
        }
    }
    return execSuperFieldIncIcCold(self, scalars, refs, tags, cur_pure, cur_mask, ins);
}

pub noinline fn execSuperFieldIncIcCold(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    if (!tags[ins.a].isManagedRef()) return false;
    const obj = refs[ins.a] orelse return false;
    const fidx: usize = @intCast(ins.imm32);
    if (1 + 2 * fidx + 1 >= obj.scalars.len) return false;
    const rt: u8 = @truncate(obj.scalars[1 + 2 * fidx]);
    const ftag: ValTag = if (rt <= 23) @enumFromInt(rt) else .@"undefined";
    if (ftag.isManagedRef()) return false;
    const fraw = obj.scalars[1 + 2 * fidx + 1];
    const has_imm = ((ins.extra >> 24) & 1) != 0;
    const otag: ValTag = if (has_imm) .i32 else tags[ins.b];
    if (otag.isManagedRef()) return false;
    const oraw: u64 = if (has_imm) @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(ins.b))))) else scalars[ins.b];
    const ak: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 16) & 0xFF)));
    const res = evalSuperArithBits(ak, ftag, fraw, otag, oraw);
    if (ins.dst != 0xFFFF) writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, res.tag, res.bits);
    obj.scalars[1 + 2 * fidx] = @intFromEnum(res.tag);
    obj.scalars[1 + 2 * fidx + 1] = res.bits;
    if (fidx < obj.edges.len and obj.edges[fidx] != null) {
        if (!self.rt.gc.writeEdgeFast(obj, fidx, null)) return false;
    }
    return true;
}

inline fn readVecArgF32(scalars: [*]u64, tags: [*]ValTag, reg: u16) ?f32 {
    @setFloatMode(.strict);
    const vec_math = rt_mod.vec_math;
    return switch (tags[reg]) {
        .f32 => vec_math.canonF32(rF32(scalars, reg)),
        .f64 => vec_math.canonF32(@floatCast(@as(f64, @bitCast(scalars[reg])))),
        .i32 => @floatFromInt(rI32(scalars, reg)),
        .u32 => @floatFromInt(rU32(scalars, reg)),
        .i64 => @floatFromInt(@as(i64, @bitCast(scalars[reg]))),
        .u64 => @floatFromInt(scalars[reg]),
        else => null,
    };
}


/// Fast path for `Op.byte_op` avoiding `STATE_SLOW_OP` frame construction on in-bounds ByteReader/ByteWriter ops.
pub noinline fn execByteOpFast(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    const ctag = tags[ins.a];
    if (ctag != .byte_reader and ctag != .byte_writer) return false;
    const cur_tv = rt_mod.TsfgVal{ .tag = @intFromEnum(ctag), .payload = scalars[ins.a] };
    const arg_tv: rt_mod.TsfgVal = if (ins.b == 0xFFFF)
        rt_mod.TsfgVal.undef()
    else
        toTypedInline(scalars, refs, tags, ins.b).toTsfgVal();
    const res = rt_mod.binary_codec.evalByteOp(self.rt, @bitCast(ins.imm32), cur_tv, arg_tv) catch return false;
    if (ins.dst != 0xFFFF) {
        const out_tag: ValTag = @enumFromInt(@as(u8, @intCast(res.tag)));
        if (out_tag.isManagedRef()) return false;
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, out_tag, res.payload);
    }
    return true;
}

/// Inline zero-allocation fast path for `Vec2f` `vec_op` (167).
pub inline fn execVec2fOpFast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    const vec_math = rt_mod.vec_math;
    const op_code: u32 = @bitCast(ins.imm32);
    const base_op: u8 = @truncate(op_code & 0xFF);
    const kind: u8 = @truncate((op_code >> 8) & 0xFF);
    const static_dst = (ins.extra != 0);
    if (base_op == vec_math.VEC_OP_VEC2F) {
        if (ins.b < 2) return false;
        const fx = readVecArgF32(scalars, tags, ins.a) orelse return false;
        const fy = readVecArgF32(scalars, tags, ins.a + 1) orelse return false;
        const bits = vec_math.packVec2f(vec_math.makeVec2f(fx, fy));
        if (static_dst) scalars[ins.dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .vec2f, bits);
        return true;
    }
    if (kind != vec_math.VEC_KIND_VEC2F) return false;
    switch (base_op) {
        vec_math.VEC_OP_ADD, vec_math.VEC_OP_SUB, vec_math.VEC_OP_MUL => {
            if (ins.b < 2 or tags[ins.a] != .vec2f or tags[ins.a + 1] != .vec2f) return false;
            const va = vec_math.unpackVec2f(scalars[ins.a]);
            const vb = vec_math.unpackVec2f(scalars[ins.a + 1]);
            const vr = switch (base_op) {
                vec_math.VEC_OP_ADD => vec_math.vec2Add(va, vb),
                vec_math.VEC_OP_SUB => vec_math.vec2Sub(va, vb),
                else => vec_math.vec2Mul(va, vb),
            };
            const bits = vec_math.packVec2f(vr);
            if (static_dst) scalars[ins.dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .vec2f, bits);
            return true;
        },
        vec_math.VEC_OP_SCALE => {
            if (ins.b < 2 or tags[ins.a] != .vec2f) return false;
            const s = readVecArgF32(scalars, tags, ins.a + 1) orelse return false;
            const bits = vec_math.packVec2f(vec_math.vec2Scale(vec_math.unpackVec2f(scalars[ins.a]), s));
            if (static_dst) scalars[ins.dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .vec2f, bits);
            return true;
        },
        vec_math.VEC_OP_DOT => {
            if (ins.b < 2 or tags[ins.a] != .vec2f or tags[ins.a + 1] != .vec2f) return false;
            const d = vec_math.vec2Dot(vec_math.unpackVec2f(scalars[ins.a]), vec_math.unpackVec2f(scalars[ins.a + 1]));
            const bits = vec_math.canonF32Bits(d);
            if (static_dst) scalars[ins.dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, bits);
            return true;
        },
        vec_math.VEC_OP_LENGTH, vec_math.VEC_OP_LENGTH_SQ => {
            if (ins.b < 1 or tags[ins.a] != .vec2f) return false;
            const v = vec_math.unpackVec2f(scalars[ins.a]);
            const r = if (base_op == vec_math.VEC_OP_LENGTH_SQ) vec_math.vec2LengthSq(v) else vec_math.vec2Length(v);
            const bits = vec_math.canonF32Bits(r);
            if (static_dst) scalars[ins.dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, bits);
            return true;
        },
        vec_math.VEC_OP_NORMALIZE => {
            if (ins.b < 1 or tags[ins.a] != .vec2f) return false;
            const bits = vec_math.packVec2f(vec_math.vec2Normalize(vec_math.unpackVec2f(scalars[ins.a])));
            if (static_dst) scalars[ins.dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .vec2f, bits);
            return true;
        },
        vec_math.VEC_OP_LERP => {
            if (ins.b < 3 or tags[ins.a] != .vec2f or tags[ins.a + 1] != .vec2f) return false;
            const t = readVecArgF32(scalars, tags, ins.a + 2) orelse return false;
            const bits = vec_math.packVec2f(vec_math.vec2Lerp(vec_math.unpackVec2f(scalars[ins.a]), vec_math.unpackVec2f(scalars[ins.a + 1]), t));
            if (static_dst) scalars[ins.dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .vec2f, bits);
            return true;
        },
        vec_math.VEC_OP_CLAMP => {
            if (ins.b < 3 or tags[ins.a] != .vec2f or tags[ins.a + 1] != .vec2f or tags[ins.a + 2] != .vec2f) return false;
            const bits = vec_math.packVec2f(vec_math.vec2Clamp(vec_math.unpackVec2f(scalars[ins.a]), vec_math.unpackVec2f(scalars[ins.a + 1]), vec_math.unpackVec2f(scalars[ins.a + 2])));
            if (static_dst) scalars[ins.dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .vec2f, bits);
            return true;
        },
        else => return false,
    }
}

/// Inline zero-allocation fast path for `Vec2f` `vec_field_get` (168).
pub inline fn execVec2fFieldGetFast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    const vec_math = rt_mod.vec_math;
    if (@as(u32, @bitCast(ins.imm32)) != vec_math.VEC_KIND_VEC2F or tags[ins.a] != .vec2f or ins.b > 1) return false;
    const raw = scalars[ins.a];
    const bits32: u32 = if (ins.b == 0) @truncate(raw) else @truncate(raw >> 32);
    const f: f32 = @bitCast(bits32);
    const bits = vec_math.canonF32Bits(f);
    if (ins.extra != 0) scalars[ins.dst] = bits else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, bits);
    return true;
}

/// Inline bump-pointer nursery fast path for `new_obj` (zero GC relocation, predecoded `ObjectKind`).
pub inline fn execNewObjFast(self: *VmInstance, cur_mod: *const bc.VerifiedModule, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    if (cur_pure or !cur_mask.isSet(ins.dst) or self.limits.gc_stress_interval != 0) return false;
    const field_count: usize = @max(@as(usize, ins.a) + @as(usize, ins.b), 1);
    const scalar_count: usize = 1 + 2 * field_count;
    const tid: u32 = @bitCast(ins.imm32);
    const edge_count: usize = field_count;
    const obj_kind: gc_mod.ObjectKind = if (ins.extra == regtypes.NEW_OBJ_EXTRA_VALUE_BOX)
        .value_box
    else if (ins.extra == regtypes.NEW_OBJ_EXTRA_CLASS)
        .class_instance
    else if (cur_mod.findTypeEntry(tid)) |te|
        (if (te.kind == .value or te.kind == .struct_lit or te.kind == .tuple) .value_box else .class_instance)
    else
        .class_instance;

    if (self.rt.gc.allocNurseryObjectFast(tid, obj_kind, scalar_count, edge_count)) |fast_obj| {
        self.alloc_counter += 1;
        scalars[ins.dst] = fast_obj.id;
        refs[ins.dst] = fast_obj;
        tags[ins.dst] = .ref;
        return true;
    }
    return execNewObjRefillCold(self, tid, obj_kind, scalar_count, edge_count, scalars, refs, tags, ins.dst);
}

noinline fn execNewObjRefillCold(self: *VmInstance, tid: u32, obj_kind: gc_mod.ObjectKind, scalar_count: usize, field_count: usize, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, dst: u16) bool {
    const total_bytes = gc_mod.GenGc.objectBytesFull(scalar_count, field_count, 0);
    if (self.rt.gc.gc_stress_mode or self.rt.gc.stats.live_bytes + total_bytes > self.rt.gc.max_heap_bytes) return false;
    const obj = self.rt.gc.alloc(tid, obj_kind, scalar_count, field_count) catch return false;
    self.alloc_counter += 1;
    scalars[dst] = obj.id;
    refs[dst] = obj;
    tags[dst] = .ref;
    return true;
}

/// Inline bump-pointer nursery fast path for `array_new` (boxed & packed small array literals).
pub noinline fn execArrayNewFast(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    if (cur_pure or !cur_mask.isSet(ins.dst) or self.limits.gc_stress_interval != 0 or ins.b > 16) return false;
    const elem_count: usize = ins.b;
    if (ins.imm32 <= 0) {
        const cap: usize = @max(elem_count, 4);
        const arr = self.rt.gc.allocNurseryFullFast(0, .array_backing, cap * 2, cap, 0) orelse blk: {
            const total_bytes = gc_mod.GenGc.objectBytesFull(cap * 2, cap, 0);
            if (self.rt.gc.gc_stress_mode or self.rt.gc.stats.live_bytes + total_bytes > self.rt.gc.max_heap_bytes) return false;
            break :blk self.rt.gc.allocFull(0, .array_backing, cap * 2, cap, 0) catch return false;
        };
        arr.aux_u32 = @intCast(elem_count);
        arr.aux_u32_2 = 0;
        arr.aux_u64 = 0;
        for (0..elem_count) |k| {
            const r = ins.a + @as(u16, @intCast(k));
            if (!writeArrayBackingElem(self, arr, k, tags[r], scalars[r], refs[r])) return false;
        }
        self.alloc_counter += 1;
        scalars[ins.dst] = arr.id;
        refs[ins.dst] = arr;
        tags[ins.dst] = .array;
        return true;
    }

    const kind_u32: u32 = @intCast(ins.imm32);
    if (kind_u32 > 11) return false;
    // Pre-validate element tags before allocating so we never bail out half-populated
    for (0..elem_count) |k| {
        const vt = tags[ins.a + @as(u16, @intCast(k))];
        const ok = switch (kind_u32) {
            1, 2, 4, 5, 6, 7 => (vt != .f32 and vt != .f64),
            3 => true,
            8 => (vt == .f32),
            9, 10 => (vt == .i64 or vt == .u64),
            11 => (vt == .f64),
            else => false,
        };
        if (!ok) return false;
    }
    const min_cap: usize = switch (kind_u32) {
        1, 2, 3 => 16,
        4, 5 => 8,
        else => 4,
    };
    const stride: usize = switch (kind_u32) {
        1, 2, 3 => 1,
        4, 5 => 2,
        6, 7, 8 => 4,
        else => 8,
    };
    const cap_bytes = @max(elem_count, min_cap) * stride;
    const arr = self.rt.gc.allocNurseryFullFast(0, .array_backing, 0, 0, cap_bytes) orelse blk: {
        const total_bytes = gc_mod.GenGc.objectBytesFull(0, 0, cap_bytes);
        if (self.rt.gc.gc_stress_mode or self.rt.gc.stats.live_bytes + total_bytes > self.rt.gc.max_heap_bytes) return false;
        break :blk self.rt.gc.allocFull(0, .array_backing, 0, 0, cap_bytes) catch return false;
    };
    arr.aux_u32 = @intCast(elem_count);
    arr.aux_u32_2 = 0;
    arr.aux_u64 = kind_u32;
    for (0..elem_count) |k| {
        const r = ins.a + @as(u16, @intCast(k));
        _ = writeArrayBackingElem(self, arr, k, tags[r], scalars[r], refs[r]);
    }
    self.alloc_counter += 1;
    scalars[ins.dst] = arr.id;
    refs[ins.dst] = arr;
    tags[ins.dst] = .array;
    return true;
}

/// Inline zero-allocation fast path for `array_push` when backing capacity suffices and zero active borrows exist.
pub noinline fn execArrayPushFast(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    if (tags[ins.a] != .array) return false;
    const arr = refs[ins.a] orelse return false;
    if (arr.kind != .array_backing or arr.aux_u32_2 != 0) return false;
    const len: usize = arr.aux_u32;
    const kind = arr.aux_u64;
    if (kind != 0) {
        const stride: usize = switch (kind) {
            1, 2, 3 => 1,
            4, 5 => 2,
            6, 7, 8 => 4,
            9, 10, 11 => 8,
            else => return false,
        };
        if ((len + 1) * stride > arr.bytes.len) return false;
    } else {
        if (len >= arr.edges.len or 2 * (len + 1) > arr.scalars.len) return false;
    }
    if (!writeArrayBackingElem(self, arr, len, tags[ins.b], scalars[ins.b], refs[ins.b])) return false;
    const new_len: u32 = @intCast(len + 1);
    arr.aux_u32 = new_len;
    writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, new_len);
    return true;
}

/// Inline zero-allocation fast path for `array_pop` when non-empty and zero active borrows exist.
pub noinline fn execArrayPopFast(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    if (tags[ins.a] != .array) return false;
    const arr = refs[ins.a] orelse return false;
    if (arr.kind != .array_backing or arr.aux_u32_2 != 0 or arr.aux_u32 == 0) return false;
    const last: usize = arr.aux_u32 - 1;
    const kind = arr.aux_u64;
    if (kind != 0) {
        switch (kind) {
            1 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, arr.bytes[last]),
            2 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(arr.bytes[last])))))),
            3 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (arr.bytes[last] != 0) 1 else 0),
            4 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(@as(i32, std.mem.readInt(i16, arr.bytes[last * 2 ..][0..2], .little))))),
            5 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, std.mem.readInt(u16, arr.bytes[last * 2 ..][0..2], .little)),
            6 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, std.mem.readInt(u32, arr.bytes[last * 4 ..][0..4], .little)),
            7 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u32, std.mem.readInt(u32, arr.bytes[last * 4 ..][0..4], .little)),
            8 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, std.mem.readInt(u32, arr.bytes[last * 4 ..][0..4], .little)),
            9 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i64, std.mem.readInt(u64, arr.bytes[last * 8 ..][0..8], .little)),
            10 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .u64, std.mem.readInt(u64, arr.bytes[last * 8 ..][0..8], .little)),
            11 => writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, std.mem.readInt(u64, arr.bytes[last * 8 ..][0..8], .little)),
            else => return false,
        }
        const stride: usize = switch (kind) { 1, 2, 3 => 1, 4, 5 => 2, 6, 7, 8 => 4, else => 8 };
        @memset(arr.bytes[last * stride ..][0..stride], 0);
        arr.aux_u32 = @intCast(last);
        return true;
    }
    const raw_tag: u16 = @truncate(arr.scalars[2 * last]);
    const tag: ValTag = if (raw_tag <= 23) @enumFromInt(@as(u8, @intCast(raw_tag))) else .@"undefined";
    if (tag.isManagedRef()) {
        if (cur_pure or !cur_mask.isSet(ins.dst)) return false;
        if (arr.edges[last]) |child| {
            scalars[ins.dst] = child.id;
            refs[ins.dst] = child;
            tags[ins.dst] = tag;
        } else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, tag, 0);
    } else {
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, tag, arr.scalars[2 * last + 1]);
    }
    arr.scalars[2 * last] = 0;
    arr.scalars[2 * last + 1] = 0;
    if (arr.edges[last] != null and !self.rt.gc.writeEdgeFast(arr, last, null)) return false;
    arr.aux_u32 = @intCast(last);
    return true;
}

/// Inline fast path for `div_dyn` (0) and `rem_dyn` (1).
pub noinline fn execDynDivRemFast(comptime is_rem: bool, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    const tl = tags[ins.a];
    const tr = tags[ins.b];
    if (tl == .f64 or tr == .f64) {
        const av = rF64(scalars, tags, ins.a);
        const bv = rF64(scalars, tags, ins.b);
        const bits = if (is_rem) numeric_ops.strictRemF64(av, bv) else numeric_ops.strictDivF64(av, bv);
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, bits);
        return true;
    }
    if (tl == .i32 and tr == .i32) {
        const a = rI32(scalars, ins.a);
        const b = rI32(scalars, ins.b);
        if (b == 0) return false;
        const res: i32 = if (is_rem)
            (if (a == std.math.minInt(i32) and b == -1) 0 else @rem(a, b))
        else
            (if (a == std.math.minInt(i32) and b == -1) std.math.minInt(i32) else @divTrunc(a, b));
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @bitCast(res)));
        return true;
    }
    if (tl == .f32 and tr == .f32) {
        const av = rF32(scalars, ins.a);
        const bv = rF32(scalars, ins.b);
        const bits = if (is_rem) numeric_ops.strictRemF32(av, bv) else numeric_ops.strictDivF32(av, bv);
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f32, bits);
        return true;
    }
    return false;
}

/// Inline fast path for `lt_dyn` (0), `le_dyn` (1), `gt_dyn` (2), `ge_dyn` (3).
pub noinline fn execDynCmpFast(comptime mode: u2, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    const tl = tags[ins.a];
    const tr = tags[ins.b];
    var res: bool = false;
    if (tl == .i32 and tr == .i32) {
        const a = rI32(scalars, ins.a);
        const b = rI32(scalars, ins.b);
        res = switch (mode) { 0 => a < b, 1 => a <= b, 2 => a > b, 3 => a >= b };
    } else if (tl == .f64 or tr == .f64) {
        const a = rF64(scalars, tags, ins.a);
        const b = rF64(scalars, tags, ins.b);
        res = switch (mode) { 0 => a < b, 1 => a <= b, 2 => a > b, 3 => a >= b };
    } else if (tl == .f32 and tr == .f32) {
        const a = rF32(scalars, ins.a);
        const b = rF32(scalars, ins.b);
        res = switch (mode) { 0 => a < b, 1 => a <= b, 2 => a > b, 3 => a >= b };
    } else return false;
    writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .bool, if (res) 1 else 0);
    return true;
}

/// Inline fast path for common `math_unary` ops (`abs`, `floor`, `ceil`, `trunc`, `sqrt`, `clz32`).
pub noinline fn execMathUnaryFast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    @setFloatMode(.strict);
    const mop: bc.MathUnaryOp = @enumFromInt(@as(u32, @intCast(ins.imm32)));
    switch (mop) {
        .clz32 => {
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .i32, @as(u32, @clz(rU32(scalars, ins.a))));
            return true;
        },
        .abs, .floor, .ceil, .trunc, .sqrt => {
            const x = rF64(scalars, tags, ins.a);
            const r: f64 = switch (mop) {
                .abs => @abs(x),
                .floor => @floor(x),
                .ceil => @ceil(x),
                .trunc => @trunc(x),
                .sqrt => numeric_ops.detSqrtF64(x),
                else => unreachable,
            };
            writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, .f64, numeric_ops.canonF64(r));
            return true;
        },
        else => return false,
    }
}

/// Inline fast path for `env_get` (non-negative slot).
pub noinline fn execEnvGetFast(scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    if (!tags[ins.a].isManagedRef()) return false;
    var cur = refs[ins.a] orelse return false;
    var d: u16 = 0;
    while (d < ins.b) : (d += 1) {
        if (cur.kind != .closure_env or cur.edges.len == 0) return false;
        cur = cur.edges[0] orelse return false;
    }
    if (cur.kind != .closure_env) return false;
    if (ins.imm32 == -1) {
        if (cur_pure or !cur_mask.isSet(ins.dst)) return false;
        scalars[ins.dst] = cur.id;
        refs[ins.dst] = cur;
        tags[ins.dst] = .ref;
        return true;
    }
    if (ins.imm32 < 0) return false;
    const slot: usize = @intCast(ins.imm32);
    if (slot >= cur.aux_u32 or 1 + slot >= cur.edges.len or 2 * slot + 1 >= cur.scalars.len) return false;
    const raw_tag: u16 = @truncate(cur.scalars[2 * slot]);
    const tag: ValTag = if (raw_tag <= 23) @enumFromInt(@as(u8, @intCast(raw_tag))) else .@"undefined";
    if (tag.isManagedRef()) {
        if (cur_pure or !cur_mask.isSet(ins.dst)) return false;
        if (cur.edges[1 + slot]) |child| {
            scalars[ins.dst] = child.id;
            refs[ins.dst] = child;
            tags[ins.dst] = tag;
        } else writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, tag, 0);
    } else {
        writeDyn(scalars, refs, tags, cur_pure, cur_mask, ins.dst, tag, cur.scalars[2 * slot + 1]);
    }
    return true;
}

/// Inline fast path for `env_set`.
pub noinline fn execEnvSetFast(self: *VmInstance, scalars: [*]u64, refs: [*]?*gc_mod.GcObject, tags: [*]ValTag, ins: PredecodedInst) bool {
    if (!tags[ins.a].isManagedRef() or ins.imm32 < 0) return false;
    var cur = refs[ins.a] orelse return false;
    var d: u16 = 0;
    while (d < ins.b) : (d += 1) {
        if (cur.kind != .closure_env or cur.edges.len == 0) return false;
        cur = cur.edges[0] orelse return false;
    }
    if (cur.kind != .closure_env) return false;
    const slot: usize = @intCast(ins.imm32);
    if (slot >= cur.aux_u32 or 1 + slot >= cur.edges.len or 2 * slot + 1 >= cur.scalars.len) return false;
    const vt = tags[ins.dst];
    if (vt.isManagedRef()) {
        const child = refs[ins.dst];
        cur.scalars[2 * slot] = @intFromEnum(vt);
        cur.scalars[2 * slot + 1] = if (child) |c| c.id else 0;
        self.rt.gc.writeEdge(cur, 1 + slot, child) catch return false;
    } else {
        cur.scalars[2 * slot] = @intFromEnum(vt);
        cur.scalars[2 * slot + 1] = scalars[ins.dst];
        if (cur.edges[1 + slot] != null) self.rt.gc.writeEdge(cur, 1 + slot, null) catch return false;
    }
    return true;
}

/// Pop top in-loop callee frame, releasing refs, inline mask, borrows, byte views, hot slot, and depth.
pub inline fn popCalleeFrame(
    self: *VmInstance,
    scalars: [*]u64,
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
    scalars: [*]u64,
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
    scalars: [*]u64,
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
    const step: StepOutcome = if (ins.op >= 200 or ins.op == @intFromEnum(Op.super_arith2) or ins.op == @intFromEnum(Op.super_for_inc_imm_backedge) or ins.op == @intFromEnum(Op.super_br_if_eq_imm))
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
    scalars: [*]u64,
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

pub const TrapKind = enum(u8) {
    fuel = 0,
    shift_count = 1,
    narrow = 2,
};

pub noinline fn trapAndUnwindCtx(
    self: *VmInstance,
    fstate: *dispatch_fast.LoopFrameState,
    fuel_rem: u64,
    cur_pc: usize,
    blk_start: usize,
    phys_ops: u64,
    kind: TrapKind,
) TypedVal {
    const ins = fstate.cur_func.predecoded.fused_stream[cur_pc];
    const is_fused_loop_fuel = (kind == .fuel) and (ins.op == regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS or
        ins.op == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS or
        ins.op == @intFromEnum(Op.super_for_inc_lt_backedge) or
        ins.op == @intFromEnum(Op.super_for_inc_imm_backedge));
    const orig_override: ?usize = if (is_fused_loop_fuel) (ins.extra & 0x3FFF) else null;
    const cost: u64 = if (is_fused_loop_fuel) fstate.cur_func.predecoded.cold.trapPhysCostAt(cur_pc, ins.phys_cost) else 1;
    const code: []const u8 = switch (kind) {
        .fuel => "r01-t-fuel",
        .shift_count => "r01-t-shift-count",
        .narrow => "r01-t-narrow",
    };
    const rule: []const u8 = switch (kind) {
        .fuel => "r01-fuel",
        .shift_count => "r01-shifts",
        .narrow => "r01-unions",
    };
    return trapAndUnwind(
        self,
        &fstate.fuel_snap,
        fuel_rem,
        fstate.entry_cf_sp,
        fstate.entry_cs_len,
        fstate.cur_mod,
        fstate.cur_func,
        fstate.cur_fn_idx,
        cur_pc,
        blk_start,
        phys_ops,
        fstate.cur_frame_idx,
        fstate.scalars,
        fstate.refs,
        fstate.tags,
        fstate.cur_reg_count,
        fstate.cur_pure,
        orig_override,
        cost,
        code,
        rule,
    );
}

pub noinline fn handleCallDepthTrapCold(
    self: *VmInstance,
    fstate: *dispatch_fast.LoopFrameState,
    fuel_rem: u64,
    call_pc: usize,
    phys_after: u64,
) TypedVal {
    const callee_func = &fstate.callee_mod.functions[fstate.callee_idx];
    syncFuel(self, &fstate.fuel_snap, fuel_rem);
    self.phys_ops = phys_after;
    call_frames_mod.syncVmCallStackForCold(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_mod, fstate.cur_func, fstate.cur_fn_idx, call_pc);
    self.cur_fn_idx = fstate.callee_idx;
    self.cur_pc = 0;
    self.cur_mod = fstate.callee_mod;
    self.cur_frame_pushed = false;
    self.setTrap("r01-t-depth", "r01-depth", callee_func.cold_spans[0]);
    call_frames_mod.unwindAllInLoopFrames(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_frame_idx, fstate.scalars, fstate.refs, fstate.tags, fstate.cur_reg_count, fstate.cur_pure);
    return TypedVal.undef();
}

pub noinline fn handleCallOomCold(
    self: *VmInstance,
    fstate: *dispatch_fast.LoopFrameState,
    fuel_rem: u64,
    call_pc: usize,
    sp_before: usize,
    c_refs: [*]?*gc_mod.GcObject,
    copied: usize,
    c_mask_idx: u16,
) TypedVal {
    const callee_func = &fstate.callee_mod.functions[fstate.callee_idx];
    if (c_mask_idx != 0xFFFF) self.reg_file.popInlineMask(c_mask_idx);
    for (0..copied) |k| c_refs[k] = null;
    self.reg_file.sp = sp_before;
    syncFuel(self, &fstate.fuel_snap, fuel_rem);
    call_frames_mod.syncVmCallStackForCold(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_mod, fstate.cur_func, fstate.cur_fn_idx, call_pc);
    self.setAbort("r05-execution-abort-oom", callee_func.cold_spans[0]);
    call_frames_mod.unwindAllInLoopFrames(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_frame_idx, fstate.scalars, fstate.refs, fstate.tags, fstate.cur_reg_count, fstate.cur_pure);
    return TypedVal.undef();
}

pub noinline fn resolveVtableMissCold(
    self: *VmInstance,
    fstate: *dispatch_fast.LoopFrameState,
    fuel_rem: u64,
    cur_pc: usize,
    blk_start: usize,
    phys_ops: u64,
    recv: *const gc_mod.GcObject,
    vslot: u32,
    ic: *call_frames_mod.VtableCallSiteIc,
) ?u32 {
    syncFuel(self, &fstate.fuel_snap, fuel_rem);
    call_frames_mod.syncVmCallStackForCold(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_mod, fstate.cur_func, fstate.cur_fn_idx, cur_pc);
    const tctx = TrapCtx{ .func = fstate.cur_func, .use_fused = true, .blk_start = blk_start, .blk_base_phys = phys_ops, .cur_pc = cur_pc };
    const resolved = call_frames_mod.resolveVtableMiss(self, fstate.cur_mod, recv, vslot, ic, tctx) orelse {
        call_frames_mod.unwindAllInLoopFrames(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_frame_idx, fstate.scalars, fstate.refs, fstate.tags, fstate.cur_reg_count, fstate.cur_pure);
        return null;
    };
    return resolved;
}

pub const ColdStateOutcome = union(enum) {
    exit: TypedVal,
    next_ip,
    jump_tgt: usize,
    goto_return,
    goto_unwind: usize,
    goto_deopt,
};

pub noinline fn handleStateUnwindCold(
    self: *VmInstance,
    fstate: *dispatch_fast.LoopFrameState,
    fuel_rem: u64,
    phys_ops: u64,
    phys_limit: u64,
    start_unwind_pc: usize,
) ColdStateOutcome {
    var unwind_pc = start_unwind_pc;
    while (true) {
        if (VmInstance.findHandlerInSlice(fstate.cur_func.predecoded.fused_handlers, unwind_pc)) |hpc| {
            const next_blk = fstate.cur_func.predecoded.fused_blocks.ptr[hpc];
            if (phys_ops + next_blk.phys_cost > phys_limit) {
                fstate.deopt_orig_pc = fstate.cur_func.predecoded.cold.origPcAt(hpc);
                return .goto_deopt;
            }
            return .{ .jump_tgt = hpc };
        }
        if (self.call_frames.sp == fstate.entry_cf_sp) {
            syncFuel(self, &fstate.fuel_snap, fuel_rem);
            self.phys_ops = phys_ops;
            fstate.entry_fctx.frame.may_hold_ref = fstate.cur_mask;
            fstate.entry_fctx.frame.is_pure_scalar = fstate.cur_pure;
            return .{ .exit = TypedVal.undef() };
        }
        const cf = popCalleeFrame(self, fstate.scalars, fstate.refs, fstate.tags, fstate.cur_reg_count, fstate.cur_mask, fstate.cur_pure);
        if (cf.caller_mod != fstate.cur_mod) {
            fstate.cur_mod = cf.caller_mod;
            fstate.const_f64 = fstate.cur_mod.const_pool_f64.ptr;
        }
        fstate.cur_func = cf.caller_func;
        fstate.cur_fn_idx = cf.caller_fn_idx;
        fstate.cur_base_sp = cf.caller_base_sp;
        fstate.cur_frame_idx = cf.caller_frame_idx;
        fstate.cur_reg_count = cf.caller_reg_count;
        fstate.scalars = cf.caller_scalars;
        fstate.refs = cf.caller_refs;
        fstate.tags = cf.caller_tags;
        const caller_af = &self.reg_file.frames.items[fstate.cur_frame_idx];
        fstate.cur_mask = self.reg_file.maskPtrFor(caller_af);
        fstate.cur_pure = caller_af.is_pure_scalar_frame;
        unwind_pc = cf.call_pc;
    }
}

pub noinline fn handleStateDeoptCold(
    self: *VmInstance,
    fstate: *dispatch_fast.LoopFrameState,
    fuel_rem_ptr: *u64,
    phys_ops_ptr: *u64,
    cur_pc: usize,
) ColdStateOutcome {
    syncFuel(self, &fstate.fuel_snap, fuel_rem_ptr.*);
    self.phys_ops = phys_ops_ptr.*;
    const rv = execDeoptCold(
        self,
        fstate.entry_cf_sp,
        fstate.entry_cs_len,
        fstate.cur_mod,
        fstate.cur_func,
        fstate.cur_fn_idx,
        cur_pc,
        fstate.cur_base_sp,
        fstate.cur_frame_idx,
        fstate.scalars,
        fstate.refs,
        fstate.tags,
        fstate.cur_reg_count,
        fstate.cur_mask,
        fstate.cur_pure,
        fstate.deopt_orig_pc,
    );
    phys_ops_ptr.* = self.phys_ops;
    fuel_rem_ptr.* = self.fuel;
    fstate.fuel_snap = self.fuel;
    const af = &self.reg_file.frames.items[fstate.cur_frame_idx];
    fstate.cur_mask = self.reg_file.maskPtrFor(af);
    fstate.cur_pure = af.is_pure_scalar_frame;
    if (self.failed) {
        call_frames_mod.unwindAllInLoopFrames(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_frame_idx, fstate.scalars, fstate.refs, fstate.tags, fstate.cur_reg_count, fstate.cur_pure);
        fstate.entry_fctx.frame.may_hold_ref = self.reg_file.maskPtrAt(fstate.entry_fctx.frame_idx);
        fstate.entry_fctx.frame.is_pure_scalar = self.reg_file.frames.items[fstate.entry_fctx.frame_idx].is_pure_scalar_frame;
        return .{ .exit = TypedVal.undef() };
    }
    if (self.exc_active) {
        if (self.call_frames.sp == fstate.entry_cf_sp) {
            fstate.entry_fctx.frame.may_hold_ref = fstate.cur_mask;
            fstate.entry_fctx.frame.is_pure_scalar = fstate.cur_pure;
            return .{ .exit = TypedVal.undef() };
        }
        const cf = popCalleeFrame(self, fstate.scalars, fstate.refs, fstate.tags, fstate.cur_reg_count, fstate.cur_mask, fstate.cur_pure);
        if (cf.caller_mod != fstate.cur_mod) {
            fstate.cur_mod = cf.caller_mod;
            fstate.const_f64 = fstate.cur_mod.const_pool_f64.ptr;
        }
        fstate.cur_func = cf.caller_func;
        fstate.cur_fn_idx = cf.caller_fn_idx;
        fstate.cur_base_sp = cf.caller_base_sp;
        fstate.cur_frame_idx = cf.caller_frame_idx;
        fstate.cur_reg_count = cf.caller_reg_count;
        fstate.scalars = cf.caller_scalars;
        fstate.refs = cf.caller_refs;
        fstate.tags = cf.caller_tags;
        const caller_af = &self.reg_file.frames.items[fstate.cur_frame_idx];
        fstate.cur_mask = self.reg_file.maskPtrFor(caller_af);
        fstate.cur_pure = caller_af.is_pure_scalar_frame;
        return .{ .goto_unwind = cf.call_pc };
    }
    fstate.ret_val = rv;
    return .goto_return;
}

pub noinline fn handleStateSlowOpCold(
    self: *VmInstance,
    fstate: *dispatch_fast.LoopFrameState,
    fuel_rem_ptr: *u64,
    phys_ops_ptr: *u64,
    phys_limit: u64,
    blk_cost: u64,
    cur_pc: usize,
    ins: PredecodedInst,
) ColdStateOutcome {
    syncFuel(self, &fstate.fuel_snap, fuel_rem_ptr.*);
    const step = execSlowStepCold(
        self,
        fstate.entry_cf_sp,
        fstate.entry_cs_len,
        fstate.cur_mod,
        fstate.cur_func,
        fstate.cur_fn_idx,
        cur_pc,
        fstate.blk_start,
        blk_cost,
        phys_ops_ptr.*,
        fstate.cur_base_sp,
        fstate.cur_frame_idx,
        fstate.scalars,
        fstate.refs,
        fstate.tags,
        fstate.cur_reg_count,
        fstate.cur_mask,
        fstate.cur_pure,
        ins,
    );
    fuel_rem_ptr.* = self.fuel;
    fstate.fuel_snap = self.fuel;
    const af = &self.reg_file.frames.items[fstate.cur_frame_idx];
    fstate.cur_mask = self.reg_file.maskPtrFor(af);
    fstate.cur_pure = af.is_pure_scalar_frame;
    if (self.failed) {
        call_frames_mod.unwindAllInLoopFrames(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_frame_idx, fstate.scalars, fstate.refs, fstate.tags, fstate.cur_reg_count, fstate.cur_pure);
        return .{ .exit = TypedVal.undef() };
    }
    switch (step) {
        .next => return .next_ip,
        .jump => |tgt| {
            phys_ops_ptr.* += blk_cost;
            const next_blk = fstate.cur_func.predecoded.fused_blocks.ptr[tgt];
            if (phys_ops_ptr.* + next_blk.phys_cost > phys_limit) {
                fstate.deopt_orig_pc = fstate.cur_func.predecoded.cold.origPcAt(tgt);
                return .goto_deopt;
            }
            return .{ .jump_tgt = tgt };
        },
        .deopt_unfused => |fallback_orig_pc| {
            phys_ops_ptr.* += predecode.prefixPhysCost(fstate.cur_func.predecoded.fused_stream, fstate.blk_start, cur_pc, ins.phys_cost);
            _ = self.pgo_deopt.recordDeopt(fstate.cur_mod, self.mod, fstate.cur_fn_idx, self.limits.pgo_deopt_threshold);
            fstate.deopt_orig_pc = fallback_orig_pc;
            return .goto_deopt;
        },
        .call_continue => |next_pc| {
            phys_ops_ptr.* = self.phys_ops;
            const next_blk = fstate.cur_func.predecoded.fused_blocks.ptr[next_pc];
            if (phys_ops_ptr.* + next_blk.phys_cost > phys_limit) {
                fstate.deopt_orig_pc = fstate.cur_func.predecoded.cold.origPcAt(next_pc);
                return .goto_deopt;
            }
            return .{ .jump_tgt = next_pc };
        },
        .ret => |rv| {
            phys_ops_ptr.* = self.phys_ops;
            if (self.exc_active) return .{ .goto_unwind = cur_pc };
            fstate.ret_val = rv;
            return .goto_return;
        },
    }
}
