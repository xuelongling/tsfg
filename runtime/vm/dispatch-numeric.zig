// SPDX-License-Identifier: MIT

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const numeric_ops = @import("../core/numeric-ops.zig");
const predecode = @import("predecode.zig");
const reg_file_mod = @import("reg-file.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const Op = types.Op;
const ValTag = types.ValTag;
const TypedVal = types.TypedVal;
const RegFrame = reg_file_mod.RegFrame;
const TrapCtx = dispatch_fast.TrapCtx;
const StepOutcome = dispatch_fast.StepOutcome;
const canonF64 = numeric_ops.canonF64;
const canonF32 = numeric_ops.canonF32;
const strictAddF64 = numeric_ops.strictAddF64;
const strictSubF64 = numeric_ops.strictSubF64;
const strictMulF64 = numeric_ops.strictMulF64;
const strictDivF64 = numeric_ops.strictDivF64;
const strictRemF64 = numeric_ops.strictRemF64;
const strictNegF64 = numeric_ops.strictNegF64;
const strictAddF32 = numeric_ops.strictAddF32;
const strictSubF32 = numeric_ops.strictSubF32;
const strictMulF32 = numeric_ops.strictMulF32;
const strictDivF32 = numeric_ops.strictDivF32;
const strictRemF32 = numeric_ops.strictRemF32;
const strictNegF32 = numeric_ops.strictNegF32;
const strictJsRoundF64 = numeric_ops.strictJsRoundF64;

pub fn evalConvScalar(self: *VmInstance, val: TypedVal, conv: bc.ConvCode, tctx: TrapCtx) TypedVal {
    @setFloatMode(.strict);
    switch (conv) {
        .checked_to_i8, .checked_to_i16, .checked_to_i32, .checked_to_i64, .checked_to_u8, .checked_to_u16, .checked_to_u32, .checked_to_u64 => {
            if (val.tag == .f64 or val.tag == .f32) {
                const f = val.asF64();
                if (std.math.isNan(f) or std.math.isInf(f)) {
                    self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                    return TypedVal.undef();
                }
                const t = @trunc(f);
                return switch (conv) {
                    .checked_to_i8 => if (t < -128.0 or t > 127.0) blk: {
                        self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI32(@intFromFloat(t)),
                    .checked_to_i16 => if (t < -32768.0 or t > 32767.0) blk: {
                        self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI32(@intFromFloat(t)),
                    .checked_to_i32 => if (t < -2147483648.0 or t > 2147483647.0) blk: {
                        self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI32(@intFromFloat(t)),
                    .checked_to_i64 => if (t < -9223372036854775808.0 or t >= 9223372036854775808.0) blk: {
                        self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI64(@intFromFloat(t)),
                    .checked_to_u8 => if (t < 0.0 or t > 255.0) blk: {
                        self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU32(@intFromFloat(t)),
                    .checked_to_u16 => if (t < 0.0 or t > 65535.0) blk: {
                        self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU32(@intFromFloat(t)),
                    .checked_to_u32 => if (t < 0.0 or t > 4294967295.0) blk: {
                        self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU32(@intFromFloat(t)),
                    .checked_to_u64 => if (t < 0.0 or t >= 18446744073709551616.0) blk: {
                        self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU64(@intFromFloat(t)),
                    else => unreachable,
                };
            }
            if (val.tag == .u64) {
                const u = val.payload;
                return switch (conv) {
                    .checked_to_i8 => if (u > 127) blk: {
                        self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI32(@intCast(u)),
                    .checked_to_i16 => if (u > 32767) blk: {
                        self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI32(@intCast(u)),
                    .checked_to_i32 => if (u > 2147483647) blk: {
                        self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI32(@intCast(u)),
                    .checked_to_i64 => if (u > @as(u64, std.math.maxInt(i64))) blk: {
                        self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI64(@intCast(u)),
                    .checked_to_u8 => if (u > 255) blk: {
                        self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU32(@intCast(u)),
                    .checked_to_u16 => if (u > 65535) blk: {
                        self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU32(@intCast(u)),
                    .checked_to_u32 => if (u > 4294967295) blk: {
                        self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU32(@intCast(u)),
                    .checked_to_u64 => TypedVal.fromU64(u),
                    else => unreachable,
                };
            }
            const iv = val.asI64();
            return switch (conv) {
                .checked_to_i8 => if (iv < -128 or iv > 127) blk: {
                    self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                    break :blk TypedVal.undef();
                } else TypedVal.fromI32(@intCast(iv)),
                .checked_to_i16 => if (iv < -32768 or iv > 32767) blk: {
                    self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                    break :blk TypedVal.undef();
                } else TypedVal.fromI32(@intCast(iv)),
                .checked_to_i32 => if (iv < std.math.minInt(i32) or iv > std.math.maxInt(i32)) blk: {
                    self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                    break :blk TypedVal.undef();
                } else TypedVal.fromI32(@intCast(iv)),
                .checked_to_i64 => TypedVal.fromI64(iv),
                .checked_to_u8 => if (iv < 0 or iv > 255) blk: {
                    self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                    break :blk TypedVal.undef();
                } else TypedVal.fromU32(@intCast(iv)),
                .checked_to_u16 => if (iv < 0 or iv > 65535) blk: {
                    self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                    break :blk TypedVal.undef();
                } else TypedVal.fromU32(@intCast(iv)),
                .checked_to_u32 => if (iv < 0 or iv > 4294967295) blk: {
                    self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                    break :blk TypedVal.undef();
                } else TypedVal.fromU32(@intCast(iv)),
                .checked_to_u64 => if (iv < 0) blk: {
                    self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                    break :blk TypedVal.undef();
                } else TypedVal.fromU64(@intCast(iv)),
                else => unreachable,
            };
        },
        .checked_to_f32 => {
            const f = val.asF64();
            const r: f32 = @floatCast(f);
            if (!std.math.isNan(f) and !std.math.isInf(f) and std.math.isInf(r)) {
                self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                return TypedVal.undef();
            }
            return TypedVal.fromF32Bits(canonF32(r));
        },
        .checked_to_f64 => return TypedVal.fromF64Bits(canonF64(val.asF64())),

        .wrap_to_i8 => return TypedVal.fromI32(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(val.payload)))))),
        .wrap_to_i16 => return TypedVal.fromI32(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(val.payload)))))),
        .wrap_to_i32 => return TypedVal.fromI32(@bitCast(@as(u32, @truncate(val.payload)))),
        .wrap_to_i64 => return TypedVal.fromI64(val.asI64()),
        .wrap_to_u8 => return TypedVal.fromU32(@as(u32, @as(u8, @truncate(val.payload)))),
        .wrap_to_u16 => return TypedVal.fromU32(@as(u32, @as(u16, @truncate(val.payload)))),
        .wrap_to_u32 => return TypedVal.fromU32(@truncate(val.payload)),
        .wrap_to_u64 => return TypedVal.fromU64(val.asU64()),

        .bits_f32_to_u32 => return TypedVal.fromU32(@truncate(val.payload)),
        .bits_u32_to_f32 => return TypedVal.fromF32Bits(@truncate(val.payload)),
        .bits_f64_to_u64 => return TypedVal.fromU64(val.payload),
        .bits_u64_to_f64 => return TypedVal.fromF64Bits(val.payload),
        .bits_f32_to_i32 => return TypedVal.fromI32(@bitCast(@as(u32, @truncate(val.payload)))),
        .bits_i32_to_f32 => return TypedVal.fromF32Bits(@truncate(val.payload)),
        .bits_f64_to_i64 => return TypedVal.fromI64(@bitCast(val.payload)),
        .bits_i64_to_f64 => return TypedVal.fromF64Bits(val.payload),
    }
}

pub fn execNumericOp(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    frame: RegFrame,
    ins: predecode.PredecodedInst,
    op_e: Op,
    tctx: TrapCtx,
) StepOutcome {
    switch (op_e) {
        .const_i32 => frame.writeI32(ins.dst, ins.imm32),
        .const_bool => frame.writeBool(ins.dst, ins.imm32 != 0),
        .const_undef => frame.writeUndef(ins.dst),
        .const_null => frame.writeNull(ins.dst),
        .const_f64 => frame.writeF64Bits(ins.dst, active_mod.const_pool_f64[@intCast(ins.imm32)]),
        .mov => frame.mov(ins.dst, ins.a),
        .add_i32 => frame.writeI32(ins.dst, frame.readI32(ins.a) +% frame.readI32(ins.b)),
        .sub_i32 => frame.writeI32(ins.dst, frame.readI32(ins.a) -% frame.readI32(ins.b)),
        .mul_i32 => frame.writeI32(ins.dst, frame.readI32(ins.a) *% frame.readI32(ins.b)),
        .div_i32 => {
            const res = numeric_ops.divI32(frame.readI32(ins.a), frame.readI32(ins.b)) catch {
                self.trapAt(tctx, 0, 1, "r01-t-divide-zero", "r01-division");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeI32(ins.dst, res);
        },
        .rem_i32 => {
            const res = numeric_ops.remI32(frame.readI32(ins.a), frame.readI32(ins.b)) catch {
                self.trapAt(tctx, 0, 1, "r01-t-remainder-zero", "r01-division");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeI32(ins.dst, res);
        },
        .neg_i32 => frame.writeI32(ins.dst, 0 -% frame.readI32(ins.a)),
        .bit_and => {
            const ta = frame.readTag(ins.a);
            const tb = frame.readTag(ins.b);
            if (ta == .u64 or tb == .u64) {
                frame.writeU64(ins.dst, frame.readU64(ins.a) & frame.readU64(ins.b));
            } else if (ta == .i64 or tb == .i64) {
                frame.writeI64(ins.dst, frame.readI64(ins.a) & frame.readI64(ins.b));
            } else if (ta == .u32 or tb == .u32) {
                frame.writeU32(ins.dst, frame.readU32(ins.a) & frame.readU32(ins.b));
            } else {
                frame.writeI32(ins.dst, frame.readI32(ins.a) & frame.readI32(ins.b));
            }
        },
        .bit_or => {
            const ta = frame.readTag(ins.a);
            const tb = frame.readTag(ins.b);
            if (ta == .u64 or tb == .u64) {
                frame.writeU64(ins.dst, frame.readU64(ins.a) | frame.readU64(ins.b));
            } else if (ta == .i64 or tb == .i64) {
                frame.writeI64(ins.dst, frame.readI64(ins.a) | frame.readI64(ins.b));
            } else if (ta == .u32 or tb == .u32) {
                frame.writeU32(ins.dst, frame.readU32(ins.a) | frame.readU32(ins.b));
            } else {
                frame.writeI32(ins.dst, frame.readI32(ins.a) | frame.readI32(ins.b));
            }
        },
        .bit_xor => {
            const ta = frame.readTag(ins.a);
            const tb = frame.readTag(ins.b);
            if (ta == .u64 or tb == .u64) {
                frame.writeU64(ins.dst, frame.readU64(ins.a) ^ frame.readU64(ins.b));
            } else if (ta == .i64 or tb == .i64) {
                frame.writeI64(ins.dst, frame.readI64(ins.a) ^ frame.readI64(ins.b));
            } else if (ta == .u32 or tb == .u32) {
                frame.writeU32(ins.dst, frame.readU32(ins.a) ^ frame.readU32(ins.b));
            } else {
                frame.writeI32(ins.dst, frame.readI32(ins.a) ^ frame.readI32(ins.b));
            }
        },
        .shl_i32 => {
            const cnt = frame.readI32(ins.b);
            const limit: i32 = if (ins.imm32 > 0) ins.imm32 else 32;
            if (cnt < 0 or cnt >= limit) {
                self.trapAt(tctx, 0, 1, "r01-t-shift-count", "r01-shifts");
                return .{ .ret = TypedVal.undef() };
            }
            const s: u5 = @intCast(cnt);
            frame.writeI32(ins.dst, frame.readI32(ins.a) << s);
        },
        .shr_i32 => {
            const cnt = frame.readI32(ins.b);
            const limit: i32 = if (ins.imm32 > 0) ins.imm32 else 32;
            if (cnt < 0 or cnt >= limit) {
                self.trapAt(tctx, 0, 1, "r01-t-shift-count", "r01-shifts");
                return .{ .ret = TypedVal.undef() };
            }
            const s: u5 = @intCast(cnt);
            frame.writeI32(ins.dst, frame.readI32(ins.a) >> s);
        },
        .ushr_i32 => {
            const cnt = frame.readI32(ins.b);
            const limit: i32 = if (ins.imm32 > 0) ins.imm32 else 32;
            if (cnt < 0 or cnt >= limit) {
                self.trapAt(tctx, 0, 1, "r01-t-shift-count", "r01-shifts");
                return .{ .ret = TypedVal.undef() };
            }
            const s: u5 = @intCast(cnt);
            const u: u32 = @bitCast(frame.readI32(ins.a));
            frame.writeI32(ins.dst, @bitCast(u >> s));
        },
        .lt_i32 => frame.writeBool(ins.dst, frame.readI32(ins.a) < frame.readI32(ins.b)),
        .le_i32 => frame.writeBool(ins.dst, frame.readI32(ins.a) <= frame.readI32(ins.b)),
        .gt_i32 => frame.writeBool(ins.dst, frame.readI32(ins.a) > frame.readI32(ins.b)),
        .ge_i32 => frame.writeBool(ins.dst, frame.readI32(ins.a) >= frame.readI32(ins.b)),
        .add_f64 => frame.writeF64Bits(ins.dst, strictAddF64(frame.readF64(ins.a), frame.readF64(ins.b))),
        .sub_f64 => frame.writeF64Bits(ins.dst, strictSubF64(frame.readF64(ins.a), frame.readF64(ins.b))),
        .mul_f64 => frame.writeF64Bits(ins.dst, strictMulF64(frame.readF64(ins.a), frame.readF64(ins.b))),
        .div_f64 => frame.writeF64Bits(ins.dst, strictDivF64(frame.readF64(ins.a), frame.readF64(ins.b))),
        .lt_f64 => frame.writeBool(ins.dst, frame.readF64(ins.a) < frame.readF64(ins.b)),
        .strict_eq => {
            const tl = frame.readTag(ins.a);
            const tr = frame.readTag(ins.b);
            const eq = if (tl != tr) false else switch (tl) {
                .@"undefined", .@"null" => true,
                .f32 => frame.readF32(ins.a) == frame.readF32(ins.b),
                .f64 => frame.readF64(ins.a) == frame.readF64(ins.b),
                .string => blk: {
                    const sl = frame.getStringObj(ins.a) orelse break :blk false;
                    const sr = frame.getStringObj(ins.b) orelse break :blk false;
                    break :blk rt_mod.stringEquals(sl, sr);
                },
                .ref, .closure, .array, .span, .map, .set => blk: {
                    const lo = frame.getManagedObj(ins.a);
                    const ro = frame.getManagedObj(ins.b);
                    break :blk if (lo != null and ro != null) lo.?.id == ro.?.id else lo == ro;
                },
                else => frame.readRaw(ins.a) == frame.readRaw(ins.b),
            };
            frame.writeBool(ins.dst, if (ins.imm32 != 0) !eq else eq);
        },
        .bool_not => frame.writeBool(ins.dst, frame.readRaw(ins.a) == 0),
        .narrow_i32 => {
            const t = frame.readTag(ins.a);
            if (t == .@"undefined") {
                self.trapAt(tctx, 0, 1, "r01-t-undefined-numeric", "r01-unions");
                return .{ .ret = TypedVal.undef() };
            }
            if (t != .i32) {
                self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-unions");
                return .{ .ret = TypedVal.undef() };
            }
            frame.writeI32(ins.dst, frame.readI32(ins.a));
        },
        .bit_not => {
            const ta = frame.readTag(ins.a);
            if (ta == .u64) {
                frame.writeU64(ins.dst, ~frame.readU64(ins.a));
            } else if (ta == .i64) {
                frame.writeI64(ins.dst, ~frame.readI64(ins.a));
            } else if (ta == .u32) {
                frame.writeU32(ins.dst, ~frame.readU32(ins.a));
            } else {
                frame.writeI32(ins.dst, ~frame.readI32(ins.a));
            }
        },
        .neg_f64 => frame.writeF64Bits(ins.dst, strictNegF64(frame.readF64(ins.a))),
        .le_f64 => frame.writeBool(ins.dst, frame.readF64(ins.a) <= frame.readF64(ins.b)),
        .gt_f64 => frame.writeBool(ins.dst, frame.readF64(ins.a) > frame.readF64(ins.b)),
        .ge_f64 => frame.writeBool(ins.dst, frame.readF64(ins.a) >= frame.readF64(ins.b)),
        .f16_round => {
            @setFloatMode(.strict);
            if (ins.imm32 == 1) {
                frame.writeU32(ins.dst, numeric_ops.f16ToU16Bits(numeric_ops.roundF16(frame.readF64(ins.a))));
            } else if (ins.imm32 == 2) {
                frame.writeF32Bits(ins.dst, canonF32(numeric_ops.u16BitsToF16(frame.readU32(ins.a))));
            } else if (ins.imm32 == 3) {
                const d = frame.readF64(ins.a);
                const f = numeric_ops.roundF16(d);
                if (!std.math.isNan(d) and !std.math.isInf(d) and std.math.isInf(f)) {
                    self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-conversions");
                    return .{ .ret = TypedVal.undef() };
                }
                frame.writeF32Bits(ins.dst, canonF32(f));
            } else {
                frame.writeF32Bits(ins.dst, canonF32(numeric_ops.roundF16(frame.readF64(ins.a))));
            }
        },
        .add_dyn => {
            const tl = frame.readTag(ins.a);
            const tr = frame.readTag(ins.b);
            if (tl == .string and tr == .string) {
                var a_slot: ?*gc_mod.GcObject = frame.getStringObj(ins.a) orelse {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                    return .{ .ret = TypedVal.undef() };
                };
                var b_slot: ?*gc_mod.GcObject = frame.getStringObj(ins.b) orelse {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                    return .{ .ret = TypedVal.undef() };
                };
                const merged = self.rt.stringConcat(&a_slot, &b_slot) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
                frame.writeRef(ins.dst, .string, merged);
            } else if (tl == .f64 or tr == .f64) {
                frame.writeF64Bits(ins.dst, strictAddF64(frame.readF64(ins.a), frame.readF64(ins.b)));
            } else if (tl == .f32 or tr == .f32) {
                const fa: f32 = if (tl == .f32) frame.readF32(ins.a) else @floatFromInt(frame.readI32(ins.a));
                const fb: f32 = if (tr == .f32) frame.readF32(ins.b) else @floatFromInt(frame.readI32(ins.b));
                frame.writeF32Bits(ins.dst, strictAddF32(fa, fb));
            } else if (tl == .u64 or tr == .u64) {
                frame.writeU64(ins.dst, frame.readU64(ins.a) +% frame.readU64(ins.b));
            } else if (tl == .i64 or tr == .i64) {
                frame.writeI64(ins.dst, frame.readI64(ins.a) +% frame.readI64(ins.b));
            } else if (tl == .u32 or tr == .u32) {
                frame.writeU32(ins.dst, frame.readU32(ins.a) +% frame.readU32(ins.b));
            } else {
                frame.writeI32(ins.dst, frame.readI32(ins.a) +% frame.readI32(ins.b));
            }
        },
        .sub_dyn => {
            const tl = frame.readTag(ins.a);
            const tr = frame.readTag(ins.b);
            if (tl == .f64 or tr == .f64) {
                frame.writeF64Bits(ins.dst, strictSubF64(frame.readF64(ins.a), frame.readF64(ins.b)));
            } else if (tl == .f32 or tr == .f32) {
                const fa: f32 = if (tl == .f32) frame.readF32(ins.a) else @floatFromInt(frame.readI32(ins.a));
                const fb: f32 = if (tr == .f32) frame.readF32(ins.b) else @floatFromInt(frame.readI32(ins.b));
                frame.writeF32Bits(ins.dst, strictSubF32(fa, fb));
            } else if (tl == .u64 or tr == .u64) {
                frame.writeU64(ins.dst, frame.readU64(ins.a) -% frame.readU64(ins.b));
            } else if (tl == .i64 or tr == .i64) {
                frame.writeI64(ins.dst, frame.readI64(ins.a) -% frame.readI64(ins.b));
            } else if (tl == .u32 or tr == .u32) {
                frame.writeU32(ins.dst, frame.readU32(ins.a) -% frame.readU32(ins.b));
            } else {
                frame.writeI32(ins.dst, frame.readI32(ins.a) -% frame.readI32(ins.b));
            }
        },
        .mul_dyn => {
            const tl = frame.readTag(ins.a);
            const tr = frame.readTag(ins.b);
            if (tl == .f64 or tr == .f64) {
                frame.writeF64Bits(ins.dst, strictMulF64(frame.readF64(ins.a), frame.readF64(ins.b)));
            } else if (tl == .f32 or tr == .f32) {
                const fa: f32 = if (tl == .f32) frame.readF32(ins.a) else @floatFromInt(frame.readI32(ins.a));
                const fb: f32 = if (tr == .f32) frame.readF32(ins.b) else @floatFromInt(frame.readI32(ins.b));
                frame.writeF32Bits(ins.dst, strictMulF32(fa, fb));
            } else if (tl == .u64 or tr == .u64) {
                frame.writeU64(ins.dst, frame.readU64(ins.a) *% frame.readU64(ins.b));
            } else if (tl == .i64 or tr == .i64) {
                frame.writeI64(ins.dst, frame.readI64(ins.a) *% frame.readI64(ins.b));
            } else if (tl == .u32 or tr == .u32) {
                frame.writeU32(ins.dst, frame.readU32(ins.a) *% frame.readU32(ins.b));
            } else {
                frame.writeI32(ins.dst, frame.readI32(ins.a) *% frame.readI32(ins.b));
            }
        },
        .div_dyn => {
            const tl = frame.readTag(ins.a);
            const tr = frame.readTag(ins.b);
            if (tl == .f64 or tr == .f64) {
                frame.writeF64Bits(ins.dst, strictDivF64(frame.readF64(ins.a), frame.readF64(ins.b)));
            } else if (tl == .f32 or tr == .f32) {
                const fa: f32 = if (tl == .f32) frame.readF32(ins.a) else @floatFromInt(frame.readI32(ins.a));
                const fb: f32 = if (tr == .f32) frame.readF32(ins.b) else @floatFromInt(frame.readI32(ins.b));
                frame.writeF32Bits(ins.dst, strictDivF32(fa, fb));
            } else if (tl == .u64 or tr == .u64) {
                const b = frame.readU64(ins.b);
                if (b == 0) {
                    self.trapAt(tctx, 0, 1, "r01-t-divide-zero", "r01-division");
                    return .{ .ret = TypedVal.undef() };
                }
                frame.writeU64(ins.dst, frame.readU64(ins.a) / b);
            } else if (tl == .i64 or tr == .i64) {
                const a = frame.readI64(ins.a);
                const b = frame.readI64(ins.b);
                if (b == 0) {
                    self.trapAt(tctx, 0, 1, "r01-t-divide-zero", "r01-division");
                    return .{ .ret = TypedVal.undef() };
                }
                const res: i64 = if (a == std.math.minInt(i64) and b == -1) std.math.minInt(i64) else @divTrunc(a, b);
                frame.writeI64(ins.dst, res);
            } else if (tl == .u32 or tr == .u32) {
                const b = frame.readU32(ins.b);
                if (b == 0) {
                    self.trapAt(tctx, 0, 1, "r01-t-divide-zero", "r01-division");
                    return .{ .ret = TypedVal.undef() };
                }
                frame.writeU32(ins.dst, frame.readU32(ins.a) / b);
            } else {
                const a = frame.readI32(ins.a);
                const b = frame.readI32(ins.b);
                if (b == 0) {
                    self.trapAt(tctx, 0, 1, "r01-t-divide-zero", "r01-division");
                    return .{ .ret = TypedVal.undef() };
                }
                const res: i32 = if (a == std.math.minInt(i32) and b == -1) std.math.minInt(i32) else @divTrunc(a, b);
                frame.writeI32(ins.dst, res);
            }
        },
        .rem_dyn => {
            const tl = frame.readTag(ins.a);
            const tr = frame.readTag(ins.b);
            if (tl == .f64 or tr == .f64) {
                frame.writeF64Bits(ins.dst, strictRemF64(frame.readF64(ins.a), frame.readF64(ins.b)));
            } else if (tl == .f32 or tr == .f32) {
                const a32: f32 = if (tl == .f32) frame.readF32(ins.a) else @floatCast(frame.readF64(ins.a));
                const b32: f32 = if (tr == .f32) frame.readF32(ins.b) else @floatCast(frame.readF64(ins.b));
                frame.writeF32Bits(ins.dst, strictRemF32(a32, b32));
            } else if (tl == .u64 or tr == .u64) {
                const b = frame.readU64(ins.b);
                if (b == 0) {
                    self.trapAt(tctx, 0, 1, "r01-t-remainder-zero", "r01-division");
                    return .{ .ret = TypedVal.undef() };
                }
                frame.writeU64(ins.dst, frame.readU64(ins.a) % b);
            } else if (tl == .u32 or tr == .u32) {
                const b = frame.readU32(ins.b);
                if (b == 0) {
                    self.trapAt(tctx, 0, 1, "r01-t-remainder-zero", "r01-division");
                    return .{ .ret = TypedVal.undef() };
                }
                frame.writeU32(ins.dst, frame.readU32(ins.a) % b);
            } else if (tl == .i64 or tr == .i64) {
                const a = frame.readI64(ins.a);
                const b = frame.readI64(ins.b);
                if (b == 0) {
                    self.trapAt(tctx, 0, 1, "r01-t-remainder-zero", "r01-division");
                    return .{ .ret = TypedVal.undef() };
                }
                const res: i64 = if (a == std.math.minInt(i64) and b == -1) 0 else @rem(a, b);
                frame.writeI64(ins.dst, res);
            } else {
                const a = frame.readI32(ins.a);
                const b = frame.readI32(ins.b);
                if (b == 0) {
                    self.trapAt(tctx, 0, 1, "r01-t-remainder-zero", "r01-division");
                    return .{ .ret = TypedVal.undef() };
                }
                const res: i32 = if (a == std.math.minInt(i32) and b == -1) 0 else @rem(a, b);
                frame.writeI32(ins.dst, res);
            }
        },
        .lt_dyn => {
            const tl = frame.readTag(ins.a);
            const tr = frame.readTag(ins.b);
            const res = if (tl == .f64 or tr == .f64) frame.readF64(ins.a) < frame.readF64(ins.b) else if (tl == .f32 or tr == .f32) (if (tl == .f32) frame.readF32(ins.a) else @as(f32, @floatFromInt(frame.readI32(ins.a)))) < (if (tr == .f32) frame.readF32(ins.b) else @as(f32, @floatFromInt(frame.readI32(ins.b)))) else if (tl == .u64 or tr == .u64) frame.readU64(ins.a) < frame.readU64(ins.b) else if (tl == .i64 or tr == .i64) frame.readI64(ins.a) < frame.readI64(ins.b) else frame.readI32(ins.a) < frame.readI32(ins.b);
            frame.writeBool(ins.dst, res);
        },
        .le_dyn => {
            const tl = frame.readTag(ins.a);
            const tr = frame.readTag(ins.b);
            const res = if (tl == .f64 or tr == .f64) frame.readF64(ins.a) <= frame.readF64(ins.b) else if (tl == .f32 or tr == .f32) (if (tl == .f32) frame.readF32(ins.a) else @as(f32, @floatFromInt(frame.readI32(ins.a)))) <= (if (tr == .f32) frame.readF32(ins.b) else @as(f32, @floatFromInt(frame.readI32(ins.b)))) else if (tl == .u64 or tr == .u64) frame.readU64(ins.a) <= frame.readU64(ins.b) else if (tl == .i64 or tr == .i64) frame.readI64(ins.a) <= frame.readI64(ins.b) else frame.readI32(ins.a) <= frame.readI32(ins.b);
            frame.writeBool(ins.dst, res);
        },
        .gt_dyn => {
            const tl = frame.readTag(ins.a);
            const tr = frame.readTag(ins.b);
            const res = if (tl == .f64 or tr == .f64) frame.readF64(ins.a) > frame.readF64(ins.b) else if (tl == .f32 or tr == .f32) (if (tl == .f32) frame.readF32(ins.a) else @as(f32, @floatFromInt(frame.readI32(ins.a)))) > (if (tr == .f32) frame.readF32(ins.b) else @as(f32, @floatFromInt(frame.readI32(ins.b)))) else if (tl == .u64 or tr == .u64) frame.readU64(ins.a) > frame.readU64(ins.b) else if (tl == .i64 or tr == .i64) frame.readI64(ins.a) > frame.readI64(ins.b) else frame.readI32(ins.a) > frame.readI32(ins.b);
            frame.writeBool(ins.dst, res);
        },
        .ge_dyn => {
            const tl = frame.readTag(ins.a);
            const tr = frame.readTag(ins.b);
            const res = if (tl == .f64 or tr == .f64) frame.readF64(ins.a) >= frame.readF64(ins.b) else if (tl == .f32 or tr == .f32) (if (tl == .f32) frame.readF32(ins.a) else @as(f32, @floatFromInt(frame.readI32(ins.a)))) >= (if (tr == .f32) frame.readF32(ins.b) else @as(f32, @floatFromInt(frame.readI32(ins.b)))) else if (tl == .u64 or tr == .u64) frame.readU64(ins.a) >= frame.readU64(ins.b) else if (tl == .i64 or tr == .i64) frame.readI64(ins.a) >= frame.readI64(ins.b) else frame.readI32(ins.a) >= frame.readI32(ins.b);
            frame.writeBool(ins.dst, res);
        },
        .neg_dyn => {
            const tv = frame.readTag(ins.a);
            if (tv == .f64) {
                frame.writeF64Bits(ins.dst, strictNegF64(frame.readF64(ins.a)));
            } else if (tv == .f32) {
                frame.writeF32Bits(ins.dst, strictNegF32(frame.readF32(ins.a)));
            } else if (tv == .u64) {
                frame.writeU64(ins.dst, 0 -% frame.readU64(ins.a));
            } else if (tv == .i64) {
                frame.writeI64(ins.dst, 0 -% frame.readI64(ins.a));
            } else if (tv == .u32) {
                frame.writeU32(ins.dst, 0 -% frame.readU32(ins.a));
            } else {
                frame.writeI32(ins.dst, 0 -% frame.readI32(ins.a));
            }
        },
        .const_i64 => frame.writeI64(ins.dst, @bitCast(active_mod.const_pool_f64[@intCast(ins.imm32)])),
        .const_u32 => frame.writeU32(ins.dst, @bitCast(ins.imm32)),
        .const_u64 => frame.writeU64(ins.dst, active_mod.const_pool_f64[@intCast(ins.imm32)]),
        .const_f32 => frame.writeF32Bits(ins.dst, @bitCast(ins.imm32)),
        .add_i64 => frame.writeI64(ins.dst, frame.readI64(ins.a) +% frame.readI64(ins.b)),
        .sub_i64 => frame.writeI64(ins.dst, frame.readI64(ins.a) -% frame.readI64(ins.b)),
        .mul_i64 => frame.writeI64(ins.dst, frame.readI64(ins.a) *% frame.readI64(ins.b)),
        .div_i64 => {
            const res = numeric_ops.divI64(frame.readI64(ins.a), frame.readI64(ins.b)) catch {
                self.trapAt(tctx, 0, 1, "r01-t-divide-zero", "r01-division");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeI64(ins.dst, res);
        },
        .rem_i64 => {
            const res = numeric_ops.remI64(frame.readI64(ins.a), frame.readI64(ins.b)) catch {
                self.trapAt(tctx, 0, 1, "r01-t-remainder-zero", "r01-division");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeI64(ins.dst, res);
        },
        .shl_i64 => {
            const cnt = frame.readI64(ins.b);
            if (cnt < 0 or cnt >= 64) {
                self.trapAt(tctx, 0, 1, "r01-t-shift-count", "r01-shifts");
                return .{ .ret = TypedVal.undef() };
            }
            const s: u6 = @intCast(cnt);
            frame.writeI64(ins.dst, frame.readI64(ins.a) << s);
        },
        .shr_i64 => {
            const cnt = frame.readI64(ins.b);
            if (cnt < 0 or cnt >= 64) {
                self.trapAt(tctx, 0, 1, "r01-t-shift-count", "r01-shifts");
                return .{ .ret = TypedVal.undef() };
            }
            const s: u6 = @intCast(cnt);
            frame.writeI64(ins.dst, frame.readI64(ins.a) >> s);
        },
        .ushr_i64 => {
            const cnt = frame.readI64(ins.b);
            if (cnt < 0 or cnt >= 64) {
                self.trapAt(tctx, 0, 1, "r01-t-shift-count", "r01-shifts");
                return .{ .ret = TypedVal.undef() };
            }
            const s: u6 = @intCast(cnt);
            const u: u64 = @bitCast(frame.readI64(ins.a));
            frame.writeI64(ins.dst, @bitCast(u >> s));
        },
        .lt_i64 => frame.writeBool(ins.dst, frame.readI64(ins.a) < frame.readI64(ins.b)),
        .le_i64 => frame.writeBool(ins.dst, frame.readI64(ins.a) <= frame.readI64(ins.b)),
        .gt_i64 => frame.writeBool(ins.dst, frame.readI64(ins.a) > frame.readI64(ins.b)),
        .ge_i64 => frame.writeBool(ins.dst, frame.readI64(ins.a) >= frame.readI64(ins.b)),
        .div_u32 => {
            const b = frame.readU32(ins.b);
            if (b == 0) {
                self.trapAt(tctx, 0, 1, "r01-t-divide-zero", "r01-division");
                return .{ .ret = TypedVal.undef() };
            }
            frame.writeU32(ins.dst, frame.readU32(ins.a) / b);
        },
        .rem_u32 => {
            const b = frame.readU32(ins.b);
            if (b == 0) {
                self.trapAt(tctx, 0, 1, "r01-t-remainder-zero", "r01-division");
                return .{ .ret = TypedVal.undef() };
            }
            frame.writeU32(ins.dst, frame.readU32(ins.a) % b);
        },
        .lt_u32 => frame.writeBool(ins.dst, frame.readU32(ins.a) < frame.readU32(ins.b)),
        .le_u32 => frame.writeBool(ins.dst, frame.readU32(ins.a) <= frame.readU32(ins.b)),
        .gt_u32 => frame.writeBool(ins.dst, frame.readU32(ins.a) > frame.readU32(ins.b)),
        .ge_u32 => frame.writeBool(ins.dst, frame.readU32(ins.a) >= frame.readU32(ins.b)),
        .div_u64 => {
            const b = frame.readU64(ins.b);
            if (b == 0) {
                self.trapAt(tctx, 0, 1, "r01-t-divide-zero", "r01-division");
                return .{ .ret = TypedVal.undef() };
            }
            frame.writeU64(ins.dst, frame.readU64(ins.a) / b);
        },
        .rem_u64 => {
            const b = frame.readU64(ins.b);
            if (b == 0) {
                self.trapAt(tctx, 0, 1, "r01-t-remainder-zero", "r01-division");
                return .{ .ret = TypedVal.undef() };
            }
            frame.writeU64(ins.dst, frame.readU64(ins.a) % b);
        },
        .lt_u64 => frame.writeBool(ins.dst, frame.readU64(ins.a) < frame.readU64(ins.b)),
        .le_u64 => frame.writeBool(ins.dst, frame.readU64(ins.a) <= frame.readU64(ins.b)),
        .gt_u64 => frame.writeBool(ins.dst, frame.readU64(ins.a) > frame.readU64(ins.b)),
        .ge_u64 => frame.writeBool(ins.dst, frame.readU64(ins.a) >= frame.readU64(ins.b)),
        .add_f32 => frame.writeF32Bits(ins.dst, strictAddF32(frame.readF32(ins.a), frame.readF32(ins.b))),
        .sub_f32 => frame.writeF32Bits(ins.dst, strictSubF32(frame.readF32(ins.a), frame.readF32(ins.b))),
        .mul_f32 => frame.writeF32Bits(ins.dst, strictMulF32(frame.readF32(ins.a), frame.readF32(ins.b))),
        .div_f32 => frame.writeF32Bits(ins.dst, strictDivF32(frame.readF32(ins.a), frame.readF32(ins.b))),
        .rem_f32 => frame.writeF32Bits(ins.dst, strictRemF32(frame.readF32(ins.a), frame.readF32(ins.b))),
        .neg_f32 => frame.writeF32Bits(ins.dst, strictNegF32(frame.readF32(ins.a))),
        .lt_f32 => frame.writeBool(ins.dst, frame.readF32(ins.a) < frame.readF32(ins.b)),
        .le_f32 => frame.writeBool(ins.dst, frame.readF32(ins.a) <= frame.readF32(ins.b)),
        .gt_f32 => frame.writeBool(ins.dst, frame.readF32(ins.a) > frame.readF32(ins.b)),
        .ge_f32 => frame.writeBool(ins.dst, frame.readF32(ins.a) >= frame.readF32(ins.b)),
        .f32_round => {
            @setFloatMode(.strict);
            const f: f32 = @floatCast(frame.readF64(ins.a));
            frame.writeF32Bits(ins.dst, canonF32(f));
        },
        .int_wrap => {
            const raw: u64 = frame.readRaw(ins.a);
            switch (ins.imm32) {
                8 => frame.writeI32(ins.dst, @as(i32, @as(i8, @bitCast(@as(u8, @truncate(raw)))))),
                -8 => frame.writeU32(ins.dst, @as(u32, @as(u8, @truncate(raw)))),
                16 => frame.writeI32(ins.dst, @as(i32, @as(i16, @bitCast(@as(u16, @truncate(raw)))))),
                -16 => frame.writeU32(ins.dst, @as(u32, @as(u16, @truncate(raw)))),
                -32 => frame.writeU32(ins.dst, @as(u32, @truncate(raw))),
                -64 => frame.writeU64(ins.dst, raw),
                64 => frame.writeI64(ins.dst, @bitCast(raw)),
                else => frame.writeI32(ins.dst, @bitCast(@as(u32, @truncate(raw)))),
            }
        },
        .math_unary => {
            @setFloatMode(.strict);
            const mop: bc.MathUnaryOp = @enumFromInt(@as(u32, @intCast(ins.imm32)));
            if (mop == .clz32) {
                const u: u32 = frame.readU32(ins.a);
                frame.writeI32(ins.dst, @intCast(@clz(u)));
            } else if (mop == .is_nan) {
                const r = switch (frame.readTag(ins.a)) {
                    .f64 => std.math.isNan(frame.readF64(ins.a)),
                    .f32 => std.math.isNan(frame.readF32(ins.a)),
                    else => false,
                };
                frame.writeBool(ins.dst, r);
            } else if (mop == .is_finite) {
                const r = switch (frame.readTag(ins.a)) {
                    .i32, .i64, .u32, .u64 => true,
                    .f64 => std.math.isFinite(frame.readF64(ins.a)),
                    .f32 => std.math.isFinite(frame.readF32(ins.a)),
                    else => false,
                };
                frame.writeBool(ins.dst, r);
            } else if (mop == .is_integer) {
                const r = switch (frame.readTag(ins.a)) {
                    .i32, .i64, .u32, .u64 => true,
                    .f64 => blk: {
                        const x = frame.readF64(ins.a);
                        break :blk std.math.isFinite(x) and @trunc(x) == x;
                    },
                    .f32 => blk: {
                        const x = frame.readF32(ins.a);
                        break :blk std.math.isFinite(x) and @trunc(x) == x;
                    },
                    else => false,
                };
                frame.writeBool(ins.dst, r);
            } else {
                const x = frame.readF64(ins.a);
                const res: f64 = switch (mop) {
                    .abs => @abs(x),
                    .floor => @floor(x),
                    .ceil => @ceil(x),
                    .round => strictJsRoundF64(x),
                    .trunc => @trunc(x),
                    .sqrt => @sqrt(x),
                    .sin => @sin(x),
                    .cos => @cos(x),
                    .tan => @tan(x),
                    .exp => @exp(x),
                    .log => @log(x),
                    .clz32, .is_nan, .is_finite, .is_integer => unreachable,
                };
                frame.writeF64Bits(ins.dst, canonF64(res));
            }
        },
        .math_binary => {
            @setFloatMode(.strict);
            const mop: bc.MathBinaryOp = @enumFromInt(@as(u32, @intCast(ins.imm32)));
            if (mop == .imul) {
                frame.writeI32(ins.dst, frame.readI32(ins.a) *% frame.readI32(ins.b));
            } else {
                const x = frame.readF64(ins.a);
                const y = frame.readF64(ins.b);
                const res: f64 = switch (mop) {
                    .min => blk: {
                        if (std.math.isNan(x) or std.math.isNan(y)) break :blk std.math.nan(f64);
                        if (x == 0.0 and y == 0.0) {
                            const xb: u64 = @bitCast(x);
                            const yb: u64 = @bitCast(y);
                            break :blk if ((xb | yb) == (@as(u64, 1) << 63)) -0.0 else 0.0;
                        }
                        break :blk @min(x, y);
                    },
                    .max => blk: {
                        if (std.math.isNan(x) or std.math.isNan(y)) break :blk std.math.nan(f64);
                        if (x == 0.0 and y == 0.0) {
                            const xb: u64 = @bitCast(x);
                            const yb: u64 = @bitCast(y);
                            break :blk if ((xb & yb) == (@as(u64, 1) << 63)) -0.0 else 0.0;
                        }
                        break :blk @max(x, y);
                    },
                    .pow => blk: {
                        if (std.math.isNan(y)) break :blk std.math.nan(f64);
                        if (y == 0.0) break :blk 1.0;
                        if (@abs(x) == 1.0 and std.math.isInf(y)) break :blk std.math.nan(f64);
                        break :blk std.math.pow(f64, x, y);
                    },
                    .atan2 => std.math.atan2(x, y),
                    .imul => unreachable,
                };
                frame.writeF64Bits(ins.dst, canonF64(res));
            }
        },
        .conv_scalar => {
            const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(ins.imm32)));
            const res = evalConvScalar(self, frame.toTypedVal(ins.a), conv, tctx);
            if (self.failed) return .{ .ret = TypedVal.undef() };
            frame.fromTypedVal(ins.dst, res);
        },
        else => unreachable,
    }
    return .next;
}
