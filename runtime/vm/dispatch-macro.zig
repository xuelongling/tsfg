// SPDX-License-Identifier: MIT
//! Phase 5 S9 Guard & Pre-Baked `W^X` Macro-Opcode Execution Engine (Opcodes `174..183`).
//!
//! Executes:
//!   - `174` (`guard_fn_id`): single-branch monomorphic closure `fn_idx`, `ValTag`, or vtable
//!     `type_id` guard; on miss immediately signals `.deopt_unfused` (fused tier) or `.jump` (unfused).
//!   - `175` (`guard_shape`): single-branch monomorphic `GcObject.type_id` (+ min-fields) guard.
//!   - `176..183`: 8 banks × 8 sub-opcodes = 64 pre-baked `W^X`-safe macro ops covering
//!     i32/f32/f64/i64 compound math, Vec2f/Vec3f strict non-FMA math, compare+branch & metered
//!     loop backedges, monomorphic field IC math, Array/Span/ScratchSpan indexed math, and ECS
//!     DynamicChunk SoA `load2_arith_store` patterns.
//!
//! Strict IEEE-754 Determinism:
//!   Every floating-point macro uses `@setFloatMode(.strict)`, two-step non-FMA rounding
//!   via `numeric_ops.strict*`, and Canonical Quiet NaN normalization (`0x7fc00000` / `0x7ff8000000000000`).

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const numeric_ops = @import("../core/numeric-ops.zig");
const predecode = @import("predecode.zig");
const reg_file_mod = @import("reg-file.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const dispatch_objects = @import("dispatch-objects.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const Op = bc.Op;
const ValTag = bc.ValTag;
const TypedVal = types.TypedVal;
const RegFrame = reg_file_mod.RegFrame;
const TrapCtx = dispatch_fast.TrapCtx;
const StepOutcome = dispatch_fast.StepOutcome;
const vec_math = rt_mod.vec_math;

inline fn strictAddF32Val(a: f32, b: f32) f32 {
    return @bitCast(numeric_ops.strictAddF32(a, b));
}

inline fn strictSubF32Val(a: f32, b: f32) f32 {
    return @bitCast(numeric_ops.strictSubF32(a, b));
}

inline fn strictMulF32Val(a: f32, b: f32) f32 {
    return @bitCast(numeric_ops.strictMulF32(a, b));
}

inline fn strictClampF32Bits(x: f32, lo: f32, hi: f32) u32 {
    @setFloatMode(.strict);
    if (std.math.isNan(x) or std.math.isNan(lo) or std.math.isNan(hi)) {
        return types.CANON_NAN_F32;
    }
    if (x < lo) return @bitCast(lo);
    if (x > hi) return @bitCast(hi);
    return @bitCast(x);
}

inline fn strictAddF64Val(a: f64, b: f64) f64 {
    return @bitCast(numeric_ops.strictAddF64(a, b));
}

inline fn strictSubF64Val(a: f64, b: f64) f64 {
    return @bitCast(numeric_ops.strictSubF64(a, b));
}

inline fn strictMulF64Val(a: f64, b: f64) f64 {
    return @bitCast(numeric_ops.strictMulF64(a, b));
}

inline fn strictClampF64Bits(x: f64, lo: f64, hi: f64) u64 {
    @setFloatMode(.strict);
    if (std.math.isNan(x) or std.math.isNan(lo) or std.math.isNan(hi)) {
        return types.CANON_NAN_F64;
    }
    if (x < lo) return @bitCast(lo);
    if (x > hi) return @bitCast(hi);
    return @bitCast(x);
}

inline fn guardMissOutcome(ins: predecode.PredecodedInst, tctx: TrapCtx) StepOutcome {
    if (tctx.use_fused) return .{ .deopt_unfused = ins.extra };
    return .{ .jump = ins.dst };
}

inline fn loadObjFieldScalar(active_mod: *const bc.VerifiedModule, base_mod: *const bc.VerifiedModule, obj: *gc_mod.GcObject, fidx: usize) TypedVal {
    if (obj.isCompact8()) return dispatch_objects.readCompact8Field(active_mod, base_mod, obj, fidx);
    if (obj.isCompact()) return TypedVal.undef();
    if (1 + 2 * fidx + 1 >= obj.scalars.len) {
        return TypedVal.undef();
    }
    const raw_tag: u8 = @truncate(obj.scalars[1 + 2 * fidx]);
    const tag: ValTag = std.enums.fromInt(ValTag, raw_tag) orelse .@"undefined";
    const payload = obj.scalars[1 + 2 * fidx + 1];
    if (tag.isManagedRef()) {
        if (fidx < obj.edges.len) {
            return if (obj.edges[fidx]) |child| TypedVal.fromManaged(tag, child) else TypedVal.nullVal();
        }
        return TypedVal.nullVal();
    }
    return .{ .tag = tag, .payload = payload };
}

inline fn loadContainerElem(
    self: *VmInstance,
    frame: RegFrame,
    recv_reg: u16,
    idx_i: i64,
    tctx: TrapCtx,
) ?TypedVal {
    const tag = frame.readTag(recv_reg);
    if (tag == .scratch_span) {
        if (idx_i < 0 or idx_i > 0xFFFF_FFFF) {
            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-scratch");
            return null;
        }
        const elem = self.rt.activeArena().scratchHandleGet(frame.readRaw(recv_reg), @intCast(idx_i)) catch |err| {
            if (err == error.SpanExpired) {
                self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-scratch");
            } else if (err == error.IndexOutOfBounds) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-scratch");
            } else {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-scratch");
            }
            return null;
        };
        return TypedVal.fromTsfgVal(elem);
    }
    const obj = frame.getManagedObj(recv_reg) orelse {
        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector");
        return null;
    };
    if (idx_i < 0 or idx_i > 0xFFFF_FFFF) {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-vector");
        return null;
    }
    const idx: u32 = @intCast(idx_i);
    if (!obj.isCompact() and tag == .array and obj.kind == .array_backing) {
        const elem = rt_mod.R06Runtime.arrayGet(obj, idx) catch {
            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-vector");
            return null;
        };
        return TypedVal.fromTsfgVal(elem);
    }
    if (!obj.isCompact() and tag == .span and obj.kind == .span_obj) {
        const elem = rt_mod.R06Runtime.spanGet(obj, idx) catch |err| {
            if (err == error.SpanExpired) {
                self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-span");
            } else {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-span");
            }
            return null;
        };
        return TypedVal.fromTsfgVal(elem);
    }
    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector");
    return null;
}

inline fn readEcsColRawF32(
    self: *VmInstance,
    chunk: *const types.EcsChunkContext,
    col_idx: usize,
    field_idx: usize,
    row_i: i32,
    tctx: TrapCtx,
) ?f32 {
    if (col_idx >= chunk.cols.len) {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
        return null;
    }
    const col = chunk.cols[col_idx];
    if (row_i < 0 or @as(usize, @intCast(row_i)) >= col.row_count) {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
        return null;
    }
    if (col.field_kinds.len > 0) {
        if (field_idx >= col.field_kinds.len or col.field_kinds[field_idx] != .f32) {
            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
            return null;
        }
    }
    const row_u: usize = @intCast(row_i);
    if (field_idx < col.soa_field_buffers.len) {
        const fb = col.soa_field_buffers[field_idx];
        const off = row_u * 4;
        if (off + 4 > fb.len) {
            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
            return null;
        }
        return @bitCast(std.mem.readInt(u32, fb[off..][0..4], .little));
    }
    const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * 4;
    if (field_off + 4 > col.stride) {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
        return null;
    }
    const byte_pos = row_u * col.stride + field_off;
    return @bitCast(std.mem.readInt(u32, col.ptr[byte_pos..][0..4], .little));
}

inline fn writeEcsColRawF32(
    self: *VmInstance,
    chunk: *const types.EcsChunkContext,
    col_idx: usize,
    field_idx: usize,
    row_i: i32,
    bits: u32,
    tctx: TrapCtx,
) bool {
    if (col_idx >= chunk.cols.len) {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
        return false;
    }
    const col = chunk.cols[col_idx];
    if (!col.writable) {
        self.trapAt(tctx, 0, 1, "r01-t-borrow-conflict", "r10-ecs");
        return false;
    }
    if (row_i < 0 or @as(usize, @intCast(row_i)) >= col.row_count) {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
        return false;
    }
    if (col.field_kinds.len > 0) {
        if (field_idx >= col.field_kinds.len or col.field_kinds[field_idx] != .f32) {
            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
            return false;
        }
    }
    const row_u: usize = @intCast(row_i);
    const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * 4;
    if (field_idx < col.soa_field_buffers.len) {
        const fb = col.soa_field_buffers[field_idx];
        const off = row_u * 4;
        if (off + 4 > fb.len) {
            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
            return false;
        }
        std.mem.writeInt(u32, fb[off..][0..4], bits, .little);
        if (col.sync_aos_on_write and field_off + 4 <= col.stride) {
            const aos_pos = row_u * col.stride + field_off;
            @memcpy(col.ptr[aos_pos..][0..4], fb[off..][0..4]);
        }
        return true;
    }
    if (field_off + 4 > col.stride) {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
        return false;
    }
    const byte_pos = row_u * col.stride + field_off;
    std.mem.writeInt(u32, col.ptr[byte_pos..][0..4], bits, .little);
    return true;
}

inline fn readEcsColRawI32(
    self: *VmInstance,
    chunk: *const types.EcsChunkContext,
    col_idx: usize,
    field_idx: usize,
    row_i: i32,
    tctx: TrapCtx,
) ?i32 {
    if (col_idx >= chunk.cols.len) {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
        return null;
    }
    const col = chunk.cols[col_idx];
    if (row_i < 0 or @as(usize, @intCast(row_i)) >= col.row_count) {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
        return null;
    }
    if (col.field_kinds.len > 0) {
        if (field_idx >= col.field_kinds.len or col.field_kinds[field_idx] != .i32) {
            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
            return null;
        }
    }
    const row_u: usize = @intCast(row_i);
    if (field_idx < col.soa_field_buffers.len) {
        const fb = col.soa_field_buffers[field_idx];
        const off = row_u * 4;
        if (off + 4 > fb.len) {
            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
            return null;
        }
        return std.mem.readInt(i32, fb[off..][0..4], .little);
    }
    const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * 4;
    if (field_off + 4 > col.stride) {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
        return null;
    }
    const byte_pos = row_u * col.stride + field_off;
    return std.mem.readInt(i32, col.ptr[byte_pos..][0..4], .little);
}

inline fn writeEcsColRawI32(
    self: *VmInstance,
    chunk: *const types.EcsChunkContext,
    col_idx: usize,
    field_idx: usize,
    row_i: i32,
    val: i32,
    tctx: TrapCtx,
) bool {
    if (col_idx >= chunk.cols.len) {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
        return false;
    }
    const col = chunk.cols[col_idx];
    if (!col.writable) {
        self.trapAt(tctx, 0, 1, "r01-t-borrow-conflict", "r10-ecs");
        return false;
    }
    if (row_i < 0 or @as(usize, @intCast(row_i)) >= col.row_count) {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
        return false;
    }
    if (col.field_kinds.len > 0) {
        if (field_idx >= col.field_kinds.len or col.field_kinds[field_idx] != .i32) {
            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
            return false;
        }
    }
    const row_u: usize = @intCast(row_i);
    const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * 4;
    if (field_idx < col.soa_field_buffers.len) {
        const fb = col.soa_field_buffers[field_idx];
        const off = row_u * 4;
        if (off + 4 > fb.len) {
            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
            return false;
        }
        std.mem.writeInt(i32, fb[off..][0..4], val, .little);
        if (col.sync_aos_on_write and field_off + 4 <= col.stride) {
            const aos_pos = row_u * col.stride + field_off;
            @memcpy(col.ptr[aos_pos..][0..4], fb[off..][0..4]);
        }
        return true;
    }
    if (field_off + 4 > col.stride) {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
        return false;
    }
    const byte_pos = row_u * col.stride + field_off;
    std.mem.writeInt(i32, col.ptr[byte_pos..][0..4], val, .little);
    return true;
}

/// Unified dispatcher for Phase 5 S9 opcodes `174..183` (guards + 64 pre-baked `W^X` macro ops).
pub fn execGuardOrMacroOp(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    frame: RegFrame,
    ins: predecode.PredecodedInst,
    op_e: Op,
    tctx: TrapCtx,
) StepOutcome {
    switch (op_e) {
        .guard_fn_id => {
            const mode: bc.GuardFnMode = @enumFromInt(ins.b);
            switch (mode) {
                .closure_fn_id => {
                    const expected_fn: u32 = @bitCast(ins.imm32);
                    if (self.hot_dispatch_hook != null) return guardMissOutcome(ins, tctx);
                    const cl = frame.getManagedObjWithTag(ins.a, .closure) orelse return guardMissOutcome(ins, tctx);
                    if (cl.isCompact() or cl.kind != .closure_obj or cl.aux_u32 != expected_fn) return guardMissOutcome(ins, tctx);
                    if (cl.scalars.len < 2 or cl.scalars[1] != @intFromPtr(active_mod)) return guardMissOutcome(ins, tctx);
                    if (self.resolveLiveCellId(active_mod, expected_fn)) |base_idx| {
                        if (base_idx < self.hot_slots.len and self.hot_slots[base_idx].current.code_version > 1) {
                            return guardMissOutcome(ins, tctx);
                        }
                    }
                    return .next;
                },
                .val_tag => {
                    const expected_tag: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
                    if (@intFromEnum(frame.readTag(ins.a)) != expected_tag) return guardMissOutcome(ins, tctx);
                    return .next;
                },
                .vtable_type_id => {
                    const expected_tid: u32 = @bitCast(ins.imm32);
                    if (self.hot_dispatch_hook != null) return guardMissOutcome(ins, tctx);
                    const obj = frame.getManagedObj(ins.a) orelse return guardMissOutcome(ins, tctx);
                    if (obj.getTypeId() != @as(u64, expected_tid)) return guardMissOutcome(ins, tctx);
                    if (self.code_version_epoch > 1) {
                        if (active_mod.findTypeEntry(expected_tid)) |te| {
                            for (te.vtable_fn_indices) |vfn_idx| {
                                if (vfn_idx == 0xFFFFFFFF) continue;
                                if (self.resolveLiveCellId(active_mod, vfn_idx)) |base_idx| {
                                    if (base_idx < self.hot_slots.len and self.hot_slots[base_idx].current.code_version > 1) {
                                        return guardMissOutcome(ins, tctx);
                                    }
                                }
                            }
                        }
                    }
                    return .next;
                },
                .direct_fn_unpatched => {
                    const expected_fn: u32 = @bitCast(ins.imm32);
                    if (self.hot_dispatch_hook != null) return guardMissOutcome(ins, tctx);
                    if (self.code_version_epoch > 1) {
                        if (self.resolveLiveCellId(active_mod, expected_fn)) |base_idx| {
                            if (base_idx < self.hot_slots.len and self.hot_slots[base_idx].current.code_version > 1) {
                                return guardMissOutcome(ins, tctx);
                            }
                        }
                    }
                    return .next;
                },
            }
        },
        .guard_shape => {
            const expected_tid: u64 = @as(u32, @bitCast(ins.imm32));
            const obj = frame.getManagedObj(ins.a) orelse return guardMissOutcome(ins, tctx);
            if (obj.getTypeId() != expected_tid) return guardMissOutcome(ins, tctx);
            if (ins.b > 0) {
                const need: usize = ins.b;
                if (obj.isCompact8()) {
                    const c8 = obj.asCompact8Const();
                    if (need > @as(usize, c8.getNumScalars()) + @as(usize, c8.getNumEdges())) return guardMissOutcome(ins, tctx);
                } else if (obj.isCompact16()) {
                    const c16 = obj.asCompactConst();
                    if (need > @as(usize, c16.num_scalars) + @as(usize, c16.num_edges)) return guardMissOutcome(ins, tctx);
                } else if (1 + 2 * need > obj.scalars.len) return guardMissOutcome(ins, tctx);
            }
            return .next;
        },
        .macro_arith_i32 => {
            const sub: bc.MacroArithI32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            const av = frame.readI32(ins.a);
            const bv = frame.readI32(ins.b);
            const res: i32 = switch (sub) {
                .madd_i32 => (av *% bv) +% frame.readI32(bc.unpackMacroRegC(ins.imm32)),
                .msub_i32 => (av *% bv) -% frame.readI32(bc.unpackMacroRegC(ins.imm32)),
                .add_mul_imm_i32 => (av +% bv) *% bc.unpackMacroImm29(ins.imm32),
                .mul_add_imm_i32 => (av *% bv) +% bc.unpackMacroImm29(ins.imm32),
                .scale_add_i32 => (av *% bc.unpackMacroImm29(ins.imm32)) +% bv,
                .scale_sub_i32 => (av *% bc.unpackMacroImm29(ins.imm32)) -% bv,
                .shl_add_i32 => blk: {
                    if (bv < 0 or bv >= 32) {
                        self.trapAt(tctx, 0, 1, "r01-t-shift-count", "r01-shifts");
                        return .{ .ret = TypedVal.undef() };
                    }
                    const sh: u5 = @intCast(bv);
                    break :blk (av << sh) +% frame.readI32(bc.unpackMacroRegC(ins.imm32));
                },
                .clamp_i32 => blk: {
                    const hi = frame.readI32(bc.unpackMacroRegC(ins.imm32));
                    const clamped_lo = if (av < bv) bv else av;
                    break :blk if (clamped_lo > hi) hi else clamped_lo;
                },
            };
            frame.writeI32(ins.dst, res);
            return .next;
        },
        .macro_arith_f32 => {
            const sub: bc.MacroArithF32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            const av = frame.readF32(ins.a);
            const bv = frame.readF32(ins.b);
            const bits: u32 = switch (sub) {
                .madd_f32 => numeric_ops.strictAddF32(strictMulF32Val(av, bv), frame.readF32(bc.unpackMacroRegC(ins.imm32))),
                .msub_f32 => numeric_ops.strictSubF32(strictMulF32Val(av, bv), frame.readF32(bc.unpackMacroRegC(ins.imm32))),
                .nmadd_f32 => numeric_ops.strictSubF32(frame.readF32(bc.unpackMacroRegC(ins.imm32)), strictMulF32Val(av, bv)),
                .lerp_f32 => blk: {
                    const tv = frame.readF32(bc.unpackMacroRegC(ins.imm32));
                    const diff = strictSubF32Val(bv, av);
                    break :blk numeric_ops.strictAddF32(av, strictMulF32Val(diff, tv));
                },
                .clamp_f32 => strictClampF32Bits(av, bv, frame.readF32(bc.unpackMacroRegC(ins.imm32))),
                .clamp_lerp_f32 => blk: {
                    const t_raw = frame.readF32(bc.unpackMacroRegC(ins.imm32));
                    const t_clamped: f32 = @bitCast(strictClampF32Bits(t_raw, 0.0, 1.0));
                    const diff = strictSubF32Val(bv, av);
                    break :blk numeric_ops.strictAddF32(av, strictMulF32Val(diff, t_clamped));
                },
                .step_damp_f32 => blk: {
                    const dt = frame.readF32(bc.unpackMacroRegC(ins.imm32));
                    const damp = frame.readF32(bc.unpackMacroRegD(ins.imm32));
                    const v_next = strictAddF32Val(av, strictMulF32Val(bv, dt));
                    break :blk numeric_ops.strictMulF32(v_next, damp);
                },
                .square_add_f32 => numeric_ops.strictAddF32(strictMulF32Val(av, av), strictMulF32Val(bv, bv)),
            };
            frame.writeF32Bits(ins.dst, bits);
            return .next;
        },
        .macro_arith_f64 => {
            const sub: bc.MacroArithF64 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            switch (sub) {
                .madd_i64 => {
                    const res = (frame.readI64(ins.a) *% frame.readI64(ins.b)) +% frame.readI64(bc.unpackMacroRegC(ins.imm32));
                    frame.writeI64(ins.dst, res);
                    return .next;
                },
                .add_imm_i64 => {
                    const res = frame.readI64(ins.a) +% @as(i64, bc.unpackMacroImm29(ins.imm32));
                    frame.writeI64(ins.dst, res);
                    return .next;
                },
                else => {},
            }
            const av = frame.readF64(ins.a);
            const bv = frame.readF64(ins.b);
            const bits: u64 = switch (sub) {
                .madd_f64 => numeric_ops.strictAddF64(strictMulF64Val(av, bv), frame.readF64(bc.unpackMacroRegC(ins.imm32))),
                .msub_f64 => numeric_ops.strictSubF64(strictMulF64Val(av, bv), frame.readF64(bc.unpackMacroRegC(ins.imm32))),
                .nmadd_f64 => numeric_ops.strictSubF64(frame.readF64(bc.unpackMacroRegC(ins.imm32)), strictMulF64Val(av, bv)),
                .lerp_f64 => blk: {
                    const tv = frame.readF64(bc.unpackMacroRegC(ins.imm32));
                    const diff = strictSubF64Val(bv, av);
                    break :blk numeric_ops.strictAddF64(av, strictMulF64Val(diff, tv));
                },
                .clamp_f64 => strictClampF64Bits(av, bv, frame.readF64(bc.unpackMacroRegC(ins.imm32))),
                .square_add_f64 => numeric_ops.strictAddF64(strictMulF64Val(av, av), strictMulF64Val(bv, bv)),
                .madd_i64, .add_imm_i64 => unreachable,
            };
            frame.writeF64Bits(ins.dst, bits);
            return .next;
        },
        .macro_vec_math => {
            const sub: bc.MacroVecMath = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            switch (sub) {
                .vec2_dot_regs => {
                    const p0 = strictMulF32Val(frame.readF32(ins.a), frame.readF32(ins.b));
                    const p1 = strictMulF32Val(frame.readF32(ins.a + 1), frame.readF32(ins.b + 1));
                    frame.writeF32Bits(ins.dst, numeric_ops.strictAddF32(p0, p1));
                },
                .vec3_dot_regs => {
                    const p0 = strictMulF32Val(frame.readF32(ins.a), frame.readF32(ins.b));
                    const p1 = strictMulF32Val(frame.readF32(ins.a + 1), frame.readF32(ins.b + 1));
                    const p2 = strictMulF32Val(frame.readF32(ins.a + 2), frame.readF32(ins.b + 2));
                    frame.writeF32Bits(ins.dst, numeric_ops.strictAddF32(strictAddF32Val(p0, p1), p2));
                },
                .vec2_madd_regs => {
                    const s = frame.readF32(bc.unpackMacroRegC(ins.imm32));
                    const r0 = numeric_ops.strictAddF32(frame.readF32(ins.a), strictMulF32Val(frame.readF32(ins.b), s));
                    const r1 = numeric_ops.strictAddF32(frame.readF32(ins.a + 1), strictMulF32Val(frame.readF32(ins.b + 1), s));
                    frame.writeF32Bits(ins.dst, r0);
                    frame.writeF32Bits(ins.dst + 1, r1);
                },
                .vec3_madd_regs => {
                    const s = frame.readF32(bc.unpackMacroRegC(ins.imm32));
                    const r0 = numeric_ops.strictAddF32(frame.readF32(ins.a), strictMulF32Val(frame.readF32(ins.b), s));
                    const r1 = numeric_ops.strictAddF32(frame.readF32(ins.a + 1), strictMulF32Val(frame.readF32(ins.b + 1), s));
                    const r2 = numeric_ops.strictAddF32(frame.readF32(ins.a + 2), strictMulF32Val(frame.readF32(ins.b + 2), s));
                    frame.writeF32Bits(ins.dst, r0);
                    frame.writeF32Bits(ins.dst + 1, r1);
                    frame.writeF32Bits(ins.dst + 2, r2);
                },
                .vec2_dist_sq_regs => {
                    const dx = strictSubF32Val(frame.readF32(ins.a), frame.readF32(ins.b));
                    const dy = strictSubF32Val(frame.readF32(ins.a + 1), frame.readF32(ins.b + 1));
                    frame.writeF32Bits(ins.dst, numeric_ops.strictAddF32(strictMulF32Val(dx, dx), strictMulF32Val(dy, dy)));
                },
                .vec3_dist_sq_regs => {
                    const dx = strictSubF32Val(frame.readF32(ins.a), frame.readF32(ins.b));
                    const dy = strictSubF32Val(frame.readF32(ins.a + 1), frame.readF32(ins.b + 1));
                    const dz = strictSubF32Val(frame.readF32(ins.a + 2), frame.readF32(ins.b + 2));
                    const dxy = strictAddF32Val(strictMulF32Val(dx, dx), strictMulF32Val(dy, dy));
                    frame.writeF32Bits(ins.dst, numeric_ops.strictAddF32(dxy, strictMulF32Val(dz, dz)));
                },
                .vec2_val_dot => {
                    if (frame.readTag(ins.a) != .vec2f or frame.readTag(ins.b) != .vec2f) {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vec");
                        return .{ .ret = TypedVal.undef() };
                    }
                    const va = vec_math.unpackVec2f(frame.readRaw(ins.a));
                    const vb = vec_math.unpackVec2f(frame.readRaw(ins.b));
                    const p0 = strictMulF32Val(va.x, vb.x);
                    const p1 = strictMulF32Val(va.y, vb.y);
                    frame.writeF32Bits(ins.dst, numeric_ops.strictAddF32(p0, p1));
                },
                .vec2_val_madd => {
                    if (frame.readTag(ins.a) != .vec2f or frame.readTag(ins.b) != .vec2f) {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vec");
                        return .{ .ret = TypedVal.undef() };
                    }
                    const va = vec_math.unpackVec2f(frame.readRaw(ins.a));
                    const vb = vec_math.unpackVec2f(frame.readRaw(ins.b));
                    const s = frame.readF32(bc.unpackMacroRegC(ins.imm32));
                    const rx = strictAddF32Val(va.x, strictMulF32Val(vb.x, s));
                    const ry = strictAddF32Val(va.y, strictMulF32Val(vb.y, s));
                    frame.writeScalar(ins.dst, .vec2f, vec_math.packVec2f(.{ .x = rx, .y = ry }));
                },
            }
            return .next;
        },
        .macro_branch_loop => {
            const sub: bc.MacroBranchLoop = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            switch (sub) {
                .br_if_lt_i32 => return if (frame.readI32(ins.a) < frame.readI32(ins.b)) .{ .jump = ins.dst } else .next,
                .br_if_le_i32 => return if (frame.readI32(ins.a) <= frame.readI32(ins.b)) .{ .jump = ins.dst } else .next,
                .br_if_ge_i32 => return if (frame.readI32(ins.a) >= frame.readI32(ins.b)) .{ .jump = ins.dst } else .next,
                .br_if_gt_i32 => return if (frame.readI32(ins.a) > frame.readI32(ins.b)) .{ .jump = ins.dst } else .next,
                .br_if_eq_i32 => return if (frame.readI32(ins.a) == frame.readI32(ins.b)) .{ .jump = ins.dst } else .next,
                .br_if_ne_i32 => return if (frame.readI32(ins.a) != frame.readI32(ins.b)) .{ .jump = ins.dst } else .next,
                .br_if_lt_imm_i32 => return if (frame.readI32(ins.a) < bc.unpackMacroImm29(ins.imm32)) .{ .jump = ins.dst } else .next,
                .fuel_inc_lt_br_i32 => {
                    if (self.limits.enable_fuel_metering) {
                        if (self.fuel == 0) {
                            self.trapAt(tctx, 0, 1, "r01-t-fuel", "r01-fuel");
                            return .{ .ret = TypedVal.undef() };
                        }
                        self.fuel -= 1;
                        self.fuel_consumed += 1;
                        self.rt.total_fuel_consumed +|= 1;
                    }
                    const next_v = frame.readI32(ins.a) +% bc.unpackMacroImm29(ins.imm32);
                    frame.writeI32(ins.a, next_v);
                    return if (next_v < frame.readI32(ins.b)) .{ .jump = ins.dst } else .next;
                },
            }
        },
        .macro_field_ic => {
            const obj = frame.getManagedObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-references");
                return .{ .ret = TypedVal.undef() };
            };
            const sub: bc.MacroFieldIc = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            switch (sub) {
                .field_get_i32_add => {
                    const f0 = loadObjFieldScalar(active_mod, self.mod, obj, bc.unpackMacroRegC(ins.imm32));
                    frame.writeI32(ins.dst, f0.asI32() +% frame.readI32(ins.b));
                },
                .field_get_f32_add => {
                    const f0 = loadObjFieldScalar(active_mod, self.mod, obj, bc.unpackMacroRegC(ins.imm32));
                    frame.writeF32Bits(ins.dst, numeric_ops.strictAddF32(f0.asF32(), frame.readF32(ins.b)));
                },
                .field_get_f64_add => {
                    const f0 = loadObjFieldScalar(active_mod, self.mod, obj, bc.unpackMacroRegC(ins.imm32));
                    frame.writeF64Bits(ins.dst, numeric_ops.strictAddF64(f0.asF64(), frame.readF64(ins.b)));
                },
                .field_add_i32_store => {
                    const fidx: usize = bc.unpackMacroRegC(ins.imm32);
                    const old_v = loadObjFieldScalar(active_mod, self.mod, obj, fidx);
                    const next_v = old_v.asI32() +% frame.readI32(ins.b);
                    if (obj.isCompact8()) {
                        const ok = dispatch_objects.writeCompact8Field(&self.rt.gc, active_mod, self.mod, obj, fidx, .i32, @as(u32, @bitCast(next_v))) catch {
                            self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                            return .{ .ret = TypedVal.undef() };
                        };
                        if (!ok) {
                            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-references");
                            return .{ .ret = TypedVal.undef() };
                        }
                        if (ins.dst != 0xFFFF) frame.writeI32(ins.dst, next_v);
                    } else {
                        if (obj.isCompact() or 1 + 2 * fidx + 1 >= obj.scalars.len) {
                            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-references");
                            return .{ .ret = TypedVal.undef() };
                        }
                        obj.scalars[1 + 2 * fidx] = @intFromEnum(ValTag.i32);
                        obj.scalars[1 + 2 * fidx + 1] = @as(u32, @bitCast(next_v));
                        if (fidx < obj.edges.len and obj.edges[fidx] != null) {
                            self.rt.gc.writeEdge(obj, fidx, null) catch {
                                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                                return .{ .ret = TypedVal.undef() };
                            };
                        }
                        if (ins.dst != 0xFFFF) frame.writeI32(ins.dst, next_v);
                    }
                },
                .field_add_f32_store => {
                    const fidx: usize = bc.unpackMacroRegC(ins.imm32);
                    const old_v = loadObjFieldScalar(active_mod, self.mod, obj, fidx);
                    const next_bits = numeric_ops.strictAddF32(old_v.asF32(), frame.readF32(ins.b));
                    if (obj.isCompact8()) {
                        const ok = dispatch_objects.writeCompact8Field(&self.rt.gc, active_mod, self.mod, obj, fidx, .f32, next_bits) catch {
                            self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                            return .{ .ret = TypedVal.undef() };
                        };
                        if (!ok) {
                            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-references");
                            return .{ .ret = TypedVal.undef() };
                        }
                        if (ins.dst != 0xFFFF) frame.writeF32Bits(ins.dst, next_bits);
                    } else {
                        if (obj.isCompact() or 1 + 2 * fidx + 1 >= obj.scalars.len) {
                            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-references");
                            return .{ .ret = TypedVal.undef() };
                        }
                        obj.scalars[1 + 2 * fidx] = @intFromEnum(ValTag.f32);
                        obj.scalars[1 + 2 * fidx + 1] = next_bits;
                        if (fidx < obj.edges.len and obj.edges[fidx] != null) {
                            self.rt.gc.writeEdge(obj, fidx, null) catch {
                                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                                return .{ .ret = TypedVal.undef() };
                            };
                        }
                        if (ins.dst != 0xFFFF) frame.writeF32Bits(ins.dst, next_bits);
                    }
                },
                .field_get2_add_i32 => {
                    const f0 = loadObjFieldScalar(active_mod, self.mod, obj, ins.b);
                    const f1 = loadObjFieldScalar(active_mod, self.mod, obj, bc.unpackMacroRegC(ins.imm32));
                    frame.writeI32(ins.dst, f0.asI32() +% f1.asI32());
                },
                .field_get2_madd_f32 => {
                    const f0 = loadObjFieldScalar(active_mod, self.mod, obj, ins.b);
                    const f1 = loadObjFieldScalar(active_mod, self.mod, obj, bc.unpackMacroRegC(ins.imm32));
                    const mul_v = frame.readF32(bc.unpackMacroRegD(ins.imm32));
                    frame.writeF32Bits(ins.dst, numeric_ops.strictAddF32(strictMulF32Val(f0.asF32(), mul_v), f1.asF32()));
                },
                .field_get_mul_add_i32 => {
                    const f0 = loadObjFieldScalar(active_mod, self.mod, obj, bc.unpackMacroRegC(ins.imm32));
                    const f1 = loadObjFieldScalar(active_mod, self.mod, obj, bc.unpackMacroRegD(ins.imm32));
                    frame.writeI32(ins.dst, (f0.asI32() *% frame.readI32(ins.b)) +% f1.asI32());
                },
            }
            return .next;
        },
        .macro_array_span => {
            const sub: bc.MacroArraySpan = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            switch (sub) {
                .arr_get_add_i32 => {
                    const elem = loadContainerElem(self, frame, ins.a, frame.readI64(ins.b), tctx) orelse return .{ .ret = TypedVal.undef() };
                    frame.writeI32(ins.dst, frame.readI32(bc.unpackMacroRegC(ins.imm32)) +% elem.asI32());
                },
                .arr_get_add_f32 => {
                    const elem = loadContainerElem(self, frame, ins.a, frame.readI64(ins.b), tctx) orelse return .{ .ret = TypedVal.undef() };
                    frame.writeF32Bits(ins.dst, numeric_ops.strictAddF32(frame.readF32(bc.unpackMacroRegC(ins.imm32)), elem.asF32()));
                },
                .arr_get_add_f64 => {
                    const elem = loadContainerElem(self, frame, ins.a, frame.readI64(ins.b), tctx) orelse return .{ .ret = TypedVal.undef() };
                    frame.writeF64Bits(ins.dst, numeric_ops.strictAddF64(frame.readF64(bc.unpackMacroRegC(ins.imm32)), elem.asF64()));
                },
                .arr_get_madd_f32 => {
                    const elem = loadContainerElem(self, frame, ins.a, frame.readI64(ins.b), tctx) orelse return .{ .ret = TypedVal.undef() };
                    const acc = frame.readF32(bc.unpackMacroRegC(ins.imm32));
                    const w = frame.readF32(bc.unpackMacroRegD(ins.imm32));
                    frame.writeF32Bits(ins.dst, numeric_ops.strictAddF32(acc, strictMulF32Val(elem.asF32(), w)));
                },
                .arr_get_madd_i32 => {
                    const elem = loadContainerElem(self, frame, ins.a, frame.readI64(ins.b), tctx) orelse return .{ .ret = TypedVal.undef() };
                    const acc = frame.readI32(bc.unpackMacroRegC(ins.imm32));
                    const w = frame.readI32(bc.unpackMacroRegD(ins.imm32));
                    frame.writeI32(ins.dst, acc +% (elem.asI32() *% w));
                },
                .arr_add_store_i32 => {
                    const idx_i = frame.readI64(ins.b);
                    const old_elem = loadContainerElem(self, frame, ins.a, idx_i, tctx) orelse return .{ .ret = TypedVal.undef() };
                    const next_v = old_elem.asI32() +% frame.readI32(bc.unpackMacroRegC(ins.imm32));
                    const tv = TypedVal.fromI32(next_v).toTsfgVal();
                    const rtag = frame.readTag(ins.a);
                    if (rtag == .scratch_span) {
                        self.rt.activeArena().scratchHandleSet(frame.readRaw(ins.a), @intCast(idx_i), tv) catch |err| {
                            switch (err) {
                                error.SpanExpired => self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-scratch"),
                                error.SpanReadOnly => self.trapAt(tctx, 0, 1, "r01-t-span-readonly", "r01-scratch"),
                                error.IndexOutOfBounds => self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-scratch"),
                                else => self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-scratch"),
                            }
                            return .{ .ret = TypedVal.undef() };
                        };
                    } else if (rtag == .array) {
                        var arr_slot = frame.getManagedObj(ins.a);
                        self.rt.arraySet(&arr_slot, @intCast(idx_i), tv) catch |err| {
                            switch (err) {
                                error.BorrowConflict => self.trapAt(tctx, 0, 1, "r01-t-borrow-conflict", "r01-span"),
                                error.IndexOutOfBounds => self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-vector"),
                                error.OutOfMemory => self.abortAt(tctx, 0, 1, "r05-execution-abort-oom"),
                                else => self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector"),
                            }
                            return .{ .ret = TypedVal.undef() };
                        };
                        frame.updateRefPtr(ins.a, arr_slot);
                    } else if (rtag == .span) {
                        const sp_obj = frame.getManagedObjWithTag(ins.a, .span) orelse {
                            self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-span");
                            return .{ .ret = TypedVal.undef() };
                        };
                        if (sp_obj.isCompact() or sp_obj.kind != .span_obj) {
                            self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-span");
                            return .{ .ret = TypedVal.undef() };
                        }
                        if (!rt_mod.R06Runtime.spanIsLive(sp_obj)) {
                            self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-span");
                            return .{ .ret = TypedVal.undef() };
                        }
                        if (!rt_mod.R06Runtime.spanIsMutable(sp_obj)) {
                            self.trapAt(tctx, 0, 1, "r01-t-span-readonly", "r01-span");
                            return .{ .ret = TypedVal.undef() };
                        }
                        self.rt.spanSet(sp_obj, @intCast(idx_i), tv) catch |err| {
                            switch (err) {
                                error.IndexOutOfBounds => self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-span"),
                                error.OutOfMemory => self.abortAt(tctx, 0, 1, "r05-execution-abort-oom"),
                                else => self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-span"),
                            }
                            return .{ .ret = TypedVal.undef() };
                        };
                    } else {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector");
                        return .{ .ret = TypedVal.undef() };
                    }
                    if (ins.dst != 0xFFFF) frame.writeI32(ins.dst, next_v);
                },
                .arr_get_const_add_i32 => {
                    const cidx: i64 = bc.unpackMacroImm29(ins.imm32);
                    const elem = loadContainerElem(self, frame, ins.a, cidx, tctx) orelse return .{ .ret = TypedVal.undef() };
                    frame.writeI32(ins.dst, frame.readI32(ins.b) +% elem.asI32());
                },
                .arr_get_const_add_f32 => {
                    const cidx: i64 = bc.unpackMacroImm29(ins.imm32);
                    const elem = loadContainerElem(self, frame, ins.a, cidx, tctx) orelse return .{ .ret = TypedVal.undef() };
                    frame.writeF32Bits(ins.dst, numeric_ops.strictAddF32(frame.readF32(ins.b), elem.asF32()));
                },
            }
            return .next;
        },
        .macro_soa_ecs => {
            const chunk_idx_i = frame.readI32(ins.a);
            if (chunk_idx_i < 0 or @as(usize, @intCast(chunk_idx_i)) >= self.ecs_chunks.items.len) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r10-ecs");
                return .{ .ret = TypedVal.undef() };
            }
            const chunk = self.ecs_chunks.items[@intCast(chunk_idx_i)];
            const row_i = frame.readI32(ins.b);
            const sub: bc.MacroSoaEcs = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            const col0 = bc.unpackSoaCol0(ins.imm32);
            const f0 = bc.unpackSoaField0(ins.imm32);
            const col1 = bc.unpackSoaCol1(ins.imm32);
            const f1 = bc.unpackSoaField1(ins.imm32);

            switch (sub) {
                .soa_load_add_store_f32 => {
                    const v0 = readEcsColRawF32(self, chunk, col0, f0, row_i, tctx) orelse return .{ .ret = TypedVal.undef() };
                    const out_bits = numeric_ops.strictAddF32(v0, frame.readF32(ins.dst));
                    if (!writeEcsColRawF32(self, chunk, col0, f0, row_i, out_bits, tctx)) return .{ .ret = TypedVal.undef() };
                },
                .soa_load2_add_store_f32 => {
                    const v0 = readEcsColRawF32(self, chunk, col0, f0, row_i, tctx) orelse return .{ .ret = TypedVal.undef() };
                    const v1 = readEcsColRawF32(self, chunk, col1, f1, row_i, tctx) orelse return .{ .ret = TypedVal.undef() };
                    const out_bits = numeric_ops.strictAddF32(v0, v1);
                    if (!writeEcsColRawF32(self, chunk, col0, f0, row_i, out_bits, tctx)) return .{ .ret = TypedVal.undef() };
                },
                .soa_load2_madd_store_f32 => {
                    const v0 = readEcsColRawF32(self, chunk, col0, f0, row_i, tctx) orelse return .{ .ret = TypedVal.undef() };
                    const v1 = readEcsColRawF32(self, chunk, col1, f1, row_i, tctx) orelse return .{ .ret = TypedVal.undef() };
                    const dt = frame.readF32(ins.dst);
                    const out_bits = numeric_ops.strictAddF32(v0, strictMulF32Val(v1, dt));
                    if (!writeEcsColRawF32(self, chunk, col0, f0, row_i, out_bits, tctx)) return .{ .ret = TypedVal.undef() };
                },
                .soa_load2_sub_store_f32 => {
                    const v0 = readEcsColRawF32(self, chunk, col0, f0, row_i, tctx) orelse return .{ .ret = TypedVal.undef() };
                    const v1 = readEcsColRawF32(self, chunk, col1, f1, row_i, tctx) orelse return .{ .ret = TypedVal.undef() };
                    const out_bits = numeric_ops.strictSubF32(v0, v1);
                    if (!writeEcsColRawF32(self, chunk, col0, f0, row_i, out_bits, tctx)) return .{ .ret = TypedVal.undef() };
                },
                .soa_load_mul_store_f32 => {
                    const v0 = readEcsColRawF32(self, chunk, col0, f0, row_i, tctx) orelse return .{ .ret = TypedVal.undef() };
                    const out_bits = numeric_ops.strictMulF32(v0, frame.readF32(ins.dst));
                    if (!writeEcsColRawF32(self, chunk, col0, f0, row_i, out_bits, tctx)) return .{ .ret = TypedVal.undef() };
                },
                .soa_load_add_store_i32 => {
                    const v0 = readEcsColRawI32(self, chunk, col0, f0, row_i, tctx) orelse return .{ .ret = TypedVal.undef() };
                    const out_v = v0 +% frame.readI32(ins.dst);
                    if (!writeEcsColRawI32(self, chunk, col0, f0, row_i, out_v, tctx)) return .{ .ret = TypedVal.undef() };
                },
                .soa_load2_add_i32 => {
                    const v0 = readEcsColRawI32(self, chunk, col0, f0, row_i, tctx) orelse return .{ .ret = TypedVal.undef() };
                    const v1 = readEcsColRawI32(self, chunk, col1, f1, row_i, tctx) orelse return .{ .ret = TypedVal.undef() };
                    frame.writeI32(ins.dst, v0 +% v1);
                },
                .soa_load2_madd_f32 => {
                    const v0 = readEcsColRawF32(self, chunk, col0, f0, row_i, tctx) orelse return .{ .ret = TypedVal.undef() };
                    const v1 = readEcsColRawF32(self, chunk, col1, f1, row_i, tctx) orelse return .{ .ret = TypedVal.undef() };
                    const out_bits = numeric_ops.strictAddF32(v0, strictMulF32Val(v1, frame.readF32(ins.dst)));
                    frame.writeF32Bits(ins.dst, out_bits);
                },
            }
            return .next;
        },
        else => unreachable,
    }
}

// ============================================================================
// Track C2 Unit Tests: 3D TRS Fusion, Flattening + CSE, GcObject Field ICs
// ============================================================================
const c2_vm_eval = @import("eval-bridge.zig");
const c2_regtypes = @import("predecode-regtypes.zig");

fn c2FnId(tag: u8) [32]u8 {
    var out: [32]u8 = @splat(0);
    out[0] = tag;
    out[1] = 0xC2;
    return out;
}

test "Track C2: 3D TRS transform chain fusion (vecStoreAllocs=0, strict bit parity, r01-t-fuel, f64->f32 overflow deopt)" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const op_vec3f: i32 = @intCast((@as(u32, vec_math.VEC_KIND_VEC3F) << 8) | vec_math.VEC_OP_VEC3F);
    const op_vec4f: i32 = @intCast((@as(u32, vec_math.VEC_KIND_VEC4F) << 8) | vec_math.VEC_OP_VEC4F);
    const op_q_id: i32 = @intCast((@as(u32, vec_math.VEC_KIND_QUATF) << 8) | vec_math.VEC_OP_QUATF_IDENTITY);
    const op_q_rot: i32 = @intCast((@as(u32, vec_math.VEC_KIND_QUATF) << 8) | vec_math.VEC_OP_QUAT_ROTATE_VEC3);
    const op_m_id: i32 = @intCast((@as(u32, vec_math.VEC_KIND_MAT4F) << 8) | vec_math.VEC_OP_MAT4F_IDENTITY);
    const op_m_trs: i32 = @intCast((@as(u32, vec_math.VEC_KIND_MAT4F) << 8) | vec_math.VEC_OP_MAT4F_TRS);
    const op_m_mul: i32 = @intCast((@as(u32, vec_math.VEC_KIND_MAT4F) << 8) | vec_math.VEC_OP_MAT4_MUL);
    const op_m_xf: i32 = @intCast((@as(u32, vec_math.VEC_KIND_MAT4F) << 8) | vec_math.VEC_OP_MAT4_TRANSFORM_VEC4);
    const op_v3_add: i32 = @intCast((@as(u32, vec_math.VEC_KIND_VEC3F) << 8) | vec_math.VEC_OP_ADD);

    // param 0: f64 scale/w (1.0 normally, 1e300 to test overflow deopt)
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f32, .dst = 1, .imm32 = @bitCast(@as(f32, 1.5)) },
        .{ .op = .const_f32, .dst = 2, .imm32 = @bitCast(@as(f32, -0.25)) },
        .{ .op = .const_f32, .dst = 3, .imm32 = @bitCast(@as(f32, 2.0)) },
        .{ .op = .vec_op, .dst = 4, .a = 0, .b = 0, .imm32 = op_q_id }, // rot
        .{ .op = .vec_op, .dst = 5, .a = 0, .b = 0, .imm32 = op_m_id }, // parentM
        .{ .op = .vec_op, .dst = 6, .a = 1, .b = 3, .imm32 = op_vec3f }, // acc
        // Fusable `[vec3f] + quatRot + scale + mat4TRS + mat4Mul + vec4f + mat4Transform + vec3f + vecAdd`
        .{ .op = .mov, .dst = 10, .a = 1 },
        .{ .op = .mov, .dst = 11, .a = 2 },
        .{ .op = .mov, .dst = 12, .a = 3 },
        .{ .op = .vec_op, .dst = 13, .a = 10, .b = 3, .imm32 = op_vec3f }, // localPos
        .{ .op = .mov, .dst = 14, .a = 4 },
        .{ .op = .mov, .dst = 15, .a = 13 },
        .{ .op = .vec_op, .dst = 16, .a = 14, .b = 2, .imm32 = op_q_rot }, // pos
        .{ .op = .conv_scalar, .dst = 17, .a = 0, .imm32 = @intFromEnum(bc.ConvCode.checked_to_f32) },
        .{ .op = .mov, .dst = 18, .a = 17 },
        .{ .op = .mov, .dst = 19, .a = 17 },
        .{ .op = .mov, .dst = 20, .a = 17 },
        .{ .op = .vec_op, .dst = 21, .a = 18, .b = 3, .imm32 = op_vec3f }, // scale
        .{ .op = .mov, .dst = 22, .a = 16 },
        .{ .op = .mov, .dst = 23, .a = 4 },
        .{ .op = .mov, .dst = 24, .a = 21 },
        .{ .op = .vec_op, .dst = 25, .a = 22, .b = 3, .imm32 = op_m_trs }, // localM
        .{ .op = .mov, .dst = 26, .a = 5 },
        .{ .op = .mov, .dst = 27, .a = 25 },
        .{ .op = .vec_op, .dst = 28, .a = 26, .b = 2, .imm32 = op_m_mul }, // worldM
        .{ .op = .vec_field_get, .dst = 29, .a = 13, .b = 0, .imm32 = vec_math.VEC_KIND_VEC3F },
        .{ .op = .vec_field_get, .dst = 30, .a = 13, .b = 1, .imm32 = vec_math.VEC_KIND_VEC3F },
        .{ .op = .vec_field_get, .dst = 31, .a = 13, .b = 2, .imm32 = vec_math.VEC_KIND_VEC3F },
        .{ .op = .conv_scalar, .dst = 32, .a = 0, .imm32 = @intFromEnum(bc.ConvCode.checked_to_f32) },
        .{ .op = .mov, .dst = 33, .a = 29 },
        .{ .op = .mov, .dst = 34, .a = 30 },
        .{ .op = .mov, .dst = 35, .a = 31 },
        .{ .op = .mov, .dst = 36, .a = 32 },
        .{ .op = .vec_op, .dst = 37, .a = 33, .b = 4, .imm32 = op_vec4f },
        .{ .op = .mov, .dst = 38, .a = 28 },
        .{ .op = .mov, .dst = 39, .a = 37 },
        .{ .op = .vec_op, .dst = 40, .a = 38, .b = 2, .imm32 = op_m_xf },
        .{ .op = .vec_field_get, .dst = 41, .a = 40, .b = 0, .imm32 = vec_math.VEC_KIND_VEC4F },
        .{ .op = .vec_field_get, .dst = 42, .a = 40, .b = 1, .imm32 = vec_math.VEC_KIND_VEC4F },
        .{ .op = .vec_field_get, .dst = 43, .a = 40, .b = 2, .imm32 = vec_math.VEC_KIND_VEC4F },
        .{ .op = .mov, .dst = 44, .a = 41 },
        .{ .op = .mov, .dst = 45, .a = 42 },
        .{ .op = .mov, .dst = 46, .a = 43 },
        .{ .op = .vec_op, .dst = 47, .a = 44, .b = 3, .imm32 = op_vec3f },
        .{ .op = .mov, .dst = 48, .a = 6 },
        .{ .op = .mov, .dst = 49, .a = 47 },
        .{ .op = .vec_op, .dst = 6, .a = 48, .b = 2, .imm32 = op_v3_add },
        .{ .op = .vec_field_get, .dst = 50, .a = 6, .b = 0, .imm32 = vec_math.VEC_KIND_VEC3F },
        .{ .op = .ret, .a = 50 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xC1),
        .abi_hash = @splat(0xC2),
        .static_schema_hash = @splat(0xC3),
        .functions = &.{.{ .function_id = c2FnId(1), .param_count = 1, .reg_count = 52, .ops = &ops }},
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xC2)));
    defer mod.deinit();

    // Confirm fused TRS-skin-accum descriptor was emitted.
    var saw_skin = false;
    for (mod.functions[0].predecoded.inst8_stream) |i8i| {
        if (i8i.op == c2_regtypes.OP_FASTCALL_BUILTIN and @as(u8, @truncate(@as(u32, @bitCast(i8i.imm32)))) == predecode.FC_TRS_SKIN_ACCUM) {
            saw_skin = true;
        }
    }
    try std.testing.expect(saw_skin);

    const vec_before = rt.vec_store.getAllocCount();
    const u_ok = c2_vm_eval.eval_bytecode(rt, &mod, c2FnId(1), &.{TypedVal.fromF64Bits(@bitCast(@as(f64, 1.0)))}, &rt.capabilities, .{ .semantic_fuel = 10, .use_superinstructions = false });
    const vec_after_unfused = rt.vec_store.getAllocCount();
    const f_ok = c2_vm_eval.eval_bytecode(rt, &mod, c2FnId(1), &.{TypedVal.fromF64Bits(@bitCast(@as(f64, 1.0)))}, &rt.capabilities, .{ .semantic_fuel = 10, .use_superinstructions = true });
    const vec_after_fused = rt.vec_store.getAllocCount();
    try std.testing.expectEqual(types.OutcomeStatus.ok, f_ok.status);
    try std.testing.expectEqual(u_ok.value.payload, f_ok.value.payload);
    try std.testing.expectEqual(u_ok.instructions_executed, f_ok.instructions_executed);
    try std.testing.expect(vec_after_unfused >= vec_before);
    try std.testing.expectEqual(@as(u64, 0), vec_after_fused - vec_after_unfused);

    const f_exact = c2_vm_eval.eval_bytecode(rt, &mod, c2FnId(1), &.{TypedVal.fromF64Bits(@bitCast(@as(f64, 1.0)))}, &rt.capabilities, .{ .semantic_fuel = 1, .use_superinstructions = true });
    const f_short = c2_vm_eval.eval_bytecode(rt, &mod, c2FnId(1), &.{TypedVal.fromF64Bits(@bitCast(@as(f64, 1.0)))}, &rt.capabilities, .{ .semantic_fuel = 0, .use_superinstructions = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, f_exact.status);
    try std.testing.expectEqual(types.OutcomeStatus.trap, f_short.status);
    try std.testing.expectEqualStrings("r01-t-fuel", f_short.code);

    // Overflowing f64 -> f32 triggers clean `guard_fn_id` deopt to untouched unfused stream.
    const u_ovf = c2_vm_eval.eval_bytecode(rt, &mod, c2FnId(1), &.{TypedVal.fromF64Bits(@bitCast(@as(f64, 1.0e300)))}, &rt.capabilities, .{ .semantic_fuel = 10, .use_superinstructions = false });
    const f_ovf = c2_vm_eval.eval_bytecode(rt, &mod, c2FnId(1), &.{TypedVal.fromF64Bits(@bitCast(@as(f64, 1.0e300)))}, &rt.capabilities, .{ .semantic_fuel = 10, .use_superinstructions = true });
    try std.testing.expectEqual(u_ovf.status, f_ovf.status);
    try std.testing.expectEqualStrings(u_ovf.code, f_ovf.code);
}

test "Track C2: bounded flattening preserves GC roots across expanded regs, exact fuel, and guard_fn_id hot-patch deopt" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    // Callee 0: allocates a new class instance storing param 0 in field 0 and returns it.
    const callee_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 1, .a = 1, .b = 0, .imm32 = 1 },
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 0 },
        .{ .op = .ret, .a = 1 },
    };
    // Caller 1 (non-pure): allocates anchor obj, calls callee 0 via `call_hot`, triggers GC, reads both.
    const caller_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 1, .a = 1, .b = 0, .imm32 = 1 },
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 0 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 77 },
        .{ .op = .call_hot, .dst = 3, .a = 2, .b = 1, .imm32 = 0 },
        .{ .op = .gc_safepoint },
        .{ .op = .field_get, .dst = 4, .a = 1, .b = 0 },
        .{ .op = .field_get, .dst = 5, .a = 3, .b = 0 },
        .{ .op = .add_i32, .dst = 6, .a = 4, .b = 5 },
        .{ .op = .ret, .a = 6 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xC4),
        .abi_hash = @splat(0xC5),
        .static_schema_hash = @splat(0xC6),
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &.{} },
        },
        .functions = &.{
            .{ .function_id = c2FnId(10), .param_count = 1, .reg_count = 2, .ops = &callee_ops },
            .{ .function_id = c2FnId(11), .param_count = 1, .reg_count = 7, .ops = &caller_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xC5)));
    defer mod.deinit();

    // Confirm flattening expanded caller regs and recorded callee ref slot (>= orig reg_count=7) in `may_hold_ref`.
    try std.testing.expectEqual(@as(u16, 1), mod.functions[1].predecoded.flattened_call_count);
    try std.testing.expect(mod.functions[1].reg_count > 7);
    try std.testing.expect(mod.functions[1].predecoded.may_hold_ref.isSet(8));

    // Stress GC at every safepoint/allocation.
    const r_ok = c2_vm_eval.eval_bytecode(rt, &mod, c2FnId(11), &.{TypedVal.fromI32(100)}, &rt.capabilities, .{
        .semantic_fuel = 2,
        .use_superinstructions = true,
        .gc_stress_interval = 1,
    });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_ok.status);
    try std.testing.expectEqual(@as(i32, 177), r_ok.value.asI32());

    // Exact fuel boundary: `exactFuel - 1 = 1` traps cleanly with `r01-t-fuel`.
    const r_fuel = c2_vm_eval.eval_bytecode(rt, &mod, c2FnId(11), &.{TypedVal.fromI32(100)}, &rt.capabilities, .{
        .semantic_fuel = 1,
        .use_superinstructions = true,
    });
    try std.testing.expectEqual(types.OutcomeStatus.trap, r_fuel.status);
    try std.testing.expectEqualStrings("r01-t-fuel", r_fuel.code);

    // Hot-patch guard deopt: when `hot_dispatch_hook` is installed, `guard_fn_id` misses and
    // deopts to untouched `unfused_ops[call_pc]`, invoking the hook instead of the inlined body.
    const HookState = struct {
        called: bool = false,
        fn cb(ctx: *anyopaque, vm_inst: *VmInstance, _: u32, _: ?*gc_mod.GcObject, _: []const TypedVal, _: bool) types.HotDispatchResult {
            const st: *@This() = @ptrCast(@alignCast(ctx));
            st.called = true;
            const obj = vm_inst.rt.gc.alloc(1, .class_instance, 3, 0) catch return .{};
            obj.scalars[0] = 1;
            obj.scalars[1] = @intFromEnum(ValTag.i32);
            obj.scalars[2] = 555;
            return .{ .handled = true, .value = TypedVal.fromManaged(.ref, obj) };
        }
    };
    var hs: HookState = .{};
    const vm = try VmInstance.create(rt, &mod, &rt.capabilities, .{
        .semantic_fuel = 10,
        .use_superinstructions = true,
    });
    defer vm.destroy();
    vm.hot_dispatch_hook = .{ .ctx = &hs, .dispatch_fn = HookState.cb };
    const r_deopt = vm.execFunction(1, &.{TypedVal.fromI32(100)});
    try std.testing.expect(hs.called);
    try std.testing.expect(!vm.failed and !vm.exc_active);
    try std.testing.expectEqual(@as(i32, 655), r_deopt.asI32());
}

test "Track C2: flattening + same-object field_get CSE folds Permute-style swap into OP_ARRAY_SWAP_I32_IC" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const swap_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .field_get, .dst = 3, .a = 0, .b = 0 },
        .{ .op = .array_get, .dst = 4, .a = 3, .b = 1 },
        .{ .op = .field_get, .dst = 5, .a = 0, .b = 0 },
        .{ .op = .field_get, .dst = 6, .a = 0, .b = 0 },
        .{ .op = .array_get, .dst = 7, .a = 6, .b = 2 },
        .{ .op = .array_set, .a = 5, .b = 1, .dst = 7 },
        .{ .op = .field_get, .dst = 8, .a = 0, .b = 0 },
        .{ .op = .array_set, .a = 8, .b = 2, .dst = 4 },
        .{ .op = .ret, .a = 0xFFFF },
    };
    const caller_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 0, .b = 1, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 11 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 22 },
        .{ .op = .array_new, .dst = 3, .a = 1, .b = 2, .imm32 = 6 },
        .{ .op = .field_set, .a = 0, .b = 0, .dst = 3 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 1 },
        .{ .op = .mov, .dst = 6, .a = 0 },
        .{ .op = .mov, .dst = 7, .a = 4 },
        .{ .op = .mov, .dst = 8, .a = 5 },
        .{ .op = .call_hot, .dst = 9, .a = 6, .b = 3, .imm32 = 0 },
        .{ .op = .field_get, .dst = 9, .a = 0, .b = 0 },
        .{ .op = .array_get, .dst = 10, .a = 9, .b = 4 },
        .{ .op = .ret, .a = 10 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xC7),
        .abi_hash = @splat(0xC8),
        .static_schema_hash = @splat(0xC9),
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 0, .ref_fields = 1, .vtable_fn_indices = &.{} },
        },
        .functions = &.{
            .{ .function_id = c2FnId(20), .param_count = 3, .reg_count = 9, .ops = &swap_ops },
            .{ .function_id = c2FnId(21), .param_count = 0, .reg_count = 11, .ops = &caller_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xC8)));
    defer mod.deinit();

    var saw_swap = false;
    var saw_synth_guard_dst_ffff = false;
    for (mod.functions[1].predecoded.fused_stream, mod.functions[1].predecoded.inst8_stream) |s16i, i8i| {
        if (i8i.op == c2_regtypes.OP_ARRAY_SWAP_I32_IC) saw_swap = true;
        if (s16i.op == @intFromEnum(bc.Op.guard_fn_id) and s16i.b == @intFromEnum(bc.GuardFnMode.direct_fn_unpatched)) {
            try std.testing.expectEqual(@as(u16, 0xFFFF), s16i.dst);
            try std.testing.expectEqual(@as(u8, 0), s16i.phys_cost);
            saw_synth_guard_dst_ffff = true;
        }
    }
    try std.testing.expect(saw_swap);
    try std.testing.expect(saw_synth_guard_dst_ffff);

    const r = c2_vm_eval.eval_bytecode(rt, &mod, c2FnId(21), &.{}, &rt.capabilities, .{ .semantic_fuel = 10, .use_superinstructions = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r.status);
    try std.testing.expectEqual(@as(i32, 22), r.value.asI32());
}

test "Track C2: flattened swap(-1, 0) mid-block deopt preserves r01-t-bounds, fuelConsumed, and phys_ops parity" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const swap_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .field_get, .dst = 3, .a = 0, .b = 0 },
        .{ .op = .array_get, .dst = 4, .a = 3, .b = 1 },
        .{ .op = .field_get, .dst = 5, .a = 0, .b = 0 },
        .{ .op = .field_get, .dst = 6, .a = 0, .b = 0 },
        .{ .op = .array_get, .dst = 7, .a = 6, .b = 2 },
        .{ .op = .array_set, .a = 5, .b = 1, .dst = 7 },
        .{ .op = .field_get, .dst = 8, .a = 0, .b = 0 },
        .{ .op = .array_set, .a = 8, .b = 2, .dst = 4 },
        .{ .op = .ret, .a = 0xFFFF },
    };
    const caller_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 0, .b = 1, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 11 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 22 },
        .{ .op = .array_new, .dst = 3, .a = 1, .b = 2, .imm32 = 6 },
        .{ .op = .field_set, .a = 0, .b = 0, .dst = 3 },
        .{ .op = .const_i32, .dst = 4, .imm32 = -1 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 0 },
        .{ .op = .mov, .dst = 6, .a = 0 },
        .{ .op = .mov, .dst = 7, .a = 4 },
        .{ .op = .mov, .dst = 8, .a = 5 },
        .{ .op = .call_hot, .dst = 9, .a = 6, .b = 3, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 10, .imm32 = 0 },
        .{ .op = .ret, .a = 10 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xCD),
        .abi_hash = @splat(0xCE),
        .static_schema_hash = @splat(0xCF),
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 0, .ref_fields = 1, .vtable_fn_indices = &.{} },
        },
        .functions = &.{
            .{ .function_id = c2FnId(22), .param_count = 3, .reg_count = 9, .ops = &swap_ops },
            .{ .function_id = c2FnId(23), .param_count = 0, .reg_count = 11, .ops = &caller_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xCE)));
    defer mod.deinit();

    var saw_swap = false;
    var saw_refund_meta = false;
    for (mod.functions[1].predecoded.inst8_stream, mod.functions[1].predecoded.cold.fused_meta) |i8i, m| {
        if (i8i.op == c2_regtypes.OP_ARRAY_SWAP_I32_IC) {
            saw_swap = true;
            if ((m.reserved & predecode.META_INLINE_FUEL_REFUND) != 0) saw_refund_meta = true;
        }
    }
    try std.testing.expect(saw_swap);
    try std.testing.expect(saw_refund_meta);

    const ru = c2_vm_eval.eval_bytecode(rt, &mod, c2FnId(23), &.{}, &rt.capabilities, .{ .semantic_fuel = 10, .use_superinstructions = false });
    const rf = c2_vm_eval.eval_bytecode(rt, &mod, c2FnId(23), &.{}, &rt.capabilities, .{ .semantic_fuel = 10, .use_superinstructions = true });
    try std.testing.expectEqual(types.OutcomeStatus.trap, ru.status);
    try std.testing.expectEqual(types.OutcomeStatus.trap, rf.status);
    try std.testing.expectEqualStrings("r01-t-bounds", ru.code);
    try std.testing.expectEqualStrings("r01-t-bounds", rf.code);
    try std.testing.expectEqual(ru.fuel_consumed, rf.fuel_consumed);
    try std.testing.expectEqual(ru.instructions_executed, rf.instructions_executed);
}

test "Track C2: field_get CSE preserves taken-branch liveness and rewrites shl_i64 reads" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // Small callee so flattening runs on caller (triggering `cseRedundantFieldGets`).
    const leaf_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .ret, .a = 0 },
    };
    const caller_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 1, .a = 2, .b = 0, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 42 },
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 2 },
        .{ .op = .const_i64, .dst = 3, .imm32 = 0 },
        .{ .op = .field_set, .a = 1, .b = 1, .dst = 3 },
        .{ .op = .call_hot, .dst = 4, .a = 0, .b = 1, .imm32 = 0 },
        // Same-object duplicate field_get: r6 is read on the taken branch of cond_br (pc 11 -> 13).
        .{ .op = .field_get, .dst = 5, .a = 1, .b = 0 },
        .{ .op = .field_get, .dst = 6, .a = 1, .b = 0 },
        .{ .op = .const_bool, .dst = 7, .imm32 = 1 },
        .{ .op = .cond_br, .a = 7, .imm32 = 13 },
        .{ .op = .const_i32, .dst = 8, .imm32 = 0 },
        .{ .op = .ret, .a = 8 },
        // Taken branch reads r6 AND tests duplicate f1 read consumed by `shl_i64`.
        .{ .op = .field_get, .dst = 9, .a = 1, .b = 1 },
        .{ .op = .field_get, .dst = 10, .a = 1, .b = 1 },
        .{ .op = .shl_i64, .dst = 11, .a = 10, .b = 9 },
        .{ .op = .conv_scalar, .dst = 12, .a = 11, .imm32 = @intFromEnum(bc.ConvCode.checked_to_i32) },
        .{ .op = .add_i32, .dst = 13, .a = 6, .b = 12 },
        .{ .op = .ret, .a = 13 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xD0),
        .abi_hash = @splat(0xD1),
        .static_schema_hash = @splat(0xD2),
        .const_pool_f64 = &.{@as(u64, 1)},
        .type_table = &.{
            .{ .numeric_type_id = 1, .kind = .class, .scalar_fields = 2, .ref_fields = 0, .vtable_fn_indices = &.{} },
        },
        .functions = &.{
            .{ .function_id = c2FnId(24), .param_count = 1, .reg_count = 1, .ops = &leaf_ops },
            .{ .function_id = c2FnId(25), .param_count = 1, .reg_count = 14, .ops = &caller_ops },
        },
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xD1)));
    defer mod.deinit();

    const ru = c2_vm_eval.eval_bytecode(rt, &mod, c2FnId(25), &.{TypedVal.fromI32(0)}, &rt.capabilities, .{ .semantic_fuel = 10, .use_superinstructions = false });
    const rf = c2_vm_eval.eval_bytecode(rt, &mod, c2FnId(25), &.{TypedVal.fromI32(0)}, &rt.capabilities, .{ .semantic_fuel = 10, .use_superinstructions = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, ru.status);
    try std.testing.expectEqual(types.OutcomeStatus.ok, rf.status);
    try std.testing.expectEqual(@as(i32, 44), ru.value.asI32());
    try std.testing.expectEqual(ru.value.asI32(), rf.value.asI32());
    try std.testing.expectEqual(ru.instructions_executed, rf.instructions_executed);
}

test "Track C2: uniform GcObject super_field_* (mul_i32 imm, f32) and macro_field_ic parity" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const f32_half: i32 = @bitCast(@as(f32, 0.5));
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        // Use 12 scalar fields so object stays uniform `GcObject` (exceeds CompactObj8 limit).
        .{ .op = .new_obj, .dst = 1, .a = 12, .b = 0, .imm32 = 9 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 7 },
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 2 },
        // super_field_inc_ic mul_i32 imm: f0 = f0 * 3 (= 21)
        .{ .op = .field_get, .dst = 3, .a = 1, .b = 0 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 3 },
        .{ .op = .mul_i32, .dst = 5, .a = 3, .b = 4 },
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 5 },
        // super_field_get_ic_arith mul_i32 imm: t = f0 * 2 (= 42)
        .{ .op = .field_get, .dst = 6, .a = 1, .b = 0 },
        .{ .op = .const_i32, .dst = 7, .imm32 = 2 },
        .{ .op = .mul_i32, .dst = 8, .a = 6, .b = 7 },
        // super_field_inc_ic f32: f1 = 1.5 + 0.5 (= 2.0)
        .{ .op = .const_f32, .dst = 9, .imm32 = @bitCast(@as(f32, 1.5)) },
        .{ .op = .field_set, .a = 1, .b = 1, .dst = 9 },
        .{ .op = .const_f32, .dst = 10, .imm32 = f32_half },
        .{ .op = .field_get, .dst = 11, .a = 1, .b = 1 },
        .{ .op = .add_f32, .dst = 12, .a = 11, .b = 10 },
        .{ .op = .field_set, .a = 1, .b = 1, .dst = 12 },
        .{ .op = .field_get, .dst = 13, .a = 1, .b = 1 },
        .{ .op = .conv_scalar, .dst = 14, .a = 13, .imm32 = @intFromEnum(bc.ConvCode.checked_to_i32) },
        .{ .op = .add_i32, .dst = 15, .a = 8, .b = 14 },
        .{ .op = .ret, .a = 15 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xCA),
        .abi_hash = @splat(0xCB),
        .static_schema_hash = @splat(0xCC),
        .functions = &.{.{ .function_id = c2FnId(30), .param_count = 0, .reg_count = 16, .ops = &ops }},
    });
    defer alloc.free(bytes);

    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xCB)));
    defer mod.deinit();

    const ru = c2_vm_eval.eval_bytecode(rt, &mod, c2FnId(30), &.{}, &rt.capabilities, .{ .semantic_fuel = 10, .use_superinstructions = false });
    const rf = c2_vm_eval.eval_bytecode(rt, &mod, c2FnId(30), &.{}, &rt.capabilities, .{ .semantic_fuel = 10, .use_superinstructions = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, rf.status);
    try std.testing.expectEqual(@as(i32, 44), rf.value.asI32());
    try std.testing.expectEqual(ru.value.asI32(), rf.value.asI32());
    try std.testing.expectEqual(ru.instructions_executed, rf.instructions_executed);
}
