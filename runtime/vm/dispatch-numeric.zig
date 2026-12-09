// SPDX-License-Identifier: MIT

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const numeric_ops = @import("../core/numeric-ops.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const Op = types.Op;
const ValTag = types.ValTag;
const TypedVal = types.TypedVal;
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

pub fn evalConvScalar(self: *VmInstance, val: TypedVal, conv: bc.ConvCode, span: bc.SourceSpan) TypedVal {
    @setFloatMode(.strict);
    switch (conv) {
        .checked_to_i8, .checked_to_i16, .checked_to_i32, .checked_to_i64, .checked_to_u8, .checked_to_u16, .checked_to_u32, .checked_to_u64 => {
            if (val.tag == .f64 or val.tag == .f32) {
                const f = val.asF64();
                if (std.math.isNan(f) or std.math.isInf(f)) {
                    self.setTrap("r01-t-narrow", "r01-conversions", span);
                    return TypedVal.undef();
                }
                const t = @trunc(f);
                return switch (conv) {
                    .checked_to_i8 => if (t < -128.0 or t > 127.0) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI32(@intFromFloat(t)),
                    .checked_to_i16 => if (t < -32768.0 or t > 32767.0) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI32(@intFromFloat(t)),
                    .checked_to_i32 => if (t < -2147483648.0 or t > 2147483647.0) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI32(@intFromFloat(t)),
                    .checked_to_i64 => if (t < -9223372036854775808.0 or t >= 9223372036854775808.0) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI64(@intFromFloat(t)),
                    .checked_to_u8 => if (t < 0.0 or t > 255.0) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU32(@intFromFloat(t)),
                    .checked_to_u16 => if (t < 0.0 or t > 65535.0) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU32(@intFromFloat(t)),
                    .checked_to_u32 => if (t < 0.0 or t > 4294967295.0) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU32(@intFromFloat(t)),
                    .checked_to_u64 => if (t < 0.0 or t >= 18446744073709551616.0) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU64(@intFromFloat(t)),
                    else => unreachable,
                };
            }
            if (val.tag == .u64) {
                const u = val.payload;
                return switch (conv) {
                    .checked_to_i8 => if (u > 127) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI32(@intCast(u)),
                    .checked_to_i16 => if (u > 32767) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI32(@intCast(u)),
                    .checked_to_i32 => if (u > 2147483647) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI32(@intCast(u)),
                    .checked_to_i64 => if (u > @as(u64, std.math.maxInt(i64))) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI64(@intCast(u)),
                    .checked_to_u8 => if (u > 255) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU32(@intCast(u)),
                    .checked_to_u16 => if (u > 65535) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU32(@intCast(u)),
                    .checked_to_u32 => if (u > 4294967295) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU32(@intCast(u)),
                    .checked_to_u64 => TypedVal.fromU64(u),
                    else => unreachable,
                };
            }
            const iv = val.asI64();
            return switch (conv) {
                .checked_to_i8 => if (iv < -128 or iv > 127) blk: {
                    self.setTrap("r01-t-narrow", "r01-conversions", span);
                    break :blk TypedVal.undef();
                } else TypedVal.fromI32(@intCast(iv)),
                .checked_to_i16 => if (iv < -32768 or iv > 32767) blk: {
                    self.setTrap("r01-t-narrow", "r01-conversions", span);
                    break :blk TypedVal.undef();
                } else TypedVal.fromI32(@intCast(iv)),
                .checked_to_i32 => if (iv < std.math.minInt(i32) or iv > std.math.maxInt(i32)) blk: {
                    self.setTrap("r01-t-narrow", "r01-conversions", span);
                    break :blk TypedVal.undef();
                } else TypedVal.fromI32(@intCast(iv)),
                .checked_to_i64 => TypedVal.fromI64(iv),
                .checked_to_u8 => if (iv < 0 or iv > 255) blk: {
                    self.setTrap("r01-t-narrow", "r01-conversions", span);
                    break :blk TypedVal.undef();
                } else TypedVal.fromU32(@intCast(iv)),
                .checked_to_u16 => if (iv < 0 or iv > 65535) blk: {
                    self.setTrap("r01-t-narrow", "r01-conversions", span);
                    break :blk TypedVal.undef();
                } else TypedVal.fromU32(@intCast(iv)),
                .checked_to_u32 => if (iv < 0 or iv > 4294967295) blk: {
                    self.setTrap("r01-t-narrow", "r01-conversions", span);
                    break :blk TypedVal.undef();
                } else TypedVal.fromU32(@intCast(iv)),
                .checked_to_u64 => if (iv < 0) blk: {
                    self.setTrap("r01-t-narrow", "r01-conversions", span);
                    break :blk TypedVal.undef();
                } else TypedVal.fromU64(@intCast(iv)),
                else => unreachable,
            };
        },
        .checked_to_f32 => {
            const f = val.asF64();
            const r: f32 = @floatCast(f);
            // R01 §4.3: finite input rounding to +/-Inf traps!
            if (!std.math.isNan(f) and !std.math.isInf(f) and std.math.isInf(r)) {
                self.setTrap("r01-t-narrow", "r01-conversions", span);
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

        // Bit reinterpretations preserve exact raw bits (including non-canonical NaNs per R01 §4.3!)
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
    regs: []TypedVal,
    ins: bc.DecodedOp,
    op_e: Op,
    span: bc.SourceSpan,
    pc: *usize,
) ?TypedVal {
    switch (op_e) {
        .const_i32 => {
            regs[ins.dst] = TypedVal.fromI32(ins.imm32);
            pc.* += 1;
        },
        .const_bool => {
            regs[ins.dst] = TypedVal.fromBool(ins.imm32 != 0);
            pc.* += 1;
        },
        .const_undef => {
            regs[ins.dst] = TypedVal.undef();
            pc.* += 1;
        },
        .const_null => {
            regs[ins.dst] = TypedVal.nullVal();
            pc.* += 1;
        },
        .const_f64 => {
            regs[ins.dst] = TypedVal.fromF64Bits(active_mod.const_pool_f64[@intCast(ins.imm32)]);
            pc.* += 1;
        },
        .mov => {
            regs[ins.dst] = regs[ins.a];
            pc.* += 1;
        },
        .add_i32 => {
            regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() +% regs[ins.b].asI32());
            pc.* += 1;
        },
        .sub_i32 => {
            regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() -% regs[ins.b].asI32());
            pc.* += 1;
        },
        .mul_i32 => {
            regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() *% regs[ins.b].asI32());
            pc.* += 1;
        },
        .div_i32 => {
            const res = numeric_ops.divI32(regs[ins.a].asI32(), regs[ins.b].asI32()) catch {
                self.setTrap("r01-t-divide-zero", "r01-division", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromI32(res);
            pc.* += 1;
        },
        .rem_i32 => {
            const res = numeric_ops.remI32(regs[ins.a].asI32(), regs[ins.b].asI32()) catch {
                self.setTrap("r01-t-remainder-zero", "r01-division", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromI32(res);
            pc.* += 1;
        },
        .neg_i32 => {
            regs[ins.dst] = TypedVal.fromI32(0 -% regs[ins.a].asI32());
            pc.* += 1;
        },
        .bit_and => {
            const a = regs[ins.a];
            const b = regs[ins.b];
            if (a.tag == .u64 or b.tag == .u64) {
                regs[ins.dst] = TypedVal.fromU64(a.asU64() & b.asU64());
            } else if (a.tag == .i64 or b.tag == .i64) {
                regs[ins.dst] = TypedVal.fromI64(a.asI64() & b.asI64());
            } else if (a.tag == .u32 or b.tag == .u32) {
                regs[ins.dst] = TypedVal.fromU32(a.asU32() & b.asU32());
            } else {
                regs[ins.dst] = TypedVal.fromI32(a.asI32() & b.asI32());
            }
            pc.* += 1;
        },
        .bit_or => {
            const a = regs[ins.a];
            const b = regs[ins.b];
            if (a.tag == .u64 or b.tag == .u64) {
                regs[ins.dst] = TypedVal.fromU64(a.asU64() | b.asU64());
            } else if (a.tag == .i64 or b.tag == .i64) {
                regs[ins.dst] = TypedVal.fromI64(a.asI64() | b.asI64());
            } else if (a.tag == .u32 or b.tag == .u32) {
                regs[ins.dst] = TypedVal.fromU32(a.asU32() | b.asU32());
            } else {
                regs[ins.dst] = TypedVal.fromI32(a.asI32() | b.asI32());
            }
            pc.* += 1;
        },
        .bit_xor => {
            const a = regs[ins.a];
            const b = regs[ins.b];
            if (a.tag == .u64 or b.tag == .u64) {
                regs[ins.dst] = TypedVal.fromU64(a.asU64() ^ b.asU64());
            } else if (a.tag == .i64 or b.tag == .i64) {
                regs[ins.dst] = TypedVal.fromI64(a.asI64() ^ b.asI64());
            } else if (a.tag == .u32 or b.tag == .u32) {
                regs[ins.dst] = TypedVal.fromU32(a.asU32() ^ b.asU32());
            } else {
                regs[ins.dst] = TypedVal.fromI32(a.asI32() ^ b.asI32());
            }
            pc.* += 1;
        },
        .shl_i32 => {
            const cnt = regs[ins.b].asI32();
            const limit: i32 = if (ins.imm32 > 0) ins.imm32 else 32;
            if (cnt < 0 or cnt >= limit) {
                self.setTrap("r01-t-shift-count", "r01-shifts", span);
                return TypedVal.undef();
            }
            const s: u5 = @intCast(cnt);
            regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() << s);
            pc.* += 1;
        },
        .shr_i32 => {
            const cnt = regs[ins.b].asI32();
            const limit: i32 = if (ins.imm32 > 0) ins.imm32 else 32;
            if (cnt < 0 or cnt >= limit) {
                self.setTrap("r01-t-shift-count", "r01-shifts", span);
                return TypedVal.undef();
            }
            const s: u5 = @intCast(cnt);
            regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() >> s);
            pc.* += 1;
        },
        .ushr_i32 => {
            const cnt = regs[ins.b].asI32();
            const limit: i32 = if (ins.imm32 > 0) ins.imm32 else 32;
            if (cnt < 0 or cnt >= limit) {
                self.setTrap("r01-t-shift-count", "r01-shifts", span);
                return TypedVal.undef();
            }
            const s: u5 = @intCast(cnt);
            const u: u32 = @bitCast(regs[ins.a].asI32());
            regs[ins.dst] = TypedVal.fromI32(@bitCast(u >> s));
            pc.* += 1;
        },
        .lt_i32 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI32() < regs[ins.b].asI32());
            pc.* += 1;
        },
        .le_i32 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI32() <= regs[ins.b].asI32());
            pc.* += 1;
        },
        .gt_i32 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI32() > regs[ins.b].asI32());
            pc.* += 1;
        },
        .ge_i32 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI32() >= regs[ins.b].asI32());
            pc.* += 1;
        },
        .add_f64 => {
            regs[ins.dst] = TypedVal.fromF64Bits(strictAddF64(regs[ins.a].asF64(), regs[ins.b].asF64()));
            pc.* += 1;
        },
        .sub_f64 => {
            regs[ins.dst] = TypedVal.fromF64Bits(strictSubF64(regs[ins.a].asF64(), regs[ins.b].asF64()));
            pc.* += 1;
        },
        .mul_f64 => {
            regs[ins.dst] = TypedVal.fromF64Bits(strictMulF64(regs[ins.a].asF64(), regs[ins.b].asF64()));
            pc.* += 1;
        },
        .div_f64 => {
            regs[ins.dst] = TypedVal.fromF64Bits(strictDivF64(regs[ins.a].asF64(), regs[ins.b].asF64()));
            pc.* += 1;
        },
        .lt_f64 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF64() < regs[ins.b].asF64());
            pc.* += 1;
        },
        .strict_eq => {
            const l = regs[ins.a];
            const r = regs[ins.b];
            const eq = if (l.tag != r.tag) false else switch (l.tag) {
                .@"undefined", .@"null" => true,
                .f32 => l.asF32() == r.asF32(),
                .f64 => l.asF64() == r.asF64(),
                .string => blk: {
                    const sl = VmInstance.getStringObj(l) orelse break :blk false;
                    const sr = VmInstance.getStringObj(r) orelse break :blk false;
                    break :blk rt_mod.stringEquals(sl, sr);
                },
                .ref, .closure, .array, .span, .map, .set => if (l.obj_ptr != null and r.obj_ptr != null)
                    l.obj_ptr.?.id == r.obj_ptr.?.id
                else
                    l.obj_ptr == r.obj_ptr,
                else => l.payload == r.payload,
            };
            regs[ins.dst] = TypedVal.fromBool(if (ins.imm32 != 0) !eq else eq);
            pc.* += 1;
        },
        .bool_not => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].payload == 0);
            pc.* += 1;
        },
        .narrow_i32 => {
            const v = regs[ins.a];
            if (v.tag == .@"undefined") {
                self.setTrap("r01-t-undefined-numeric", "r01-unions", span);
                return TypedVal.undef();
            }
            if (v.tag != .i32) {
                self.setTrap("r01-t-narrow", "r01-unions", span);
                return TypedVal.undef();
            }
            regs[ins.dst] = v;
            pc.* += 1;
        },
        .super_add_i32_imm => {
            regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() +% ins.imm32);
            pc.* += 2;
        },
        .super_inc_local_i32 => {
            regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() +% ins.imm32);
            pc.* += 2;
        },
        .bit_not => {
            const a = regs[ins.a];
            if (a.tag == .u64) {
                regs[ins.dst] = TypedVal.fromU64(~a.asU64());
            } else if (a.tag == .i64) {
                regs[ins.dst] = TypedVal.fromI64(~a.asI64());
            } else if (a.tag == .u32) {
                regs[ins.dst] = TypedVal.fromU32(~a.asU32());
            } else {
                regs[ins.dst] = TypedVal.fromI32(~a.asI32());
            }
            pc.* += 1;
        },
        .neg_f64 => {
            regs[ins.dst] = TypedVal.fromF64Bits(strictNegF64(regs[ins.a].asF64()));
            pc.* += 1;
        },
        .le_f64 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF64() <= regs[ins.b].asF64());
            pc.* += 1;
        },
        .gt_f64 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF64() > regs[ins.b].asF64());
            pc.* += 1;
        },
        .ge_f64 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF64() >= regs[ins.b].asF64());
            pc.* += 1;
        },
        .f16_round => {
            @setFloatMode(.strict);
            if (ins.imm32 == 1) {
                regs[ins.dst] = TypedVal.fromU32(numeric_ops.f16ToU16Bits(numeric_ops.roundF16(VmInstance.asNumF64(regs[ins.a]))));
            } else if (ins.imm32 == 2) {
                regs[ins.dst] = TypedVal.fromF32Bits(canonF32(numeric_ops.u16BitsToF16(regs[ins.a].asU32())));
            } else if (ins.imm32 == 3) {
                const d = VmInstance.asNumF64(regs[ins.a]);
                const f = numeric_ops.roundF16(d);
                if (!std.math.isNan(d) and !std.math.isInf(d) and std.math.isInf(f)) {
                    self.setTrap("r01-t-narrow", "r01-conversions", span);
                    return TypedVal.undef();
                }
                regs[ins.dst] = TypedVal.fromF32Bits(canonF32(f));
            } else {
                regs[ins.dst] = TypedVal.fromF32Bits(canonF32(numeric_ops.roundF16(VmInstance.asNumF64(regs[ins.a]))));
            }
            pc.* += 1;
        },
        .add_dyn => {
            const l = regs[ins.a];
            const r = regs[ins.b];
            if (l.tag == .string and r.tag == .string) {
                var a_slot: ?*gc_mod.GcObject = VmInstance.getStringObj(l) orelse {
                    self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                    return TypedVal.undef();
                };
                var b_slot: ?*gc_mod.GcObject = VmInstance.getStringObj(r) orelse {
                    self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                    return TypedVal.undef();
                };
                const merged = self.rt.stringConcat(&a_slot, &b_slot) catch {
                    self.setAbort("r05-execution-abort-oom", span);
                    return TypedVal.undef();
                };
                regs[ins.dst] = TypedVal.fromStringObj(merged);
            } else if (l.tag == .f64 or r.tag == .f64) {
                regs[ins.dst] = TypedVal.fromF64Bits(strictAddF64(VmInstance.asNumF64(l), VmInstance.asNumF64(r)));
            } else if (l.tag == .f32 or r.tag == .f32) {
                const fa: f32 = if (l.tag == .f32) l.asF32() else @floatFromInt(l.asI32());
                const fb: f32 = if (r.tag == .f32) r.asF32() else @floatFromInt(r.asI32());
                regs[ins.dst] = TypedVal.fromF32Bits(strictAddF32(fa, fb));
            } else if (l.tag == .u64 or r.tag == .u64) {
                regs[ins.dst] = TypedVal.fromU64(l.asU64() +% r.asU64());
            } else if (l.tag == .i64 or r.tag == .i64) {
                regs[ins.dst] = TypedVal.fromI64(l.asI64() +% r.asI64());
            } else if (l.tag == .u32 or r.tag == .u32) {
                regs[ins.dst] = TypedVal.fromU32(l.asU32() +% r.asU32());
            } else {
                regs[ins.dst] = TypedVal.fromI32(l.asI32() +% r.asI32());
            }
            pc.* += 1;
        },
        .sub_dyn => {
            const l = regs[ins.a];
            const r = regs[ins.b];
            if (l.tag == .f64 or r.tag == .f64) {
                regs[ins.dst] = TypedVal.fromF64Bits(strictSubF64(VmInstance.asNumF64(l), VmInstance.asNumF64(r)));
            } else if (l.tag == .f32 or r.tag == .f32) {
                const fa: f32 = if (l.tag == .f32) l.asF32() else @floatFromInt(l.asI32());
                const fb: f32 = if (r.tag == .f32) r.asF32() else @floatFromInt(r.asI32());
                regs[ins.dst] = TypedVal.fromF32Bits(strictSubF32(fa, fb));
            } else if (l.tag == .u64 or r.tag == .u64) {
                regs[ins.dst] = TypedVal.fromU64(l.asU64() -% r.asU64());
            } else if (l.tag == .i64 or r.tag == .i64) {
                regs[ins.dst] = TypedVal.fromI64(l.asI64() -% r.asI64());
            } else if (l.tag == .u32 or r.tag == .u32) {
                regs[ins.dst] = TypedVal.fromU32(l.asU32() -% r.asU32());
            } else {
                regs[ins.dst] = TypedVal.fromI32(l.asI32() -% r.asI32());
            }
            pc.* += 1;
        },
        .mul_dyn => {
            const l = regs[ins.a];
            const r = regs[ins.b];
            if (l.tag == .f64 or r.tag == .f64) {
                regs[ins.dst] = TypedVal.fromF64Bits(strictMulF64(VmInstance.asNumF64(l), VmInstance.asNumF64(r)));
            } else if (l.tag == .f32 or r.tag == .f32) {
                const fa: f32 = if (l.tag == .f32) l.asF32() else @floatFromInt(l.asI32());
                const fb: f32 = if (r.tag == .f32) r.asF32() else @floatFromInt(r.asI32());
                regs[ins.dst] = TypedVal.fromF32Bits(strictMulF32(fa, fb));
            } else if (l.tag == .u64 or r.tag == .u64) {
                regs[ins.dst] = TypedVal.fromU64(l.asU64() *% r.asU64());
            } else if (l.tag == .i64 or r.tag == .i64) {
                regs[ins.dst] = TypedVal.fromI64(l.asI64() *% r.asI64());
            } else if (l.tag == .u32 or r.tag == .u32) {
                regs[ins.dst] = TypedVal.fromU32(l.asU32() *% r.asU32());
            } else {
                regs[ins.dst] = TypedVal.fromI32(l.asI32() *% r.asI32());
            }
            pc.* += 1;
        },
        .div_dyn => {
            const l = regs[ins.a];
            const r = regs[ins.b];
            if (l.tag == .f64 or r.tag == .f64) {
                regs[ins.dst] = TypedVal.fromF64Bits(strictDivF64(VmInstance.asNumF64(l), VmInstance.asNumF64(r)));
            } else if (l.tag == .f32 or r.tag == .f32) {
                const fa: f32 = if (l.tag == .f32) l.asF32() else @floatFromInt(l.asI32());
                const fb: f32 = if (r.tag == .f32) r.asF32() else @floatFromInt(r.asI32());
                regs[ins.dst] = TypedVal.fromF32Bits(strictDivF32(fa, fb));
            } else if (l.tag == .u64 or r.tag == .u64) {
                const b = r.asU64();
                if (b == 0) {
                    self.setTrap("r01-t-divide-zero", "r01-division", span);
                    return TypedVal.undef();
                }
                regs[ins.dst] = TypedVal.fromU64(l.asU64() / b);
            } else if (l.tag == .i64 or r.tag == .i64) {
                const a = l.asI64();
                const b = r.asI64();
                if (b == 0) {
                    self.setTrap("r01-t-divide-zero", "r01-division", span);
                    return TypedVal.undef();
                }
                const res: i64 = if (a == std.math.minInt(i64) and b == -1) std.math.minInt(i64) else @divTrunc(a, b);
                regs[ins.dst] = TypedVal.fromI64(res);
            } else if (l.tag == .u32 or r.tag == .u32) {
                const b = r.asU32();
                if (b == 0) {
                    self.setTrap("r01-t-divide-zero", "r01-division", span);
                    return TypedVal.undef();
                }
                regs[ins.dst] = TypedVal.fromU32(l.asU32() / b);
            } else {
                const a = l.asI32();
                const b = r.asI32();
                if (b == 0) {
                    self.setTrap("r01-t-divide-zero", "r01-division", span);
                    return TypedVal.undef();
                }
                const res: i32 = if (a == std.math.minInt(i32) and b == -1) std.math.minInt(i32) else @divTrunc(a, b);
                regs[ins.dst] = TypedVal.fromI32(res);
            }
            pc.* += 1;
        },
        .rem_dyn => {
            const l = regs[ins.a];
            const r = regs[ins.b];
            if (l.tag == .f64 or r.tag == .f64) {
                regs[ins.dst] = TypedVal.fromF64Bits(strictRemF64(VmInstance.asNumF64(l), VmInstance.asNumF64(r)));
            } else if (l.tag == .f32 or r.tag == .f32) {
                const a32: f32 = if (l.tag == .f32) l.asF32() else @floatCast(VmInstance.asNumF64(l));
                const b32: f32 = if (r.tag == .f32) r.asF32() else @floatCast(VmInstance.asNumF64(r));
                regs[ins.dst] = TypedVal.fromF32Bits(strictRemF32(a32, b32));
            } else if (l.tag == .u64 or r.tag == .u64) {
                const b = r.asU64();
                if (b == 0) {
                    self.setTrap("r01-t-remainder-zero", "r01-division", span);
                    return TypedVal.undef();
                }
                regs[ins.dst] = TypedVal.fromU64(l.asU64() % b);
            } else if (l.tag == .u32 or r.tag == .u32) {
                const b = r.asU32();
                if (b == 0) {
                    self.setTrap("r01-t-remainder-zero", "r01-division", span);
                    return TypedVal.undef();
                }
                regs[ins.dst] = TypedVal.fromU32(l.asU32() % b);
            } else if (l.tag == .i64 or r.tag == .i64) {
                const a = l.asI64();
                const b = r.asI64();
                if (b == 0) {
                    self.setTrap("r01-t-remainder-zero", "r01-division", span);
                    return TypedVal.undef();
                }
                const res: i64 = if (a == std.math.minInt(i64) and b == -1) 0 else @rem(a, b);
                regs[ins.dst] = TypedVal.fromI64(res);
            } else {
                const a = l.asI32();
                const b = r.asI32();
                if (b == 0) {
                    self.setTrap("r01-t-remainder-zero", "r01-division", span);
                    return TypedVal.undef();
                }
                const res: i32 = if (a == std.math.minInt(i32) and b == -1) 0 else @rem(a, b);
                regs[ins.dst] = TypedVal.fromI32(res);
            }
            pc.* += 1;
        },
        .lt_dyn => {
            const l = regs[ins.a];
            const r = regs[ins.b];
            const res = if (l.tag == .f64 or r.tag == .f64) VmInstance.asNumF64(l) < VmInstance.asNumF64(r) else if (l.tag == .f32 or r.tag == .f32) (if (l.tag == .f32) l.asF32() else @as(f32, @floatFromInt(l.asI32()))) < (if (r.tag == .f32) r.asF32() else @as(f32, @floatFromInt(r.asI32()))) else if (l.tag == .u64 or r.tag == .u64) l.asU64() < r.asU64() else if (l.tag == .i64 or r.tag == .i64) l.asI64() < r.asI64() else l.asI32() < r.asI32();
            regs[ins.dst] = TypedVal.fromBool(res);
            pc.* += 1;
        },
        .le_dyn => {
            const l = regs[ins.a];
            const r = regs[ins.b];
            const res = if (l.tag == .f64 or r.tag == .f64) VmInstance.asNumF64(l) <= VmInstance.asNumF64(r) else if (l.tag == .f32 or r.tag == .f32) (if (l.tag == .f32) l.asF32() else @as(f32, @floatFromInt(l.asI32()))) <= (if (r.tag == .f32) r.asF32() else @as(f32, @floatFromInt(r.asI32()))) else if (l.tag == .u64 or r.tag == .u64) l.asU64() <= r.asU64() else if (l.tag == .i64 or r.tag == .i64) l.asI64() <= r.asI64() else l.asI32() <= r.asI32();
            regs[ins.dst] = TypedVal.fromBool(res);
            pc.* += 1;
        },
        .gt_dyn => {
            const l = regs[ins.a];
            const r = regs[ins.b];
            const res = if (l.tag == .f64 or r.tag == .f64) VmInstance.asNumF64(l) > VmInstance.asNumF64(r) else if (l.tag == .f32 or r.tag == .f32) (if (l.tag == .f32) l.asF32() else @as(f32, @floatFromInt(l.asI32()))) > (if (r.tag == .f32) r.asF32() else @as(f32, @floatFromInt(r.asI32()))) else if (l.tag == .u64 or r.tag == .u64) l.asU64() > r.asU64() else if (l.tag == .i64 or r.tag == .i64) l.asI64() > r.asI64() else l.asI32() > r.asI32();
            regs[ins.dst] = TypedVal.fromBool(res);
            pc.* += 1;
        },
        .ge_dyn => {
            const l = regs[ins.a];
            const r = regs[ins.b];
            const res = if (l.tag == .f64 or r.tag == .f64) VmInstance.asNumF64(l) >= VmInstance.asNumF64(r) else if (l.tag == .f32 or r.tag == .f32) (if (l.tag == .f32) l.asF32() else @as(f32, @floatFromInt(l.asI32()))) >= (if (r.tag == .f32) r.asF32() else @as(f32, @floatFromInt(r.asI32()))) else if (l.tag == .u64 or r.tag == .u64) l.asU64() >= r.asU64() else if (l.tag == .i64 or r.tag == .i64) l.asI64() >= r.asI64() else l.asI32() >= r.asI32();
            regs[ins.dst] = TypedVal.fromBool(res);
            pc.* += 1;
        },
        .neg_dyn => {
            const v = regs[ins.a];
            if (v.tag == .f64) {
                regs[ins.dst] = TypedVal.fromF64Bits(strictNegF64(v.asF64()));
            } else if (v.tag == .f32) {
                regs[ins.dst] = TypedVal.fromF32Bits(strictNegF32(v.asF32()));
            } else if (v.tag == .u64) {
                regs[ins.dst] = TypedVal.fromU64(0 -% v.asU64());
            } else if (v.tag == .i64) {
                regs[ins.dst] = TypedVal.fromI64(0 -% v.asI64());
            } else if (v.tag == .u32) {
                regs[ins.dst] = TypedVal.fromU32(0 -% v.asU32());
            } else {
                regs[ins.dst] = TypedVal.fromI32(0 -% v.asI32());
            }
            pc.* += 1;
        },
        .const_i64 => {
            regs[ins.dst] = TypedVal.fromI64(@bitCast(active_mod.const_pool_f64[@intCast(ins.imm32)]));
            pc.* += 1;
        },
        .const_u32 => {
            regs[ins.dst] = TypedVal.fromU32(@bitCast(ins.imm32));
            pc.* += 1;
        },
        .const_u64 => {
            regs[ins.dst] = TypedVal.fromU64(active_mod.const_pool_f64[@intCast(ins.imm32)]);
            pc.* += 1;
        },
        .const_f32 => {
            regs[ins.dst] = TypedVal.fromF32Bits(@bitCast(ins.imm32));
            pc.* += 1;
        },
        .add_i64 => {
            regs[ins.dst] = TypedVal.fromI64(regs[ins.a].asI64() +% regs[ins.b].asI64());
            pc.* += 1;
        },
        .sub_i64 => {
            regs[ins.dst] = TypedVal.fromI64(regs[ins.a].asI64() -% regs[ins.b].asI64());
            pc.* += 1;
        },
        .mul_i64 => {
            regs[ins.dst] = TypedVal.fromI64(regs[ins.a].asI64() *% regs[ins.b].asI64());
            pc.* += 1;
        },
        .div_i64 => {
            const res = numeric_ops.divI64(regs[ins.a].asI64(), regs[ins.b].asI64()) catch {
                self.setTrap("r01-t-divide-zero", "r01-division", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromI64(res);
            pc.* += 1;
        },
        .rem_i64 => {
            const res = numeric_ops.remI64(regs[ins.a].asI64(), regs[ins.b].asI64()) catch {
                self.setTrap("r01-t-remainder-zero", "r01-division", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromI64(res);
            pc.* += 1;
        },
        .shl_i64 => {
            const cnt = regs[ins.b].asI64();
            if (cnt < 0 or cnt >= 64) {
                self.setTrap("r01-t-shift-count", "r01-shifts", span);
                return TypedVal.undef();
            }
            const s: u6 = @intCast(cnt);
            regs[ins.dst] = TypedVal.fromI64(regs[ins.a].asI64() << s);
            pc.* += 1;
        },
        .shr_i64 => {
            const cnt = regs[ins.b].asI64();
            if (cnt < 0 or cnt >= 64) {
                self.setTrap("r01-t-shift-count", "r01-shifts", span);
                return TypedVal.undef();
            }
            const s: u6 = @intCast(cnt);
            regs[ins.dst] = TypedVal.fromI64(regs[ins.a].asI64() >> s);
            pc.* += 1;
        },
        .ushr_i64 => {
            const cnt = regs[ins.b].asI64();
            if (cnt < 0 or cnt >= 64) {
                self.setTrap("r01-t-shift-count", "r01-shifts", span);
                return TypedVal.undef();
            }
            const s: u6 = @intCast(cnt);
            const u: u64 = @bitCast(regs[ins.a].asI64());
            regs[ins.dst] = TypedVal.fromI64(@bitCast(u >> s));
            pc.* += 1;
        },
        .lt_i64 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI64() < regs[ins.b].asI64());
            pc.* += 1;
        },
        .le_i64 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI64() <= regs[ins.b].asI64());
            pc.* += 1;
        },
        .gt_i64 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI64() > regs[ins.b].asI64());
            pc.* += 1;
        },
        .ge_i64 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI64() >= regs[ins.b].asI64());
            pc.* += 1;
        },
        .div_u32 => {
            const b = regs[ins.b].asU32();
            if (b == 0) {
                self.setTrap("r01-t-divide-zero", "r01-division", span);
                return TypedVal.undef();
            }
            regs[ins.dst] = TypedVal.fromU32(regs[ins.a].asU32() / b);
            pc.* += 1;
        },
        .rem_u32 => {
            const b = regs[ins.b].asU32();
            if (b == 0) {
                self.setTrap("r01-t-remainder-zero", "r01-division", span);
                return TypedVal.undef();
            }
            regs[ins.dst] = TypedVal.fromU32(regs[ins.a].asU32() % b);
            pc.* += 1;
        },
        .lt_u32 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU32() < regs[ins.b].asU32());
            pc.* += 1;
        },
        .le_u32 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU32() <= regs[ins.b].asU32());
            pc.* += 1;
        },
        .gt_u32 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU32() > regs[ins.b].asU32());
            pc.* += 1;
        },
        .ge_u32 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU32() >= regs[ins.b].asU32());
            pc.* += 1;
        },
        .div_u64 => {
            const b = regs[ins.b].asU64();
            if (b == 0) {
                self.setTrap("r01-t-divide-zero", "r01-division", span);
                return TypedVal.undef();
            }
            regs[ins.dst] = TypedVal.fromU64(regs[ins.a].asU64() / b);
            pc.* += 1;
        },
        .rem_u64 => {
            const b = regs[ins.b].asU64();
            if (b == 0) {
                self.setTrap("r01-t-remainder-zero", "r01-division", span);
                return TypedVal.undef();
            }
            regs[ins.dst] = TypedVal.fromU64(regs[ins.a].asU64() % b);
            pc.* += 1;
        },
        .lt_u64 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU64() < regs[ins.b].asU64());
            pc.* += 1;
        },
        .le_u64 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU64() <= regs[ins.b].asU64());
            pc.* += 1;
        },
        .gt_u64 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU64() > regs[ins.b].asU64());
            pc.* += 1;
        },
        .ge_u64 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU64() >= regs[ins.b].asU64());
            pc.* += 1;
        },
        .add_f32 => {
            regs[ins.dst] = TypedVal.fromF32Bits(strictAddF32(regs[ins.a].asF32(), regs[ins.b].asF32()));
            pc.* += 1;
        },
        .sub_f32 => {
            regs[ins.dst] = TypedVal.fromF32Bits(strictSubF32(regs[ins.a].asF32(), regs[ins.b].asF32()));
            pc.* += 1;
        },
        .mul_f32 => {
            regs[ins.dst] = TypedVal.fromF32Bits(strictMulF32(regs[ins.a].asF32(), regs[ins.b].asF32()));
            pc.* += 1;
        },
        .div_f32 => {
            regs[ins.dst] = TypedVal.fromF32Bits(strictDivF32(regs[ins.a].asF32(), regs[ins.b].asF32()));
            pc.* += 1;
        },
        .rem_f32 => {
            regs[ins.dst] = TypedVal.fromF32Bits(strictRemF32(regs[ins.a].asF32(), regs[ins.b].asF32()));
            pc.* += 1;
        },
        .neg_f32 => {
            regs[ins.dst] = TypedVal.fromF32Bits(strictNegF32(regs[ins.a].asF32()));
            pc.* += 1;
        },
        .lt_f32 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF32() < regs[ins.b].asF32());
            pc.* += 1;
        },
        .le_f32 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF32() <= regs[ins.b].asF32());
            pc.* += 1;
        },
        .gt_f32 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF32() > regs[ins.b].asF32());
            pc.* += 1;
        },
        .ge_f32 => {
            regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF32() >= regs[ins.b].asF32());
            pc.* += 1;
        },
        .f32_round => {
            @setFloatMode(.strict);
            const f: f32 = @floatCast(regs[ins.a].asF64());
            regs[ins.dst] = TypedVal.fromF32Bits(canonF32(f));
            pc.* += 1;
        },
        .int_wrap => {
            const raw: u64 = regs[ins.a].payload;
            regs[ins.dst] = switch (ins.imm32) {
                8 => TypedVal.fromI32(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(raw)))))),
                -8 => TypedVal.fromU32(@as(u32, @as(u8, @truncate(raw)))),
                16 => TypedVal.fromI32(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(raw)))))),
                -16 => TypedVal.fromU32(@as(u32, @as(u16, @truncate(raw)))),
                -32 => TypedVal.fromU32(@as(u32, @truncate(raw))),
                -64 => TypedVal.fromU64(raw),
                64 => TypedVal.fromI64(@bitCast(raw)),
                else => TypedVal.fromI32(@bitCast(@as(u32, @truncate(raw)))),
            };
            pc.* += 1;
        },
        .math_unary => {
            @setFloatMode(.strict);
            const mop: bc.MathUnaryOp = @enumFromInt(@as(u32, @intCast(ins.imm32)));
            if (mop == .clz32) {
                const u: u32 = regs[ins.a].asU32();
                regs[ins.dst] = TypedVal.fromI32(@intCast(@clz(u)));
            } else if (mop == .is_nan) {
                const v = regs[ins.a];
                const r = switch (v.tag) {
                    .f64 => std.math.isNan(v.asF64()),
                    .f32 => std.math.isNan(v.asF32()),
                    else => false,
                };
                regs[ins.dst] = TypedVal.fromBool(r);
            } else if (mop == .is_finite) {
                const v = regs[ins.a];
                const r = switch (v.tag) {
                    .i32, .i64, .u32, .u64 => true,
                    .f64 => std.math.isFinite(v.asF64()),
                    .f32 => std.math.isFinite(v.asF32()),
                    else => false,
                };
                regs[ins.dst] = TypedVal.fromBool(r);
            } else if (mop == .is_integer) {
                const v = regs[ins.a];
                const r = switch (v.tag) {
                    .i32, .i64, .u32, .u64 => true,
                    .f64 => blk: {
                        const x = v.asF64();
                        break :blk std.math.isFinite(x) and @trunc(x) == x;
                    },
                    .f32 => blk: {
                        const x = v.asF32();
                        break :blk std.math.isFinite(x) and @trunc(x) == x;
                    },
                    else => false,
                };
                regs[ins.dst] = TypedVal.fromBool(r);
            } else {
                const x = regs[ins.a].asF64();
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
                regs[ins.dst] = TypedVal.fromF64Bits(canonF64(res));
            }
            pc.* += 1;
        },
        .math_binary => {
            @setFloatMode(.strict);
            const mop: bc.MathBinaryOp = @enumFromInt(@as(u32, @intCast(ins.imm32)));
            if (mop == .imul) {
                regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() *% regs[ins.b].asI32());
            } else {
                const x = regs[ins.a].asF64();
                const y = regs[ins.b].asF64();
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
                regs[ins.dst] = TypedVal.fromF64Bits(canonF64(res));
            }
            pc.* += 1;
        },
        .conv_scalar => {
            const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(ins.imm32)));
            regs[ins.dst] = evalConvScalar(self, regs[ins.a], conv, span);
            if (self.failed) return TypedVal.undef();
            pc.* += 1;
        },
        // --- v3 Lexical Closure Environments (108-110) ---
        else => unreachable,
    }
    return null;
}
