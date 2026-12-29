// SPDX-License-Identifier: MIT
//! 2-Plane (`vals` + `tags`) Leaf-Safe Hot Helpers, Monomorphic Per-Site `array_ics` Fast Paths,
//! Nursery String/Env/ECS Fast Paths, and Out-of-Line Cold Handlers for `dispatch-fast.zig` (VM-4A/4B/4C).

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const coll_ops = @import("../core/collection-ops.zig");
const numeric_ops = @import("../core/numeric-ops.zig");
const predecode = @import("predecode.zig");
const regtypes = @import("predecode-regtypes.zig");
const super_mod = @import("superinstructions.zig");
const reg_file_mod = @import("reg-file.zig");
const call_frames_mod = @import("call-frames.zig");
const dispatch_simd = @import("dispatch-simd.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const dispatch_objects = @import("dispatch-objects.zig");
const dispatch_scratch_vec = @import("dispatch-scratch-vec.zig");
const spatial_builtins = @import("../ecs/spatial-builtins.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const Op = types.Op;
const ValTag = types.ValTag;
const TypedVal = types.TypedVal;
const EcsColKind = types.EcsColKind;
const VmRegFile = reg_file_mod.VmRegFile;
const RefBitSet = reg_file_mod.RefBitSet;
const ArithKind = super_mod.ArithKind;
const CmpKind = super_mod.CmpKind;
const Inst8 = predecode.Inst8;
const PredecodedInst = predecode.PredecodedInst;
const VmCallFrame = call_frames_mod.VmCallFrame;
const TrapCtx = dispatch_fast.TrapCtx;
const FrameExecCtx = dispatch_fast.FrameExecCtx;
const StepOutcome = dispatch_fast.StepOutcome;

pub const ptrFromRaw = reg_file_mod.ptrFromRaw;
pub const rawFromPtr = reg_file_mod.rawFromPtr;

pub inline fn rI32(vals: [*]u64, r: usize) i32 {
    @setRuntimeSafety(false);
    return @bitCast(@as(u32, @truncate(vals[r])));
}

pub inline fn rU32(vals: [*]u64, r: usize) u32 {
    @setRuntimeSafety(false);
    return @truncate(vals[r]);
}

pub inline fn rF32(vals: [*]u64, r: usize) f32 {
    @setRuntimeSafety(false);
    return @bitCast(@as(u32, @truncate(vals[r])));
}

pub inline fn storeStrictF64(vals: [*]u64, dst: usize, res: f64) void {
    @setRuntimeSafety(false);
    @setFloatMode(.strict);
    if (res != res) {
        @branchHint(.unlikely);
        vals[dst] = types.CANON_NAN_F64;
        return;
    }
    @as(*f64, @ptrCast(vals + dst)).* = res;
}

pub inline fn storeStrictF32(vals: [*]u64, dst: usize, res: f32) void {
    @setRuntimeSafety(false);
    @setFloatMode(.strict);
    if (res != res) {
        @branchHint(.unlikely);
        vals[dst] = types.CANON_NAN_F32;
        return;
    }
    vals[dst] = @as(u32, @bitCast(res));
}

pub inline fn rF64(vals: [*]u64, tags: [*]ValTag, r: usize) f64 {
    @setRuntimeSafety(false);
    const raw = vals[r];
    if (tags[r] == .f64) return @bitCast(raw);
    return switch (tags[r]) {
        .f32 => @floatCast(@as(f32, @bitCast(@as(u32, @truncate(raw))))),
        .i64 => @floatFromInt(@as(i64, @bitCast(raw))),
        .u64 => @floatFromInt(raw),
        .u32 => @floatFromInt(@as(u32, @truncate(raw))),
        else => @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(raw))))),
    };
}

/// 2-Plane branchless non-ref register write (2 stores, zero `refs[dst] = null` branch!).
pub inline fn writeDyn(vals: [*]u64, tags: [*]ValTag, dst: usize, tag: ValTag, bits: u64) void {
    @setRuntimeSafety(false);
    vals[dst] = bits;
    tags[dst] = tag;
}

/// 2-Plane managed reference write (`@intFromPtr(obj)` in `vals[dst]`, or `.@"null"` / `0`).
pub inline fn writeRefOrNull(vals: [*]u64, tags: [*]ValTag, dst: usize, tag: ValTag, obj: ?*gc_mod.GcObject) void {
    @setRuntimeSafety(false);
    if (obj) |c| {
        vals[dst] = @intFromPtr(c);
        tags[dst] = tag;
    } else {
        vals[dst] = 0;
        tags[dst] = .@"null";
    }
}

/// 2-Plane managed reference write preserving `tag` even when `obj == null`.
pub inline fn writeRefKeepTag(vals: [*]u64, tags: [*]ValTag, dst: usize, tag: ValTag, obj: ?*gc_mod.GcObject) void {
    @setRuntimeSafety(false);
    vals[dst] = rawFromPtr(obj);
    tags[dst] = tag;
}

pub inline fn isManagedRefTagFast(tag: ValTag) bool {
    @setRuntimeSafety(false);
    const tb: u8 = @intFromEnum(tag);
    return ((@as(u32, 0xC3E0) >> @as(u5, @truncate(tb))) & 1) != 0;
}

pub inline fn readObjTypeIdFast(obj: *const gc_mod.GcObject) u64 {
    @setRuntimeSafety(false);
    const w0 = obj.id;
    if ((w0 & gc_mod.COMPACT_OBJ_BIT) == 0) return obj.type_id;
    if ((w0 & gc_mod.COMPACT8_OBJ_BIT) != 0) return obj.asCompact8Const().type_id;
    return obj.asCompactConst().type_id;
}

/// Flushes VM inline bump-pointer nursery cursor, `young.items.len`, and fast allocation count
/// back into `GenGc` and `VmInstance` before any GC, slow path, host call, or frame exit.
pub inline fn flushVmNurseryCursor(self: *VmInstance, fs: *dispatch_fast.LoopFrameState) void {
    @setRuntimeSafety(false);
    if (fs.nursery_active) {
        const gc = &self.rt.gc;
        const base_addr = @intFromPtr(gc.nursery.cur_base.?);
        const cur_off = fs.nursery_cur - base_addr;
        gc.nursery.cursor = cur_off;
        if (cur_off > gc.nursery_synced_cursor) {
            const delta = cur_off - gc.nursery_synced_cursor;
            gc.young_bytes +|= delta;
            gc.stats.live_bytes +|= delta;
        }
        gc.nursery_synced_cursor = cur_off;
        gc.young.items.len = fs.young_len;
        gc.stats.young_count = fs.young_len;
        fs.nursery_active = false;
        fs.eff_nursery_limit = 0;
    }
    if (fs.fast_alloc_count != 0) {
        self.alloc_counter += fs.fast_alloc_count;
        fs.fast_alloc_count = 0;
    }
}

/// Refreshes VM inline bump-pointer nursery cursor and clamped upper limit so a single
/// `fs.nursery_cur + alloc_bytes <= fs.eff_nursery_limit` check guarantees chunk fit,
/// `max_heap_bytes`, `young_gc_threshold`, `young.capacity`, and `young_gc_object_threshold`.
pub inline fn refreshVmNurseryCursor(self: *VmInstance, fs: *dispatch_fast.LoopFrameState) void {
    @setRuntimeSafety(false);
    const gc = &self.rt.gc;
    fs.major_marking_active = gc.major_marking_active;
    if (self.hot_dispatch_hook != null or
        self.code_version_epoch != 1 or
        self.total_hot_patches != 0 or
        fs.cur_mod != self.mod or
        gc.gc_stress_mode or
        self.limits.gc_stress_interval != 0 or
        gc.major_marking_active or
        gc.nursery.cur_base == null or
        gc.max_heap_bytes < gc_mod.nursery_mod.NURSERY_MIN_CHUNK_BYTES or
        gc.stats.live_bytes >= gc.max_heap_bytes or
        gc.young_bytes >= gc.young_gc_threshold or
        gc.young.items.len >= gc.young.capacity or
        gc.young.items.len >= gc.young_gc_object_threshold)
    {
        fs.nursery_active = false;
        fs.nursery_cur = 0;
        fs.eff_nursery_limit = 0;
        fs.young_len = gc.young.items.len;
        return;
    }
    const base_addr = @intFromPtr(gc.nursery.cur_base.?);
    const cur_addr = base_addr + gc.nursery.cursor;
    const max_obj = gc.nursery.maxObjBytes(gc.max_heap_bytes);
    if (max_obj < 16) {
        fs.nursery_active = false;
        fs.nursery_cur = 0;
        fs.eff_nursery_limit = 0;
        fs.young_len = gc.young.items.len;
        return;
    }
    const rem_chunk = gc.nursery.cap -| gc.nursery.cursor;
    const rem_heap = gc.max_heap_bytes - gc.stats.live_bytes;
    const rem_ybytes = gc.young_gc_threshold - gc.young_bytes;
    const rem_ycap = gc.young.capacity - gc.young.items.len;
    const rem_yobj = gc.young_gc_object_threshold - gc.young.items.len;
    const rem_slots_bytes = @min(rem_ycap, rem_yobj) *| 16;
    const rem_bytes = @min(rem_chunk, @min(rem_heap, @min(rem_ybytes, rem_slots_bytes)));
    fs.nursery_cur = cur_addr;
    fs.eff_nursery_limit = cur_addr +| rem_bytes;
    fs.young_ptr = gc.young.items.ptr;
    fs.young_len = gc.young.items.len;
    fs.nursery_active = true;
}

pub inline fn toTypedInline(vals: [*]u64, tags: [*]ValTag, slot: usize) TypedVal {
    @setRuntimeSafety(false);
    const tag = tags[slot];
    if (tag.isManagedRef()) {
        const p = ptrFromRaw(vals[slot]);
        return .{ .tag = tag, .payload = if (p) |o| o.getExistingStableId() else 0, .obj_ptr = p };
    }
    return .{ .tag = tag, .payload = vals[slot], .obj_ptr = null };
}

pub inline fn pcFromIp8(ip: [*]const Inst8, base: [*]const Inst8) usize {
    return (@intFromPtr(ip) - @intFromPtr(base)) >> 3;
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

/// Reconstructs a canonical `PredecodedInst` with a valid `bc.Op` opcode byte for `execSlowStepCold` / traps.
pub inline fn reconstructSlowInst(s16: PredecodedInst) PredecodedInst {
    var out = s16;
    switch (s16.op) {
        regtypes.OP_SUPER_FOR_INC1_LT_I32_SS,
        regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS,
        => out.op = @intFromEnum(Op.super_for_inc_lt_backedge),
        regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS => out.op = @intFromEnum(Op.super_for_inc_imm_backedge),
        regtypes.OP_ARRAY_GET_IC => out.op = @intFromEnum(Op.array_get),
        regtypes.OP_ARRAY_SET_IC => out.op = @intFromEnum(Op.array_set),
        regtypes.OP_SUPER_SPAN_GET_CONST_IC => out.op = @intFromEnum(Op.super_span_get_const),
        regtypes.OP_SUPER_SPAN_GET_ADD_IC => {
            out.op = @intFromEnum(Op.super_span_get_add);
            out.extra &= 0xFFFF;
        },
        regtypes.OP_CONST_I32_SS => out.op = @intFromEnum(Op.const_i32),
        regtypes.OP_CONST_U32_SS => out.op = @intFromEnum(Op.const_u32),
        regtypes.OP_CONST_BOOL_SS => out.op = @intFromEnum(Op.const_bool),
        regtypes.OP_CONST_F32_SS => out.op = @intFromEnum(Op.const_f32),
        regtypes.OP_CONST_F64_SS => out.op = @intFromEnum(Op.const_f64),
        regtypes.OP_MOV_SS => out.op = @intFromEnum(Op.mov),
        regtypes.OP_ADD_I32_SS => out.op = @intFromEnum(Op.add_i32),
        regtypes.OP_SUB_I32_SS => out.op = @intFromEnum(Op.sub_i32),
        regtypes.OP_MUL_I32_SS => out.op = @intFromEnum(Op.mul_i32),
        regtypes.OP_NEG_I32_SS => out.op = @intFromEnum(Op.neg_i32),
        regtypes.OP_LT_I32_SS => out.op = @intFromEnum(Op.lt_i32),
        regtypes.OP_LE_I32_SS => out.op = @intFromEnum(Op.le_i32),
        regtypes.OP_GT_I32_SS => out.op = @intFromEnum(Op.gt_i32),
        regtypes.OP_GE_I32_SS => out.op = @intFromEnum(Op.ge_i32),
        regtypes.OP_ADD_F32_SS => out.op = @intFromEnum(Op.add_f32),
        regtypes.OP_SUB_F32_SS => out.op = @intFromEnum(Op.sub_f32),
        regtypes.OP_MUL_F32_SS => out.op = @intFromEnum(Op.mul_f32),
        regtypes.OP_DIV_F32_SS => out.op = @intFromEnum(Op.div_f32),
        regtypes.OP_ADD_F64_SS => out.op = @intFromEnum(Op.add_f64),
        regtypes.OP_SUB_F64_SS => out.op = @intFromEnum(Op.sub_f64),
        regtypes.OP_MUL_F64_SS => out.op = @intFromEnum(Op.mul_f64),
        regtypes.OP_DIV_F64_SS => out.op = @intFromEnum(Op.div_f64),
        regtypes.OP_NEG_F64_SS => out.op = @intFromEnum(Op.neg_f64),
        regtypes.OP_LT_F64_SS => out.op = @intFromEnum(Op.lt_f64),
        regtypes.OP_LE_F64_SS => out.op = @intFromEnum(Op.le_f64),
        regtypes.OP_GT_F64_SS => out.op = @intFromEnum(Op.gt_f64),
        regtypes.OP_GE_F64_SS => out.op = @intFromEnum(Op.ge_f64),
        regtypes.OP_BOOL_NOT_SS => out.op = @intFromEnum(Op.bool_not),
        regtypes.OP_BIT_AND_I32_SS => out.op = @intFromEnum(Op.bit_and),
        regtypes.OP_BIT_OR_I32_SS => out.op = @intFromEnum(Op.bit_or),
        regtypes.OP_BIT_XOR_I32_SS => out.op = @intFromEnum(Op.bit_xor),
        regtypes.OP_SHL_I32_SS => out.op = @intFromEnum(Op.shl_i32),
        regtypes.OP_SHR_I32_SS => out.op = @intFromEnum(Op.shr_i32),
        regtypes.OP_USHR_I32_SS => out.op = @intFromEnum(Op.ushr_i32),
        regtypes.OP_MACRO_ARITH_I32_SS => out.op = @intFromEnum(Op.macro_arith_i32),
        regtypes.OP_SUPER_ADD_I32_IMM_SS => out.op = @intFromEnum(Op.super_add_i32_imm),
        regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS => out.op = @intFromEnum(Op.super_sub_mul_i32_imm),
        regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS => out.op = @intFromEnum(Op.super_local_arith_mov),
        regtypes.OP_SUPER_ARITH2_SS => out.op = @intFromEnum(Op.super_arith2),
        regtypes.OP_VEC_MOV => out.op = @intFromEnum(Op.mov),
        regtypes.OP_FASTCALL_BUILTIN => out.op = @intFromEnum(Op.call_host),
        else => {},
    }
    return out;
}

/// Full 2-plane strict equality (used by `dispatch-super.zig` and cold/medium `strict_eq`).
pub inline fn evalStrictEqRegs(vals: [*]u64, tags: [*]ValTag, a: usize, b: usize, is_ne: bool) bool {
    @setRuntimeSafety(false);
    const tl = tags[a];
    const tr = tags[b];
    const eq = if (tl != tr) false else switch (tl) {
        .@"undefined", .@"null" => true,
        .i32, .u32 => rU32(vals, a) == rU32(vals, b),
        .f32 => rF32(vals, a) == rF32(vals, b),
        .f64 => @as(f64, @bitCast(vals[a])) == @as(f64, @bitCast(vals[b])),
        .string => blk: {
            const sl = ptrFromRaw(vals[a]) orelse break :blk false;
            const sr = ptrFromRaw(vals[b]) orelse break :blk false;
            if (sl == sr) break :blk !sl.isCompact() and sl.kind == .string_obj;
            break :blk !sl.isCompact() and !sr.isCompact() and sl.kind == .string_obj and sr.kind == .string_obj and rt_mod.stringEquals(sl, sr);
        },
        .ref, .closure, .array, .span, .map, .set => vals[a] == vals[b],
        else => vals[a] == vals[b],
    };
    return if (is_ne) !eq else eq;
}

/// Zero-call leaf strict equality: returns `null` ONLY when two distinct non-null `.string` pointers
/// require content comparison (`stringEquals`), keeping hot leaf handlers 100% free of `callq`!
pub inline fn evalStrictEqLeaf(vals: [*]u64, tags: [*]ValTag, a: usize, b: usize, is_ne: bool) ?bool {
    @setEvalBranchQuota(10_000);
    @setRuntimeSafety(false);
    const tl = tags[a];
    const tr = tags[b];
    const eq: bool = if (tl != tr) false else switch (tl) {
        .@"undefined", .@"null" => true,
        .i32, .u32 => rU32(vals, a) == rU32(vals, b),
        .f32 => rF32(vals, a) == rF32(vals, b),
        .f64 => @as(f64, @bitCast(vals[a])) == @as(f64, @bitCast(vals[b])),
        .string => blk: {
            const raw_l = vals[a];
            const raw_r = vals[b];
            if (raw_l == 0 or raw_r == 0) break :blk false;
            if (raw_l == raw_r) {
                const sl = ptrFromRaw(raw_l).?;
                break :blk !sl.isCompact() and sl.kind == .string_obj;
            }
            return null;
        },
        .ref, .closure, .array, .span, .map, .set => vals[a] == vals[b],
        else => vals[a] == vals[b],
    };
    return if (is_ne) !eq else eq;
}

pub inline fn evalCmpExtraLeaf(extra: u32, vals: [*]u64, tags: [*]ValTag, a: usize, b: usize) ?bool {
    @setRuntimeSafety(false);
    const kind: CmpKind = @enumFromInt(@as(u8, @truncate(extra & 0xFF)));
    if ((extra & regtypes.CMP_EXTRA_STATIC_F64) != 0) {
        const fa: f64 = @bitCast(vals[a]);
        const fb: f64 = @bitCast(vals[b]);
        return switch (kind) {
            .lt_f64 => fa < fb,
            .le_f64 => fa <= fb,
            .gt_f64 => fa > fb,
            .ge_f64 => fa >= fb,
            else => evalCmpLeaf(kind, vals, tags, a, b),
        };
    }
    return evalCmpLeaf(kind, vals, tags, a, b);
}

pub inline fn evalCmpLeaf(kind: CmpKind, vals: [*]u64, tags: [*]ValTag, a: usize, b: usize) ?bool {
    return switch (kind) {
        .lt_i32 => rI32(vals, a) < rI32(vals, b),
        .le_i32 => rI32(vals, a) <= rI32(vals, b),
        .gt_i32 => rI32(vals, a) > rI32(vals, b),
        .ge_i32 => rI32(vals, a) >= rI32(vals, b),
        .lt_u32 => rU32(vals, a) < rU32(vals, b),
        .le_u32 => rU32(vals, a) <= rU32(vals, b),
        .gt_u32 => rU32(vals, a) > rU32(vals, b),
        .ge_u32 => rU32(vals, a) >= rU32(vals, b),
        .lt_f64 => rF64(vals, tags, a) < rF64(vals, tags, b),
        .le_f64 => rF64(vals, tags, a) <= rF64(vals, tags, b),
        .gt_f64 => rF64(vals, tags, a) > rF64(vals, tags, b),
        .ge_f64 => rF64(vals, tags, a) >= rF64(vals, tags, b),
        .lt_f32 => rF32(vals, a) < rF32(vals, b),
        .le_f32 => rF32(vals, a) <= rF32(vals, b),
        .gt_f32 => rF32(vals, a) > rF32(vals, b),
        .ge_f32 => rF32(vals, a) >= rF32(vals, b),
        .eq_strict => evalStrictEqLeaf(vals, tags, a, b, false),
        .ne_strict => evalStrictEqLeaf(vals, tags, a, b, true),
    };
}

pub inline fn evalCmpExtraFull(extra: u32, vals: [*]u64, tags: [*]ValTag, a: usize, b: usize) bool {
    if (evalCmpExtraLeaf(extra, vals, tags, a, b)) |c| return c;
    const kind: CmpKind = @enumFromInt(@as(u8, @truncate(extra & 0xFF)));
    return evalStrictEqRegs(vals, tags, a, b, kind == .ne_strict);
}

/// Direct fixed-header scalar pointer (`obj + 112`) for non-resizable `.class_instance` objects.
pub inline fn objFixedScalarsConst(obj: *const gc_mod.GcObject) [*]const u64 {
    @setRuntimeSafety(false);
    return @ptrCast(@alignCast(@as([*]const u8, @ptrCast(obj)) + 112));
}

pub inline fn objFixedScalarsMut(obj: *gc_mod.GcObject) [*]u64 {
    @setRuntimeSafety(false);
    return @ptrCast(@alignCast(@as([*]u8, @ptrCast(obj)) + 112));
}

/// Zero-call generational write-barrier check for leaf handlers (`false` => bail out to cold barrier).
pub inline fn canWriteEdgeLeaf(gc: *const gc_mod.GenGc, parent: *const gc_mod.GcObject, edge_idx: usize, child: ?*const gc_mod.GcObject) bool {
    @setRuntimeSafety(false);
    return !parent.isCompact() and edge_idx < parent.edges.len and !gc.major_marking_active and
        (parent.generation == .young or child == null or parent.in_remembered_set);
}

/// Zero-call leaf fast path for `field_get` on `Inst8` (supports both `CompactObj8` and `GcObject`).
pub inline fn execFieldGetLeafFast(active_mod: *const bc.VerifiedModule, base_mod: *const bc.VerifiedModule, vals: [*]u64, tags: [*]ValTag, ins: Inst8) bool {
    @setRuntimeSafety(false);
    if (!isManagedRefTagFast(tags[ins.a])) return false;
    const obj = ptrFromRaw(vals[ins.a]) orelse return false;
    const fidx: usize = ins.b;
    if (obj.isCompact()) {
        if (!obj.isCompact8()) return false;
        const desc = dispatch_objects.findCompactClassDescWithFallback(active_mod, base_mod, obj) orelse return false;
        if (fidx >= desc.fields.len) {
            writeDyn(vals, tags, ins.dst, .@"undefined", 0);
            return true;
        }
        const fm = desc.fields[fidx];
        const p: [*]align(8) const u64 = @ptrCast(@alignCast(obj));
        const word = p[fm.word_offset];
        if (fm.is_edge != 0) {
            writeRefOrNull(vals, tags, ins.dst, fm.static_tag, if (word == 0) null else @ptrFromInt(@as(usize, @intCast(word))));
        } else {
            writeDyn(vals, tags, ins.dst, fm.static_tag, word);
        }
        return true;
    }
    if (obj.kind == .class_instance) {
        if (1 + 2 * fidx + 1 >= obj.scalars.len) {
            writeDyn(vals, tags, ins.dst, .@"undefined", 0);
            return true;
        }
        const sp = objFixedScalarsConst(obj);
        const raw_tag: u8 = @truncate(sp[1 + 2 * fidx]);
        const tag: ValTag = if (raw_tag <= 23) @enumFromInt(raw_tag) else .@"undefined";
        if (tag.isManagedRef()) {
            const child: ?*gc_mod.GcObject = if (fidx < obj.edges.len) obj.edges.ptr[fidx] else null;
            writeRefOrNull(vals, tags, ins.dst, tag, child);
        } else {
            if (reg_file_mod.isWideVecTag(tag)) return false;
            writeDyn(vals, tags, ins.dst, tag, sp[1 + 2 * fidx + 1]);
        }
        return true;
    }
    if (1 + 2 * fidx + 1 >= obj.scalars.len) {
        writeDyn(vals, tags, ins.dst, .@"undefined", 0);
        return true;
    }
    const raw_tag: u8 = @truncate(obj.scalars[1 + 2 * fidx]);
    const tag: ValTag = if (raw_tag <= 23) @enumFromInt(raw_tag) else .@"undefined";
    if (tag.isManagedRef()) {
        const child: ?*gc_mod.GcObject = if (fidx < obj.edges.len) obj.edges[fidx] else null;
        writeRefOrNull(vals, tags, ins.dst, tag, child);
    } else {
        if (reg_file_mod.isWideVecTag(tag)) return false;
        writeDyn(vals, tags, ins.dst, tag, obj.scalars[1 + 2 * fidx + 1]);
    }
    return true;
}

/// Zero-call leaf fast path for `field_set` on `Inst8` (supports both `CompactObj8` and `GcObject`, zero `callq`).
pub inline fn execFieldSetLeafFast(gc: *gc_mod.GenGc, active_mod: *const bc.VerifiedModule, base_mod: *const bc.VerifiedModule, vals: [*]u64, tags: [*]ValTag, ins: Inst8) bool {
    @setRuntimeSafety(false);
    if (!isManagedRefTagFast(tags[ins.a])) return false;
    const obj = ptrFromRaw(vals[ins.a]) orelse return false;
    const fidx: usize = ins.b;
    if (obj.isCompact()) {
        if (!obj.isCompact8()) return false;
        const desc = dispatch_objects.findCompactClassDescWithFallback(active_mod, base_mod, obj) orelse return false;
        if (fidx >= desc.fields.len) return false;
        const fm = desc.fields[fidx];
        const val_tag = tags[ins.dst];
        const p: [*]align(8) u64 = @ptrCast(@alignCast(obj));
        if (fm.is_edge != 0) {
            if (val_tag != .@"null" and val_tag != fm.static_tag) return false;
            const c8 = obj.asCompact8Const();
            if ((c8.flags & 0x01) != 0 or gc.major_marking_active) return false;
            p[fm.word_offset] = if (val_tag == .@"null") 0 else vals[ins.dst];
            return true;
        }
        if (val_tag != fm.static_tag) return false;
        var store_val = vals[ins.dst];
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
        p[fm.word_offset] = store_val;
        return true;
    }
    if (1 + 2 * fidx + 1 >= obj.scalars.len) return false;
    const val_tag = tags[ins.dst];
    const sp: [*]u64 = if (obj.kind == .class_instance) objFixedScalarsMut(obj) else obj.scalars.ptr;
    if (val_tag.isManagedRef()) {
        const child = ptrFromRaw(vals[ins.dst]);
        if (!canWriteEdgeLeaf(gc, obj, fidx, child)) return false;
        sp[1 + 2 * fidx] = @intFromEnum(val_tag);
        sp[1 + 2 * fidx + 1] = if (child) |c| c.getExistingStableId() else 0;
        obj.edges.ptr[fidx] = child;
        return true;
    }
    if (fidx < obj.edges.len and obj.edges.ptr[fidx] != null) {
        if (!canWriteEdgeLeaf(gc, obj, fidx, null)) return false;
        obj.edges.ptr[fidx] = null;
    }
    if (reg_file_mod.isWideVecTag(val_tag) and reg_file_mod.isInlineVregRaw(vals[ins.dst])) return false;
    sp[1 + 2 * fidx] = @intFromEnum(val_tag);
    sp[1 + 2 * fidx + 1] = vals[ins.dst];
    return true;
}

/// Zero-call leaf fast path for `OP_ARRAY_GET_IC` (252) & `OP_SUPER_SPAN_GET_CONST_IC` (254).
fn resolveSpanBacking(raw_val: u64, req_mask: u64, idx_i: i32, out_arr: **gc_mod.GcObject, out_idx: *usize) bool {
    @setRuntimeSafety(false);
    const sp = ptrFromRaw(raw_val) orelse return false;
    if (sp.isCompact() or sp.kind != .span_obj or sp.scalars.len < 2 or (sp.scalars[1] & req_mask) != req_mask) return false;
    const sp_len: u32 = @truncate(sp.scalars[0] >> 32);
    if (idx_i < 0 or @as(u32, @intCast(idx_i)) >= sp_len) return false;
    const backing = sp.edges[0] orelse return false;
    const abs_idx: u32 = @as(u32, @truncate(sp.scalars[0])) + @as(u32, @intCast(idx_i));
    if (backing.isCompact() or backing.kind != .array_backing or abs_idx >= backing.aux_u32) return false;
    out_arr.* = backing;
    out_idx.* = abs_idx;
    return true;
}

inline fn resolveArrayOrSpanLeaf(comptime require_mutable_span: bool, rtag: ValTag, raw_val: u64, idx_i: i32, out_arr: **gc_mod.GcObject, out_idx: *usize) bool {
    @setRuntimeSafety(false);
    if (rtag == .array) {
        const obj = ptrFromRaw(raw_val) orelse return false;
        if (obj.isCompact() or obj.kind != .array_backing or idx_i < 0 or @as(u32, @intCast(idx_i)) >= obj.aux_u32) return false;
        out_arr.* = obj;
        out_idx.* = @intCast(idx_i);
        return true;
    }
    if (rtag == .span) return resolveSpanBacking(raw_val, if (require_mutable_span) 3 else 1, idx_i, out_arr, out_idx);
    return false;
}

pub inline fn execArrayGetIcLeaf(array_ics: [*]const u8, ic_idx: u32, vals: [*]u64, tags: [*]ValTag, recv_reg: usize, idx_i: i32, dst: usize) bool {
    @setRuntimeSafety(false);
    var arr: *gc_mod.GcObject = undefined;
    var idx: usize = undefined;
    if (!resolveArrayOrSpanLeaf(false, tags[recv_reg], vals[recv_reg], idx_i, &arr, &idx)) return false;
    const cached = array_ics[ic_idx];
    if (arr.aux_u64 != cached) return false;
    const bp = arr.bytes.ptr;
    switch (cached) {
        0 => {
            const sp = arr.scalars.ptr;
            const raw_tag: u16 = @truncate(sp[2 * idx]);
            const tag: ValTag = if (raw_tag <= 23) @enumFromInt(@as(u8, @intCast(raw_tag))) else .@"undefined";
            if (tag.isManagedRef()) {
                writeRefKeepTag(vals, tags, dst, tag, arr.edges.ptr[idx]);
            } else {
                if (reg_file_mod.isWideVecTag(tag)) return false;
                writeDyn(vals, tags, dst, tag, sp[2 * idx + 1]);
            }
            return true;
        },
        6 => {
            writeDyn(vals, tags, dst, .i32, std.mem.readInt(u32, (bp + idx * 4)[0..4], .little));
            return true;
        },
        11 => {
            writeDyn(vals, tags, dst, .f64, std.mem.readInt(u64, (bp + idx * 8)[0..8], .little));
            return true;
        },
        8 => {
            writeDyn(vals, tags, dst, .f32, std.mem.readInt(u32, (bp + idx * 4)[0..4], .little));
            return true;
        },
        1 => {
            writeDyn(vals, tags, dst, .u32, bp[idx]);
            return true;
        },
        7 => {
            writeDyn(vals, tags, dst, .u32, std.mem.readInt(u32, (bp + idx * 4)[0..4], .little));
            return true;
        },
        3 => {
            writeDyn(vals, tags, dst, .bool, if (bp[idx] != 0) 1 else 0);
            return true;
        },
        12 => {
            writeRefOrNull(vals, tags, dst, .ref, arr.edges.ptr[idx]);
            return true;
        },
        else => return false,
    }
}

/// Zero-call leaf fast path for `OP_ARRAY_SET_IC` (253).
pub inline fn execArraySetIcLeaf(gc: *gc_mod.GenGc, array_ics: [*]const u8, ic_idx: u32, vals: [*]u64, tags: [*]ValTag, recv_reg: usize, idx_reg: usize, val_reg: usize) bool {
    @setRuntimeSafety(false);
    var arr: *gc_mod.GcObject = undefined;
    var idx: usize = undefined;
    if (!resolveArrayOrSpanLeaf(true, tags[recv_reg], vals[recv_reg], rI32(vals, idx_reg), &arr, &idx)) return false;
    const cached = array_ics[ic_idx];
    if (arr.aux_u64 != cached) return false;
    const vt = tags[val_reg];
    const bp = arr.bytes.ptr;
    switch (cached) {
        0 => {
            const sp = arr.scalars.ptr;
            if (vt.isManagedRef()) {
                const vr = ptrFromRaw(vals[val_reg]);
                if (!canWriteEdgeLeaf(gc, arr, idx, vr)) return false;
                sp[2 * idx] = @as(u64, @intFromEnum(vt)) | ((if (vr) |c| (if (c.isCompact()) @as(u64, 0) else @as(u64, c.aux_u32)) else 0) << 32);
                sp[2 * idx + 1] = if (vr) |c| c.getExistingStableId() else 0;
                arr.edges.ptr[idx] = vr;
                return true;
            }
            if (arr.edges.ptr[idx] != null) {
                if (!canWriteEdgeLeaf(gc, arr, idx, null)) return false;
                arr.edges.ptr[idx] = null;
            }
            if (reg_file_mod.isWideVecTag(vt) and reg_file_mod.isInlineVregRaw(vals[val_reg])) return false;
            sp[2 * idx] = @intFromEnum(vt);
            sp[2 * idx + 1] = vals[val_reg];
            return true;
        },
        6, 7 => if (vt != .f32 and vt != .f64) {
            std.mem.writeInt(u32, (bp + idx * 4)[0..4], @truncate(vals[val_reg]), .little);
            return true;
        },
        11 => if (vt == .f64) {
            const raw = vals[val_reg];
            const d: f64 = @bitCast(raw);
            std.mem.writeInt(u64, (bp + idx * 8)[0..8], if (d != d) types.CANON_NAN_F64 else raw, .little);
            return true;
        },
        8 => if (vt == .f32) {
            const raw32: u32 = @truncate(vals[val_reg]);
            const f: f32 = @bitCast(raw32);
            std.mem.writeInt(u32, (bp + idx * 4)[0..4], if (f != f) types.CANON_NAN_F32 else raw32, .little);
            return true;
        },
        1, 2 => if (vt != .f32 and vt != .f64) {
            bp[idx] = @truncate(vals[val_reg]);
            return true;
        },
        3 => {
            bp[idx] = if (vals[val_reg] != 0) 1 else 0;
            return true;
        },
        12 => if (vt == .@"null" or (vt == .ref and vals[val_reg] != 0)) {
            const vr = if (vt == .ref) ptrFromRaw(vals[val_reg]) else null;
            if (!canWriteEdgeLeaf(gc, arr, idx, vr)) return false;
            arr.edges.ptr[idx] = vr;
            return true;
        },
        else => {},
    }
    return false;
}

/// Zero-call leaf fast path for `OP_SUPER_SPAN_GET_ADD_IC` (255).
pub inline fn execSuperSpanGetAddIcLeaf(array_ics: [*]const u8, vals: [*]u64, tags: [*]ValTag, s16: PredecodedInst) bool {
    @setRuntimeSafety(false);
    if (tags[s16.b] != .i32 and tags[s16.b] != .u32) return false;
    var arr: *gc_mod.GcObject = undefined;
    var idx: usize = undefined;
    if (!resolveArrayOrSpanLeaf(false, tags[s16.a], vals[s16.a], rI32(vals, s16.b), &arr, &idx)) return false;
    const ic_idx: u32 = s16.extra >> 16;
    const cached = array_ics[ic_idx];
    if (arr.aux_u64 != cached) return false;
    const oreg: usize = @intCast(s16.imm32);
    const otag = tags[oreg];
    const mode = s16.extra & 0xFF;
    if (mode == 0 and otag == .i32) {
        if (cached == 6) {
            const ev: i32 = @bitCast(std.mem.readInt(u32, (arr.bytes.ptr + idx * 4)[0..4], .little));
            writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(ev +% rI32(vals, oreg))));
            return true;
        }
        if (cached == 0 and @as(u16, @truncate(arr.scalars.ptr[2 * idx])) == @intFromEnum(ValTag.i32)) {
            const ev: i32 = @bitCast(@as(u32, @truncate(arr.scalars.ptr[2 * idx + 1])));
            writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(ev +% rI32(vals, oreg))));
            return true;
        }
    } else if (mode == 2 and otag == .f64) {
        if (cached == 11) {
            @setFloatMode(.strict);
            const ev: f64 = @bitCast(std.mem.readInt(u64, (arr.bytes.ptr + idx * 8)[0..8], .little));
            const ov: f64 = @bitCast(vals[oreg]);
            const lhs_is_elem = ((s16.extra >> 8) & 1) != 0;
            const res = if (lhs_is_elem) ev + ov else ov + ev;
            tags[s16.dst] = .f64;
            storeStrictF64(vals, s16.dst, res);
            return true;
        }
        if (cached == 0 and @as(u16, @truncate(arr.scalars.ptr[2 * idx])) == @intFromEnum(ValTag.f64)) {
            @setFloatMode(.strict);
            const ev: f64 = @bitCast(arr.scalars.ptr[2 * idx + 1]);
            const ov: f64 = @bitCast(vals[oreg]);
            const lhs_is_elem = ((s16.extra >> 8) & 1) != 0;
            const res = if (lhs_is_elem) ev + ov else ov + ev;
            tags[s16.dst] = .f64;
            storeStrictF64(vals, s16.dst, res);
            return true;
        }
    } else if (mode == 1 and otag == .f32 and cached == 8) {
        @setFloatMode(.strict);
        const ev: f32 = @bitCast(std.mem.readInt(u32, (arr.bytes.ptr + idx * 4)[0..4], .little));
        const ov = rF32(vals, oreg);
        const lhs_is_elem = ((s16.extra >> 8) & 1) != 0;
        const res = if (lhs_is_elem) ev + ov else ov + ev;
        tags[s16.dst] = .f32;
        storeStrictF32(vals, s16.dst, res);
        return true;
    }
    return false;
}

/// Zero-call leaf fast path for `super_field_get_ic_arith` (210).
pub inline fn execSuperFieldGetIcArithLeaf(active_mod: *const bc.VerifiedModule, base_mod: *const bc.VerifiedModule, vals: [*]u64, tags: [*]ValTag, s16: PredecodedInst) bool {
    @setRuntimeSafety(false);
    if (!isManagedRefTagFast(tags[s16.a])) return false;
    const obj = ptrFromRaw(vals[s16.a]) orelse return false;
    const fidx: usize = @intCast(s16.imm32);
    var rt: u8 = 0;
    var fraw: u64 = 0;
    if (obj.isCompact()) {
        if (!obj.isCompact8()) return false;
        const desc = dispatch_objects.findCompactClassDescWithFallback(active_mod, base_mod, obj) orelse return false;
        if (fidx >= desc.fields.len) return false;
        const fm = desc.fields[fidx];
        if (fm.is_edge != 0) return false;
        const p: [*]align(8) const u64 = @ptrCast(@alignCast(obj));
        rt = @intFromEnum(fm.static_tag);
        fraw = p[fm.word_offset];
    } else {
        if (obj.kind != .class_instance or 1 + 2 * fidx + 1 >= obj.scalars.len) return false;
        const sp = objFixedScalarsConst(obj);
        rt = @truncate(sp[1 + 2 * fidx]);
        fraw = sp[1 + 2 * fidx + 1];
    }
    const has_imm = ((s16.extra >> 24) & 1) != 0;
    const ak: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 8) & 0xFF)));
    const lhs_is_field = ((s16.extra >> 16) & 1) != 0;
    if (has_imm) {
        if (rt == @intFromEnum(ValTag.i32)) {
            const fv: i32 = @bitCast(@as(u32, @truncate(fraw)));
            const ov: i32 = @as(i16, @bitCast(s16.b));
            const res: i32 = switch (ak) {
                .sub_i32 => fv -% ov,
                .mul_i32 => fv *% ov,
                else => fv +% ov,
            };
            writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(res)));
            return true;
        }
        return false;
    }
    const otag = tags[s16.b];
    if (rt == @intFromEnum(ValTag.f32) and otag == .f32) {
        @setFloatMode(.strict);
        const fv: f32 = @bitCast(@as(u32, @truncate(fraw)));
        const ov = rF32(vals, s16.b);
        const l = if (lhs_is_field) fv else ov;
        const r = if (lhs_is_field) ov else fv;
        const res: f32 = switch (ak) {
            .add_f32 => l + r,
            .sub_f32 => l - r,
            .mul_f32 => l * r,
            else => return false,
        };
        tags[s16.dst] = .f32;
        storeStrictF32(vals, s16.dst, res);
        return true;
    }
    if (rt == @intFromEnum(ValTag.f64) and otag == .f64) {
        @setFloatMode(.strict);
        const fv: f64 = @bitCast(fraw);
        const ov: f64 = @bitCast(vals[s16.b]);
        const l = if (lhs_is_field) fv else ov;
        const r = if (lhs_is_field) ov else fv;
        const res: f64 = switch (ak) {
            .add_f64 => l + r,
            .sub_f64 => l - r,
            .mul_f64 => l * r,
            else => return false,
        };
        tags[s16.dst] = .f64;
        storeStrictF64(vals, s16.dst, res);
        return true;
    }
    if (rt == @intFromEnum(ValTag.i32) and otag == .i32) {
        const fv: i32 = @bitCast(@as(u32, @truncate(fraw)));
        const ov = rI32(vals, s16.b);
        const l = if (lhs_is_field) fv else ov;
        const r = if (lhs_is_field) ov else fv;
        const res: i32 = switch (ak) {
            .add_i32 => l +% r,
            .sub_i32 => l -% r,
            .mul_i32 => l *% r,
            else => return false,
        };
        writeDyn(vals, tags, s16.dst, .i32, @as(u32, @bitCast(res)));
        return true;
    }
    return false;
}

/// Zero-call leaf fast path for `super_field_inc_ic` (211).
pub inline fn execSuperFieldIncIcLeaf(active_mod: *const bc.VerifiedModule, base_mod: *const bc.VerifiedModule, vals: [*]u64, tags: [*]ValTag, s16: PredecodedInst) bool {
    @setRuntimeSafety(false);
    if (!isManagedRefTagFast(tags[s16.a])) return false;
    const obj = ptrFromRaw(vals[s16.a]) orelse return false;
    const fidx: usize = @intCast(s16.imm32);
    var slot_ptr: *u64 = undefined;
    var rt: u8 = 0;
    if (obj.isCompact()) {
        if (!obj.isCompact8()) return false;
        const desc = dispatch_objects.findCompactClassDescWithFallback(active_mod, base_mod, obj) orelse return false;
        if (fidx >= desc.fields.len) return false;
        const fm = desc.fields[fidx];
        if (fm.is_edge != 0) return false;
        const p: [*]align(8) u64 = @ptrCast(@alignCast(obj));
        rt = @intFromEnum(fm.static_tag);
        slot_ptr = &p[fm.word_offset];
    } else {
        if (obj.kind != .class_instance or 1 + 2 * fidx + 1 >= obj.scalars.len) return false;
        const sp = objFixedScalarsMut(obj);
        rt = @truncate(sp[1 + 2 * fidx]);
        slot_ptr = &sp[1 + 2 * fidx + 1];
    }
    const fraw = slot_ptr.*;
    const has_imm = ((s16.extra >> 24) & 1) != 0;
    const ak: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 16) & 0xFF)));
    if (has_imm) {
        if (rt == @intFromEnum(ValTag.i32)) {
            const fv: i32 = @bitCast(@as(u32, @truncate(fraw)));
            const ov: i32 = @as(i16, @bitCast(s16.b));
            const res: i32 = switch (ak) {
                .sub_i32 => fv -% ov,
                .mul_i32 => fv *% ov,
                else => fv +% ov,
            };
            const bits: u64 = @as(u32, @bitCast(res));
            if (s16.dst != 0xFFFF) writeDyn(vals, tags, s16.dst, .i32, bits);
            slot_ptr.* = bits;
            return true;
        }
        return false;
    }
    const otag = tags[s16.b];
    if (rt == @intFromEnum(ValTag.f32) and otag == .f32) {
        @setFloatMode(.strict);
        const fv: f32 = @bitCast(@as(u32, @truncate(fraw)));
        const ov = rF32(vals, s16.b);
        const res: f32 = switch (ak) {
            .add_f32 => fv + ov,
            .sub_f32 => fv - ov,
            .mul_f32 => fv * ov,
            else => return false,
        };
        const bits: u64 = if (res != res) types.CANON_NAN_F32 else @as(u32, @bitCast(res));
        if (s16.dst != 0xFFFF) writeDyn(vals, tags, s16.dst, .f32, bits);
        slot_ptr.* = bits;
        return true;
    }
    if (rt == @intFromEnum(ValTag.i32) and otag == .i32) {
        const fv: i32 = @bitCast(@as(u32, @truncate(fraw)));
        const ov = rI32(vals, s16.b);
        const res: i32 = switch (ak) {
            .add_i32 => fv +% ov,
            .sub_i32 => fv -% ov,
            .mul_i32 => fv *% ov,
            else => return false,
        };
        const bits: u64 = @as(u32, @bitCast(res));
        if (s16.dst != 0xFFFF) writeDyn(vals, tags, s16.dst, .i32, bits);
        slot_ptr.* = bits;
        return true;
    }
    if (rt == @intFromEnum(ValTag.f64) and otag == .f64) {
        @setFloatMode(.strict);
        const fv: f64 = @bitCast(fraw);
        const ov: f64 = @bitCast(vals[s16.b]);
        const res: f64 = switch (ak) {
            .add_f64 => fv + ov,
            .sub_f64 => fv - ov,
            .mul_f64 => fv * ov,
            else => return false,
        };
        const bits: u64 = if (res != res) types.CANON_NAN_F64 else @bitCast(res);
        if (s16.dst != 0xFFFF) writeDyn(vals, tags, s16.dst, .f64, bits);
        slot_ptr.* = bits;
        return true;
    }
    return false;
}

/// Zero-call leaf cache lookup for `ScratchSpan` (bails to `execColdDispatchArm` on cache miss).
pub inline fn resolveScratchLeafHit(self: *const VmInstance, sc_epoch: u64, handle: u64) ?rt_mod.values.ValueArena.FastScratchView {
    @setRuntimeSafety(false);
    const way: usize = @as(u5, @truncate(handle ^ (handle >> 5)));
    const ce = &self.scratch_cache[way];
    if (ce.handle == handle and ce.arena_epoch == sc_epoch and handle != 0) {
        return ce.view;
    }
    return null;
}

/// Direct 32-way lookup into `VmInstance.scratch_cache` (avoids inline MRU branch overhead and
/// keeps `LoopFrameState` hot fields in cachelines 0-2 for 7-span `awfy-nbody` & `awfy-bounce`).
pub inline fn resolveScratchMruOrCache(fs: *const dispatch_fast.LoopFrameState, handle: u64) ?rt_mod.values.ValueArena.FastScratchView {
    @setRuntimeSafety(false);
    return resolveScratchLeafHit(fs.vm, fs.sc_epoch, handle);
}

pub inline fn execScratchSpanGetLeafMru(fs: *dispatch_fast.LoopFrameState, vals: [*]u64, tags: [*]ValTag, s16: PredecodedInst) bool {
    @setRuntimeSafety(false);
    if (tags[s16.a] != .scratch_span) return false;
    const static_dst = (s16.extra & 1) != 0;
    const const_idx = (s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0;
    var idx: u32 = 0;
    if (const_idx) {
        idx = @bitCast(s16.imm32);
    } else {
        const itag = tags[s16.b];
        if (itag != .i32 and itag != .u32) return false;
        const idx_i = rI32(vals, s16.b);
        if (itag == .i32 and idx_i < 0) return false;
        idx = @bitCast(idx_i);
    }
    const view = resolveScratchMruOrCache(fs, vals[s16.a]) orelse return false;
    if (idx >= view.len) return false;
    const i: usize = idx;
    const values = rt_mod.values;
    switch (view.elem_kind) {
        values.SCRATCH_ELEM_F64 => {
            const bits = std.mem.readInt(u64, (view.ptr + i * 8)[0..8], .little);
            if (static_dst) vals[s16.dst] = bits else writeDyn(vals, tags, s16.dst, .f64, bits);
            return true;
        },
        values.SCRATCH_ELEM_I32 => {
            const bits = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little);
            if (static_dst) vals[s16.dst] = bits else writeDyn(vals, tags, s16.dst, .i32, bits);
            return true;
        },
        values.SCRATCH_ELEM_U32 => {
            const bits = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little);
            if (static_dst) vals[s16.dst] = bits else writeDyn(vals, tags, s16.dst, .u32, bits);
            return true;
        },
        values.SCRATCH_ELEM_F32 => {
            const bits = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little);
            if (static_dst) vals[s16.dst] = bits else writeDyn(vals, tags, s16.dst, .f32, bits);
            return true;
        },
        values.SCRATCH_ELEM_U8 => {
            const bits: u32 = view.ptr[i];
            if (static_dst) vals[s16.dst] = bits else writeDyn(vals, tags, s16.dst, .u32, bits);
            return true;
        },
        else => return false,
    }
}

pub inline fn execScratchSpanSetLeafMru(fs: *dispatch_fast.LoopFrameState, vals: [*]u64, tags: [*]ValTag, s16: PredecodedInst) bool {
    @setRuntimeSafety(false);
    if (tags[s16.a] != .scratch_span) return false;
    const itag = tags[s16.b];
    if (itag != .i32 and itag != .u32) return false;
    const idx_i = rI32(vals, s16.b);
    if (itag == .i32 and idx_i < 0) return false;
    const idx: u32 = @bitCast(idx_i);
    const view = resolveScratchMruOrCache(fs, vals[s16.a]) orelse return false;
    if (view.is_mut == 0 or idx >= view.len) return false;
    const i: usize = idx;
    const values = rt_mod.values;
    if (s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT) {
        const raw32: u32 = @bitCast(s16.imm32);
        if (view.elem_kind == values.SCRATCH_ELEM_U8 or view.elem_kind == values.SCRATCH_ELEM_I8) {
            view.ptr[i] = @truncate(raw32);
            return true;
        }
        if (view.elem_kind == values.SCRATCH_ELEM_I32 or view.elem_kind == values.SCRATCH_ELEM_U32) {
            std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], raw32, .little);
            return true;
        }
        return false;
    }
    if (s16.extra != 0 and s16.extra != super_mod.SCRATCH_SET_EXTRA_FUSED_IDX) return false;
    const vt = tags[s16.dst];
    const raw = vals[s16.dst];
    if (view.elem_kind == values.SCRATCH_ELEM_I32 or view.elem_kind == values.SCRATCH_ELEM_U32) {
        if (vt != .i32 and vt != .u32) return false;
        std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], @truncate(raw), .little);
        return true;
    }
    if (view.elem_kind == values.SCRATCH_ELEM_F32) {
        if (vt != .f32) return false;
        const raw32: u32 = @truncate(raw);
        const f: f32 = @bitCast(raw32);
        std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], if (f != f) types.CANON_NAN_F32 else raw32, .little);
        return true;
    }
    if (view.elem_kind == values.SCRATCH_ELEM_U8 or view.elem_kind == values.SCRATCH_ELEM_I8) {
        if (vt != .i32 and vt != .u32) return false;
        view.ptr[i] = @truncate(raw);
        return true;
    }
    if (view.elem_kind == values.SCRATCH_ELEM_F64) {
        if (vt != .f64) return false;
        const d: f64 = @bitCast(raw);
        std.mem.writeInt(u64, (view.ptr + i * 8)[0..8], if (d != d) types.CANON_NAN_F64 else raw, .little);
        return true;
    }
    return false;
}

/// Zero-call inline SwissTable first-bucket `id29` / `i32` probe for `Op.map_get` / `Op.set_has`.
/// Returns `true` when resolved (hit or instant miss); `false` bails to cold full probe.
inline fn execSwissFirstBucket(comptime is_map: bool, vals: [*]u64, tags: [*]ValTag, ins: Inst8) bool {
    @setRuntimeSafety(false);
    const expect_tag: ValTag = if (is_map) .map else .set;
    const expect_kind: gc_mod.ObjectKind = if (is_map) .map_obj else .set_obj;
    if (tags[ins.a] != expect_tag) return false;
    const obj = ptrFromRaw(vals[ins.a]) orelse return false;
    if (obj.isCompact() or obj.kind != expect_kind) return false;
    const bcount = obj.bytes.len / 4;
    if (bcount == 0 or obj.aux_u32 == 0) {
        if (is_map) writeDyn(vals, tags, ins.dst, .@"undefined", 0) else writeDyn(vals, tags, ins.dst, .bool, 0);
        return true;
    }
    const ktag = tags[ins.b];
    const is_i32 = (ktag == .i32);
    var full_hash: u64 = 0;
    var key_cmp: u64 = 0;
    if (is_i32) {
        const kv = rI32(vals, ins.b);
        full_hash = coll_ops.hashI32Key(kv);
        key_cmp = @as(u32, @bitCast(kv));
    } else if (ktag != .string and isManagedRefTagFast(ktag)) {
        const kobj = ptrFromRaw(vals[ins.b]) orelse return false;
        const tid: u64 = if (kobj.isCompact8()) blk: {
            const id29 = kobj.asCompact8Const().getInlineId29();
            if (id29 == 0) {
                if (is_map) writeDyn(vals, tags, ins.dst, .@"undefined", 0) else writeDyn(vals, tags, ins.dst, .bool, 0);
                return true;
            }
            if (id29 == gc_mod.CompactObj8.EXT_ID29_SENTINEL) return false;
            break :blk gc_mod.COMPACT8_TAG_MASK | (@as(u64, id29) << 33);
        } else if (!kobj.isCompact()) blk: {
            if (kobj.id == 0) {
                if (is_map) writeDyn(vals, tags, ins.dst, .@"undefined", 0) else writeDyn(vals, tags, ins.dst, .bool, 0);
                return true;
            }
            break :blk kobj.id;
        } else return false;
        full_hash = rt_mod.values.hashU64(tid ^ (@as(u64, @intFromEnum(ktag)) << 56));
        key_cmp = tid;
    } else return false;

    const buck = std.mem.readInt(u32, (obj.bytes.ptr + @as(usize, @intCast(full_hash & (bcount - 1))) * 4)[0..4], .little);
    if (buck == 0) {
        if (is_map) writeDyn(vals, tags, ins.dst, .@"undefined", 0) else writeDyn(vals, tags, ins.dst, .bool, 0);
        return true;
    }
    const h2 = coll_ops.h2FromHash(full_hash);
    if (buck == 0xFFFF_FFFF or !coll_ops.bucketH2Matches(buck, h2)) return false;

    const slot: usize = coll_ops.bucketSlotIndex(buck);
    const stride: usize = if (is_map) 4 else 2;
    const sc = obj.scalars.ptr;
    const slot_tag: u16 = @truncate(sc[stride * slot]);
    const slot_key: u64 = if (is_i32) @as(u32, @truncate(sc[stride * slot + 1])) else sc[stride * slot + 1];
    if (slot_tag != @intFromEnum(ktag) or slot_key != key_cmp) return false;
    if (is_map) {
        const raw_vt: u16 = @truncate(sc[4 * slot + 2]);
        const vtag: ValTag = if (raw_vt <= 23) @enumFromInt(@as(u8, @intCast(raw_vt))) else .@"undefined";
        if (vtag.isManagedRef()) {
            writeRefKeepTag(vals, tags, ins.dst, vtag, obj.edges.ptr[2 * slot + 1]);
        } else {
            writeDyn(vals, tags, ins.dst, vtag, sc[4 * slot + 3]);
        }
    } else {
        writeDyn(vals, tags, ins.dst, .bool, 1);
    }
    return true;
}

pub inline fn execMapGetFirstBucket(vals: [*]u64, tags: [*]ValTag, ins: Inst8) bool {
    return execSwissFirstBucket(true, vals, tags, ins);
}

pub inline fn execSetHasFirstBucket(vals: [*]u64, tags: [*]ValTag, ins: Inst8) bool {
    return execSwissFirstBucket(false, vals, tags, ins);
}

pub inline fn execScratchSpanGetLeaf(self: *const VmInstance, sc_epoch: u64, vals: [*]u64, tags: [*]ValTag, s16: PredecodedInst) bool {
    @setRuntimeSafety(false);
    if (tags[s16.a] != .scratch_span) return false;
    const static_dst = (s16.extra & 1) != 0;
    const const_idx = (s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0;
    var idx: u32 = 0;
    if (const_idx) {
        idx = @bitCast(s16.imm32);
    } else {
        const itag = tags[s16.b];
        if (itag != .i32 and itag != .u32) return false;
        const idx_i = rI32(vals, s16.b);
        if (itag == .i32 and idx_i < 0) return false;
        idx = @bitCast(idx_i);
    }
    const view = resolveScratchLeafHit(self, sc_epoch, vals[s16.a]) orelse return false;
    if (idx >= view.len) return false;
    const i: usize = idx;
    const values = rt_mod.values;
    switch (view.elem_kind) {
        values.SCRATCH_ELEM_F64 => {
            const bits = std.mem.readInt(u64, (view.ptr + i * 8)[0..8], .little);
            if (static_dst) vals[s16.dst] = bits else writeDyn(vals, tags, s16.dst, .f64, bits);
            return true;
        },
        values.SCRATCH_ELEM_I32 => {
            const bits = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little);
            if (static_dst) vals[s16.dst] = bits else writeDyn(vals, tags, s16.dst, .i32, bits);
            return true;
        },
        values.SCRATCH_ELEM_U32 => {
            const bits = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little);
            if (static_dst) vals[s16.dst] = bits else writeDyn(vals, tags, s16.dst, .u32, bits);
            return true;
        },
        values.SCRATCH_ELEM_F32 => {
            const bits = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little);
            if (static_dst) vals[s16.dst] = bits else writeDyn(vals, tags, s16.dst, .f32, bits);
            return true;
        },
        values.SCRATCH_ELEM_U8 => {
            const bits: u32 = view.ptr[i];
            if (static_dst) vals[s16.dst] = bits else writeDyn(vals, tags, s16.dst, .u32, bits);
            return true;
        },
        else => return false,
    }
}

pub inline fn execScratchSpanSetLeaf(self: *const VmInstance, sc_epoch: u64, vals: [*]u64, tags: [*]ValTag, s16: PredecodedInst) bool {
    @setRuntimeSafety(false);
    const values = rt_mod.values;
    if (s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT) {
        if (tags[s16.a] != .scratch_span) return false;
        const itag = tags[s16.b];
        if (itag != .i32 and itag != .u32) return false;
        const idx_i = rI32(vals, s16.b);
        if (itag == .i32 and idx_i < 0) return false;
        const idx: u32 = @bitCast(idx_i);
        const view = resolveScratchLeafHit(self, sc_epoch, vals[s16.a]) orelse return false;
        if (view.is_mut == 0 or idx >= view.len) return false;
        const i: usize = idx;
        const raw32: u32 = @bitCast(s16.imm32);
        switch (view.elem_kind) {
            values.SCRATCH_ELEM_U8, values.SCRATCH_ELEM_I8 => { view.ptr[i] = @truncate(raw32); return true; },
            values.SCRATCH_ELEM_I32, values.SCRATCH_ELEM_U32 => { std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], raw32, .little); return true; },
            values.SCRATCH_ELEM_I16, values.SCRATCH_ELEM_U16 => { std.mem.writeInt(u16, (view.ptr + i * 2)[0..2], @truncate(raw32), .little); return true; },
            else => return false,
        }
    }
    if (s16.extra == super_mod.SCRATCH_SET_EXTRA_COPY_SPAN) {
        const src_span_reg = s16.dst;
        const src_idx_reg: u16 = @intCast(s16.imm32);
        if (tags[src_span_reg] != .scratch_span or tags[s16.a] != .scratch_span) return false;
        const sitag = tags[src_idx_reg];
        const ditag = tags[s16.b];
        if ((sitag != .i32 and sitag != .u32) or (ditag != .i32 and ditag != .u32)) return false;
        const sidx_i = rI32(vals, src_idx_reg);
        const didx_i = rI32(vals, s16.b);
        if ((sitag == .i32 and sidx_i < 0) or (ditag == .i32 and didx_i < 0)) return false;
        const sidx: u32 = @bitCast(sidx_i);
        const didx: u32 = @bitCast(didx_i);
        const sh = vals[src_span_reg];
        const dh = vals[s16.a];
        const sview = resolveScratchLeafHit(self, sc_epoch, sh) orelse return false;
        if (sidx >= sview.len) return false;
        const dview = if (dh == sh) sview else (resolveScratchLeafHit(self, sc_epoch, dh) orelse return false);
        if (dview.is_mut == 0 or didx >= dview.len or sview.elem_kind != dview.elem_kind) return false;
        const si: usize = sidx;
        const di: usize = didx;
        switch (dview.elem_kind) {
            values.SCRATCH_ELEM_I32, values.SCRATCH_ELEM_U32, values.SCRATCH_ELEM_F32 => {
                std.mem.writeInt(u32, (dview.ptr + di * 4)[0..4], std.mem.readInt(u32, (sview.ptr + si * 4)[0..4], .little), .little);
                return true;
            },
            values.SCRATCH_ELEM_U8, values.SCRATCH_ELEM_I8, values.SCRATCH_ELEM_BOOL => { dview.ptr[di] = sview.ptr[si]; return true; },
            values.SCRATCH_ELEM_F64, values.SCRATCH_ELEM_I64, values.SCRATCH_ELEM_U64, values.SCRATCH_ELEM_ISIZE, values.SCRATCH_ELEM_USIZE => {
                std.mem.writeInt(u64, (dview.ptr + di * 8)[0..8], std.mem.readInt(u64, (sview.ptr + si * 8)[0..8], .little), .little);
                return true;
            },
            else => return false,
        }
    }
    if (s16.extra != 0 and s16.extra != super_mod.SCRATCH_SET_EXTRA_FUSED_IDX) return false;
    if (tags[s16.a] != .scratch_span) return false;
    const itag = tags[s16.b];
    if (itag != .i32 and itag != .u32) return false;
    const idx_i = rI32(vals, s16.b);
    if (itag == .i32 and idx_i < 0) return false;
    const idx: u32 = @bitCast(idx_i);
    const view = resolveScratchLeafHit(self, sc_epoch, vals[s16.a]) orelse return false;
    if (view.is_mut == 0 or idx >= view.len) return false;
    const vt = tags[s16.dst];
    const raw = vals[s16.dst];
    const i: usize = idx;
    switch (view.elem_kind) {
        values.SCRATCH_ELEM_I32, values.SCRATCH_ELEM_U32 => if (vt == .i32 or vt == .u32) {
            std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], @truncate(raw), .little);
            return true;
        },
        values.SCRATCH_ELEM_F64 => if (vt == .f64) {
            const d: f64 = @bitCast(raw);
            std.mem.writeInt(u64, (view.ptr + i * 8)[0..8], if (d != d) types.CANON_NAN_F64 else raw, .little);
            return true;
        },
        values.SCRATCH_ELEM_F32 => if (vt == .f32) {
            const raw32: u32 = @truncate(raw);
            const f: f32 = @bitCast(raw32);
            std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], if (f != f) types.CANON_NAN_F32 else raw32, .little);
            return true;
        },
        values.SCRATCH_ELEM_U8, values.SCRATCH_ELEM_I8 => if (vt == .u32 or vt == .i32) {
            view.ptr[i] = @truncate(raw);
            return true;
        },
        else => {},
    }
    return false;
}

/// Tight L1i-friendly leaf for `OP_ARRAY_SET_IC` (`6, 7, 8, 11, 12` only; `0/1/2/3/span` bail cold).
pub inline fn execArraySetIcTightLeaf(gc: *gc_mod.GenGc, array_ics: [*]const u8, ic_idx: u32, vals: [*]u64, tags: [*]ValTag, recv_reg: usize, idx_reg: usize, val_reg: usize) bool {
    @setRuntimeSafety(false);
    if (tags[recv_reg] != .array) return false;
    const arr = ptrFromRaw(vals[recv_reg]) orelse return false;
    const idx_u: u32 = @bitCast(rI32(vals, idx_reg));
    if (arr.isCompact() or arr.kind != .array_backing or idx_u >= arr.aux_u32) return false;
    const cached = array_ics[ic_idx];
    if (arr.aux_u64 != cached) return false;
    const vt = tags[val_reg];
    const idx: usize = idx_u;
    const bp = arr.bytes.ptr;
    if (cached == 6 or cached == 7) {
        if (vt != .i32 and vt != .u32) return false;
        std.mem.writeInt(u32, (bp + idx * 4)[0..4], @truncate(vals[val_reg]), .little);
        return true;
    }
    if (cached == 11) {
        if (vt != .f64) return false;
        const raw = vals[val_reg];
        const d: f64 = @bitCast(raw);
        std.mem.writeInt(u64, (bp + idx * 8)[0..8], if (d != d) types.CANON_NAN_F64 else raw, .little);
        return true;
    }
    if (cached == 8) {
        if (vt != .f32) return false;
        const raw32: u32 = @truncate(vals[val_reg]);
        const f: f32 = @bitCast(raw32);
        std.mem.writeInt(u32, (bp + idx * 4)[0..4], if (f != f) types.CANON_NAN_F32 else raw32, .little);
        return true;
    }
    if (cached == 12) {
        if (vt != .@"null" and !(vt == .ref and vals[val_reg] != 0)) return false;
        const child = if (vt == .ref) ptrFromRaw(vals[val_reg]) else null;
        if (!canWriteEdgeLeaf(gc, arr, idx, child)) return false;
        arr.edges.ptr[idx] = child;
        return true;
    }
    if (cached == 3) {
        if (vt != .bool) return false;
        bp[idx] = if (vals[val_reg] != 0) 1 else 0;
        return true;
    }
    if (cached == 1 or cached == 2) {
        if (vt != .u32 and vt != .i32) return false;
        bp[idx] = @truncate(vals[val_reg]);
        return true;
    }
    return false;
}

/// Tight L1i-friendly leaf for `Op.array_push` (`6, 7, 11, 12` only; `0/8` bail cold).
pub inline fn execArrayPushTypedLeaf(gc: *gc_mod.GenGc, vals: [*]u64, tags: [*]ValTag, ins: Inst8) bool {
    @setRuntimeSafety(false);
    if (tags[ins.a] != .array) return false;
    const arr = ptrFromRaw(vals[ins.a]) orelse return false;
    if (arr.isCompact() or arr.kind != .array_backing or arr.aux_u32_2 != 0) return false;
    const len: usize = arr.aux_u32;
    const vt = tags[ins.b];
    const raw = vals[ins.b];
    const k = arr.aux_u64;
    if (k == 6 or k == 7) {
        if ((len + 1) * 4 > arr.bytes.len or (vt != .i32 and vt != .u32)) return false;
        std.mem.writeInt(u32, (arr.bytes.ptr + len * 4)[0..4], @truncate(raw), .little);
    } else if (k == 11) {
        if ((len + 1) * 8 > arr.bytes.len or vt != .f64) return false;
        const d: f64 = @bitCast(raw);
        std.mem.writeInt(u64, (arr.bytes.ptr + len * 8)[0..8], if (d != d) types.CANON_NAN_F64 else raw, .little);
    } else if (k == 12) {
        if (len >= arr.edges.len or !(vt == .@"null" or (vt == .ref and raw != 0))) return false;
        const child = if (vt == .ref) ptrFromRaw(raw) else null;
        if (!canWriteEdgeLeaf(gc, arr, len, child)) return false;
        arr.edges.ptr[len] = child;
    } else return false;
    const new_len: u32 = @intCast(len + 1);
    arr.aux_u32 = new_len;
    writeDyn(vals, tags, ins.dst, .u32, new_len);
    return true;
}

/// Zero-call leaf fast path for `Op.array_push` when spare backing capacity is available.
pub inline fn execArrayPushLeaf(gc: *gc_mod.GenGc, vals: [*]u64, tags: [*]ValTag, ins: Inst8) bool {
    @setRuntimeSafety(false);
    if (tags[ins.a] != .array) return false;
    const arr = ptrFromRaw(vals[ins.a]) orelse return false;
    if (arr.isCompact() or arr.kind != .array_backing or arr.aux_u32_2 != 0) return false;
    const len: usize = arr.aux_u32;
    const vt = tags[ins.b];
    const raw = vals[ins.b];
    switch (arr.aux_u64) {
        0 => {
            if (len >= arr.edges.len or 2 * (len + 1) > arr.scalars.len) return false;
            if (vt.isManagedRef()) {
                const child = ptrFromRaw(raw);
                if (!canWriteEdgeLeaf(gc, arr, len, child)) return false;
                arr.scalars.ptr[2 * len] = @intFromEnum(vt);
                arr.scalars.ptr[2 * len + 1] = if (child) |c| c.getExistingStableId() else 0;
                arr.edges.ptr[len] = child;
            } else {
                if (arr.edges.ptr[len] != null) {
                    if (!canWriteEdgeLeaf(gc, arr, len, null)) return false;
                    arr.edges.ptr[len] = null;
                }
                if (reg_file_mod.isWideVecTag(vt) and reg_file_mod.isInlineVregRaw(raw)) return false;
                arr.scalars.ptr[2 * len] = @intFromEnum(vt);
                arr.scalars.ptr[2 * len + 1] = raw;
            }
        },
        6 => {
            if ((len + 1) * 4 > arr.bytes.len or (vt != .i32 and vt != .u32)) return false;
            std.mem.writeInt(u32, (arr.bytes.ptr + len * 4)[0..4], @truncate(raw), .little);
        },
        7 => {
            if ((len + 1) * 4 > arr.bytes.len or (vt != .u32 and vt != .i32)) return false;
            std.mem.writeInt(u32, (arr.bytes.ptr + len * 4)[0..4], @truncate(raw), .little);
        },
        8 => {
            if ((len + 1) * 4 > arr.bytes.len or vt != .f32) return false;
            const raw32: u32 = @truncate(raw);
            const f: f32 = @bitCast(raw32);
            std.mem.writeInt(u32, (arr.bytes.ptr + len * 4)[0..4], if (f != f) types.CANON_NAN_F32 else raw32, .little);
        },
        11 => {
            if ((len + 1) * 8 > arr.bytes.len or vt != .f64) return false;
            const d: f64 = @bitCast(raw);
            std.mem.writeInt(u64, (arr.bytes.ptr + len * 8)[0..8], if (d != d) types.CANON_NAN_F64 else raw, .little);
        },
        12 => {
            if (len >= arr.edges.len or !(vt == .@"null" or (vt == .ref and raw != 0))) return false;
            const child = if (vt == .ref) ptrFromRaw(raw) else null;
            if (!canWriteEdgeLeaf(gc, arr, len, child)) return false;
            arr.edges.ptr[len] = child;
        },
        else => return false,
    }
    const new_len: u32 = @intCast(len + 1);
    arr.aux_u32 = new_len;
    writeDyn(vals, tags, ins.dst, .u32, new_len);
    return true;
}

// ============================================================================
// Full Fast-Path Helpers (Invoked by `execColdDispatchArm` & IC Miss Refill)
// ============================================================================

inline fn readScratchIdxFast(vals: [*]u64, tags: [*]ValTag, idx_reg: u16) ?u32 {
    return switch (tags[idx_reg]) {
        .i32 => blk: {
            const iv = rI32(vals, idx_reg);
            if (iv < 0) break :blk null;
            break :blk @intCast(iv);
        },
        .u32 => rU32(vals, idx_reg),
        .i64 => blk: {
            const iv: i64 = @bitCast(vals[idx_reg]);
            if (iv < 0 or iv > 0xFFFF_FFFF) break :blk null;
            break :blk @intCast(iv);
        },
        .u64 => blk: {
            const uv = vals[idx_reg];
            if (uv > 0xFFFF_FFFF) break :blk null;
            break :blk @intCast(uv);
        },
        else => null,
    };
}

pub inline fn resolveScratchFastEpoch(self: *VmInstance, arena: *const rt_mod.values.ValueArena, sc_epoch: u64, handle: u64) ?rt_mod.values.ValueArena.FastScratchView {
    @setRuntimeSafety(false);
    const way: usize = @as(u5, @truncate(handle ^ (handle >> 5)));
    const ce = &self.scratch_cache[way];
    if (ce.handle == handle and ce.arena_epoch == sc_epoch and handle != 0) return ce.view;
    const v = arena.resolveScratchFast(handle) orelse return null;
    ce.* = .{ .handle = handle, .arena_epoch = sc_epoch, .view = v };
    return v;
}

pub inline fn resolveScratchCached(self: *VmInstance, arena: *const rt_mod.values.ValueArena, handle: u64) ?rt_mod.values.ValueArena.FastScratchView {
    return resolveScratchFastEpoch(self, arena, arena.rewind_epoch ^ @intFromPtr(arena), handle);
}

pub inline fn execScratchSpanLenFast(self: *VmInstance, arena: *const rt_mod.values.ValueArena, sc_epoch: u64, vals: [*]u64, tags: [*]ValTag, recv_reg: u16, dst: u16) bool {
    @setRuntimeSafety(false);
    if (tags[recv_reg] != .scratch_span) return false;
    const view = resolveScratchFastEpoch(self, arena, sc_epoch, vals[recv_reg]) orelse return false;
    writeDyn(vals, tags, dst, .u32, view.len);
    return true;
}

inline fn writeScratchElemOut(vals: [*]u64, tags: [*]ValTag, dst: u16, static_dst: bool, tag: ValTag, bits: u64) void {
    if (static_dst) vals[dst] = bits else writeDyn(vals, tags, dst, tag, bits);
}

pub fn execScratchSpanGetEpochFull(self: *VmInstance, arena: *const rt_mod.values.ValueArena, sc_epoch: u64, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    const recv_reg = ins.a;
    const dst = ins.dst;
    const static_dst = (ins.extra & 1) != 0;
    const const_idx = (ins.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0;
    const fused_idx = (ins.extra & super_mod.SCRATCH_GET_EXTRA_FUSED_IDX) != 0;
    if (tags[recv_reg] != .scratch_span) return false;
    const idx: u32 = if (const_idx)
        @bitCast(ins.imm32)
    else
        (readScratchIdxFast(vals, tags, ins.b) orelse return false);
    const view = resolveScratchFastEpoch(self, arena, sc_epoch, vals[recv_reg]) orelse return false;
    if (idx >= view.len) return false;
    const i: usize = idx;
    const values = rt_mod.values;
    switch (view.elem_kind) {
        values.SCRATCH_ELEM_BOOL => writeScratchElemOut(vals, tags, dst, static_dst, .bool, if (view.ptr[i] != 0) 1 else 0),
        values.SCRATCH_ELEM_I8 => writeScratchElemOut(vals, tags, dst, static_dst, .i32, @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(view.ptr[i])))))),
        values.SCRATCH_ELEM_U8 => writeScratchElemOut(vals, tags, dst, static_dst, .u32, view.ptr[i]),
        values.SCRATCH_ELEM_I16 => writeScratchElemOut(vals, tags, dst, static_dst, .i32, @as(u32, @bitCast(@as(i32, std.mem.readInt(i16, (view.ptr + i * 2)[0..2], .little))))),
        values.SCRATCH_ELEM_U16 => writeScratchElemOut(vals, tags, dst, static_dst, .u32, std.mem.readInt(u16, (view.ptr + i * 2)[0..2], .little)),
        values.SCRATCH_ELEM_I32 => writeScratchElemOut(vals, tags, dst, static_dst, .i32, std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little)),
        values.SCRATCH_ELEM_U32 => writeScratchElemOut(vals, tags, dst, static_dst, .u32, std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little)),
        values.SCRATCH_ELEM_F32 => writeScratchElemOut(vals, tags, dst, static_dst, .f32, std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little)),
        values.SCRATCH_ELEM_I64, values.SCRATCH_ELEM_ISIZE => writeScratchElemOut(vals, tags, dst, static_dst, .i64, std.mem.readInt(u64, (view.ptr + i * 8)[0..8], .little)),
        values.SCRATCH_ELEM_U64, values.SCRATCH_ELEM_USIZE => writeScratchElemOut(vals, tags, dst, static_dst, .u64, std.mem.readInt(u64, (view.ptr + i * 8)[0..8], .little)),
        values.SCRATCH_ELEM_F64 => writeScratchElemOut(vals, tags, dst, static_dst, .f64, std.mem.readInt(u64, (view.ptr + i * 8)[0..8], .little)),
        else => {
            _ = fused_idx;
            return false;
        },
    }
    return true;
}

pub fn execScratchSpanSetEpochFull(self: *VmInstance, arena: *const rt_mod.values.ValueArena, sc_epoch: u64, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    const values = rt_mod.values;
    if (ins.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT) {
        if (tags[ins.a] != .scratch_span) return false;
        const idx = readScratchIdxFast(vals, tags, ins.b) orelse return false;
        const view = resolveScratchFastEpoch(self, arena, sc_epoch, vals[ins.a]) orelse return false;
        if (view.is_mut == 0 or idx >= view.len) return false;
        const i: usize = idx;
        const raw32: u32 = @bitCast(ins.imm32);
        switch (view.elem_kind) {
            values.SCRATCH_ELEM_U8, values.SCRATCH_ELEM_I8 => { view.ptr[i] = @truncate(raw32); return true; },
            values.SCRATCH_ELEM_I32, values.SCRATCH_ELEM_U32 => { std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], raw32, .little); return true; },
            values.SCRATCH_ELEM_I16, values.SCRATCH_ELEM_U16 => { std.mem.writeInt(u16, (view.ptr + i * 2)[0..2], @truncate(raw32), .little); return true; },
            else => return false,
        }
    }
    if (ins.extra == super_mod.SCRATCH_SET_EXTRA_COPY_SPAN) {
        const src_span_reg = ins.dst;
        const src_idx_reg: u16 = @intCast(ins.imm32);
        if (tags[src_span_reg] != .scratch_span or tags[ins.a] != .scratch_span) return false;
        const sidx = readScratchIdxFast(vals, tags, src_idx_reg) orelse return false;
        const didx = readScratchIdxFast(vals, tags, ins.b) orelse return false;
        const sh = vals[src_span_reg];
        const dh = vals[ins.a];
        const sview = resolveScratchFastEpoch(self, arena, sc_epoch, sh) orelse return false;
        if (sidx >= sview.len) return false;
        const dview = if (dh == sh) sview else (resolveScratchFastEpoch(self, arena, sc_epoch, dh) orelse return false);
        if (dview.is_mut == 0 or didx >= dview.len or sview.elem_kind != dview.elem_kind) return false;
        const si: usize = sidx;
        const di: usize = didx;
        switch (dview.elem_kind) {
            values.SCRATCH_ELEM_I32, values.SCRATCH_ELEM_U32, values.SCRATCH_ELEM_F32 => {
                std.mem.writeInt(u32, (dview.ptr + di * 4)[0..4], std.mem.readInt(u32, (sview.ptr + si * 4)[0..4], .little), .little);
                return true;
            },
            values.SCRATCH_ELEM_U8, values.SCRATCH_ELEM_I8, values.SCRATCH_ELEM_BOOL => {
                dview.ptr[di] = sview.ptr[si];
                return true;
            },
            values.SCRATCH_ELEM_F64, values.SCRATCH_ELEM_I64, values.SCRATCH_ELEM_U64, values.SCRATCH_ELEM_ISIZE, values.SCRATCH_ELEM_USIZE => {
                std.mem.writeInt(u64, (dview.ptr + di * 8)[0..8], std.mem.readInt(u64, (sview.ptr + si * 8)[0..8], .little), .little);
                return true;
            },
            values.SCRATCH_ELEM_I16, values.SCRATCH_ELEM_U16 => {
                std.mem.writeInt(u16, (dview.ptr + di * 2)[0..2], std.mem.readInt(u16, (sview.ptr + si * 2)[0..2], .little), .little);
                return true;
            },
            else => return false,
        }
    }
    if (tags[ins.a] != .scratch_span) return false;
    const idx = readScratchIdxFast(vals, tags, ins.b) orelse return false;
    const view = resolveScratchFastEpoch(self, arena, sc_epoch, vals[ins.a]) orelse return false;
    if (view.is_mut == 0 or idx >= view.len) return false;
    const vt = tags[ins.dst];
    if (vt.isManagedRef()) return false;
    const raw = vals[ins.dst];
    const i: usize = idx;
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
            std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], if (std.math.isNan(f)) types.CANON_NAN_F32 else @bitCast(f), .little);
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
            std.mem.writeInt(u64, (view.ptr + i * 8)[0..8], if (std.math.isNan(d)) types.CANON_NAN_F64 else @bitCast(d), .little);
        },
        else => return false,
    }
    return true;
}

pub fn execArrayGetFull(self: *VmInstance, array_ics_opt: ?[*]u8, ic_idx: u32, vals: [*]u64, tags: [*]ValTag, recv_reg: u16, idx_i: i32, idx_reg_opt: ?u16, dst: u16) bool {
    const rtag = tags[recv_reg];
    var arr: *const gc_mod.GcObject = undefined;
    var idx: usize = undefined;
    if (rtag == .array) {
        const obj = ptrFromRaw(vals[recv_reg]) orelse return false;
        if (obj.isCompact() or obj.kind != .array_backing or idx_i < 0 or @as(u32, @intCast(idx_i)) >= obj.aux_u32) return false;
        arr = obj;
        idx = @intCast(idx_i);
        if (array_ics_opt) |ics| {
            if (arr.aux_u64 <= 12) ics[ic_idx] = @truncate(arr.aux_u64);
        }
    } else if (rtag == .span) {
        const obj = ptrFromRaw(vals[recv_reg]) orelse return false;
        if (obj.isCompact() or obj.kind != .span_obj or obj.scalars.len < 2 or (obj.scalars[1] & 1) == 0) return false;
        const sp_len: u32 = @truncate(obj.scalars[0] >> 32);
        if (idx_i < 0 or @as(u32, @intCast(idx_i)) >= sp_len) return false;
        arr = obj.edges[0] orelse return false;
        const abs_idx: u32 = @as(u32, @truncate(obj.scalars[0])) + @as(u32, @intCast(idx_i));
        if (arr.isCompact() or arr.kind != .array_backing or abs_idx >= arr.aux_u32) return false;
        idx = abs_idx;
        if (array_ics_opt) |ics| {
            if (arr.aux_u64 <= 12) ics[ic_idx] = @truncate(arr.aux_u64);
        }
    } else if (rtag == .scratch_span) {
        if (idx_reg_opt) |ireg| {
            const arena = self.rt.activeArena();
            return execScratchSpanGetEpochFull(self, arena, arena.rewind_epoch ^ @intFromPtr(arena), vals, tags, .{
                .op = @intFromEnum(Op.scratch_span_get),
                .dst = dst,
                .a = recv_reg,
                .b = ireg,
            });
        }
        return false;
    } else return false;

    const kind = arr.aux_u64;
    if (kind != 0) {
        switch (kind) {
            1 => writeDyn(vals, tags, dst, .u32, arr.bytes[idx]),
            2 => writeDyn(vals, tags, dst, .i32, @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(arr.bytes[idx])))))),
            3 => writeDyn(vals, tags, dst, .bool, if (arr.bytes[idx] != 0) 1 else 0),
            4 => writeDyn(vals, tags, dst, .i32, @as(u32, @bitCast(@as(i32, std.mem.readInt(i16, arr.bytes[idx * 2 ..][0..2], .little))))),
            5 => writeDyn(vals, tags, dst, .u32, std.mem.readInt(u16, arr.bytes[idx * 2 ..][0..2], .little)),
            6 => writeDyn(vals, tags, dst, .i32, std.mem.readInt(u32, arr.bytes[idx * 4 ..][0..4], .little)),
            7 => writeDyn(vals, tags, dst, .u32, std.mem.readInt(u32, arr.bytes[idx * 4 ..][0..4], .little)),
            8 => writeDyn(vals, tags, dst, .f32, std.mem.readInt(u32, arr.bytes[idx * 4 ..][0..4], .little)),
            9 => writeDyn(vals, tags, dst, .i64, std.mem.readInt(u64, arr.bytes[idx * 8 ..][0..8], .little)),
            10 => writeDyn(vals, tags, dst, .u64, std.mem.readInt(u64, arr.bytes[idx * 8 ..][0..8], .little)),
            11 => writeDyn(vals, tags, dst, .f64, std.mem.readInt(u64, arr.bytes[idx * 8 ..][0..8], .little)),
            12 => writeRefOrNull(vals, tags, dst, .ref, arr.edges[idx]),
            else => return false,
        }
        return true;
    }
    const raw_tag: u16 = @truncate(arr.scalars[2 * idx]);
    const tag: ValTag = if (raw_tag <= 23) @enumFromInt(@as(u8, @intCast(raw_tag))) else .@"undefined";
    if (tag.isManagedRef()) {
        writeRefKeepTag(vals, tags, dst, tag, arr.edges[idx]);
    } else {
        if (reg_file_mod.isWideVecTag(tag)) return false;
        writeDyn(vals, tags, dst, tag, arr.scalars[2 * idx + 1]);
    }
    return true;
}

inline fn writeArrayBackingElem(self: *VmInstance, arr: *gc_mod.GcObject, idx: usize, val_tag: ValTag, val_raw: u64) bool {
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
                std.mem.writeInt(u32, arr.bytes[idx * 4 ..][0..4], if (std.math.isNan(f)) types.CANON_NAN_F32 else @truncate(val_raw), .little);
            },
            9, 10 => {
                if (val_tag != .i64 and val_tag != .u64) return false;
                std.mem.writeInt(u64, arr.bytes[idx * 8 ..][0..8], val_raw, .little);
            },
            11 => {
                if (val_tag != .f64) return false;
                const d: f64 = @bitCast(val_raw);
                std.mem.writeInt(u64, arr.bytes[idx * 8 ..][0..8], if (std.math.isNan(d)) types.CANON_NAN_F64 else val_raw, .little);
            },
            12 => {
                if (!(val_tag == .@"null" or (val_tag == .ref and val_raw != 0))) return false;
                const vr = if (val_tag == .ref) ptrFromRaw(val_raw) else null;
                if (!self.rt.gc.writeEdgeFast(arr, idx, vr)) return false;
            },
            else => return false,
        }
        return true;
    }
    if (val_tag.isManagedRef()) {
        const val_ref = ptrFromRaw(val_raw);
        arr.scalars[2 * idx] = @as(u64, @intFromEnum(val_tag)) | ((if (val_ref) |c| (if (c.isCompact()) @as(u64, 0) else @as(u64, c.aux_u32)) else 0) << 32);
        arr.scalars[2 * idx + 1] = if (val_ref) |c| c.getExistingStableId() else 0;
        if (!self.rt.gc.writeEdgeFast(arr, idx, val_ref)) return false;
    } else {
        if (reg_file_mod.isWideVecTag(val_tag) and reg_file_mod.isInlineVregRaw(val_raw)) return false;
        arr.scalars[2 * idx] = @intFromEnum(val_tag);
        arr.scalars[2 * idx + 1] = val_raw;
        if (arr.edges[idx] != null and !self.rt.gc.writeEdgeFast(arr, idx, null)) return false;
    }
    return true;
}

pub fn execSpanSetFast(self: *VmInstance, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    if (tags[ins.a] != .span) return false;
    const sp = ptrFromRaw(vals[ins.a]) orelse return false;
    if (sp.isCompact() or sp.kind != .span_obj or sp.scalars.len < 2 or (sp.scalars[1] & 3) != 3) return false;
    const idx_i = rI32(vals, ins.b);
    const sp_len: u32 = @truncate(sp.scalars[0] >> 32);
    if (idx_i < 0 or @as(u32, @intCast(idx_i)) >= sp_len) return false;
    const arr = sp.edges[0] orelse return false;
    const abs_idx: u32 = @as(u32, @truncate(sp.scalars[0])) + @as(u32, @intCast(idx_i));
    if (arr.isCompact() or arr.kind != .array_backing or abs_idx >= arr.aux_u32) return false;
    return writeArrayBackingElem(self, arr, abs_idx, tags[ins.dst], vals[ins.dst]);
}

pub fn execArraySetFull(self: *VmInstance, array_ics_opt: ?[*]u8, ic_idx: u32, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    const rtag = tags[ins.a];
    if (rtag == .scratch_span) {
        const arena = self.rt.activeArena();
        return execScratchSpanSetEpochFull(self, arena, arena.rewind_epoch ^ @intFromPtr(arena), vals, tags, .{
            .op = @intFromEnum(Op.scratch_span_set),
            .dst = ins.dst,
            .a = ins.a,
            .b = ins.b,
        });
    }
    if (rtag == .span) {
        if (ptrFromRaw(vals[ins.a])) |sp| {
            if (!sp.isCompact() and sp.kind == .span_obj and sp.edges.len > 0) {
                if (sp.edges[0]) |backing| {
                    if (array_ics_opt) |ics| {
                        if (!backing.isCompact() and backing.kind == .array_backing and backing.aux_u64 <= 12) ics[ic_idx] = @truncate(backing.aux_u64);
                    }
                }
            }
        }
        return execSpanSetFast(self, vals, tags, ins);
    }
    if (rtag != .array) return false;
    const arr = ptrFromRaw(vals[ins.a]) orelse return false;
    const idx_i = rI32(vals, ins.b);
    if (arr.isCompact() or arr.kind != .array_backing or idx_i < 0 or @as(u32, @intCast(idx_i)) >= arr.aux_u32) return false;
    if (array_ics_opt) |ics| {
        if (arr.aux_u64 <= 12) ics[ic_idx] = @truncate(arr.aux_u64);
    }
    return writeArrayBackingElem(self, arr, @intCast(idx_i), tags[ins.dst], vals[ins.dst]);
}

pub fn execBitOpFast(comptime kind: u2, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) void {
    const ta = tags[ins.a];
    const tb = tags[ins.b];
    if (ta == .u64 or tb == .u64) {
        const av = vals[ins.a];
        const bv = vals[ins.b];
        writeDyn(vals, tags, ins.dst, .u64, switch (kind) { 0 => av & bv, 1 => av | bv, else => av ^ bv });
    } else if (ta == .i64 or tb == .i64) {
        const av: u64 = if (ta == .i64) vals[ins.a] else @bitCast(@as(i64, rI32(vals, ins.a)));
        const bv: u64 = if (tb == .i64) vals[ins.b] else @bitCast(@as(i64, rI32(vals, ins.b)));
        writeDyn(vals, tags, ins.dst, .i64, switch (kind) { 0 => av & bv, 1 => av | bv, else => av ^ bv });
    } else if (ta == .u32 or tb == .u32) {
        const av = rU32(vals, ins.a);
        const bv = rU32(vals, ins.b);
        writeDyn(vals, tags, ins.dst, .u32, switch (kind) { 0 => av & bv, 1 => av | bv, else => av ^ bv });
    } else {
        const av = rI32(vals, ins.a);
        const bv = rI32(vals, ins.b);
        writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(switch (kind) { 0 => av & bv, 1 => av | bv, else => av ^ bv })));
    }
}

pub fn execBitNotFast(vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) void {
    const ta = tags[ins.a];
    if (ta == .u64) {
        writeDyn(vals, tags, ins.dst, .u64, ~vals[ins.a]);
    } else if (ta == .i64) {
        writeDyn(vals, tags, ins.dst, .i64, ~vals[ins.a]);
    } else if (ta == .u32) {
        writeDyn(vals, tags, ins.dst, .u32, ~rU32(vals, ins.a));
    } else {
        writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(~rI32(vals, ins.a))));
    }
}

pub inline fn execIntWrapFast(vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) void {
    const res = types.evalIntWrapVal(tags[ins.a], vals[ins.a], ins.imm32);
    writeDyn(vals, tags, ins.dst, res.tag, res.bits);
}

pub inline fn execConvScalarFast(vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    @setFloatMode(.strict);
    if (ins.extra == regtypes.CONV_EXTRA_STATIC_I32_TO_U32) {
        const iv = rI32(vals, ins.a);
        if (iv < 0) return false;
        vals[ins.dst] = @as(u32, @bitCast(iv));
        return true;
    }
    const static_dst = (ins.extra != 0);
    const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(ins.imm32)));
    const st = tags[ins.a];
    const raw = vals[ins.a];
    switch (conv) {
        .wrap_to_i8 => { const b: u64 = @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(raw))))))); if (static_dst) vals[ins.dst] = b else writeDyn(vals, tags, ins.dst, .i32, b); },
        .wrap_to_i16 => { const b: u64 = @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(raw))))))); if (static_dst) vals[ins.dst] = b else writeDyn(vals, tags, ins.dst, .i32, b); },
        .wrap_to_i32, .bits_f32_to_i32 => { const b: u64 = @as(u32, @truncate(raw)); if (static_dst) vals[ins.dst] = b else writeDyn(vals, tags, ins.dst, .i32, b); },
        .wrap_to_u8 => { const b: u64 = @as(u8, @truncate(raw)); if (static_dst) vals[ins.dst] = b else writeDyn(vals, tags, ins.dst, .u32, b); },
        .wrap_to_u16 => { const b: u64 = @as(u16, @truncate(raw)); if (static_dst) vals[ins.dst] = b else writeDyn(vals, tags, ins.dst, .u32, b); },
        .wrap_to_u32, .bits_f32_to_u32 => { const b: u64 = @as(u32, @truncate(raw)); if (static_dst) vals[ins.dst] = b else writeDyn(vals, tags, ins.dst, .u32, b); },
        .bits_u32_to_f32, .bits_i32_to_f32 => { const b: u64 = @as(u32, @truncate(raw)); if (static_dst) vals[ins.dst] = b else writeDyn(vals, tags, ins.dst, .f32, b); },
        .checked_to_f32 => {
            const b: u64 = if (st == .f32) blk: {
                const f = rF32(vals, ins.a);
                break :blk if (std.math.isNan(f)) types.CANON_NAN_F32 else @as(u32, @bitCast(f));
            } else if (st == .i32)
                @as(u32, @bitCast(@as(f32, @floatFromInt(rI32(vals, ins.a)))))
            else if (st == .u32)
                @as(u32, @bitCast(@as(f32, @floatFromInt(rU32(vals, ins.a)))))
            else
                return false;
            if (static_dst) vals[ins.dst] = b else writeDyn(vals, tags, ins.dst, .f32, b);
        },
        .checked_to_f64 => {
            const d = rF64(vals, tags, ins.a);
            const b: u64 = if (std.math.isNan(d)) types.CANON_NAN_F64 else @bitCast(d);
            if (static_dst) vals[ins.dst] = b else writeDyn(vals, tags, ins.dst, .f64, b);
        },
        .checked_to_i32 => {
            const b: u64 = if (st == .i32)
                @as(u32, @truncate(raw))
            else if (st == .u32) blk: {
                const u = rU32(vals, ins.a);
                if (u > 2147483647) return false;
                break :blk u;
            } else if (st == .f32) blk: {
                const f = rF32(vals, ins.a);
                if (!std.math.isFinite(f)) return false;
                const t = @trunc(f);
                if (t < -2147483648.0 or t >= 2147483648.0) return false;
                break :blk @as(u32, @bitCast(@as(i32, @intFromFloat(t))));
            } else return false;
            if (static_dst) vals[ins.dst] = b else writeDyn(vals, tags, ins.dst, .i32, b);
        },
        .checked_to_u32 => {
            const b: u64 = if (st == .u32)
                @as(u32, @truncate(raw))
            else if (st == .i32) blk: {
                const iv = rI32(vals, ins.a);
                if (iv < 0) return false;
                break :blk @as(u32, @intCast(iv));
            } else return false;
            if (static_dst) vals[ins.dst] = b else writeDyn(vals, tags, ins.dst, .u32, b);
        },
        else => return false,
    }
    return true;
}

pub fn execDynArithFast(comptime kind: u2, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    const tl = tags[ins.a];
    const tr = tags[ins.b];
    if (kind == 0 and tl == .string and tr == .string) return false;
    if (tl == .u32 or tr == .u32) {
        if (tl != .f64 and tr != .f64 and tl != .f32 and tr != .f32 and tl != .u64 and tr != .u64 and tl != .i64 and tr != .i64) {
            const av = rU32(vals, ins.a);
            const bv = rU32(vals, ins.b);
            writeDyn(vals, tags, ins.dst, .u32, switch (kind) { 0 => av +% bv, 1 => av -% bv, else => av *% bv });
            return true;
        }
    }
    if (tl == .i32 and tr == .i32) {
        const av = rI32(vals, ins.a);
        const bv = rI32(vals, ins.b);
        writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(switch (kind) { 0 => av +% bv, 1 => av -% bv, else => av *% bv })));
        return true;
    }
    if (tl == .f32 and tr == .f32) {
        const av = rF32(vals, ins.a);
        const bv = rF32(vals, ins.b);
        writeDyn(vals, tags, ins.dst, .f32, switch (kind) { 0 => numeric_ops.strictAddF32(av, bv), 1 => numeric_ops.strictSubF32(av, bv), else => numeric_ops.strictMulF32(av, bv) });
        return true;
    }
    if (tl == .f64 or tr == .f64) {
        const av = rF64(vals, tags, ins.a);
        const bv = rF64(vals, tags, ins.b);
        writeDyn(vals, tags, ins.dst, .f64, switch (kind) { 0 => numeric_ops.strictAddF64(av, bv), 1 => numeric_ops.strictSubF64(av, bv), else => numeric_ops.strictMulF64(av, bv) });
        return true;
    }
    return false;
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

pub inline fn execMacroArithF32Fast(vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) void {
    @setFloatMode(.strict);
    const av = rF32(vals, ins.a);
    const bv = rF32(vals, ins.b);
    const sub: bc.MacroArithF32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
    const bits: u32 = switch (sub) {
        .madd_f32 => numeric_ops.strictAddF32(@bitCast(numeric_ops.strictMulF32(av, bv)), rF32(vals, bc.unpackMacroRegC(ins.imm32))),
        .msub_f32 => numeric_ops.strictSubF32(@bitCast(numeric_ops.strictMulF32(av, bv)), rF32(vals, bc.unpackMacroRegC(ins.imm32))),
        .nmadd_f32 => numeric_ops.strictSubF32(rF32(vals, bc.unpackMacroRegC(ins.imm32)), @bitCast(numeric_ops.strictMulF32(av, bv))),
        .lerp_f32 => blk: {
            const tv = rF32(vals, bc.unpackMacroRegC(ins.imm32));
            const diff: f32 = @bitCast(numeric_ops.strictSubF32(bv, av));
            break :blk numeric_ops.strictAddF32(av, @bitCast(numeric_ops.strictMulF32(diff, tv)));
        },
        .clamp_f32 => strictClampF32BitsFast(av, bv, rF32(vals, bc.unpackMacroRegC(ins.imm32))),
        .clamp_lerp_f32 => blk: {
            const t_clamped: f32 = @bitCast(strictClampF32BitsFast(rF32(vals, bc.unpackMacroRegC(ins.imm32)), 0.0, 1.0));
            const diff: f32 = @bitCast(numeric_ops.strictSubF32(bv, av));
            break :blk numeric_ops.strictAddF32(av, @bitCast(numeric_ops.strictMulF32(diff, t_clamped)));
        },
        .step_damp_f32 => blk: {
            const dt = rF32(vals, bc.unpackMacroRegC(ins.imm32));
            const damp = rF32(vals, bc.unpackMacroRegD(ins.imm32));
            const v_next: f32 = @bitCast(numeric_ops.strictAddF32(av, @bitCast(numeric_ops.strictMulF32(bv, dt))));
            break :blk numeric_ops.strictMulF32(v_next, damp);
        },
        .square_add_f32 => numeric_ops.strictAddF32(@bitCast(numeric_ops.strictMulF32(av, av)), @bitCast(numeric_ops.strictMulF32(bv, bv))),
    };
    if ((ins.extra & regtypes.MACRO_EXTRA_STATIC_DST) != 0) vals[ins.dst] = bits else writeDyn(vals, tags, ins.dst, .f32, bits);
}

pub inline fn execMacroArithF64Fast(vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) void {
    @setFloatMode(.strict);
    const sub: bc.MacroArithF64 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
    if ((ins.extra & regtypes.MACRO_EXTRA_STATIC_F64_ALL) != 0) {
        const av: f64 = @bitCast(vals[ins.a]);
        const bv: f64 = @bitCast(vals[ins.b]);
        switch (sub) {
            .madd_f64 => storeStrictF64(vals, ins.dst, (av * bv) + @as(f64, @bitCast(vals[bc.unpackMacroRegC(ins.imm32)]))),
            .msub_f64 => storeStrictF64(vals, ins.dst, (av * bv) - @as(f64, @bitCast(vals[bc.unpackMacroRegC(ins.imm32)]))),
            .nmadd_f64 => storeStrictF64(vals, ins.dst, @as(f64, @bitCast(vals[bc.unpackMacroRegC(ins.imm32)])) - (av * bv)),
            .lerp_f64 => storeStrictF64(vals, ins.dst, av + ((bv - av) * @as(f64, @bitCast(vals[bc.unpackMacroRegC(ins.imm32)])))),
            .clamp_f64 => vals[ins.dst] = strictClampF64BitsFast(av, bv, @bitCast(vals[bc.unpackMacroRegC(ins.imm32)])),
            .square_add_f64 => storeStrictF64(vals, ins.dst, (av * av) + (bv * bv)),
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
            const res: u64 = @bitCast((readI64(vals, tags, ins.a) *% readI64(vals, tags, ins.b)) +% readI64(vals, tags, bc.unpackMacroRegC(ins.imm32)));
            if ((ins.extra & regtypes.MACRO_EXTRA_STATIC_DST) != 0) vals[ins.dst] = res else writeDyn(vals, tags, ins.dst, .i64, res);
            return;
        },
        .add_imm_i64 => {
            const av64: i64 = if (tags[ins.a] == .i64 or tags[ins.a] == .u64) @bitCast(vals[ins.a]) else if (tags[ins.a] == .u32) @intCast(rU32(vals, ins.a)) else @intCast(rI32(vals, ins.a));
            const res: u64 = @bitCast(av64 +% @as(i64, bc.unpackMacroImm29(ins.imm32)));
            if ((ins.extra & regtypes.MACRO_EXTRA_STATIC_DST) != 0) vals[ins.dst] = res else writeDyn(vals, tags, ins.dst, .i64, res);
            return;
        },
        else => {},
    }
    const av = rF64(vals, tags, ins.a);
    const bv = rF64(vals, tags, ins.b);
    const bits: u64 = switch (sub) {
        .madd_f64 => numeric_ops.strictAddF64(@bitCast(numeric_ops.strictMulF64(av, bv)), rF64(vals, tags, bc.unpackMacroRegC(ins.imm32))),
        .msub_f64 => numeric_ops.strictSubF64(@bitCast(numeric_ops.strictMulF64(av, bv)), rF64(vals, tags, bc.unpackMacroRegC(ins.imm32))),
        .nmadd_f64 => numeric_ops.strictSubF64(rF64(vals, tags, bc.unpackMacroRegC(ins.imm32)), @bitCast(numeric_ops.strictMulF64(av, bv))),
        .lerp_f64 => blk: {
            const tv = rF64(vals, tags, bc.unpackMacroRegC(ins.imm32));
            const diff: f64 = @bitCast(numeric_ops.strictSubF64(bv, av));
            break :blk numeric_ops.strictAddF64(av, @bitCast(numeric_ops.strictMulF64(diff, tv)));
        },
        .clamp_f64 => strictClampF64BitsFast(av, bv, rF64(vals, tags, bc.unpackMacroRegC(ins.imm32))),
        .square_add_f64 => numeric_ops.strictAddF64(@bitCast(numeric_ops.strictMulF64(av, av)), @bitCast(numeric_ops.strictMulF64(bv, bv))),
        .madd_i64, .add_imm_i64 => unreachable,
    };
    if ((ins.extra & regtypes.MACRO_EXTRA_STATIC_DST) != 0) vals[ins.dst] = bits else writeDyn(vals, tags, ins.dst, .f64, bits);
}

pub fn execMacroVecMathFast(vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    @setFloatMode(.strict);
    const sub: bc.MacroVecMath = @enumFromInt(bc.unpackMacroSub(ins.imm32));
    switch (sub) {
        .vec2_dot_regs => {
            const p0: f32 = @bitCast(numeric_ops.strictMulF32(rF32(vals, ins.a), rF32(vals, ins.b)));
            const p1: f32 = @bitCast(numeric_ops.strictMulF32(rF32(vals, ins.a + 1), rF32(vals, ins.b + 1)));
            writeDyn(vals, tags, ins.dst, .f32, numeric_ops.strictAddF32(p0, p1));
        },
        .vec3_dot_regs => {
            const p0: f32 = @bitCast(numeric_ops.strictMulF32(rF32(vals, ins.a), rF32(vals, ins.b)));
            const p1: f32 = @bitCast(numeric_ops.strictMulF32(rF32(vals, ins.a + 1), rF32(vals, ins.b + 1)));
            const p2: f32 = @bitCast(numeric_ops.strictMulF32(rF32(vals, ins.a + 2), rF32(vals, ins.b + 2)));
            const p01: f32 = @bitCast(numeric_ops.strictAddF32(p0, p1));
            writeDyn(vals, tags, ins.dst, .f32, numeric_ops.strictAddF32(p01, p2));
        },
        .vec2_madd_regs => {
            const s = rF32(vals, bc.unpackMacroRegC(ins.imm32));
            writeDyn(vals, tags, ins.dst, .f32, numeric_ops.strictAddF32(rF32(vals, ins.a), @bitCast(numeric_ops.strictMulF32(rF32(vals, ins.b), s))));
            writeDyn(vals, tags, ins.dst + 1, .f32, numeric_ops.strictAddF32(rF32(vals, ins.a + 1), @bitCast(numeric_ops.strictMulF32(rF32(vals, ins.b + 1), s))));
        },
        .vec3_madd_regs => {
            const s = rF32(vals, bc.unpackMacroRegC(ins.imm32));
            writeDyn(vals, tags, ins.dst, .f32, numeric_ops.strictAddF32(rF32(vals, ins.a), @bitCast(numeric_ops.strictMulF32(rF32(vals, ins.b), s))));
            writeDyn(vals, tags, ins.dst + 1, .f32, numeric_ops.strictAddF32(rF32(vals, ins.a + 1), @bitCast(numeric_ops.strictMulF32(rF32(vals, ins.b + 1), s))));
            writeDyn(vals, tags, ins.dst + 2, .f32, numeric_ops.strictAddF32(rF32(vals, ins.a + 2), @bitCast(numeric_ops.strictMulF32(rF32(vals, ins.b + 2), s))));
        },
        .vec2_dist_sq_regs => {
            const dx: f32 = @bitCast(numeric_ops.strictSubF32(rF32(vals, ins.a), rF32(vals, ins.b)));
            const dy: f32 = @bitCast(numeric_ops.strictSubF32(rF32(vals, ins.a + 1), rF32(vals, ins.b + 1)));
            writeDyn(vals, tags, ins.dst, .f32, numeric_ops.strictAddF32(@bitCast(numeric_ops.strictMulF32(dx, dx)), @bitCast(numeric_ops.strictMulF32(dy, dy))));
        },
        .vec3_dist_sq_regs => {
            const dx: f32 = @bitCast(numeric_ops.strictSubF32(rF32(vals, ins.a), rF32(vals, ins.b)));
            const dy: f32 = @bitCast(numeric_ops.strictSubF32(rF32(vals, ins.a + 1), rF32(vals, ins.b + 1)));
            const dz: f32 = @bitCast(numeric_ops.strictSubF32(rF32(vals, ins.a + 2), rF32(vals, ins.b + 2)));
            const dxy: f32 = @bitCast(numeric_ops.strictAddF32(@bitCast(numeric_ops.strictMulF32(dx, dx)), @bitCast(numeric_ops.strictMulF32(dy, dy))));
            writeDyn(vals, tags, ins.dst, .f32, numeric_ops.strictAddF32(dxy, @bitCast(numeric_ops.strictMulF32(dz, dz))));
        },
        .vec2_val_dot => {
            if (tags[ins.a] != .vec2f or tags[ins.b] != .vec2f) return false;
            const va = rt_mod.vec_math.unpackVec2f(vals[ins.a]);
            const vb = rt_mod.vec_math.unpackVec2f(vals[ins.b]);
            const bits = numeric_ops.strictAddF32(@bitCast(numeric_ops.strictMulF32(va.x, vb.x)), @bitCast(numeric_ops.strictMulF32(va.y, vb.y)));
            if (ins.extra != 0) vals[ins.dst] = bits else writeDyn(vals, tags, ins.dst, .f32, bits);
        },
        .vec2_val_madd => {
            if (tags[ins.a] != .vec2f or tags[ins.b] != .vec2f) return false;
            const va = rt_mod.vec_math.unpackVec2f(vals[ins.a]);
            const vb = rt_mod.vec_math.unpackVec2f(vals[ins.b]);
            const s = rF32(vals, bc.unpackMacroRegC(ins.imm32));
            const rx: f32 = @bitCast(numeric_ops.strictAddF32(va.x, @bitCast(numeric_ops.strictMulF32(vb.x, s))));
            const ry: f32 = @bitCast(numeric_ops.strictAddF32(va.y, @bitCast(numeric_ops.strictMulF32(vb.y, s))));
            const bits = rt_mod.vec_math.packVec2f(.{ .x = rx, .y = ry });
            if (ins.extra != 0) vals[ins.dst] = bits else writeDyn(vals, tags, ins.dst, .vec2f, bits);
        },
    }
    return true;
}

inline fn readObjScalarFast(active_mod: *const bc.VerifiedModule, base_mod: *const bc.VerifiedModule, obj: *gc_mod.GcObject, fidx: usize) ?TypedVal {
    if (obj.isCompact()) {
        if (!obj.isCompact8()) return null;
        const desc = dispatch_objects.findCompactClassDescWithFallback(active_mod, base_mod, obj) orelse return null;
        if (fidx >= desc.fields.len) return TypedVal.undef();
        const fm = desc.fields[fidx];
        if (fm.is_edge != 0) return null;
        const p: [*]align(8) const u64 = @ptrCast(@alignCast(obj));
        return .{ .tag = fm.static_tag, .payload = p[fm.word_offset] };
    }
    if (1 + 2 * fidx + 1 >= obj.scalars.len) return TypedVal.undef();
    const sp: [*]const u64 = if (obj.kind == .class_instance) objFixedScalarsConst(obj) else obj.scalars.ptr;
    const raw_tag: u8 = @truncate(sp[1 + 2 * fidx]);
    const tag: ValTag = if (raw_tag <= 23) @enumFromInt(raw_tag) else .@"undefined";
    if (tag.isManagedRef()) return null;
    return .{ .tag = tag, .payload = sp[1 + 2 * fidx + 1] };
}

pub fn execMacroFieldIcFast(self: *VmInstance, mod: *const bc.VerifiedModule, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    if (!isManagedRefTagFast(tags[ins.a])) return false;
    const obj = ptrFromRaw(vals[ins.a]) orelse return false;
    if (obj.isCompact() and !obj.isCompact8()) return false;
    const sub: bc.MacroFieldIc = @enumFromInt(bc.unpackMacroSub(ins.imm32));
    switch (sub) {
        .field_get_i32_add => {
            const f0 = readObjScalarFast(mod, self.mod, obj, bc.unpackMacroRegC(ins.imm32)) orelse return false;
            writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(f0.asI32() +% rI32(vals, ins.b))));
        },
        .field_get_f32_add => {
            const f0 = readObjScalarFast(mod, self.mod, obj, bc.unpackMacroRegC(ins.imm32)) orelse return false;
            writeDyn(vals, tags, ins.dst, .f32, numeric_ops.strictAddF32(f0.asF32(), rF32(vals, ins.b)));
        },
        .field_get_f64_add => {
            const f0 = readObjScalarFast(mod, self.mod, obj, bc.unpackMacroRegC(ins.imm32)) orelse return false;
            writeDyn(vals, tags, ins.dst, .f64, numeric_ops.strictAddF64(f0.asF64(), rF64(vals, tags, ins.b)));
        },
        .field_add_i32_store => {
            const fidx: usize = bc.unpackMacroRegC(ins.imm32);
            const f0 = readObjScalarFast(mod, self.mod, obj, fidx) orelse return false;
            const next_v = f0.asI32() +% rI32(vals, ins.b);
            if (obj.isCompact8()) {
                const desc = dispatch_objects.findCompactClassDescWithFallback(mod, self.mod, obj) orelse return false;
                if (fidx >= desc.fields.len) return false;
                const fm = desc.fields[fidx];
                if (fm.is_edge != 0 or fm.static_tag != .i32) return false;
                const p: [*]align(8) u64 = @ptrCast(@alignCast(obj));
                p[fm.word_offset] = @as(u32, @bitCast(next_v));
            } else {
                if (1 + 2 * fidx + 1 >= obj.scalars.len) return false;
                const sp: [*]u64 = if (obj.kind == .class_instance) objFixedScalarsMut(obj) else obj.scalars.ptr;
                sp[1 + 2 * fidx] = @intFromEnum(ValTag.i32);
                sp[1 + 2 * fidx + 1] = @as(u32, @bitCast(next_v));
                if (fidx < obj.edges.len and obj.edges.ptr[fidx] != null) {
                    if (!canWriteEdgeLeaf(&self.rt.gc, obj, fidx, null)) return false;
                    obj.edges.ptr[fidx] = null;
                }
            }
            if (ins.dst != 0xFFFF) writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(next_v)));
        },
        .field_add_f32_store => {
            const fidx: usize = bc.unpackMacroRegC(ins.imm32);
            const f0 = readObjScalarFast(mod, self.mod, obj, fidx) orelse return false;
            const next_bits = numeric_ops.strictAddF32(f0.asF32(), rF32(vals, ins.b));
            if (obj.isCompact8()) {
                const desc = dispatch_objects.findCompactClassDescWithFallback(mod, self.mod, obj) orelse return false;
                if (fidx >= desc.fields.len) return false;
                const fm = desc.fields[fidx];
                if (fm.is_edge != 0 or fm.static_tag != .f32) return false;
                const p: [*]align(8) u64 = @ptrCast(@alignCast(obj));
                p[fm.word_offset] = next_bits;
            } else {
                if (1 + 2 * fidx + 1 >= obj.scalars.len) return false;
                const sp: [*]u64 = if (obj.kind == .class_instance) objFixedScalarsMut(obj) else obj.scalars.ptr;
                sp[1 + 2 * fidx] = @intFromEnum(ValTag.f32);
                sp[1 + 2 * fidx + 1] = next_bits;
                if (fidx < obj.edges.len and obj.edges.ptr[fidx] != null) {
                    if (!canWriteEdgeLeaf(&self.rt.gc, obj, fidx, null)) return false;
                    obj.edges.ptr[fidx] = null;
                }
            }
            if (ins.dst != 0xFFFF) writeDyn(vals, tags, ins.dst, .f32, next_bits);
        },
        .field_get2_add_i32 => {
            const f0 = readObjScalarFast(mod, self.mod, obj, ins.b) orelse return false;
            const f1 = readObjScalarFast(mod, self.mod, obj, bc.unpackMacroRegC(ins.imm32)) orelse return false;
            writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(f0.asI32() +% f1.asI32())));
        },
        .field_get2_madd_f32 => {
            const f0 = readObjScalarFast(mod, self.mod, obj, ins.b) orelse return false;
            const f1 = readObjScalarFast(mod, self.mod, obj, bc.unpackMacroRegC(ins.imm32)) orelse return false;
            const mul_v = rF32(vals, bc.unpackMacroRegD(ins.imm32));
            writeDyn(vals, tags, ins.dst, .f32, numeric_ops.strictAddF32(@bitCast(numeric_ops.strictMulF32(f0.asF32(), mul_v)), f1.asF32()));
        },
        .field_get_mul_add_i32 => {
            const f0 = readObjScalarFast(mod, self.mod, obj, bc.unpackMacroRegC(ins.imm32)) orelse return false;
            const f1 = readObjScalarFast(mod, self.mod, obj, bc.unpackMacroRegD(ins.imm32)) orelse return false;
            writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast((f0.asI32() *% rI32(vals, ins.b)) +% f1.asI32())));
        },
    }
    return true;
}

inline fn readMacroContainerScalarFast(self: *VmInstance, vals: [*]u64, tags: [*]ValTag, recv_reg: u16, idx_i: i64) ?TypedVal {
    if (idx_i < 0 or idx_i > 0x7FFF_FFFF) return null;
    const idx_u32: u32 = @intCast(idx_i);
    const rtag = tags[recv_reg];
    if (rtag == .array) {
        const arr = ptrFromRaw(vals[recv_reg]) orelse return null;
        if (arr.isCompact() or arr.kind != .array_backing or idx_u32 >= arr.aux_u32) return null;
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
        const sp = ptrFromRaw(vals[recv_reg]) orelse return null;
        if (sp.isCompact() or sp.kind != .span_obj or sp.scalars.len < 2 or (sp.scalars[1] & 1) == 0) return null;
        const sp_len: u32 = @truncate(sp.scalars[0] >> 32);
        if (idx_u32 >= sp_len) return null;
        const arr = sp.edges[0] orelse return null;
        const abs_idx: usize = @as(u32, @truncate(sp.scalars[0])) + idx_u32;
        if (arr.isCompact() or arr.kind != .array_backing or abs_idx >= arr.aux_u32) return null;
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
        const view = resolveScratchCached(self, self.rt.activeArena(), vals[recv_reg]) orelse return null;
        if (idx_u32 >= view.len) return null;
        const i: usize = idx_u32;
        const values = rt_mod.values;
        return switch (view.elem_kind) {
            values.SCRATCH_ELEM_I32 => .{ .tag = .i32, .payload = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little) },
            values.SCRATCH_ELEM_U32 => .{ .tag = .u32, .payload = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little) },
            values.SCRATCH_ELEM_F32 => .{ .tag = .f32, .payload = std.mem.readInt(u32, (view.ptr + i * 4)[0..4], .little) },
            values.SCRATCH_ELEM_F64 => .{ .tag = .f64, .payload = std.mem.readInt(u64, (view.ptr + i * 8)[0..8], .little) },
            values.SCRATCH_ELEM_U8 => .{ .tag = .u32, .payload = view.ptr[i] },
            else => blk: {
                const tv = self.rt.activeArena().scratchHandleGet(vals[recv_reg], idx_u32) catch break :blk null;
                break :blk TypedVal.fromTsfgVal(tv);
            },
        };
    }
    return null;
}

pub fn execMacroArraySpanFast(self: *VmInstance, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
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
            const elem = readMacroContainerScalarFast(self, vals, tags, ins.a, readIdxI64(vals, tags, ins.b)) orelse return false;
            writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(rI32(vals, bc.unpackMacroRegC(ins.imm32)) +% elem.asI32())));
        },
        .arr_get_add_f32 => {
            const elem = readMacroContainerScalarFast(self, vals, tags, ins.a, readIdxI64(vals, tags, ins.b)) orelse return false;
            writeDyn(vals, tags, ins.dst, .f32, numeric_ops.strictAddF32(rF32(vals, bc.unpackMacroRegC(ins.imm32)), elem.asF32()));
        },
        .arr_get_add_f64 => {
            const elem = readMacroContainerScalarFast(self, vals, tags, ins.a, readIdxI64(vals, tags, ins.b)) orelse return false;
            writeDyn(vals, tags, ins.dst, .f64, numeric_ops.strictAddF64(rF64(vals, tags, bc.unpackMacroRegC(ins.imm32)), elem.asF64()));
        },
        .arr_get_madd_f32 => {
            const elem = readMacroContainerScalarFast(self, vals, tags, ins.a, readIdxI64(vals, tags, ins.b)) orelse return false;
            const acc = rF32(vals, bc.unpackMacroRegC(ins.imm32));
            const w = rF32(vals, bc.unpackMacroRegD(ins.imm32));
            writeDyn(vals, tags, ins.dst, .f32, numeric_ops.strictAddF32(acc, @bitCast(numeric_ops.strictMulF32(elem.asF32(), w))));
        },
        .arr_get_madd_i32 => {
            const elem = readMacroContainerScalarFast(self, vals, tags, ins.a, readIdxI64(vals, tags, ins.b)) orelse return false;
            const acc = rI32(vals, bc.unpackMacroRegC(ins.imm32));
            const w = rI32(vals, bc.unpackMacroRegD(ins.imm32));
            writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(acc +% (elem.asI32() *% w))));
        },
        .arr_add_store_i32 => {
            const idx_i = readIdxI64(vals, tags, ins.b);
            const old_elem = readMacroContainerScalarFast(self, vals, tags, ins.a, idx_i) orelse return false;
            const next_v = old_elem.asI32() +% rI32(vals, bc.unpackMacroRegC(ins.imm32));
            const next_bits: u64 = @as(u32, @bitCast(next_v));
            const idx_u32: u32 = @intCast(idx_i);
            const rtag = tags[ins.a];
            if (rtag == .array) {
                const arr = ptrFromRaw(vals[ins.a]) orelse return false;
                if (arr.isCompact() or arr.kind != .array_backing or arr.aux_u32_2 > 0 or idx_u32 >= arr.aux_u32) return false;
                if (!writeArrayBackingElem(self, arr, idx_u32, .i32, next_bits)) return false;
            } else if (rtag == .span) {
                const sp = ptrFromRaw(vals[ins.a]) orelse return false;
                if (sp.isCompact() or sp.kind != .span_obj or sp.scalars.len < 2 or (sp.scalars[1] & 3) != 3) return false;
                const sp_len: u32 = @truncate(sp.scalars[0] >> 32);
                if (idx_u32 >= sp_len) return false;
                const arr = sp.edges[0] orelse return false;
                const abs_idx: usize = @as(u32, @truncate(sp.scalars[0])) + idx_u32;
                if (arr.isCompact() or arr.kind != .array_backing or abs_idx >= arr.aux_u32) return false;
                if (!writeArrayBackingElem(self, arr, abs_idx, .i32, next_bits)) return false;
            } else if (rtag == .scratch_span) {
                self.rt.activeArena().scratchHandleSet(vals[ins.a], idx_u32, rt_mod.TsfgVal.fromI32(next_v)) catch return false;
            } else return false;
            if (ins.dst != 0xFFFF) writeDyn(vals, tags, ins.dst, .i32, next_bits);
        },
        .arr_get_const_add_i32 => {
            const elem = readMacroContainerScalarFast(self, vals, tags, ins.a, bc.unpackMacroImm29(ins.imm32)) orelse return false;
            writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(rI32(vals, ins.b) +% elem.asI32())));
        },
        .arr_get_const_add_f32 => {
            const elem = readMacroContainerScalarFast(self, vals, tags, ins.a, bc.unpackMacroImm29(ins.imm32)) orelse return false;
            writeDyn(vals, tags, ins.dst, .f32, numeric_ops.strictAddF32(rF32(vals, ins.b), elem.asF32()));
        },
    }
    return true;
}

pub fn execMapGetFast(gc: *const gc_mod.GenGc, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    if (tags[ins.a] != .map) return false;
    const m = ptrFromRaw(vals[ins.a]) orelse return false;
    if (m.isCompact() or m.kind != .map_obj) return false;
    const ktag = tags[ins.b];
    const tv: rt_mod.TsfgVal = if (ktag == .i32)
        (rt_mod.R06Runtime.mapGetI32(m, rI32(vals, ins.b)) catch return false)
    else if (ktag != .string and ktag.isManagedRef())
        (rt_mod.collection_ops.mapGetRefGc(gc, m, @intFromEnum(ktag), ptrFromRaw(vals[ins.b])) catch return false)
    else
        (rt_mod.collection_ops.mapGetGc(gc, m, toTypedInline(vals, tags, ins.b).toTsfgVal()) catch return false);
    const rtv = TypedVal.fromTsfgVal(tv);
    if (rtv.tag.isManagedRef()) {
        writeRefKeepTag(vals, tags, ins.dst, rtv.tag, rtv.obj_ptr);
    } else {
        if (reg_file_mod.isWideVecTag(rtv.tag)) return false;
        writeDyn(vals, tags, ins.dst, rtv.tag, rtv.payload);
    }
    return true;
}

pub fn execMapHasFast(gc: *const gc_mod.GenGc, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    if (tags[ins.a] != .map) return false;
    const m = ptrFromRaw(vals[ins.a]) orelse return false;
    if (m.isCompact() or m.kind != .map_obj) return false;
    const ktag = tags[ins.b];
    const found: bool = if (ktag == .i32)
        (rt_mod.R06Runtime.mapHasI32(m, rI32(vals, ins.b)) catch return false)
    else if (ktag != .string and ktag.isManagedRef())
        (rt_mod.collection_ops.mapHasRefGc(gc, m, @intFromEnum(ktag), ptrFromRaw(vals[ins.b])) catch return false)
    else
        (rt_mod.collection_ops.mapHasGc(gc, m, toTypedInline(vals, tags, ins.b).toTsfgVal()) catch return false);
    writeDyn(vals, tags, ins.dst, .bool, if (found) 1 else 0);
    return true;
}

pub fn execSetHasFast(gc: *const gc_mod.GenGc, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    if (tags[ins.a] != .set) return false;
    const s = ptrFromRaw(vals[ins.a]) orelse return false;
    if (s.isCompact() or s.kind != .set_obj) return false;
    const ktag = tags[ins.b];
    const found: bool = if (ktag == .i32)
        (rt_mod.R06Runtime.setHasI32(s, rI32(vals, ins.b)) catch return false)
    else if (ktag != .string and ktag.isManagedRef())
        (rt_mod.collection_ops.setHasRefGc(gc, s, @intFromEnum(ktag), ptrFromRaw(vals[ins.b])) catch return false)
    else
        (rt_mod.collection_ops.setHasGc(gc, s, toTypedInline(vals, tags, ins.b).toTsfgVal()) catch return false);
    writeDyn(vals, tags, ins.dst, .bool, if (found) 1 else 0);
    return true;
}

/// Genuine nursery fast path for `Op.str_concat` (eliminates `VM_COLD_DISPATCH_FALLBACK` on strings).
pub fn execStrConcatFast(self: *VmInstance, vals: [*]u64, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    if (cur_pure or !cur_mask.isSet(ins.dst) or self.limits.gc_stress_interval != 0 or self.rt.gc.gc_stress_mode) return false;
    if (tags[ins.a] != .string or tags[ins.b] != .string) return false;
    const sa = ptrFromRaw(vals[ins.a]) orelse return false;
    const sb = ptrFromRaw(vals[ins.b]) orelse return false;
    if (sa.isCompact() or sb.isCompact() or sa.kind != .string_obj or sb.kind != .string_obj) return false;
    if ((sa.bytes.len == sa.aux_u32 or sa.aux_u32_2 == 1) and (sb.bytes.len == sb.aux_u32 or sb.aux_u32_2 == 1)) {
        const out_len = sa.bytes.len + sb.bytes.len;
        if (self.rt.gc.allocNurseryFullFast(0, .string_obj, 0, 0, out_len)) |out_obj| {
            if (sa.bytes.len > 0) @memcpy(out_obj.bytes[0..sa.bytes.len], sa.bytes);
            if (sb.bytes.len > 0) @memcpy(out_obj.bytes[sa.bytes.len..], sb.bytes);
            out_obj.aux_u32 = sa.aux_u32 + sb.aux_u32;
            out_obj.aux_u32_2 = 1;
            out_obj.aux_u64 = rt_mod.values.hashBytes64(out_obj.bytes);
            self.alloc_counter += 1;
            vals[ins.dst] = @intFromPtr(out_obj);
            tags[ins.dst] = .string;
            return true;
        }
    }
    var a_slot: ?*gc_mod.GcObject = sa;
    var b_slot: ?*gc_mod.GcObject = sb;
    const merged = self.rt.stringConcat(&a_slot, &b_slot) catch return false;
    self.alloc_counter += 1;
    vals[ins.dst] = @intFromPtr(merged);
    tags[ins.dst] = .string;
    return true;
}

/// Genuine nursery fast path for `Op.str_slice` (eliminates `VM_COLD_DISPATCH_FALLBACK` on JSON/string slicing).
pub fn execStrSliceFast(self: *VmInstance, vals: [*]u64, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    if (cur_pure or !cur_mask.isSet(ins.dst) or self.limits.gc_stress_interval != 0 or self.rt.gc.gc_stress_mode or ins.imm32 < 0) return false;
    if (tags[ins.a] != .string) return false;
    const s0 = ptrFromRaw(vals[ins.a]) orelse return false;
    if (s0.isCompact() or s0.kind != .string_obj) return false;
    const st_i = rI32(vals, ins.b);
    const en_i = rI32(vals, @intCast(ins.imm32));
    if (s0.bytes.len == s0.aux_u32) {
        const len_i: i32 = @intCast(s0.aux_u32);
        var st = st_i;
        var en = en_i;
        if (st < 0) st = @max(len_i + st, 0);
        if (st > len_i) st = len_i;
        if (en < 0) en = @max(len_i + en, 0);
        if (en > len_i) en = len_i;
        if (en < st) en = st;
        const st_u: u32 = @intCast(st);
        const en_u: u32 = @intCast(en);
        const slice_len: u32 = en_u - st_u;
        if (self.rt.gc.allocNurseryFullFast(0, .string_obj, 0, 0, slice_len)) |out_obj| {
            if (slice_len > 0) @memcpy(out_obj.bytes, s0.bytes[st_u..en_u]);
            out_obj.aux_u32 = slice_len;
            out_obj.aux_u64 = rt_mod.values.hashBytes64(out_obj.bytes);
            self.alloc_counter += 1;
            vals[ins.dst] = @intFromPtr(out_obj);
            tags[ins.dst] = .string;
            return true;
        }
    }
    var s_slot: ?*gc_mod.GcObject = s0;
    const sliced = self.rt.stringSlice(&s_slot, st_i, en_i) catch return false;
    self.alloc_counter += 1;
    vals[ins.dst] = @intFromPtr(sliced);
    tags[ins.dst] = .string;
    return true;
}

/// Genuine nursery bump fast path for `Op.env_new` (eliminates `VM_COLD_DISPATCH_FALLBACK` on lexical scopes).
pub fn execEnvNewFast(self: *VmInstance, vals: [*]u64, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    if (cur_pure or !cur_mask.isSet(ins.dst) or self.limits.gc_stress_interval != 0 or self.rt.gc.gc_stress_mode) return false;
    const parent: ?*gc_mod.GcObject = if (ins.b == 0xFFFF) null else (if (tags[ins.b].isManagedRef()) ptrFromRaw(vals[ins.b]) else null);
    const n: usize = ins.a;
    if (self.rt.gc.allocNurseryFullFast(0, .closure_env, n * 2, 1 + n, 0)) |env| {
        env.aux_u32 = ins.a;
        if (parent != null and !self.rt.gc.writeEdgeFast(env, 0, parent)) return false;
        self.alloc_counter += 1;
        vals[ins.dst] = @intFromPtr(env);
        tags[ins.dst] = .ref;
        return true;
    }
    var p_slot: ?*gc_mod.GcObject = parent;
    const env = self.rt.allocEnv(ins.a, &p_slot) catch return false;
    self.alloc_counter += 1;
    vals[ins.dst] = @intFromPtr(env);
    tags[ins.dst] = .ref;
    return true;
}

/// Inline fast path for `macro_arith_i32` / `OP_MACRO_ARITH_I32_SS` (returns `null` on invalid shift count trap).
pub inline fn evalMacroArithI32Fast(vals: [*]u64, ins: Inst8) ?i32 {
    const av = rI32(vals, ins.a);
    const bv = rI32(vals, ins.b);
    return switch (@as(bc.MacroArithI32, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
        .madd_i32 => (av *% bv) +% rI32(vals, bc.unpackMacroRegC(ins.imm32)),
        .msub_i32 => (av *% bv) -% rI32(vals, bc.unpackMacroRegC(ins.imm32)),
        .add_mul_imm_i32 => (av +% bv) *% bc.unpackMacroImm29(ins.imm32),
        .mul_add_imm_i32 => (av *% bv) +% bc.unpackMacroImm29(ins.imm32),
        .scale_add_i32 => (av *% bc.unpackMacroImm29(ins.imm32)) +% bv,
        .scale_sub_i32 => (av *% bc.unpackMacroImm29(ins.imm32)) -% bv,
        .shl_add_i32 => if (bv < 0 or bv >= 32) null else (av << @as(u5, @intCast(bv))) +% rI32(vals, bc.unpackMacroRegC(ins.imm32)),
        .clamp_i32 => blk: {
            const hi = rI32(vals, bc.unpackMacroRegC(ins.imm32));
            const lo_c = if (av < bv) bv else av;
            break :blk if (lo_c > hi) hi else lo_c;
        },
    };
}

inline fn stepI32(ak: ArithKind, l: i32, r: i32) i32 {
    return switch (ak) { .add_i32 => l +% r, .sub_i32 => l -% r, else => l *% r };
}
inline fn stepF32Raw(ak: ArithKind, l: f32, r: f32) f32 {
    @setFloatMode(.strict);
    return switch (ak) { .add_f32 => l + r, .sub_f32 => l - r, else => l * r };
}
inline fn stepF64Raw(ak: ArithKind, l: f64, r: f64) f64 {
    @setFloatMode(.strict);
    return switch (ak) { .add_f64 => l + r, .sub_f64 => l - r, else => l * r };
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

pub inline fn storeSuperArith2SS(vals: [*]u64, ins: PredecodedInst) void {
    @setFloatMode(.strict);
    const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xF)));
    const ak1: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 4) & 0xF)));
    const lhs_is_t0 = ((ins.extra >> 8) & 1) != 0;
    const both_t0 = ((ins.extra >> 9) & 1) != 0;
    const z_reg: usize = @intCast(ins.imm32);
    switch (ak0) {
        .add_i32, .sub_i32, .mul_i32 => {
            const v0 = stepI32(ak0, rI32(vals, ins.a), rI32(vals, ins.b));
            const v1 = if (both_t0) stepI32(ak1, v0, v0) else if (lhs_is_t0) stepI32(ak1, v0, rI32(vals, z_reg)) else stepI32(ak1, rI32(vals, z_reg), v0);
            vals[ins.dst] = @as(u32, @bitCast(v1));
        },
        .add_f32, .sub_f32, .mul_f32 => {
            const v0 = stepF32Raw(ak0, rF32(vals, ins.a), rF32(vals, ins.b));
            const v1 = if (both_t0) stepF32Raw(ak1, v0, v0) else if (lhs_is_t0) stepF32Raw(ak1, v0, rF32(vals, z_reg)) else stepF32Raw(ak1, rF32(vals, z_reg), v0);
            storeStrictF32(vals, ins.dst, v1);
        },
        .add_f64, .sub_f64, .mul_f64 => {
            const v0 = stepF64Raw(ak0, @bitCast(vals[ins.a]), @bitCast(vals[ins.b]));
            const v1 = if (both_t0) stepF64Raw(ak1, v0, v0) else if (lhs_is_t0) stepF64Raw(ak1, v0, @bitCast(vals[z_reg])) else stepF64Raw(ak1, @bitCast(vals[z_reg]), v0);
            storeStrictF64(vals, ins.dst, v1);
        },
    }
}

pub inline fn execScratchSpanSetExtraMru(fs: *dispatch_fast.LoopFrameState, vals: [*]u64, tags: [*]ValTag, s16: PredecodedInst) bool {
    @setRuntimeSafety(false);
    const values = rt_mod.values;
    if (s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT) {
        if (tags[s16.a] != .scratch_span) return false;
        const itag = tags[s16.b];
        if (itag != .i32 and itag != .u32) return false;
        const idx_i = rI32(vals, s16.b);
        if (itag == .i32 and idx_i < 0) return false;
        const idx: u32 = @bitCast(idx_i);
        const view = resolveScratchMruOrCache(fs, vals[s16.a]) orelse return false;
        if (view.is_mut == 0 or idx >= view.len) return false;
        const i: usize = idx;
        const raw32: u32 = @bitCast(s16.imm32);
        switch (view.elem_kind) {
            values.SCRATCH_ELEM_U8, values.SCRATCH_ELEM_I8 => { view.ptr[i] = @truncate(raw32); return true; },
            values.SCRATCH_ELEM_I32, values.SCRATCH_ELEM_U32 => { std.mem.writeInt(u32, (view.ptr + i * 4)[0..4], raw32, .little); return true; },
            values.SCRATCH_ELEM_I16, values.SCRATCH_ELEM_U16 => { std.mem.writeInt(u16, (view.ptr + i * 2)[0..2], @truncate(raw32), .little); return true; },
            else => return false,
        }
    }
    if (s16.extra == super_mod.SCRATCH_SET_EXTRA_COPY_SPAN) {
        const src_span_reg = s16.dst;
        const src_idx_reg: u16 = @intCast(s16.imm32);
        if (tags[src_span_reg] != .scratch_span or tags[s16.a] != .scratch_span) return false;
        const sitag = tags[src_idx_reg];
        const ditag = tags[s16.b];
        if ((sitag != .i32 and sitag != .u32) or (ditag != .i32 and ditag != .u32)) return false;
        const sidx_i = rI32(vals, src_idx_reg);
        const didx_i = rI32(vals, s16.b);
        if ((sitag == .i32 and sidx_i < 0) or (ditag == .i32 and didx_i < 0)) return false;
        const sidx: u32 = @bitCast(sidx_i);
        const didx: u32 = @bitCast(didx_i);
        const sh = vals[src_span_reg];
        const dh = vals[s16.a];
        const sview = resolveScratchMruOrCache(fs, sh) orelse return false;
        if (sidx >= sview.len) return false;
        const dview = if (dh == sh) sview else (resolveScratchMruOrCache(fs, dh) orelse return false);
        if (dview.is_mut == 0 or didx >= dview.len or sview.elem_kind != dview.elem_kind) return false;
        const si: usize = sidx;
        const di: usize = didx;
        switch (dview.elem_kind) {
            values.SCRATCH_ELEM_I32, values.SCRATCH_ELEM_U32, values.SCRATCH_ELEM_F32 => {
                std.mem.writeInt(u32, (dview.ptr + di * 4)[0..4], std.mem.readInt(u32, (sview.ptr + si * 4)[0..4], .little), .little);
                return true;
            },
            values.SCRATCH_ELEM_U8, values.SCRATCH_ELEM_I8, values.SCRATCH_ELEM_BOOL => { dview.ptr[di] = sview.ptr[si]; return true; },
            values.SCRATCH_ELEM_F64, values.SCRATCH_ELEM_I64, values.SCRATCH_ELEM_U64, values.SCRATCH_ELEM_ISIZE, values.SCRATCH_ELEM_USIZE => {
                std.mem.writeInt(u64, (dview.ptr + di * 8)[0..8], std.mem.readInt(u64, (sview.ptr + si * 8)[0..8], .little), .little);
                return true;
            },
            else => return false,
        }
    }
    return false;
}

pub fn execSuperArith2Dyn(vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) void {
    const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xF)));
    const ak1: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 4) & 0xF)));
    const lhs_is_t0 = ((ins.extra >> 8) & 1) != 0;
    const both_t0 = ((ins.extra >> 9) & 1) != 0;
    const z_reg: usize = @intCast(ins.imm32);
    switch (ak0) {
        .add_i32, .sub_i32, .mul_i32 => {
            const v0 = stepI32(ak0, rI32(vals, ins.a), rI32(vals, ins.b));
            const v1 = if (both_t0) stepI32(ak1, v0, v0) else if (lhs_is_t0) stepI32(ak1, v0, rI32(vals, z_reg)) else stepI32(ak1, rI32(vals, z_reg), v0);
            writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(v1)));
        },
        .add_f32, .sub_f32, .mul_f32 => {
            const v0 = stepF32(ak0, rF32(vals, ins.a), rF32(vals, ins.b));
            const v1 = if (both_t0) stepF32(ak1, v0, v0) else if (lhs_is_t0) stepF32(ak1, v0, rF32(vals, z_reg)) else stepF32(ak1, rF32(vals, z_reg), v0);
            writeDyn(vals, tags, ins.dst, .f32, @as(u32, @bitCast(v1)));
        },
        .add_f64, .sub_f64, .mul_f64 => {
            const v0 = stepF64(ak0, rF64(vals, tags, ins.a), rF64(vals, tags, ins.b));
            const v1 = if (both_t0) stepF64(ak1, v0, v0) else if (lhs_is_t0) stepF64(ak1, v0, rF64(vals, tags, z_reg)) else stepF64(ak1, rF64(vals, tags, z_reg), v0);
            writeDyn(vals, tags, ins.dst, .f64, @as(u64, @bitCast(v1)));
        },
    }
}

pub fn execSuperLocalArithMovLeaf(vals: [*]u64, tags: [*]ValTag, s16: PredecodedInst) bool {
    @setFloatMode(.strict);
    const chk_u32 = (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0;
    const int_tag: ValTag = if ((s16.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) .u32 else .i32;
    switch (@as(ArithKind, @enumFromInt(@as(u8, @truncate(s16.extra))))) {
        .add_i32 => {
            const res = rI32(vals, s16.a) +% rI32(vals, s16.b);
            if (chk_u32 and res < 0) return false;
            writeDyn(vals, tags, s16.dst, int_tag, @as(u32, @bitCast(res)));
        },
        .sub_i32 => {
            const res = rI32(vals, s16.a) -% rI32(vals, s16.b);
            if (chk_u32 and res < 0) return false;
            writeDyn(vals, tags, s16.dst, int_tag, @as(u32, @bitCast(res)));
        },
        .mul_i32 => {
            const res = rI32(vals, s16.a) *% rI32(vals, s16.b);
            if (chk_u32 and res < 0) return false;
            writeDyn(vals, tags, s16.dst, int_tag, @as(u32, @bitCast(res)));
        },
        .add_f32 => { tags[s16.dst] = .f32; storeStrictF32(vals, s16.dst, rF32(vals, s16.a) + rF32(vals, s16.b)); },
        .sub_f32 => { tags[s16.dst] = .f32; storeStrictF32(vals, s16.dst, rF32(vals, s16.a) - rF32(vals, s16.b)); },
        .mul_f32 => { tags[s16.dst] = .f32; storeStrictF32(vals, s16.dst, rF32(vals, s16.a) * rF32(vals, s16.b)); },
        .add_f64 => { tags[s16.dst] = .f64; storeStrictF64(vals, s16.dst, rF64(vals, tags, s16.a) + rF64(vals, tags, s16.b)); },
        .sub_f64 => { tags[s16.dst] = .f64; storeStrictF64(vals, s16.dst, rF64(vals, tags, s16.a) - rF64(vals, tags, s16.b)); },
        .mul_f64 => { tags[s16.dst] = .f64; storeStrictF64(vals, s16.dst, rF64(vals, tags, s16.a) * rF64(vals, tags, s16.b)); },
    }
    return true;
}

inline fn evalSuperArithBits(ak: ArithKind, ltag: ValTag, lraw: u64, rtag: ValTag, rraw: u64) struct { tag: ValTag, bits: u64 } {
    const asI32 = struct {
        inline fn f(t: ValTag, v: u64) i32 {
            _ = t;
            return @bitCast(@as(u32, @truncate(v)));
        }
    }.f;
    const asF32 = struct {
        inline fn f(t: ValTag, v: u64) f32 {
            return switch (t) {
                .f32 => @bitCast(@as(u32, @truncate(v))),
                .f64 => @floatCast(@as(f64, @bitCast(v))),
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

pub fn execSuperSpanGetAddFull(array_ics_opt: ?[*]u8, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    const rtag = tags[ins.a];
    const obj = ptrFromRaw(vals[ins.a]) orelse return false;
    const idx_i = rI32(vals, ins.b);
    var arr: *const gc_mod.GcObject = undefined;
    var idx: usize = undefined;
    if (rtag == .array) {
        if (obj.isCompact() or obj.kind != .array_backing or idx_i < 0 or @as(u32, @intCast(idx_i)) >= obj.aux_u32) return false;
        arr = obj;
        idx = @intCast(idx_i);
        if (array_ics_opt) |ics| {
            if (arr.aux_u64 <= 11) ics[ins.extra >> 16] = @truncate(arr.aux_u64);
        }
    } else if (rtag == .span) {
        if (obj.isCompact() or obj.kind != .span_obj or obj.scalars.len < 2 or (obj.scalars[1] & 1) == 0) return false;
        const sp_len: u32 = @truncate(obj.scalars[0] >> 32);
        if (idx_i < 0 or @as(u32, @intCast(idx_i)) >= sp_len) return false;
        arr = obj.edges[0] orelse return false;
        const abs_idx: u32 = @as(u32, @truncate(obj.scalars[0])) + @as(u32, @intCast(idx_i));
        if (arr.isCompact() or arr.kind != .array_backing or abs_idx >= arr.aux_u32) return false;
        idx = abs_idx;
        if (array_ics_opt) |ics| {
            if (arr.aux_u64 <= 11) ics[ins.extra >> 16] = @truncate(arr.aux_u64);
        }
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

    const oreg: usize = @intCast(ins.imm32);
    const otag = tags[oreg];
    if (otag.isManagedRef()) return false;
    const oraw = vals[oreg];
    const lhs_is_elem = ((ins.extra >> 8) & 1) != 0;
    const ak: ArithKind = switch (ins.extra & 0xFF) {
        0 => .add_i32,
        1 => .add_f32,
        else => .add_f64,
    };
    const res = if (lhs_is_elem) evalSuperArithBits(ak, etag, eraw, otag, oraw) else evalSuperArithBits(ak, otag, oraw, etag, eraw);
    writeDyn(vals, tags, ins.dst, res.tag, res.bits);
    return true;
}

pub fn execEcsColGetFast(self: *VmInstance, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    const chunk_idx_i = rI32(vals, ins.a);
    const row_i = rI32(vals, ins.b);
    if (chunk_idx_i < 0 or @as(usize, @intCast(chunk_idx_i)) >= self.ecs_chunks.items.len) return false;
    const chunk = self.ecs_chunks.items[@intCast(chunk_idx_i)];
    const packed_u: u32 = @bitCast(ins.imm32);
    const col_idx: usize = (packed_u >> 16) & 0xFFFF;
    const field_idx: usize = packed_u & 0xFFFF;
    if (col_idx >= chunk.cols.len) return false;
    const col = chunk.cols[col_idx];
    if (row_i < 0 or @as(usize, @intCast(row_i)) >= col.row_count) return false;
    if (col.field_kinds.len > 0 and field_idx >= col.field_kinds.len) return false;
    const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * 4;
    const kind: EcsColKind = if (field_idx < col.field_kinds.len) col.field_kinds[field_idx] else .f32;
    const elem_size: usize = switch (kind) { .bool, .i8, .u8 => 1, .i16, .u16 => 2, .f32, .i32, .u32 => 4, .f64, .i64, .u64 => 8 };
    const row_u: usize = @intCast(row_i);
    const src_ptr: [*]const u8 = if (field_idx < col.soa_field_buffers.len) blk: {
        const fb = col.soa_field_buffers[field_idx];
        const off = row_u * elem_size;
        if (off + elem_size > fb.len) return false;
        break :blk fb.ptr + off;
    } else blk: {
        if (field_off + elem_size > col.stride) return false;
        break :blk col.ptr + row_u * col.stride + field_off;
    };
    switch (kind) {
        .bool => writeDyn(vals, tags, ins.dst, .bool, if (src_ptr[0] != 0) 1 else 0),
        .i8 => writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(src_ptr[0])))))),
        .u8 => writeDyn(vals, tags, ins.dst, .u32, src_ptr[0]),
        .i16 => writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(@as(i32, std.mem.readInt(i16, src_ptr[0..2], .little))))),
        .u16 => writeDyn(vals, tags, ins.dst, .u32, std.mem.readInt(u16, src_ptr[0..2], .little)),
        .f32 => writeDyn(vals, tags, ins.dst, .f32, std.mem.readInt(u32, src_ptr[0..4], .little)),
        .i32 => writeDyn(vals, tags, ins.dst, .i32, std.mem.readInt(u32, src_ptr[0..4], .little)),
        .u32 => writeDyn(vals, tags, ins.dst, .u32, std.mem.readInt(u32, src_ptr[0..4], .little)),
        .f64 => writeDyn(vals, tags, ins.dst, .f64, std.mem.readInt(u64, src_ptr[0..8], .little)),
        .i64 => writeDyn(vals, tags, ins.dst, .i64, std.mem.readInt(u64, src_ptr[0..8], .little)),
        .u64 => writeDyn(vals, tags, ins.dst, .u64, std.mem.readInt(u64, src_ptr[0..8], .little)),
    }
    return true;
}

pub fn execEcsColSetFast(self: *VmInstance, vals: [*]u64, ins: PredecodedInst) bool {
    const chunk_idx_i = rI32(vals, ins.a);
    const row_i = rI32(vals, ins.b);
    if (chunk_idx_i < 0 or @as(usize, @intCast(chunk_idx_i)) >= self.ecs_chunks.items.len) return false;
    const chunk = self.ecs_chunks.items[@intCast(chunk_idx_i)];
    const packed_u: u32 = @bitCast(ins.imm32);
    const col_idx: usize = (packed_u >> 16) & 0xFFFF;
    const field_idx: usize = packed_u & 0xFFFF;
    if (col_idx >= chunk.cols.len) return false;
    const col = chunk.cols[col_idx];
    if (!col.writable or row_i < 0 or @as(usize, @intCast(row_i)) >= col.row_count) return false;
    if (col.field_kinds.len > 0 and field_idx >= col.field_kinds.len) return false;
    const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * 4;
    const kind: EcsColKind = if (field_idx < col.field_kinds.len) col.field_kinds[field_idx] else .f32;
    const elem_size: usize = switch (kind) { .bool, .i8, .u8 => 1, .i16, .u16 => 2, .f32, .i32, .u32 => 4, .f64, .i64, .u64 => 8 };
    const row_u: usize = @intCast(row_i);
    const use_soa = field_idx < col.soa_field_buffers.len;
    const dst_ptr: [*]u8 = if (use_soa) blk: {
        const fb = col.soa_field_buffers[field_idx];
        const off = row_u * elem_size;
        if (off + elem_size > fb.len) return false;
        break :blk fb.ptr + off;
    } else blk: {
        if (field_off + elem_size > col.stride) return false;
        break :blk col.ptr + row_u * col.stride + field_off;
    };
    const raw = vals[ins.dst];
    switch (kind) {
        .bool => dst_ptr[0] = if (raw != 0) 1 else 0,
        .i8, .u8 => dst_ptr[0] = @truncate(raw),
        .i16, .u16 => std.mem.writeInt(u16, dst_ptr[0..2], @truncate(raw), .little),
        .f32, .i32, .u32 => std.mem.writeInt(u32, dst_ptr[0..4], @truncate(raw), .little),
        .f64, .i64, .u64 => std.mem.writeInt(u64, dst_ptr[0..8], raw, .little),
    }
    if (use_soa and col.sync_aos_on_write and field_off + elem_size <= col.stride) {
        const aos_pos = row_u * col.stride + field_off;
        @memcpy(col.ptr[aos_pos..][0..elem_size], dst_ptr[0..elem_size]);
    }
    return true;
}

pub fn execSuperFieldGetIcArithFull(active_mod: *const bc.VerifiedModule, base_mod: *const bc.VerifiedModule, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    if (!isManagedRefTagFast(tags[ins.a])) return false;
    const obj = ptrFromRaw(vals[ins.a]) orelse return false;
    const fidx: usize = @intCast(ins.imm32);
    var ftag: ValTag = .@"undefined";
    var fraw: u64 = 0;
    if (obj.isCompact()) {
        if (!obj.isCompact8()) return false;
        const desc = dispatch_objects.findCompactClassDescWithFallback(active_mod, base_mod, obj) orelse return false;
        if (fidx < desc.fields.len) {
            const fm = desc.fields[fidx];
            if (fm.is_edge != 0) return false;
            const p: [*]align(8) const u64 = @ptrCast(@alignCast(obj));
            ftag = fm.static_tag;
            fraw = p[fm.word_offset];
        }
    } else if (1 + 2 * fidx + 1 < obj.scalars.len) {
        const rt: u8 = @truncate(obj.scalars[1 + 2 * fidx]);
        ftag = if (rt <= 23) @enumFromInt(rt) else .@"undefined";
        if (ftag.isManagedRef()) return false;
        fraw = obj.scalars[1 + 2 * fidx + 1];
    }
    const has_imm = ((ins.extra >> 24) & 1) != 0;
    const otag: ValTag = if (has_imm) .i32 else tags[ins.b];
    if (otag.isManagedRef()) return false;
    const oraw: u64 = if (has_imm) @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(ins.b))))) else vals[ins.b];
    const ak: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 8) & 0xFF)));
    const lhs_is_field = ((ins.extra >> 16) & 1) != 0;
    const res = if (lhs_is_field) evalSuperArithBits(ak, ftag, fraw, otag, oraw) else evalSuperArithBits(ak, otag, oraw, ftag, fraw);
    writeDyn(vals, tags, ins.dst, res.tag, res.bits);
    return true;
}

pub fn execSuperFieldIncIcFull(self: *VmInstance, active_mod: *const bc.VerifiedModule, base_mod: *const bc.VerifiedModule, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    if (!isManagedRefTagFast(tags[ins.a])) return false;
    const obj = ptrFromRaw(vals[ins.a]) orelse return false;
    const fidx: usize = @intCast(ins.imm32);
    const has_imm = ((ins.extra >> 24) & 1) != 0;
    const otag: ValTag = if (has_imm) .i32 else tags[ins.b];
    if (otag.isManagedRef()) return false;
    const oraw: u64 = if (has_imm) @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(ins.b))))) else vals[ins.b];
    const ak: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 16) & 0xFF)));
    if (obj.isCompact()) {
        if (!obj.isCompact8()) return false;
        const desc = dispatch_objects.findCompactClassDescWithFallback(active_mod, base_mod, obj) orelse return false;
        if (fidx >= desc.fields.len) return false;
        const fm = desc.fields[fidx];
        if (fm.is_edge != 0) return false;
        const p: [*]align(8) u64 = @ptrCast(@alignCast(obj));
        const res = evalSuperArithBits(ak, fm.static_tag, p[fm.word_offset], otag, oraw);
        if (res.tag != fm.static_tag) return false;
        if (ins.dst != 0xFFFF) writeDyn(vals, tags, ins.dst, res.tag, res.bits);
        p[fm.word_offset] = res.bits;
        return true;
    }
    if (1 + 2 * fidx + 1 >= obj.scalars.len) return false;
    const rt: u8 = @truncate(obj.scalars[1 + 2 * fidx]);
    const ftag: ValTag = if (rt <= 23) @enumFromInt(rt) else .@"undefined";
    if (ftag.isManagedRef()) return false;
    const fraw = obj.scalars[1 + 2 * fidx + 1];
    const res = evalSuperArithBits(ak, ftag, fraw, otag, oraw);
    if (ins.dst != 0xFFFF) writeDyn(vals, tags, ins.dst, res.tag, res.bits);
    obj.scalars[1 + 2 * fidx] = @intFromEnum(res.tag);
    obj.scalars[1 + 2 * fidx + 1] = res.bits;
    if (fidx < obj.edges.len and obj.edges[fidx] != null) {
        if (!self.rt.gc.writeEdgeFast(obj, fidx, null)) return false;
    }
    return true;
}

/// Genuine fast path for `Op.super_ecs_col_get_arith` (212) (eliminates `VM_COLD_DISPATCH_FALLBACK` on ECS loops).
pub fn execSuperEcsColGetArithFast(self: *VmInstance, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    const chunk_idx_i = rI32(vals, ins.a);
    const row_i = rI32(vals, ins.b);
    if (chunk_idx_i < 0 or @as(usize, @intCast(chunk_idx_i)) >= self.ecs_chunks.items.len) return false;
    const chunk = self.ecs_chunks.items[@intCast(chunk_idx_i)];
    const packed_u: u32 = @bitCast(ins.imm32);
    const col_idx: usize = (packed_u >> 16) & 0xFFFF;
    const field_idx: usize = packed_u & 0xFFFF;
    if (col_idx >= chunk.cols.len) return false;
    const col = chunk.cols[col_idx];
    if (row_i < 0 or @as(usize, @intCast(row_i)) >= col.row_count) return false;
    if (col.field_kinds.len > 0 and field_idx >= col.field_kinds.len) return false;
    const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * 4;
    const kind: EcsColKind = if (field_idx < col.field_kinds.len) col.field_kinds[field_idx] else .f32;
    const elem_size: usize = switch (kind) {
        .bool, .i8, .u8 => 1,
        .i16, .u16 => 2,
        .f32, .i32, .u32 => 4,
        .f64, .i64, .u64 => 8,
    };
    const row_u: usize = @intCast(row_i);
    const src_ptr: [*]const u8 = if (field_idx < col.soa_field_buffers.len) blk: {
        const fb = col.soa_field_buffers[field_idx];
        const off = row_u * elem_size;
        if (off + elem_size > fb.len) return false;
        break :blk fb.ptr + off;
    } else blk: {
        if (field_off + elem_size > col.stride) return false;
        break :blk col.ptr + row_u * col.stride + field_off;
    };
    var ctag: ValTag = .f32;
    var craw: u64 = 0;
    switch (kind) {
        .bool => { ctag = .bool; craw = if (src_ptr[0] != 0) 1 else 0; },
        .i8 => { ctag = .i32; craw = @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(src_ptr[0]))))); },
        .u8 => { ctag = .u32; craw = src_ptr[0]; },
        .i16 => { ctag = .i32; craw = @as(u32, @bitCast(@as(i32, std.mem.readInt(i16, src_ptr[0..2], .little)))); },
        .u16 => { ctag = .u32; craw = std.mem.readInt(u16, src_ptr[0..2], .little); },
        .f32 => { ctag = .f32; craw = std.mem.readInt(u32, src_ptr[0..4], .little); },
        .i32 => { ctag = .i32; craw = std.mem.readInt(u32, src_ptr[0..4], .little); },
        .u32 => { ctag = .u32; craw = std.mem.readInt(u32, src_ptr[0..4], .little); },
        .f64 => { ctag = .f64; craw = std.mem.readInt(u64, src_ptr[0..8], .little); },
        .i64 => { ctag = .i64; craw = std.mem.readInt(u64, src_ptr[0..8], .little); },
        .u64 => { ctag = .u64; craw = std.mem.readInt(u64, src_ptr[0..8], .little); },
    }
    const other_reg: u16 = @truncate(ins.extra & 0xFFFF);
    const otag = tags[other_reg];
    if (otag.isManagedRef()) return false;
    const oraw = vals[other_reg];
    const ak: ArithKind = @enumFromInt(@as(u8, @truncate((ins.extra >> 16) & 0xFF)));
    const lhs_is_col = ((ins.extra >> 24) & 1) != 0;
    const res = if (lhs_is_col) evalSuperArithBits(ak, ctag, craw, otag, oraw) else evalSuperArithBits(ak, otag, oraw, ctag, craw);
    writeDyn(vals, tags, ins.dst, res.tag, res.bits);
    return true;
}

inline fn readVecArgF32(vals: [*]u64, tags: [*]ValTag, reg: u16) ?f32 {
    @setFloatMode(.strict);
    const vec_math = rt_mod.vec_math;
    return switch (tags[reg]) {
        .f32 => vec_math.canonF32(rF32(vals, reg)),
        .f64 => vec_math.canonF32(@floatCast(@as(f64, @bitCast(vals[reg])))),
        .i32 => @floatFromInt(rI32(vals, reg)),
        .u32 => @floatFromInt(rU32(vals, reg)),
        .i64 => @floatFromInt(@as(i64, @bitCast(vals[reg]))),
        .u64 => @floatFromInt(vals[reg]),
        else => null,
    };
}

pub fn execByteOpFast(self: *VmInstance, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    const ctag = tags[ins.a];
    if (ctag != .byte_reader and ctag != .byte_writer) return false;
    const cur_tv = rt_mod.TsfgVal{ .tag = @intFromEnum(ctag), .payload = vals[ins.a] };
    const arg_tv: rt_mod.TsfgVal = if (ins.b == 0xFFFF)
        rt_mod.TsfgVal.undef()
    else
        toTypedInline(vals, tags, ins.b).toTsfgVal();
    const res = rt_mod.binary_codec.evalByteOp(self.rt, @bitCast(ins.imm32), cur_tv, arg_tv) catch return false;
    if (ins.dst != 0xFFFF) {
        const out_tag: ValTag = @enumFromInt(@as(u8, @intCast(res.tag)));
        if (out_tag.isManagedRef()) return false;
        writeDyn(vals, tags, ins.dst, out_tag, res.payload);
    }
    return true;
}

pub fn execVec2fOpFast(vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    const vec_math = rt_mod.vec_math;
    const op_code: u32 = @bitCast(ins.imm32);
    const base_op: u8 = @truncate(op_code & 0xFF);
    const kind: u8 = @truncate((op_code >> 8) & 0xFF);
    const static_dst = (ins.extra != 0);
    if (base_op == vec_math.VEC_OP_VEC2F) {
        if (ins.b < 2) return false;
        const fx = readVecArgF32(vals, tags, ins.a) orelse return false;
        const fy = readVecArgF32(vals, tags, ins.a + 1) orelse return false;
        const bits = vec_math.packVec2f(vec_math.makeVec2f(fx, fy));
        if (static_dst) vals[ins.dst] = bits else writeDyn(vals, tags, ins.dst, .vec2f, bits);
        return true;
    }
    if (kind != vec_math.VEC_KIND_VEC2F) return false;
    switch (base_op) {
        vec_math.VEC_OP_ADD, vec_math.VEC_OP_SUB, vec_math.VEC_OP_MUL => {
            if (ins.b < 2 or tags[ins.a] != .vec2f or tags[ins.a + 1] != .vec2f) return false;
            const va = vec_math.unpackVec2f(vals[ins.a]);
            const vb = vec_math.unpackVec2f(vals[ins.a + 1]);
            const vr = switch (base_op) {
                vec_math.VEC_OP_ADD => vec_math.vec2Add(va, vb),
                vec_math.VEC_OP_SUB => vec_math.vec2Sub(va, vb),
                else => vec_math.vec2Mul(va, vb),
            };
            const bits = vec_math.packVec2f(vr);
            if (static_dst) vals[ins.dst] = bits else writeDyn(vals, tags, ins.dst, .vec2f, bits);
            return true;
        },
        vec_math.VEC_OP_SCALE => {
            if (ins.b < 2 or tags[ins.a] != .vec2f) return false;
            const s = readVecArgF32(vals, tags, ins.a + 1) orelse return false;
            const bits = vec_math.packVec2f(vec_math.vec2Scale(vec_math.unpackVec2f(vals[ins.a]), s));
            if (static_dst) vals[ins.dst] = bits else writeDyn(vals, tags, ins.dst, .vec2f, bits);
            return true;
        },
        vec_math.VEC_OP_DOT => {
            if (ins.b < 2 or tags[ins.a] != .vec2f or tags[ins.a + 1] != .vec2f) return false;
            const bits = vec_math.canonF32Bits(vec_math.vec2Dot(vec_math.unpackVec2f(vals[ins.a]), vec_math.unpackVec2f(vals[ins.a + 1])));
            if (static_dst) vals[ins.dst] = bits else writeDyn(vals, tags, ins.dst, .f32, bits);
            return true;
        },
        vec_math.VEC_OP_LENGTH, vec_math.VEC_OP_LENGTH_SQ => {
            if (ins.b < 1 or tags[ins.a] != .vec2f) return false;
            const v = vec_math.unpackVec2f(vals[ins.a]);
            const bits = vec_math.canonF32Bits(if (base_op == vec_math.VEC_OP_LENGTH_SQ) vec_math.vec2LengthSq(v) else vec_math.vec2Length(v));
            if (static_dst) vals[ins.dst] = bits else writeDyn(vals, tags, ins.dst, .f32, bits);
            return true;
        },
        vec_math.VEC_OP_NORMALIZE => {
            if (ins.b < 1 or tags[ins.a] != .vec2f) return false;
            const bits = vec_math.packVec2f(vec_math.vec2Normalize(vec_math.unpackVec2f(vals[ins.a])));
            if (static_dst) vals[ins.dst] = bits else writeDyn(vals, tags, ins.dst, .vec2f, bits);
            return true;
        },
        vec_math.VEC_OP_LERP => {
            if (ins.b < 3 or tags[ins.a] != .vec2f or tags[ins.a + 1] != .vec2f) return false;
            const t = readVecArgF32(vals, tags, ins.a + 2) orelse return false;
            const bits = vec_math.packVec2f(vec_math.vec2Lerp(vec_math.unpackVec2f(vals[ins.a]), vec_math.unpackVec2f(vals[ins.a + 1]), t));
            if (static_dst) vals[ins.dst] = bits else writeDyn(vals, tags, ins.dst, .vec2f, bits);
            return true;
        },
        vec_math.VEC_OP_CLAMP => {
            if (ins.b < 3 or tags[ins.a] != .vec2f or tags[ins.a + 1] != .vec2f or tags[ins.a + 2] != .vec2f) return false;
            const bits = vec_math.packVec2f(vec_math.vec2Clamp(vec_math.unpackVec2f(vals[ins.a]), vec_math.unpackVec2f(vals[ins.a + 1]), vec_math.unpackVec2f(vals[ins.a + 2])));
            if (static_dst) vals[ins.dst] = bits else writeDyn(vals, tags, ins.dst, .vec2f, bits);
            return true;
        },
        else => return false,
    }
}

pub fn execVec2fFieldGetFast(vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    @setRuntimeSafety(false);
    const vec_math = rt_mod.vec_math;
    if (@as(u32, @bitCast(ins.imm32)) != vec_math.VEC_KIND_VEC2F or tags[ins.a] != .vec2f or ins.b > 1) return false;
    const raw = vals[ins.a];
    const bits32: u32 = if (ins.b == 0) @truncate(raw) else @truncate(raw >> 32);
    const bits = vec_math.canonF32Bits(@bitCast(bits32));
    if (ins.extra != 0) vals[ins.dst] = bits else writeDyn(vals, tags, ins.dst, .f32, bits);
    return true;
}

pub fn execNewObjFast(self: *VmInstance, cur_mod: *const bc.VerifiedModule, vals: [*]u64, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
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
        vals[ins.dst] = @intFromPtr(fast_obj);
        tags[ins.dst] = .ref;
        return true;
    }
    const total_bytes = gc_mod.GenGc.objectBytesFull(scalar_count, edge_count, 0);
    if (self.rt.gc.gc_stress_mode or self.rt.gc.stats.live_bytes + total_bytes > self.rt.gc.max_heap_bytes) return false;
    const obj = self.rt.gc.alloc(tid, obj_kind, scalar_count, edge_count) catch return false;
    self.alloc_counter += 1;
    vals[ins.dst] = @intFromPtr(obj);
    tags[ins.dst] = .ref;
    return true;
}

pub fn execArrayNewFast(self: *VmInstance, vals: [*]u64, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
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
            if (!writeArrayBackingElem(self, arr, k, tags[r], vals[r])) return false;
        }
        self.alloc_counter += 1;
        vals[ins.dst] = @intFromPtr(arr);
        tags[ins.dst] = .array;
        return true;
    }

    const kind_u32: u32 = @intCast(ins.imm32);
    if (kind_u32 == 12) {
        if (self.rt.gc.major_marking_active) return false;
        for (0..elem_count) |k| {
            const r = ins.a + @as(u16, @intCast(k));
            const vt = tags[r];
            if (!(vt == .@"null" or (vt == .ref and vals[r] != 0))) return false;
        }
        const edges_cap: usize = @max(elem_count, 10);
        const arr12 = self.rt.gc.allocNurseryFullFast(0, .array_backing, 0, edges_cap, 0) orelse blk12: {
            const total_bytes = gc_mod.GenGc.objectBytesFull(0, edges_cap, 0);
            if (self.rt.gc.gc_stress_mode or self.rt.gc.stats.live_bytes + total_bytes > self.rt.gc.max_heap_bytes) return false;
            break :blk12 self.rt.gc.allocFull(0, .array_backing, 0, edges_cap, 0) catch return false;
        };
        arr12.aux_u32 = @intCast(elem_count);
        arr12.aux_u32_2 = 0;
        arr12.aux_u64 = 12;
        for (0..elem_count) |k| {
            const r = ins.a + @as(u16, @intCast(k));
            if (!writeArrayBackingElem(self, arr12, k, tags[r], vals[r])) return false;
        }
        self.alloc_counter += 1;
        vals[ins.dst] = @intFromPtr(arr12);
        tags[ins.dst] = .array;
        return true;
    }
    if (kind_u32 > 11) return false;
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
    const min_cap: usize = switch (kind_u32) { 1, 2, 3 => 16, 4, 5 => 8, else => 4 };
    const stride: usize = switch (kind_u32) { 1, 2, 3 => 1, 4, 5 => 2, 6, 7, 8 => 4, else => 8 };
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
        _ = writeArrayBackingElem(self, arr, k, tags[r], vals[r]);
    }
    self.alloc_counter += 1;
    vals[ins.dst] = @intFromPtr(arr);
    tags[ins.dst] = .array;
    return true;
}

pub fn execArrayPushFast(self: *VmInstance, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    if (tags[ins.a] != .array) return false;
    const arr = ptrFromRaw(vals[ins.a]) orelse return false;
    if (arr.isCompact() or arr.kind != .array_backing or arr.aux_u32_2 != 0) return false;
    const len: usize = arr.aux_u32;
    const kind = arr.aux_u64;
    if (kind == 12) {
        if (len >= arr.edges.len) return false;
    } else if (kind != 0) {
        const stride: usize = switch (kind) { 1, 2, 3 => 1, 4, 5 => 2, 6, 7, 8 => 4, 9, 10, 11 => 8, else => return false };
        if ((len + 1) * stride > arr.bytes.len) return false;
    } else {
        if (len >= arr.edges.len or 2 * (len + 1) > arr.scalars.len) return false;
    }
    if (!writeArrayBackingElem(self, arr, len, tags[ins.b], vals[ins.b])) return false;
    const new_len: u32 = @intCast(len + 1);
    arr.aux_u32 = new_len;
    writeDyn(vals, tags, ins.dst, .u32, new_len);
    return true;
}

pub fn execArrayPopFast(self: *VmInstance, vals: [*]u64, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    if (tags[ins.a] != .array) return false;
    const arr = ptrFromRaw(vals[ins.a]) orelse return false;
    if (arr.isCompact() or arr.kind != .array_backing or arr.aux_u32_2 != 0 or arr.aux_u32 == 0) return false;
    const last: usize = arr.aux_u32 - 1;
    const kind = arr.aux_u64;
    if (kind == 12) {
        const ep = arr.edges[last];
        if (ep != null and (cur_pure or !cur_mask.isSet(ins.dst))) return false;
        if (ep != null and !self.rt.gc.writeEdgeFast(arr, last, null)) return false;
        writeRefOrNull(vals, tags, ins.dst, .ref, ep);
        arr.aux_u32 = @intCast(last);
        return true;
    }
    if (kind != 0) {
        switch (kind) {
            1 => writeDyn(vals, tags, ins.dst, .u32, arr.bytes[last]),
            2 => writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(arr.bytes[last])))))),
            3 => writeDyn(vals, tags, ins.dst, .bool, if (arr.bytes[last] != 0) 1 else 0),
            4 => writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(@as(i32, std.mem.readInt(i16, arr.bytes[last * 2 ..][0..2], .little))))),
            5 => writeDyn(vals, tags, ins.dst, .u32, std.mem.readInt(u16, arr.bytes[last * 2 ..][0..2], .little)),
            6 => writeDyn(vals, tags, ins.dst, .i32, std.mem.readInt(u32, arr.bytes[last * 4 ..][0..4], .little)),
            7 => writeDyn(vals, tags, ins.dst, .u32, std.mem.readInt(u32, arr.bytes[last * 4 ..][0..4], .little)),
            8 => writeDyn(vals, tags, ins.dst, .f32, std.mem.readInt(u32, arr.bytes[last * 4 ..][0..4], .little)),
            9 => writeDyn(vals, tags, ins.dst, .i64, std.mem.readInt(u64, arr.bytes[last * 8 ..][0..8], .little)),
            10 => writeDyn(vals, tags, ins.dst, .u64, std.mem.readInt(u64, arr.bytes[last * 8 ..][0..8], .little)),
            11 => writeDyn(vals, tags, ins.dst, .f64, std.mem.readInt(u64, arr.bytes[last * 8 ..][0..8], .little)),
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
        writeRefKeepTag(vals, tags, ins.dst, tag, arr.edges[last]);
    } else {
        if (reg_file_mod.isWideVecTag(tag)) return false;
        writeDyn(vals, tags, ins.dst, tag, arr.scalars[2 * last + 1]);
    }
    arr.scalars[2 * last] = 0;
    arr.scalars[2 * last + 1] = 0;
    if (arr.edges[last] != null and !self.rt.gc.writeEdgeFast(arr, last, null)) return false;
    arr.aux_u32 = @intCast(last);
    return true;
}

pub fn execDynDivRemFast(comptime is_rem: bool, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    const tl = tags[ins.a];
    const tr = tags[ins.b];
    if (tl == .f64 or tr == .f64) {
        const av = rF64(vals, tags, ins.a);
        const bv = rF64(vals, tags, ins.b);
        writeDyn(vals, tags, ins.dst, .f64, if (is_rem) numeric_ops.strictRemF64(av, bv) else numeric_ops.strictDivF64(av, bv));
        return true;
    }
    if (tl == .i32 and tr == .i32) {
        const a = rI32(vals, ins.a);
        const b = rI32(vals, ins.b);
        if (b == 0) return false;
        const res: i32 = if (is_rem)
            (if (a == std.math.minInt(i32) and b == -1) 0 else @rem(a, b))
        else
            (if (a == std.math.minInt(i32) and b == -1) std.math.minInt(i32) else @divTrunc(a, b));
        writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(res)));
        return true;
    }
    if (tl == .f32 and tr == .f32) {
        const av = rF32(vals, ins.a);
        const bv = rF32(vals, ins.b);
        writeDyn(vals, tags, ins.dst, .f32, if (is_rem) numeric_ops.strictRemF32(av, bv) else numeric_ops.strictDivF32(av, bv));
        return true;
    }
    return false;
}

pub fn execDynCmpFast(comptime mode: u2, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    const tl = tags[ins.a];
    const tr = tags[ins.b];
    var res: bool = false;
    if (tl == .i32 and tr == .i32) {
        const a = rI32(vals, ins.a);
        const b = rI32(vals, ins.b);
        res = switch (mode) { 0 => a < b, 1 => a <= b, 2 => a > b, 3 => a >= b };
    } else if (tl == .f64 or tr == .f64) {
        const a = rF64(vals, tags, ins.a);
        const b = rF64(vals, tags, ins.b);
        res = switch (mode) { 0 => a < b, 1 => a <= b, 2 => a > b, 3 => a >= b };
    } else if (tl == .f32 and tr == .f32) {
        const a = rF32(vals, ins.a);
        const b = rF32(vals, ins.b);
        res = switch (mode) { 0 => a < b, 1 => a <= b, 2 => a > b, 3 => a >= b };
    } else return false;
    writeDyn(vals, tags, ins.dst, .bool, if (res) 1 else 0);
    return true;
}

pub fn execMathUnaryFast(vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    @setFloatMode(.strict);
    const mop: bc.MathUnaryOp = @enumFromInt(@as(u32, @intCast(ins.imm32)));
    switch (mop) {
        .clz32 => {
            writeDyn(vals, tags, ins.dst, .i32, @as(u32, @clz(rU32(vals, ins.a))));
            return true;
        },
        .abs, .floor, .ceil, .trunc, .sqrt, .sin, .cos => {
            const x = rF64(vals, tags, ins.a);
            const r: f64 = switch (mop) {
                .abs => @abs(x),
                .floor => @floor(x),
                .ceil => @ceil(x),
                .trunc => @trunc(x),
                .sqrt => numeric_ops.detSqrtF64(x),
                .sin => numeric_ops.detSinF64(x),
                .cos => numeric_ops.detCosF64(x),
                else => unreachable,
            };
            writeDyn(vals, tags, ins.dst, .f64, numeric_ops.canonF64(r));
            return true;
        },
        else => return false,
    }
}

pub fn execMathBinaryFast(vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    @setFloatMode(.strict);
    const mop: bc.MathBinaryOp = @enumFromInt(@as(u32, @intCast(ins.imm32)));
    switch (mop) {
        .imul => {
            writeDyn(vals, tags, ins.dst, .i32, @as(u32, @bitCast(rI32(vals, ins.a) *% rI32(vals, ins.b))));
            return true;
        },
        .min, .max => {
            const x = rF64(vals, tags, ins.a);
            const y = rF64(vals, tags, ins.b);
            var r: f64 = undefined;
            if (std.math.isNan(x) or std.math.isNan(y)) {
                r = @bitCast(types.CANON_NAN_F64);
            } else if (x == 0.0 and y == 0.0) {
                const xb: u64 = @bitCast(x);
                const yb: u64 = @bitCast(y);
                const sign_bit = @as(u64, 1) << 63;
                r = if (mop == .min)
                    (if ((xb | yb) == sign_bit) -0.0 else 0.0)
                else
                    (if ((xb & yb) == sign_bit) -0.0 else 0.0);
            } else {
                r = if (mop == .min) @min(x, y) else @max(x, y);
            }
            writeDyn(vals, tags, ins.dst, .f64, numeric_ops.canonF64(r));
            return true;
        },
        else => return false,
    }
}

inline fn isNumericFastCallTag(t: ValTag) bool {
    return switch (t) {
        .i32, .u32, .i64, .u64, .f32, .f64 => true,
        else => false,
    };
}

/// Shared zero-frame builtin executor used by `OP_FASTCALL_BUILTIN` and `execCallHostSlow`.
pub fn execFastCallBuiltinById(
    self: *VmInstance,
    vreg_base: usize,
    vreg_map: []const u16,
    reg_count: usize,
    mask: *const RefBitSet,
    is_pure: bool,
    vals: [*]u64,
    tags: [*]ValTag,
    fc: regtypes.FastCallId,
    dst_u: u16,
    a_u: u16,
    argc: u16,
) bool {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const a: usize = a_u;
    const dst: usize = dst_u;
    switch (fc) {
        .math_sin, .math_cos, .math_sqrt, .math_abs, .math_floor, .math_ceil => {
            if (argc < 1 or !isNumericFastCallTag(tags[a])) return false;
            const x = rF64(vals, tags, a);
            const r: f64 = switch (fc) {
                .math_sin => numeric_ops.detSinF64(x),
                .math_cos => numeric_ops.detCosF64(x),
                .math_sqrt => numeric_ops.detSqrtF64(x),
                .math_abs => @abs(x),
                .math_floor => @floor(x),
                .math_ceil => @ceil(x),
                else => unreachable,
            };
            writeDyn(vals, tags, dst, .f64, numeric_ops.canonF64(r));
            return true;
        },
        .math_fround => {
            if (argc < 1 or !isNumericFastCallTag(tags[a])) return false;
            const f: f32 = @floatCast(rF64(vals, tags, a));
            writeDyn(vals, tags, dst, .f32, numeric_ops.canonF32(f));
            return true;
        },
        .math_clz32 => {
            if (argc < 1 or !isNumericFastCallTag(tags[a])) return false;
            writeDyn(vals, tags, dst, .i32, @as(u32, @clz(rU32(vals, a))));
            return true;
        },
        .math_imul => {
            if (argc < 2 or !isNumericFastCallTag(tags[a]) or !isNumericFastCallTag(tags[a + 1])) return false;
            writeDyn(vals, tags, dst, .i32, @as(u32, @bitCast(rI32(vals, a) *% rI32(vals, a + 1))));
            return true;
        },
        .math_min, .math_max => {
            if (argc < 2 or !isNumericFastCallTag(tags[a]) or !isNumericFastCallTag(tags[a + 1])) return false;
            const mop: bc.MathBinaryOp = if (fc == .math_min) .min else .max;
            return execMathBinaryFast(vals, tags, .{
                .op = @intFromEnum(Op.math_binary),
                .dst = dst_u,
                .a = a_u,
                .b = a_u + 1,
                .imm32 = @intCast(@intFromEnum(mop)),
            });
        },
        else => {},
    }

    const vec_math = rt_mod.vec_math;
    const base_op: u8 = switch (fc) {
        .vec2f => vec_math.VEC_OP_VEC2F,
        .vec3f => vec_math.VEC_OP_VEC3F,
        .vec4f => vec_math.VEC_OP_VEC4F,
        .quatf_identity => vec_math.VEC_OP_QUATF_IDENTITY,
        .quatf_from_axis_angle => vec_math.VEC_OP_QUATF_FROM_AXIS_ANGLE,
        .mat4f_identity => vec_math.VEC_OP_MAT4F_IDENTITY,
        .mat4f_trs => vec_math.VEC_OP_MAT4F_TRS,
        .vec_add => vec_math.VEC_OP_ADD,
        .vec_sub => vec_math.VEC_OP_SUB,
        .vec_mul => vec_math.VEC_OP_MUL,
        .vec_scale => vec_math.VEC_OP_SCALE,
        .vec_dot => vec_math.VEC_OP_DOT,
        .vec_length_sq => vec_math.VEC_OP_LENGTH_SQ,
        .vec_length => vec_math.VEC_OP_LENGTH,
        .vec_normalize => vec_math.VEC_OP_NORMALIZE,
        .vec_lerp => vec_math.VEC_OP_LERP,
        .vec_clamp => vec_math.VEC_OP_CLAMP,
        .quat_mul => vec_math.VEC_OP_QUAT_MUL,
        .quat_rotate_vec3 => vec_math.VEC_OP_QUAT_ROTATE_VEC3,
        .mat4_mul => vec_math.VEC_OP_MAT4_MUL,
        .mat4_transform_vec4 => vec_math.VEC_OP_MAT4_TRANSFORM_VEC4,
        else => return false,
    };
    const kind: u8 = switch (base_op) {
        vec_math.VEC_OP_VEC2F => vec_math.VEC_KIND_VEC2F,
        vec_math.VEC_OP_VEC3F => vec_math.VEC_KIND_VEC3F,
        vec_math.VEC_OP_VEC4F => vec_math.VEC_KIND_VEC4F,
        vec_math.VEC_OP_QUATF_IDENTITY, vec_math.VEC_OP_QUATF_FROM_AXIS_ANGLE, vec_math.VEC_OP_QUAT_MUL, vec_math.VEC_OP_QUAT_ROTATE_VEC3 => vec_math.VEC_KIND_QUATF,
        vec_math.VEC_OP_MAT4F_IDENTITY, vec_math.VEC_OP_MAT4F_TRS, vec_math.VEC_OP_MAT4_MUL, vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 => vec_math.VEC_KIND_MAT4F,
        else => switch (tags[a]) {
            .vec2f => vec_math.VEC_KIND_VEC2F,
            .vec3f => vec_math.VEC_KIND_VEC3F,
            .vec4f => vec_math.VEC_KIND_VEC4F,
            .quatf => vec_math.VEC_KIND_QUATF,
            .mat4f => vec_math.VEC_KIND_MAT4F,
            else => vec_math.VEC_KIND_VEC2F,
        },
    };

    const op_code: u32 = (@as(u32, kind) << 8) | base_op;
    if (!vec_math.isWideVecOp(base_op, kind)) {
        return execVec2fOpFast(vals, tags, .{
            .op = @intFromEnum(Op.vec_op),
            .dst = dst_u,
            .a = a_u,
            .b = argc,
            .imm32 = @bitCast(op_code),
            .extra = 0,
        });
    }
    if (dispatch_scratch_vec.evalWideVecOpDirect(
        &self.reg_file,
        &self.rt.vec_store,
        vreg_base,
        vreg_map,
        vals,
        tags,
        op_code,
        dst_u,
        a_u,
        argc,
    )) return true;

    // Escape fallback when destination register has no predecoded `vreg_map` slot.
    var arg_buf: [8]rt_mod.TsfgVal = undefined;
    const n_args: usize = @min(argc, 8);
    const rf = reg_file_mod.RegFrame{
        .scalars = vals,
        .tags = tags,
        .len = reg_count,
        .may_hold_ref = mask,
        .is_pure_scalar = is_pure,
        .vreg_file = &self.reg_file,
        .vreg_base = vreg_base,
        .vreg_map = vreg_map,
        .vec_store = &self.rt.vec_store,
    };
    for (0..n_args) |k| arg_buf[k] = rf.toTsfgVal(a_u + @as(u16, @intCast(k)));
    const res = vec_math.evalVecOp(&self.rt.vec_store, op_code, arg_buf[0..n_args]) catch return false;
    rf.fromTsfgVal(dst_u, res);
    return true;
}

noinline fn loadVec4FromStoreCold(
    store: *rt_mod.vec_math.VecStore,
    raw: u64,
    out: *[4]f32,
) bool {
    @branchHint(.cold);
    const v4 = store.loadVec4(raw) catch return false;
    out.* = .{ v4.x, v4.y, v4.z, v4.w };
    return true;
}

noinline fn loadMat4FromStoreCold(
    store: *rt_mod.vec_math.VecStore,
    raw: u64,
    out: *[4][4]f32,
) bool {
    @branchHint(.cold);
    const m = store.loadMat4(raw) catch return false;
    out.* = .{
        .{ m.c0.x, m.c0.y, m.c0.z, m.c0.w },
        .{ m.c1.x, m.c1.y, m.c1.z, m.c1.w },
        .{ m.c2.x, m.c2.y, m.c2.z, m.c2.w },
        .{ m.c3.x, m.c3.y, m.c3.z, m.c3.w },
    };
    return true;
}

inline fn loadVec4ForChain(
    vregs: []align(16) [4]f32,
    store: *rt_mod.vec_math.VecStore,
    vals: [*]const u64,
    tags: [*]const ValTag,
    r: usize,
    expected: ValTag,
) ?[4]f32 {
    @setRuntimeSafety(false);
    if (tags[r] != expected) {
        @branchHint(.unlikely);
        return null;
    }
    const raw = vals[r];
    if (reg_file_mod.isInlineVregRaw(raw)) {
        const abs = reg_file_mod.inlineVregAbsIdx(raw);
        if (abs >= vregs.len) {
            @branchHint(.unlikely);
            return null;
        }
        return vregs.ptr[abs];
    }
    var tmp: [4]f32 = undefined;
    if (!loadVec4FromStoreCold(store, raw, &tmp)) return null;
    return tmp;
}

inline fn loadMat4ForChain(
    vregs: []align(16) [4]f32,
    store: *rt_mod.vec_math.VecStore,
    vals: [*]const u64,
    tags: [*]const ValTag,
    r: usize,
) ?[4][4]f32 {
    @setRuntimeSafety(false);
    if (tags[r] != .mat4f) {
        @branchHint(.unlikely);
        return null;
    }
    const raw = vals[r];
    if (reg_file_mod.isInlineVregRaw(raw)) {
        const abs = reg_file_mod.inlineVregAbsIdx(raw);
        if (abs + 4 > vregs.len) {
            @branchHint(.unlikely);
            return null;
        }
        return .{ vregs.ptr[abs + 0], vregs.ptr[abs + 1], vregs.ptr[abs + 2], vregs.ptr[abs + 3] };
    }
    var tmp: [4][4]f32 = undefined;
    if (!loadMat4FromStoreCold(store, raw, &tmp)) return null;
    return tmp;
}

inline fn readScalarF32ForChain(vals: [*]const u64, tags: [*]const ValTag, r: usize, checked_f64: bool) ?f32 {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const vec_math = rt_mod.vec_math;
    const t = tags[r];
    if (t == .f32) {
        return vec_math.canonF32(@bitCast(@as(u32, @truncate(vals[r]))));
    }
    if (t == .f64) {
        const d: f64 = @bitCast(vals[r]);
        const f: f32 = @floatCast(d);
        if (checked_f64 and !std.math.isNan(d) and !std.math.isInf(d) and std.math.isInf(f)) return null;
        return vec_math.canonF32(f);
    }
    return readScalarF32Fallback(vals, r, t);
}

noinline fn readScalarF32Fallback(vals: [*]const u64, r: usize, t: ValTag) ?f32 {
    @branchHint(.cold);
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    return switch (t) {
        .i32 => @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(vals[r]))))),
        .u32 => @floatFromInt(@as(u32, @truncate(vals[r]))),
        .i64 => @floatFromInt(@as(i64, @bitCast(vals[r]))),
        .u64 => @floatFromInt(vals[r]),
        else => null,
    };
}

inline fn storeVec4InlineChain(
    vregs: []align(16) [4]f32,
    vreg_base: usize,
    vals: [*]u64,
    tags: [*]ValTag,
    dst: u8,
    dst_vreg: u8,
    tag: ValTag,
    val: [4]f32,
) bool {
    @setRuntimeSafety(false);
    const abs = vreg_base + dst_vreg;
    if (abs >= vregs.len) {
        @branchHint(.unlikely);
        return false;
    }
    vregs.ptr[abs] = val;
    vals[dst] = reg_file_mod.packInlineVregRaw(abs);
    tags[dst] = tag;
    return true;
}

inline fn storeMat4InlineChain(
    vregs: []align(16) [4]f32,
    vreg_base: usize,
    vals: [*]u64,
    tags: [*]ValTag,
    dst: u8,
    dst_vreg: u8,
    m: *const [4][4]f32,
) bool {
    @setRuntimeSafety(false);
    const abs = vreg_base + dst_vreg;
    if (abs + 4 > vregs.len) {
        @branchHint(.unlikely);
        return false;
    }
    vregs.ptr[abs + 0] = m[0];
    vregs.ptr[abs + 1] = m[1];
    vregs.ptr[abs + 2] = m[2];
    vregs.ptr[abs + 3] = m[3];
    vals[dst] = reg_file_mod.packInlineVregRaw(abs);
    tags[dst] = .mat4f;
    return true;
}

noinline fn execVec3FromScalarsKernel(
    vregs: []align(16) [4]f32,
    vb: usize,
    vals: [*]u64,
    tags: [*]ValTag,
    d: predecode.VecChainDesc,
) bool {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const chk_f64 = (d.flags & 2) != 0;
    const x = readScalarF32ForChain(vals, tags, d.r0, chk_f64) orelse return false;
    const y = readScalarF32ForChain(vals, tags, d.r1, chk_f64) orelse return false;
    const z = readScalarF32ForChain(vals, tags, d.r2, chk_f64) orelse return false;
    return storeVec4InlineChain(vregs, vb, vals, tags, d.dst, d.dst_vreg, .vec3f, .{ x, y, z, 0.0 });
}

noinline fn execQuatRotTrsMulKernel(
    vregs: []align(16) [4]f32,
    vb: usize,
    store: *rt_mod.vec_math.VecStore,
    vals: [*]u64,
    tags: [*]ValTag,
    d: predecode.VecChainDesc,
) bool {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const vec_math = rt_mod.vec_math;
    const chk_f64 = (d.flags & 2) != 0;
    const parent_m = loadMat4ForChain(vregs, store, vals, tags, d.r0) orelse return false;
    const q = loadVec4ForChain(vregs, store, vals, tags, d.r1, .quatf) orelse return false;
    const local_pos = loadVec4ForChain(vregs, store, vals, tags, d.r2, .vec3f) orelse return false;
    const s: [4]f32 = if ((d.flags & 1) != 0)
        (loadVec4ForChain(vregs, store, vals, tags, d.r3, .vec3f) orelse return false)
    else blk: {
        const sx = readScalarF32ForChain(vals, tags, d.r3, chk_f64) orelse return false;
        const sy = readScalarF32ForChain(vals, tags, d.r4, chk_f64) orelse return false;
        const sz = readScalarF32ForChain(vals, tags, d.r5, chk_f64) orelse return false;
        break :blk .{ sx, sy, sz, 0.0 };
    };
    const pos = vec_math.quatRotateVec3Arr(q, local_pos);
    var local_m: [4][4]f32 = undefined;
    vec_math.mat4TrsArr(pos, q, s, &local_m);
    var world_m: [4][4]f32 = undefined;
    vec_math.mat4MulArr(&parent_m, &local_m, &world_m);
    if (d.aux0 != 0xFF) {
        @branchHint(.unlikely);
        if (!storeVec4InlineChain(vregs, vb, vals, tags, d.aux0, d.aux0_vreg, .vec3f, pos)) return false;
    }
    if (d.aux1 != 0xFF) {
        @branchHint(.unlikely);
        if (!storeMat4InlineChain(vregs, vb, vals, tags, d.aux1, d.aux1_vreg, &local_m)) return false;
    }
    return storeMat4InlineChain(vregs, vb, vals, tags, d.dst, d.dst_vreg, &world_m);
}

noinline fn execMat4XformV3wAddKernel(
    vregs: []align(16) [4]f32,
    vb: usize,
    store: *rt_mod.vec_math.VecStore,
    vals: [*]u64,
    tags: [*]ValTag,
    d: predecode.VecChainDesc,
) bool {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const vec_math = rt_mod.vec_math;
    const chk_f64 = (d.flags & 2) != 0;
    const m = loadMat4ForChain(vregs, store, vals, tags, d.r0) orelse return false;
    const v3 = loadVec4ForChain(vregs, store, vals, tags, d.r1, .vec3f) orelse return false;
    const acc = loadVec4ForChain(vregs, store, vals, tags, d.r2, .vec3f) orelse return false;
    const w = readScalarF32ForChain(vals, tags, d.r3, chk_f64) orelse return false;
    const p4 = vec_math.mat4TransformVec4Arr(&m, .{ v3[0], v3[1], v3[2], w });
    const out_acc = vec_math.v3AddArr(acc, .{ p4[0], p4[1], p4[2], 0.0 });
    if (d.aux0 != 0xFF) {
        @branchHint(.unlikely);
        if (!storeVec4InlineChain(vregs, vb, vals, tags, d.aux0, d.aux0_vreg, .vec4f, p4)) return false;
    }
    return storeVec4InlineChain(vregs, vb, vals, tags, d.dst, d.dst_vreg, .vec3f, out_acc);
}

noinline fn execMiscVecChainKernel(
    vregs: []align(16) [4]f32,
    vb: usize,
    store: *rt_mod.vec_math.VecStore,
    vals: [*]u64,
    tags: [*]ValTag,
    fc_id: u8,
    d: predecode.VecChainDesc,
) bool {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const vec_math = rt_mod.vec_math;
    const chk_f64 = (d.flags & 2) != 0;
    switch (fc_id) {
        predecode.FC_TRS_MAT4_MUL => {
            const parent_m = loadMat4ForChain(vregs, store, vals, tags, d.r0) orelse return false;
            const q = loadVec4ForChain(vregs, store, vals, tags, d.r1, .quatf) orelse return false;
            const t = loadVec4ForChain(vregs, store, vals, tags, d.r2, .vec3f) orelse return false;
            const s = loadVec4ForChain(vregs, store, vals, tags, d.r3, .vec3f) orelse return false;
            var local_m: [4][4]f32 = undefined;
            vec_math.mat4TrsArr(t, q, s, &local_m);
            var world_m: [4][4]f32 = undefined;
            vec_math.mat4MulArr(&parent_m, &local_m, &world_m);
            if (d.aux1 != 0xFF) {
                if (!storeMat4InlineChain(vregs, vb, vals, tags, d.aux1, d.aux1_vreg, &local_m)) return false;
            }
            return storeMat4InlineChain(vregs, vb, vals, tags, d.dst, d.dst_vreg, &world_m);
        },
        predecode.FC_MAT4_XFORM_V3W => {
            const m = loadMat4ForChain(vregs, store, vals, tags, d.r0) orelse return false;
            const v3 = loadVec4ForChain(vregs, store, vals, tags, d.r1, .vec3f) orelse return false;
            const w = readScalarF32ForChain(vals, tags, d.r3, chk_f64) orelse return false;
            const p4 = vec_math.mat4TransformVec4Arr(&m, .{ v3[0], v3[1], v3[2], w });
            return storeVec4InlineChain(vregs, vb, vals, tags, d.dst, d.dst_vreg, .vec4f, p4);
        },
        predecode.FC_QUAT_ROT_V3_ADD => {
            const q = loadVec4ForChain(vregs, store, vals, tags, d.r0, .quatf) orelse return false;
            const v3 = loadVec4ForChain(vregs, store, vals, tags, d.r1, .vec3f) orelse return false;
            const acc = loadVec4ForChain(vregs, store, vals, tags, d.r2, .vec3f) orelse return false;
            const rotated = vec_math.quatRotateVec3Arr(q, v3);
            const out_acc = vec_math.v3AddArr(acc, rotated);
            if (d.aux0 != 0xFF) {
                if (!storeVec4InlineChain(vregs, vb, vals, tags, d.aux0, d.aux0_vreg, .vec3f, rotated)) return false;
            }
            return storeVec4InlineChain(vregs, vb, vals, tags, d.dst, d.dst_vreg, .vec3f, out_acc);
        },
        else => return false,
    }
}

noinline fn execTrsSkinAccumSlow(
    vregs: []align(16) [4]f32,
    vb: usize,
    store: *rt_mod.vec_math.VecStore,
    vals: [*]u64,
    tags: [*]ValTag,
    descs: [*]const predecode.VecChainDesc,
) bool {
    @branchHint(.cold);
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const vec_math = rt_mod.vec_math;
    const qd = descs[0];
    const xd = descs[1];
    const vd = descs[2];
    const chk_q = (qd.flags & 2) != 0;
    const chk_x = (xd.flags & 2) != 0;
    const parent_m = loadMat4ForChain(vregs, store, vals, tags, qd.r0) orelse return false;
    const q = loadVec4ForChain(vregs, store, vals, tags, qd.r1, .quatf) orelse return false;
    const acc = loadVec4ForChain(vregs, store, vals, tags, xd.r2, .vec3f) orelse return false;
    const lx = readScalarF32ForChain(vals, tags, vd.r0, false) orelse return false;
    const ly = readScalarF32ForChain(vals, tags, vd.r1, false) orelse return false;
    const lz = readScalarF32ForChain(vals, tags, vd.r2, false) orelse return false;
    const s: [4]f32 = if ((qd.flags & 1) != 0)
        (loadVec4ForChain(vregs, store, vals, tags, qd.r3, .vec3f) orelse return false)
    else blk: {
        const sx = readScalarF32ForChain(vals, tags, qd.r3, chk_q) orelse return false;
        const sy = readScalarF32ForChain(vals, tags, qd.r4, chk_q) orelse return false;
        const sz = readScalarF32ForChain(vals, tags, qd.r5, chk_q) orelse return false;
        break :blk .{ sx, sy, sz, 0.0 };
    };
    const w = readScalarF32ForChain(vals, tags, xd.r3, chk_x) orelse return false;
    const pos = vec_math.quatRotateVec3Arr(q, .{ lx, ly, lz, 0.0 });
    var local_m: [4][4]f32 = undefined;
    vec_math.mat4TrsArr(pos, q, s, &local_m);
    var world_m: [4][4]f32 = undefined;
    vec_math.mat4MulArr(&parent_m, &local_m, &world_m);
    const p4 = vec_math.mat4TransformVec4Arr(&world_m, .{ lx, ly, lz, w });
    const out_acc = vec_math.v3AddArr(acc, .{ p4[0], p4[1], p4[2], 0.0 });
    return storeVec4InlineChain(vregs, vb, vals, tags, xd.dst, xd.dst_vreg, .vec3f, out_acc);
}

/// XMM-resident strict IEEE-754 non-FMA kernel for `[vec3f] + quatRotateVec3 + mat4TRS + mat4Mul + mat4TransformVec4 + v3Add`.
/// Separates cold `VecStore` / non-float scalar fallbacks out-of-line so LLVM keeps all matrices in XMM registers.
noinline fn execTrsSkinAccumKernel(
    self: *VmInstance,
    vb: usize,
    vals: [*]u64,
    tags: [*]ValTag,
    descs: [*]const predecode.VecChainDesc,
) bool {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const vregs = self.reg_file.vregs;
    const vlen = vregs.len;
    const qd = descs[0];
    const xd = descs[1];
    const vd = descs[2];
    if (tags[qd.r0] != .mat4f or tags[qd.r1] != .quatf or tags[xd.r2] != .vec3f or
        tags[vd.r0] != .f32 or tags[vd.r1] != .f32 or tags[vd.r2] != .f32)
    {
        return execTrsSkinAccumSlow(vregs, vb, &self.rt.vec_store, vals, tags, descs);
    }
    const pm_raw = vals[qd.r0];
    const q_raw = vals[qd.r1];
    const acc_raw = vals[xd.r2];
    if (!reg_file_mod.isInlineVregRaw(pm_raw) or !reg_file_mod.isInlineVregRaw(q_raw) or !reg_file_mod.isInlineVregRaw(acc_raw)) {
        return execTrsSkinAccumSlow(vregs, vb, &self.rt.vec_store, vals, tags, descs);
    }
    const pm_abs = reg_file_mod.inlineVregAbsIdx(pm_raw);
    const q_abs = reg_file_mod.inlineVregAbsIdx(q_raw);
    const acc_abs = reg_file_mod.inlineVregAbsIdx(acc_raw);
    const dst_abs = vb + xd.dst_vreg;
    if (pm_abs + 4 > vlen or q_abs >= vlen or acc_abs >= vlen or dst_abs >= vlen) {
        return execTrsSkinAccumSlow(vregs, vb, &self.rt.vec_store, vals, tags, descs);
    }

    const vec_math = rt_mod.vec_math;
    const fastF = struct {
        inline fn read(vs: [*]const u64, ts: [*]const ValTag, r: usize) ?f32 {
            @setFloatMode(.strict);
            @setRuntimeSafety(false);
            const t = ts[r];
            if (t == .f32) return @bitCast(@as(u32, @truncate(vs[r])));
            if (t == .f64) {
                const db: f64 = @bitCast(vs[r]);
                const f: f32 = @floatCast(db);
                if (!std.math.isNan(db) and !std.math.isInf(db) and std.math.isInf(f)) return null;
                return f;
            }
            return null;
        }
    }.read;

    var sx: f32 = undefined;
    var sy: f32 = undefined;
    var sz: f32 = undefined;
    if ((qd.flags & 1) != 0) {
        if (tags[qd.r3] != .vec3f or !reg_file_mod.isInlineVregRaw(vals[qd.r3])) {
            return execTrsSkinAccumSlow(vregs, vb, &self.rt.vec_store, vals, tags, descs);
        }
        const sa = reg_file_mod.inlineVregAbsIdx(vals[qd.r3]);
        if (sa >= vlen) return execTrsSkinAccumSlow(vregs, vb, &self.rt.vec_store, vals, tags, descs);
        const sv = vregs.ptr[sa];
        sx = sv[0];
        sy = sv[1];
        sz = sv[2];
    } else {
        sx = fastF(vals, tags, qd.r3) orelse return execTrsSkinAccumSlow(vregs, vb, &self.rt.vec_store, vals, tags, descs);
        sy = fastF(vals, tags, qd.r4) orelse return execTrsSkinAccumSlow(vregs, vb, &self.rt.vec_store, vals, tags, descs);
        sz = fastF(vals, tags, qd.r5) orelse return execTrsSkinAccumSlow(vregs, vb, &self.rt.vec_store, vals, tags, descs);
    }
    const w = fastF(vals, tags, xd.r3) orelse return execTrsSkinAccumSlow(vregs, vb, &self.rt.vec_store, vals, tags, descs);

    const lx = vec_math.canonF32(@bitCast(@as(u32, @truncate(vals[vd.r0]))));
    const ly = vec_math.canonF32(@bitCast(@as(u32, @truncate(vals[vd.r1]))));
    const lz = vec_math.canonF32(@bitCast(@as(u32, @truncate(vals[vd.r2]))));
    const vp = vregs.ptr;
    const pm: [4][4]f32 = .{ vp[pm_abs + 0], vp[pm_abs + 1], vp[pm_abs + 2], vp[pm_abs + 3] };
    const q = vp[q_abs];
    const acc = vp[acc_abs];
    const pos = vec_math.quatRotateVec3Arr(q, .{ lx, ly, lz, 0.0 });
    var lm: [4][4]f32 = undefined;
    vec_math.mat4TrsArr(pos, q, .{ vec_math.canonF32(sx), vec_math.canonF32(sy), vec_math.canonF32(sz), 0.0 }, &lm);
    var wm: [4][4]f32 = undefined;
    vec_math.mat4MulArr(&pm, &lm, &wm);
    const p4 = vec_math.mat4TransformVec4Arr(&wm, .{ lx, ly, lz, vec_math.canonF32(w) });
    vp[dst_abs] = vec_math.v3AddArr(acc, .{ p4[0], p4[1], p4[2], 0.0 });
    vals[xd.dst] = reg_file_mod.packInlineVregRaw(dst_abs);
    tags[xd.dst] = .vec3f;
    return true;
}

/// Dispatch router for fused `vregs[]` 3D transform chain micro-kernels (keeps each kernel tight,
/// zero `VecStore` allocations, zero bloat in `DISPATCH_TABLE*.run`, clean `guard_fn_id` deopt).
inline fn execFusedVecChainKernel(
    self: *VmInstance,
    fs: *dispatch_fast.LoopFrameState,
    vals: [*]u64,
    tags: [*]ValTag,
    fc_id: u8,
    desc_idx: u32,
) bool {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const descs = fs.cur_func.predecoded.vec_chain_descs;
    if (desc_idx >= descs.len) {
        @branchHint(.unlikely);
        return false;
    }
    const vregs = self.reg_file.vregs;
    if (vregs.len == 0) {
        @branchHint(.unlikely);
        return false;
    }
    const vb = fs.cur_vreg_base;
    if (fc_id == predecode.FC_TRS_SKIN_ACCUM) {
        if (desc_idx + 2 >= descs.len) {
            @branchHint(.unlikely);
            return false;
        }
        return execTrsSkinAccumKernel(self, vb, vals, tags, descs.ptr + desc_idx);
    }
    const d = descs.ptr[desc_idx];
    return switch (fc_id) {
        predecode.FC_VEC3_FROM_SCALARS => execVec3FromScalarsKernel(vregs, vb, vals, tags, d),
        predecode.FC_QUAT_ROT_TRS_MUL => execQuatRotTrsMulKernel(vregs, vb, &self.rt.vec_store, vals, tags, d),
        predecode.FC_MAT4_XFORM_V3W_ADD => execMat4XformV3wAddKernel(vregs, vb, &self.rt.vec_store, vals, tags, d),
        else => execMiscVecChainKernel(vregs, vb, &self.rt.vec_store, vals, tags, fc_id, d),
    };
}

/// Zero-frame `OP_FASTCALL_BUILTIN` executor operating directly on caller `vals[]`/`tags[]`/`vregs[]`.
pub fn execFastCallBuiltin(
    self: *VmInstance,
    fs: *dispatch_fast.LoopFrameState,
    vals: [*]u64,
    tags: [*]ValTag,
    ins: Inst8,
) bool {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const imm_u: u32 = @bitCast(ins.imm32);
    const raw_fc: u8 = @truncate(imm_u);
    if (raw_fc >= 128) {
        return execFusedVecChainKernel(self, fs, vals, tags, raw_fc, imm_u >> 8);
    }
    if (self.host_fn_hook != null) return false;
    const fc: regtypes.FastCallId = std.enums.fromInt(regtypes.FastCallId, raw_fc) orelse return false;
    return execFastCallBuiltinById(self, fs.cur_vreg_base, fs.cur_func.predecoded.vreg_map, fs.cur_reg_count, fs.cur_mask, fs.cur_pure, vals, tags, fc, ins.dst, ins.a, ins.b);
}

pub fn execEnvGetFast(vals: [*]u64, tags: [*]ValTag, cur_pure: bool, cur_mask: *const RefBitSet, ins: PredecodedInst) bool {
    if (!tags[ins.a].isManagedRef()) return false;
    var cur = ptrFromRaw(vals[ins.a]) orelse return false;
    var d: u16 = 0;
    while (d < ins.b) : (d += 1) {
        if (cur.isCompact() or cur.kind != .closure_env or cur.edges.len == 0) return false;
        cur = cur.edges[0] orelse return false;
    }
    if (cur.isCompact() or cur.kind != .closure_env) return false;
    if (ins.imm32 == -1) {
        if (cur_pure or !cur_mask.isSet(ins.dst)) return false;
        vals[ins.dst] = @intFromPtr(cur);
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
        writeRefKeepTag(vals, tags, ins.dst, tag, cur.edges[1 + slot]);
    } else {
        if (reg_file_mod.isWideVecTag(tag)) return false;
        writeDyn(vals, tags, ins.dst, tag, cur.scalars[2 * slot + 1]);
    }
    return true;
}

pub fn execEnvSetFast(self: *VmInstance, vals: [*]u64, tags: [*]ValTag, ins: PredecodedInst) bool {
    if (!tags[ins.a].isManagedRef() or ins.imm32 < 0) return false;
    var cur = ptrFromRaw(vals[ins.a]) orelse return false;
    var d: u16 = 0;
    while (d < ins.b) : (d += 1) {
        if (cur.isCompact() or cur.kind != .closure_env or cur.edges.len == 0) return false;
        cur = cur.edges[0] orelse return false;
    }
    if (cur.isCompact() or cur.kind != .closure_env) return false;
    const slot: usize = @intCast(ins.imm32);
    if (slot >= cur.aux_u32 or 1 + slot >= cur.edges.len or 2 * slot + 1 >= cur.scalars.len) return false;
    const vt = tags[ins.dst];
    if (vt.isManagedRef()) {
        const child = ptrFromRaw(vals[ins.dst]);
        cur.scalars[2 * slot] = @intFromEnum(vt);
        cur.scalars[2 * slot + 1] = if (child) |c| c.getExistingStableId() else 0;
        self.rt.gc.writeEdge(cur, 1 + slot, child) catch return false;
    } else {
        if (reg_file_mod.isWideVecTag(vt) and reg_file_mod.isInlineVregRaw(vals[ins.dst])) return false;
        cur.scalars[2 * slot] = @intFromEnum(vt);
        cur.scalars[2 * slot + 1] = vals[ins.dst];
        if (cur.edges[1 + slot] != null) self.rt.gc.writeEdge(cur, 1 + slot, null) catch return false;
    }
    return true;
}

// ============================================================================
// Frame Pop, Inline Mask Merge, Traps, Unwind, Deopt & Slow Fallback (2-Plane)
// ============================================================================

pub inline fn popCalleeFrame(
    self: *VmInstance,
    vals: [*]u64,
    tags: [*]ValTag,
    reg_count: u16,
    mask: *const RefBitSet,
    is_pure: bool,
) VmCallFrame {
    @setRuntimeSafety(false);
    self.call_frames.sp -= 1;
    const cf = self.call_frames.frames[self.call_frames.sp];
    if (cf.pushed_active_frame) {
        const popped_af = self.reg_file.frames.pop().?;
        if (popped_af.inline_mask_idx != 0xFFFF) {
            @branchHint(.unlikely);
            self.reg_file.popInlineMask(popped_af.inline_mask_idx);
        }
        if (cf.was_overlapped and !is_pure) {
            @branchHint(.unlikely);
            VmRegFile.clearFrameRefsOnExit(.{ .scalars = vals, .tags = tags, .len = reg_count, .may_hold_ref = mask, .is_pure_scalar = false });
        }
    }
    self.reg_file.sp = cf.callee_sp_restore;
    if (self.call_frames.vreg_side.len > self.call_frames.sp) {
        @branchHint(.unlikely);
        const vs = self.call_frames.vreg_side[self.call_frames.sp];
        if (vs.callee_vreg_stride > 0) self.reg_file.vreg_sp = vs.callee_vreg_base;
        if (!vs.vec_escaped) self.rt.vec_store.rewind(vs.vec_store_wm);
    }
    if (self.active_byte_views.items.len > cf.callee_byte_view_mark) {
        @branchHint(.unlikely);
        self.releaseFrameByteViews(cf.callee_byte_view_mark);
    }
    if (self.active_borrows.items.len > cf.callee_borrow_mark) {
        @branchHint(.unlikely);
        self.releaseFrameBorrows(cf.callee_borrow_mark);
    }
    self.depth -= 1;
    if (cf.callee_hot_slot != 0xFFFF_FFFF) {
        @branchHint(.unlikely);
        const slot = &self.hot_slots[cf.callee_hot_slot];
        slot.active_frames -= 1;
        if (slot.active_frames == 0) _ = self.reclaimRetiredPatches();
    }
    return cf;
}

pub noinline fn buildCalleeInlineMask(
    self: *VmInstance,
    callee_func: *const bc.VerifiedFunction,
    c_vals: [*]const u64,
    c_tags: [*]const ValTag,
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
            if (hi < bc.MAX_REGS and c_tags[hi].isManagedRef() and c_vals[hi] != 0) merged.set(hi);
        }
    }
    predecode.propagateRefClosure(callee_func.unfused_ops, &merged);
    return self.reg_file.pushInlineMask(self.rt.allocator, merged);
}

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
    vals: [*]u64,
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
    call_frames_mod.unwindAllInLoopFrames(self, entry_cf_sp, entry_cs_len, cur_frame_idx, vals, tags, cur_reg_count, cur_is_pure);
    return TypedVal.undef();
}

inline fn slowOpNeedsCallStackSync(op_e: Op) bool {
    return switch (op_e) {
        .call_direct, .call_method, .call_hot, .call_vtable, .call_indirect, .call_host, .host_call => true,
        else => false,
    };
}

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
    vals: [*]u64,
    tags: [*]ValTag,
    cur_reg_count: u16,
    cur_mask: *const RefBitSet,
    cur_pure: bool,
    cur_vreg_base: usize,
    raw_ins: PredecodedInst,
) StepOutcome {
    const ins = reconstructSlowInst(raw_ins);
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
        .frame = .{
            .scalars = vals,
            .tags = tags,
            .len = cur_reg_count,
            .may_hold_ref = cur_mask,
            .is_pure_scalar = cur_pure,
            .vreg_file = &self.reg_file,
            .vreg_base = cur_vreg_base,
            .vreg_map = cur_func.predecoded.vreg_map,
            .vec_store = &self.rt.vec_store,
        },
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
    vals: [*]u64,
    tags: [*]ValTag,
    cur_reg_count: u16,
    cur_mask: *const RefBitSet,
    cur_pure: bool,
    cur_vreg_base: usize,
    deopt_orig_pc: usize,
) TypedVal {
    call_frames_mod.syncVmCallStackForCold(self, entry_cf_sp, entry_cs_len, cur_mod, cur_func, cur_fn_idx, cur_pc);
    var dummy_mask: RefBitSet = undefined;
    var tmp_fctx = FrameExecCtx{
        .frame = .{
            .scalars = vals,
            .tags = tags,
            .len = cur_reg_count,
            .may_hold_ref = cur_mask,
            .is_pure_scalar = cur_pure,
            .vreg_file = &self.reg_file,
            .vreg_base = cur_vreg_base,
            .vreg_map = cur_func.predecoded.vreg_map,
            .vec_store = &self.rt.vec_store,
        },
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
    const is_fused_loop_fuel = (kind == .fuel) and (ins.op == regtypes.OP_SUPER_FOR_INC1_LT_I32_SS or
        ins.op == regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS or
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
    call_frames_mod.unwindAllInLoopFrames(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_frame_idx, fstate.scalars, fstate.tags, fstate.cur_reg_count, fstate.cur_pure);
    return TypedVal.undef();
}

pub noinline fn handleCallOomCold(
    self: *VmInstance,
    fstate: *dispatch_fast.LoopFrameState,
    fuel_rem: u64,
    call_pc: usize,
    sp_before: usize,
    c_tags: [*]ValTag,
    copied: usize,
    c_mask_idx: u16,
) TypedVal {
    const callee_func = &fstate.callee_mod.functions[fstate.callee_idx];
    if (c_mask_idx != 0xFFFF) self.reg_file.popInlineMask(c_mask_idx);
    for (0..copied) |k| c_tags[k] = .@"undefined";
    self.reg_file.sp = sp_before;
    syncFuel(self, &fstate.fuel_snap, fuel_rem);
    call_frames_mod.syncVmCallStackForCold(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_mod, fstate.cur_func, fstate.cur_fn_idx, call_pc);
    self.setAbort("r05-execution-abort-oom", callee_func.cold_spans[0]);
    call_frames_mod.unwindAllInLoopFrames(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_frame_idx, fstate.scalars, fstate.tags, fstate.cur_reg_count, fstate.cur_pure);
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
        call_frames_mod.unwindAllInLoopFrames(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_frame_idx, fstate.scalars, fstate.tags, fstate.cur_reg_count, fstate.cur_pure);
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

pub inline fn syncCalleeFramePointers(self: *VmInstance, fstate: *dispatch_fast.LoopFrameState, cf: VmCallFrame) void {
    const same_fn = (cf.caller_fn_idx == fstate.cur_fn_idx and cf.caller_mod == fstate.cur_mod);
    if (cf.caller_mod != fstate.cur_mod) {
        fstate.cur_mod = cf.caller_mod;
        fstate.const_f64 = fstate.cur_mod.const_pool_f64.ptr;
        fstate.compact_descs = fstate.cur_mod.compact_descs.ptr;
    }
    if (!same_fn) {
        fstate.cur_func = cf.caller_func;
        fstate.cur_fn_idx = cf.caller_fn_idx;
        fstate.ops_base = cf.caller_func.predecoded.inst8_stream.ptr;
        fstate.side16_base = cf.caller_func.predecoded.fused_stream.ptr;
        fstate.array_ics = cf.caller_func.predecoded.array_ics.ptr;
        fstate.blocks = cf.caller_func.predecoded.fused_blocks.ptr;
        fstate.cur_reg_count = cf.caller_reg_count;
    }
    fstate.cur_base_sp = cf.caller_base_sp;
    fstate.cur_frame_idx = cf.caller_frame_idx;
    fstate.scalars = cf.caller_scalars;
    fstate.tags = cf.caller_tags;
    if (fstate.vregs_ever_active and self.call_frames.vreg_side.len > self.call_frames.sp) {
        const vs = self.call_frames.vreg_side[self.call_frames.sp];
        fstate.cur_vreg_base = vs.caller_vreg_base;
        fstate.cur_vreg_stride = vs.caller_vreg_stride;
        if (self.reg_file.vregs.len > 0) {
            fstate.vregs = self.reg_file.vregs.ptr + vs.caller_vreg_base;
        }
    }
    if (cf.caller_frame_idx == call_frames_mod.NO_ACTIVE_FRAME) {
        fstate.cur_mask = &cf.caller_func.predecoded.may_hold_ref;
        fstate.cur_pure = true;
    } else {
        const caller_af = &self.reg_file.frames.items[fstate.cur_frame_idx];
        fstate.cur_mask = self.reg_file.maskPtrFor(caller_af);
        fstate.cur_pure = caller_af.is_pure_scalar_frame;
    }
}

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
        const cf = popCalleeFrame(self, fstate.scalars, fstate.tags, fstate.cur_reg_count, fstate.cur_mask, fstate.cur_pure);
        syncCalleeFramePointers(self, fstate, cf);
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
    const meta_slice = fstate.cur_func.predecoded.cold.fused_meta;
    const s16_slice = fstate.cur_func.predecoded.fused_stream;
    if (cur_pc < meta_slice.len and cur_pc < s16_slice.len) {
        const cur_s16 = s16_slice[cur_pc];
        if (cur_s16.op != @intFromEnum(bc.Op.guard_fn_id) and cur_s16.op != @intFromEnum(bc.Op.guard_shape)) {
            const is_br_deopt = predecode.isCondOrUncondBranchOp(cur_s16.op);
            const same_callee = !is_br_deopt or
                (fstate.deopt_tgt_pc < meta_slice.len and meta_slice[fstate.deopt_tgt_pc].orig_pc == meta_slice[cur_pc].orig_pc);
            if (same_callee) {
                const rsv = meta_slice[cur_pc].reserved;
                if (rsv != 0) {
                    if ((rsv & predecode.META_INLINE_FUEL_REFUND) != 0 and fstate.fuel_enabled) {
                        fuel_rem_ptr.* += 1;
                    }
                    phys_ops_ptr.* -|= @as(u64, rsv & predecode.META_INLINE_PHYS_MASK);
                }
            }
        }
    }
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
        fstate.tags,
        fstate.cur_reg_count,
        fstate.cur_mask,
        fstate.cur_pure,
        fstate.cur_vreg_base,
        fstate.deopt_orig_pc,
    );
    phys_ops_ptr.* = self.phys_ops;
    fuel_rem_ptr.* = self.fuel;
    fstate.fuel_snap = self.fuel;
    if (fstate.cur_frame_idx == call_frames_mod.NO_ACTIVE_FRAME) {
        fstate.cur_mask = &fstate.cur_func.predecoded.may_hold_ref;
        fstate.cur_pure = true;
    } else {
        const af = &self.reg_file.frames.items[fstate.cur_frame_idx];
        fstate.cur_mask = self.reg_file.maskPtrFor(af);
        fstate.cur_pure = af.is_pure_scalar_frame;
    }
    if (self.failed) {
        call_frames_mod.unwindAllInLoopFrames(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_frame_idx, fstate.scalars, fstate.tags, fstate.cur_reg_count, fstate.cur_pure);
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
        const cf = popCalleeFrame(self, fstate.scalars, fstate.tags, fstate.cur_reg_count, fstate.cur_mask, fstate.cur_pure);
        syncCalleeFramePointers(self, fstate, cf);
        return .{ .goto_unwind = cf.call_pc };
    }
    fstate.ret_val = rv;
    fstate.ret_tag = rv.tag;
    fstate.ret_raw = if (rv.tag.isManagedRef()) (if (rv.obj_ptr) |o| @intFromPtr(o) else 0) else rv.payload;
    return .goto_return;
}

pub noinline fn execCallHostInLoopCold(
    self: *VmInstance,
    fstate: *dispatch_fast.LoopFrameState,
    fuel_rem_ptr: *u64,
    phys_ops_ptr: *u64,
    phys_limit: u64,
    blk_cost: u64,
    cur_pc: usize,
    s16: PredecodedInst,
) ColdStateOutcome {
    syncFuel(self, &fstate.fuel_snap, fuel_rem_ptr.*);
    call_frames_mod.syncVmCallStackForCold(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_mod, fstate.cur_func, fstate.cur_fn_idx, cur_pc);
    const tctx = TrapCtx{ .func = fstate.cur_func, .use_fused = true, .blk_start = fstate.blk_start, .blk_base_phys = phys_ops_ptr.*, .cur_pc = cur_pc };
    self.phys_ops = phys_ops_ptr.* + blk_cost;
    self.cur_pc = fstate.cur_func.predecoded.origPcAt(true, cur_pc, 0);

    const str_idx: usize = @intCast(s16.imm32);
    const name_u16 = fstate.cur_mod.const_pool_str[str_idx];
    var dummy_mask: RefBitSet = undefined;
    var tmp_fctx = FrameExecCtx{
        .frame = .{
            .scalars = fstate.scalars,
            .tags = fstate.tags,
            .len = fstate.cur_reg_count,
            .may_hold_ref = fstate.cur_mask,
            .is_pure_scalar = fstate.cur_pure,
            .vreg_file = &self.reg_file,
            .vreg_base = fstate.cur_vreg_base,
            .vreg_map = fstate.cur_func.predecoded.vreg_map,
            .vec_store = &self.rt.vec_store,
        },
        .frame_idx = fstate.cur_frame_idx,
        .eff_mask = &dummy_mask,
        .base_sp = fstate.cur_base_sp,
    };

    var handled = false;
    if (name_u16.len >= spatial_builtins.BuiltinPrefix.len) {
        if (self.rt.ecs_p4_destroy_fn == null) {
            self.rt.ecs_p4_destroy_fn = &spatial_builtins.destroyOpaqueState;
        }
        var stack_buf: [16]TypedVal = undefined;
        var mat = tmp_fctx.frame.materializeTypedArgs(s16.a, s16.b, &stack_buf, self.rt.allocator) catch {
            self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
            self.call_stack_len = fstate.entry_cs_len;
            call_frames_mod.unwindAllInLoopFrames(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_frame_idx, fstate.scalars, fstate.tags, fstate.cur_reg_count, fstate.cur_pure);
            return .{ .exit = TypedVal.undef() };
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
                handled = true;
                self.storeCallResult(fstate.cur_func, &tmp_fctx, s16.dst, .{
                    .tag = @enumFromInt(v.tag),
                    .payload = v.payload,
                    .obj_ptr = v.asGcPtr(),
                });
            },
            .err => |code| {
                handled = true;
                self.trapAt(tctx, 0, 1, if (code == 12) "r01-t-oom" else "r01-t-invalid-handle", "r05-host-call");
            },
        }
    }
    if (!handled) {
        if (self.host_fn_hook) |hook| {
        var stack_buf: [16]TypedVal = undefined;
        var mat = tmp_fctx.frame.materializeTypedArgs(s16.a, s16.b, &stack_buf, self.rt.allocator) catch {
            self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
            self.call_stack_len = fstate.entry_cs_len;
            call_frames_mod.unwindAllInLoopFrames(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_frame_idx, fstate.scalars, fstate.tags, fstate.cur_reg_count, fstate.cur_pure);
            return .{ .exit = TypedVal.undef() };
        };
        defer mat.deinit(self.rt.allocator);
        const hr = hook.call_fn(hook.ctx, self, name_u16, mat.slice);
        if (hr.handled) {
            handled = true;
            const rv = self.applyHotDispatchResult(hr, tctx.span(0));
            if (!self.failed and !self.exc_active) {
                if (rv.tag.isManagedRef() and rv.obj_ptr != null and fstate.cur_frame_idx == call_frames_mod.NO_ACTIVE_FRAME) {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-invalid-frame");
                } else {
                    self.storeCallResult(fstate.cur_func, &tmp_fctx, s16.dst, rv);
                }
            }
        }
        }
    }
    if (!handled and !self.failed and !self.exc_active) {
        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r05-host-call");
    }

    self.call_stack_len = fstate.entry_cs_len;
    fuel_rem_ptr.* = self.fuel;
    fstate.fuel_snap = self.fuel;
    if (fstate.cur_frame_idx == call_frames_mod.NO_ACTIVE_FRAME) {
        fstate.cur_mask = &fstate.cur_func.predecoded.may_hold_ref;
        fstate.cur_pure = true;
    } else {
        const af = &self.reg_file.frames.items[fstate.cur_frame_idx];
        fstate.cur_mask = self.reg_file.maskPtrFor(af);
        fstate.cur_pure = af.is_pure_scalar_frame;
    }
    fstate.active_arena = self.rt.activeArena();
    fstate.sc_epoch = fstate.active_arena.rewind_epoch ^ @intFromPtr(fstate.active_arena);
    if (self.failed) {
        call_frames_mod.unwindAllInLoopFrames(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_frame_idx, fstate.scalars, fstate.tags, fstate.cur_reg_count, fstate.cur_pure);
        return .{ .exit = TypedVal.undef() };
    }
    if (self.exc_active) {
        return .{ .goto_unwind = cur_pc };
    }
    phys_ops_ptr.* = self.phys_ops;
    const next_pc = cur_pc + 1;
    const next_blk = fstate.cur_func.predecoded.fused_blocks.ptr[next_pc];
    if (phys_ops_ptr.* + next_blk.phys_cost > phys_limit) {
        fstate.deopt_orig_pc = fstate.cur_func.predecoded.cold.origPcAt(next_pc);
        return .goto_deopt;
    }
    return .{ .jump_tgt = next_pc };
}

pub noinline fn handleStateSlowOpCold(
    self: *VmInstance,
    fstate: *dispatch_fast.LoopFrameState,
    fuel_rem_ptr: *u64,
    phys_ops_ptr: *u64,
    phys_limit: u64,
    blk_cost: u64,
    cur_pc: usize,
    raw_ins: PredecodedInst,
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
        fstate.tags,
        fstate.cur_reg_count,
        fstate.cur_mask,
        fstate.cur_pure,
        fstate.cur_vreg_base,
        raw_ins,
    );
    fuel_rem_ptr.* = self.fuel;
    fstate.fuel_snap = self.fuel;
    if (fstate.cur_frame_idx == call_frames_mod.NO_ACTIVE_FRAME) {
        fstate.cur_mask = &fstate.cur_func.predecoded.may_hold_ref;
        fstate.cur_pure = true;
    } else {
        const af = &self.reg_file.frames.items[fstate.cur_frame_idx];
        fstate.cur_mask = self.reg_file.maskPtrFor(af);
        fstate.cur_pure = af.is_pure_scalar_frame;
    }
    if (self.failed) {
        call_frames_mod.unwindAllInLoopFrames(self, fstate.entry_cf_sp, fstate.entry_cs_len, fstate.cur_frame_idx, fstate.scalars, fstate.tags, fstate.cur_reg_count, fstate.cur_pure);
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
            phys_ops_ptr.* += predecode.prefixPhysCost(fstate.cur_func.predecoded.fused_stream, fstate.blk_start, cur_pc, raw_ins.phys_cost);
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
            fstate.ret_tag = rv.tag;
            fstate.ret_raw = if (rv.tag.isManagedRef()) (if (rv.obj_ptr) |o| @intFromPtr(o) else 0) else rv.payload;
            return .goto_return;
        },
    }
}
