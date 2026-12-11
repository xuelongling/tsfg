// SPDX-License-Identifier: MIT
// Zig VM opcode dispatch for E1 (`withScratch` / `ScratchSpan<T>` / `ReadScratchSpan<T>`)
// and E2 (value-plane SIMD math `Vec2f..Mat4f` & explicit-endian `ByteReader`/`ByteWriter`).
// Calls the exact same `runtime/core/{values,vec-math,binary-codec}.zig` implementation as AOT.

const bc = @import("../tsfg-bytecode.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const predecode = @import("predecode.zig");
const types = @import("types.zig");
const VmInstance = @import("interpreter.zig").VmInstance;

const Op = types.Op;
const TypedVal = types.TypedVal;
const vec_math = rt_mod.vec_math;
const binary_codec = rt_mod.binary_codec;

fn trapFromRuntimeErr(self: *VmInstance, err: anyerror, rule: []const u8, span: bc.SourceSpan) TypedVal {
    switch (err) {
        error.ArenaOverflow, error.OutOfMemory => self.setTrap("r05-execution-abort-oom", "r05-memory", span),
        error.IndexOutOfBounds => self.setTrap("r01-t-bounds", rule, span),
        error.SpanExpired => self.setTrap("r01-t-span-expired", rule, span),
        error.SpanReadOnly => self.setTrap("r01-t-span-readonly", rule, span),
        else => self.setTrap("r01-t-invalid-handle", rule, span),
    }
    return TypedVal.undef();
}

pub fn execScratchVecOp(
    self: *VmInstance,
    regs: []TypedVal,
    ins: predecode.PredecodedInst,
    op_e: Op,
    span: bc.SourceSpan,
    pc: *usize,
) ?TypedVal {
    switch (op_e) {
        .scratch_mark => {
            const gen = self.rt.activeArena().markGen() catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", span);
            };
            regs[ins.dst] = TypedVal.fromU64(gen);
            pc.* += 1;
        },
        .scratch_rewind => {
            const gen = regs[ins.a].asU64();
            self.rt.activeArena().rewindToMarkGen(gen) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", span);
            };
            pc.* += 1;
        },
        .scratch_alloc_span => {
            const len_i = regs[ins.a].asI64();
            if (len_i < 0 or len_i > 0xFFFF_FFFF) {
                self.setTrap("r05-execution-abort-oom", "r05-memory", span);
                return TypedVal.undef();
            }
            const elem_kind: u8 = @truncate(ins.b);
            const is_mut = ins.imm32 != 0;
            const handle = self.rt.activeArena().allocScratchHandle(elem_kind, @intCast(len_i), is_mut) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", span);
            };
            regs[ins.dst] = .{ .tag = .scratch_span, .payload = handle, .obj_ptr = null };
            pc.* += 1;
        },
        .scratch_alloc_read_span => {
            const elem_kind: u8 = @truncate(ins.b);
            const src_val = regs[ins.a].toTsfgVal();
            const handle = binary_codec.allocReadScratchSpanFromVal(self.rt, elem_kind, src_val) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", span);
            };
            regs[ins.dst] = .{ .tag = .scratch_span, .payload = handle, .obj_ptr = null };
            pc.* += 1;
        },
        .scratch_span_len => {
            const recv = regs[ins.a];
            if (recv.tag != .scratch_span) {
                self.setTrap("r01-t-invalid-handle", "r01-scratch", span);
                return TypedVal.undef();
            }
            const len = self.rt.activeArena().scratchHandleLen(recv.payload) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", span);
            };
            regs[ins.dst] = TypedVal.fromU32(len);
            pc.* += 1;
        },
        .scratch_span_get => {
            const recv = regs[ins.a];
            if (recv.tag != .scratch_span) {
                self.setTrap("r01-t-invalid-handle", "r01-scratch", span);
                return TypedVal.undef();
            }
            const idx_i = regs[ins.b].asI64();
            if (idx_i < 0 or idx_i > 0xFFFF_FFFF) {
                self.setTrap("r01-t-bounds", "r01-scratch", span);
                return TypedVal.undef();
            }
            const val = self.rt.activeArena().scratchHandleGet(recv.payload, @intCast(idx_i)) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", span);
            };
            regs[ins.dst] = TypedVal.fromTsfgVal(val);
            pc.* += 1;
        },
        .scratch_span_set => {
            const recv = regs[ins.a];
            if (recv.tag != .scratch_span) {
                self.setTrap("r01-t-invalid-handle", "r01-scratch", span);
                return TypedVal.undef();
            }
            const idx_i = regs[ins.b].asI64();
            if (idx_i < 0 or idx_i > 0xFFFF_FFFF) {
                self.setTrap("r01-t-bounds", "r01-scratch", span);
                return TypedVal.undef();
            }
            self.rt.activeArena().scratchHandleSet(recv.payload, @intCast(idx_i), regs[ins.dst].toTsfgVal()) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", span);
            };
            pc.* += 1;
        },
        .vec_op => {
            var arg_buf: [8]rt_mod.TsfgVal = undefined;
            const argc: usize = @min(ins.b, 8);
            for (0..argc) |k| {
                arg_buf[k] = regs[ins.a + k].toTsfgVal();
            }
            const res = vec_math.evalVecOp(&self.rt.vec_store, @bitCast(ins.imm32), arg_buf[0..argc]) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-vec", span);
            };
            regs[ins.dst] = TypedVal.fromTsfgVal(res);
            pc.* += 1;
        },
        .vec_field_get => {
            const res = vec_math.evalVecFieldGet(
                &self.rt.vec_store,
                @bitCast(ins.imm32),
                ins.b,
                regs[ins.a].toTsfgVal(),
            ) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-vec", span);
            };
            regs[ins.dst] = TypedVal.fromTsfgVal(res);
            pc.* += 1;
        },
        .byte_view_new => {
            const is_writer = ins.b != 0;
            const res = binary_codec.byteViewNew(self.rt, regs[ins.a].toTsfgVal(), is_writer) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-binary", span);
            };
            self.active_byte_views.append(self.rt.allocator, res) catch {
                binary_codec.byteViewRelease(self.rt, res);
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromTsfgVal(res);
            pc.* += 1;
        },
        .byte_view_release => {
            const tv = regs[ins.a];
            if (tv.tag == .byte_reader or tv.tag == .byte_writer) {
                const cv = tv.toTsfgVal();
                binary_codec.byteViewRelease(self.rt, cv);
                // Remove from frame cleanup stack if present
                var i = self.active_byte_views.items.len;
                while (i > 0) {
                    i -= 1;
                    if (self.active_byte_views.items[i].payload == cv.payload) {
                        _ = self.active_byte_views.swapRemove(i);
                        break;
                    }
                }
            }
            pc.* += 1;
        },
        .byte_op => {
            const arg_val = if (ins.b == 0xFFFF) rt_mod.TsfgVal.undef() else regs[ins.b].toTsfgVal();
            const res = binary_codec.evalByteOp(
                self.rt,
                @bitCast(ins.imm32),
                regs[ins.a].toTsfgVal(),
                arg_val,
            ) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-binary", span);
            };
            if (ins.dst != 0xFFFF) {
                regs[ins.dst] = TypedVal.fromTsfgVal(res);
            }
            pc.* += 1;
        },
        .scratch_write => {
            const span_v = regs[ins.a];
            if (span_v.tag != .scratch_span) {
                self.setTrap("r01-t-invalid-handle", "r01-scratch", span);
                return TypedVal.undef();
            }
            const off_i = regs[ins.a + 1].asI64();
            if (off_i < 0 or off_i > 0xFFFF_FFFF) {
                self.setTrap("r01-t-bounds", "r01-scratch", span);
                return TypedVal.undef();
            }
            const ret_u32 = binary_codec.evalScratchWriteOp(
                self.rt,
                @bitCast(ins.imm32),
                span_v.payload,
                @intCast(off_i),
                regs[ins.a + 2].toTsfgVal(),
            ) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", span);
            };
            regs[ins.dst] = TypedVal.fromU32(ret_u32);
            pc.* += 1;
        },
        else => unreachable,
    }
    return null;
}
