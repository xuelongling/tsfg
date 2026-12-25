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
