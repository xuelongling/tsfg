// SPDX-License-Identifier: MIT
// Zig VM opcode dispatch for E1 (`withScratch` / `ScratchSpan<T>` / `ReadScratchSpan<T>`)
// and E2 (value-plane SIMD math `Vec2f..Mat4f` & explicit-endian `ByteReader`/`ByteWriter`).
// Calls the exact same `runtime/core/{values,vec-math,binary-codec}.zig` implementation as AOT.

const rt_mod = @import("../tsfg-core-runtime.zig");
const predecode = @import("predecode.zig");
const reg_file_mod = @import("reg-file.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const types = @import("types.zig");
const VmInstance = @import("interpreter.zig").VmInstance;

const Op = types.Op;
const TypedVal = types.TypedVal;
const RegFrame = reg_file_mod.RegFrame;
const TrapCtx = dispatch_fast.TrapCtx;
const StepOutcome = dispatch_fast.StepOutcome;
const vec_math = rt_mod.vec_math;
const binary_codec = rt_mod.binary_codec;

fn trapFromRuntimeErr(self: *VmInstance, err: anyerror, rule: []const u8, tctx: TrapCtx) StepOutcome {
    switch (err) {
        error.ArenaOverflow, error.OutOfMemory => self.trapAt(tctx, 0, 1, "r05-execution-abort-oom", "r05-memory"),
        error.IndexOutOfBounds => self.trapAt(tctx, 0, 1, "r01-t-bounds", rule),
        error.SpanExpired => self.trapAt(tctx, 0, 1, "r01-t-span-expired", rule),
        error.SpanReadOnly => self.trapAt(tctx, 0, 1, "r01-t-span-readonly", rule),
        else => self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", rule),
    }
    return .{ .ret = TypedVal.undef() };
}

pub fn execScratchVecOp(
    self: *VmInstance,
    frame: RegFrame,
    ins: predecode.PredecodedInst,
    op_e: Op,
    tctx: TrapCtx,
) StepOutcome {
    switch (op_e) {
        .scratch_mark => {
            const gen = self.rt.activeArena().markGen() catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
            frame.writeU64(ins.dst, gen);
        },
        .scratch_rewind => {
            const gen = frame.readU64(ins.a);
            self.rt.activeArena().rewindToMarkGen(gen) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
        },
        .scratch_alloc_span => {
            const len_i = frame.readI64(ins.a);
            if (len_i < 0 or len_i > 0xFFFF_FFFF) {
                self.trapAt(tctx, 0, 1, "r05-execution-abort-oom", "r05-memory");
                return .{ .ret = TypedVal.undef() };
            }
            const elem_kind: u8 = @truncate(ins.b);
            const is_mut = ins.imm32 != 0;
            const handle = self.rt.activeArena().allocScratchHandle(elem_kind, @intCast(len_i), is_mut) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
            frame.writeScalar(ins.dst, .scratch_span, handle);
        },
        .scratch_alloc_read_span => {
            const elem_kind: u8 = @truncate(ins.b);
            const src_val = frame.toTsfgVal(ins.a);
            const handle = binary_codec.allocReadScratchSpanFromVal(self.rt, elem_kind, src_val) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
            frame.writeScalar(ins.dst, .scratch_span, handle);
        },
        .scratch_span_len => {
            if (frame.readTag(ins.a) != .scratch_span) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-scratch");
                return .{ .ret = TypedVal.undef() };
            }
            const len = self.rt.activeArena().scratchHandleLen(frame.readRaw(ins.a)) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
            frame.writeU32(ins.dst, len);
        },
        .scratch_span_get => {
            if (frame.readTag(ins.a) != .scratch_span) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-scratch");
                return .{ .ret = TypedVal.undef() };
            }
            const idx_i = frame.readI64(ins.b);
            if (idx_i < 0 or idx_i > 0xFFFF_FFFF) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-scratch");
                return .{ .ret = TypedVal.undef() };
            }
            const val = self.rt.activeArena().scratchHandleGet(frame.readRaw(ins.a), @intCast(idx_i)) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
            frame.fromTsfgVal(ins.dst, val);
        },
        .scratch_span_set => {
            if (frame.readTag(ins.a) != .scratch_span) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-scratch");
                return .{ .ret = TypedVal.undef() };
            }
            const idx_i = frame.readI64(ins.b);
            if (idx_i < 0 or idx_i > 0xFFFF_FFFF) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-scratch");
                return .{ .ret = TypedVal.undef() };
            }
            self.rt.activeArena().scratchHandleSet(frame.readRaw(ins.a), @intCast(idx_i), frame.toTsfgVal(ins.dst)) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
        },
        .vec_op => {
            var arg_buf: [8]rt_mod.TsfgVal = undefined;
            const argc: usize = @min(ins.b, 8);
            for (0..argc) |k| {
                arg_buf[k] = frame.toTsfgVal(ins.a + @as(u16, @intCast(k)));
            }
            const res = vec_math.evalVecOp(&self.rt.vec_store, @bitCast(ins.imm32), arg_buf[0..argc]) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-vec", tctx);
            };
            frame.fromTsfgVal(ins.dst, res);
        },
        .vec_field_get => {
            const res = vec_math.evalVecFieldGet(
                &self.rt.vec_store,
                @bitCast(ins.imm32),
                ins.b,
                frame.toTsfgVal(ins.a),
            ) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-vec", tctx);
            };
            frame.fromTsfgVal(ins.dst, res);
        },
        .byte_view_new => {
            const is_writer = ins.b != 0;
            const res = binary_codec.byteViewNew(self.rt, frame.toTsfgVal(ins.a), is_writer) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-binary", tctx);
            };
            self.active_byte_views.append(self.rt.allocator, res) catch {
                binary_codec.byteViewRelease(self.rt, res);
                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                return .{ .ret = TypedVal.undef() };
            };
            frame.fromTsfgVal(ins.dst, res);
        },
        .byte_view_release => {
            const tag = frame.readTag(ins.a);
            if (tag == .byte_reader or tag == .byte_writer) {
                const cv = frame.toTsfgVal(ins.a);
                binary_codec.byteViewRelease(self.rt, cv);
                var i = self.active_byte_views.items.len;
                while (i > 0) {
                    i -= 1;
                    if (self.active_byte_views.items[i].payload == cv.payload) {
                        _ = self.active_byte_views.swapRemove(i);
                        break;
                    }
                }
            }
        },
        .byte_op => {
            const arg_val = if (ins.b == 0xFFFF) rt_mod.TsfgVal.undef() else frame.toTsfgVal(ins.b);
            const res = binary_codec.evalByteOp(
                self.rt,
                @bitCast(ins.imm32),
                frame.toTsfgVal(ins.a),
                arg_val,
            ) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-binary", tctx);
            };
            if (ins.dst != 0xFFFF) {
                frame.fromTsfgVal(ins.dst, res);
            }
        },
        .scratch_write => {
            if (frame.readTag(ins.a) != .scratch_span) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-scratch");
                return .{ .ret = TypedVal.undef() };
            }
            const off_i = frame.readI64(ins.a + 1);
            if (off_i < 0 or off_i > 0xFFFF_FFFF) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-scratch");
                return .{ .ret = TypedVal.undef() };
            }
            const ret_u32 = binary_codec.evalScratchWriteOp(
                self.rt,
                @bitCast(ins.imm32),
                frame.readRaw(ins.a),
                @intCast(off_i),
                frame.toTsfgVal(ins.a + 2),
            ) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
            frame.writeU32(ins.dst, ret_u32);
        },
        else => unreachable,
    }
    return .next;
}
