// SPDX-License-Identifier: MIT

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const predecode = @import("predecode.zig");
const reg_file_mod = @import("reg-file.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const Op = types.Op;
const TypedVal = types.TypedVal;
const RegFrame = reg_file_mod.RegFrame;
const TrapCtx = dispatch_fast.TrapCtx;
const StepOutcome = dispatch_fast.StepOutcome;

pub fn execCollectionOp(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    frame: RegFrame,
    ins: predecode.PredecodedInst,
    op_e: Op,
    tctx: TrapCtx,
) StepOutcome {
    switch (op_e) {
        .const_str => {
            const units = active_mod.const_pool_str[@intCast(ins.imm32)];
            const obj = self.rt.allocStringU16(units) catch {
                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeRef(ins.dst, .string, obj);
            self.maybeGcSafepointAt(false, tctx);
        },
        .str_len => {
            const sobj = frame.getStringObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeI32(ins.dst, @intCast(rt_mod.stringLenU16(sobj)));
        },
        .str_concat => {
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
            self.maybeGcSafepointAt(false, tctx);
        },
        .str_slice => {
            var s_slot: ?*gc_mod.GcObject = frame.getStringObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                return .{ .ret = TypedVal.undef() };
            };
            const st = frame.readI32(ins.b);
            const en = frame.readI32(@intCast(ins.imm32));
            const sliced = self.rt.stringSlice(&s_slot, st, en) catch {
                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeRef(ins.dst, .string, sliced);
            self.maybeGcSafepointAt(false, tctx);
        },
        .str_char_code_at => {
            const sobj = frame.getStringObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                return .{ .ret = TypedVal.undef() };
            };
            const idx_i = frame.readI32(ins.b);
            if (idx_i < 0) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-strings");
                return .{ .ret = TypedVal.undef() };
            }
            const cu = rt_mod.stringCharCodeAt(sobj, @intCast(idx_i)) catch {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-strings");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeI32(ins.dst, @intCast(cu));
        },
        .str_view => {
            if (frame.readTag(ins.a) == .scratch_span) {
                const arena = self.rt.activeArena();
                const meta = arena.validateScratchHandle(frame.readRaw(ins.a)) catch |err| {
                    if (err == error.SpanExpired) {
                        self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-strings");
                    } else {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                    }
                    return .{ .ret = TypedVal.undef() };
                };
                if (meta.elem_kind != rt_mod.values.SCRATCH_ELEM_U8) {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                    return .{ .ret = TypedVal.undef() };
                }
                const s: usize = meta.byte_offset;
                _ = rt_mod.StringView.fromStrictUtf8(arena.buf[s .. s + @as(usize, meta.byte_len)]) catch {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-utf8", "r01-strings");
                    return .{ .ret = TypedVal.undef() };
                };
                frame.mov(ins.dst, ins.a);
                return .next;
            }
            var s_slot: ?*gc_mod.GcObject = frame.getStringObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                return .{ .ret = TypedVal.undef() };
            };
            if (ins.imm32 != 0) {
                const lossy = self.rt.stringToLossyUtf8(&s_slot) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
                frame.writeRef(ins.dst, .string, lossy);
            } else {
                _ = rt_mod.stringToStrictView(s_slot.?) catch {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-utf8", "r01-strings");
                    return .{ .ret = TypedVal.undef() };
                };
                frame.mov(ins.dst, ins.a);
            }
        },
        .str_view_len => {
            if (frame.readTag(ins.a) == .scratch_span) {
                const arena = self.rt.activeArena();
                const meta = arena.validateScratchHandle(frame.readRaw(ins.a)) catch |err| {
                    if (err == error.SpanExpired) {
                        self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-strings");
                    } else {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                    }
                    return .{ .ret = TypedVal.undef() };
                };
                if (meta.elem_kind != rt_mod.values.SCRATCH_ELEM_U8) {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                    return .{ .ret = TypedVal.undef() };
                }
                frame.writeU32(ins.dst, meta.len);
                return .next;
            }
            const sobj = frame.getStringObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                return .{ .ret = TypedVal.undef() };
            };
            const blen = rt_mod.stringViewByteLen(sobj) catch {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeU32(ins.dst, blen);
        },
        .str_view_byte_at => {
            if (frame.readTag(ins.a) == .scratch_span) {
                const idx_i = frame.readI32(ins.b);
                if (idx_i < 0) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-strings");
                    return .{ .ret = TypedVal.undef() };
                }
                const arena = self.rt.activeArena();
                const meta = arena.validateScratchHandle(frame.readRaw(ins.a)) catch |err| {
                    if (err == error.SpanExpired) {
                        self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-strings");
                    } else {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                    }
                    return .{ .ret = TypedVal.undef() };
                };
                if (meta.elem_kind != rt_mod.values.SCRATCH_ELEM_U8) {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                    return .{ .ret = TypedVal.undef() };
                }
                const u_idx: u32 = @intCast(idx_i);
                if (u_idx >= meta.len) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-strings");
                    return .{ .ret = TypedVal.undef() };
                }
                frame.writeU32(ins.dst, arena.buf[@as(usize, meta.byte_offset) + @as(usize, u_idx)]);
                return .next;
            }
            const sobj = frame.getStringObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                return .{ .ret = TypedVal.undef() };
            };
            const idx_i = frame.readI32(ins.b);
            if (idx_i < 0) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-strings");
                return .{ .ret = TypedVal.undef() };
            }
            const bval = rt_mod.stringViewByteAt(sobj, @intCast(idx_i)) catch |err| {
                if (err == error.IndexOutOfBounds) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-strings");
                } else {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                }
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeU32(ins.dst, bval);
        },
        .collection_entries => {
            const c_tag = frame.readTag(ins.a);
            var c_slot: ?*gc_mod.GcObject = frame.getManagedObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            };
            const arr_obj = if (ins.imm32 == 1) blk: {
                if (c_tag != .set or c_slot.?.isCompact() or c_slot.?.kind != .set_obj) {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                    return .{ .ret = TypedVal.undef() };
                }
                break :blk self.rt.setValuesArray(&c_slot) catch |err| {
                    if (err == error.OutOfMemory) {
                        self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    } else {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                    }
                    return .{ .ret = TypedVal.undef() };
                };
            } else blk: {
                if (c_tag != .map or c_slot.?.isCompact() or c_slot.?.kind != .map_obj) {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                    return .{ .ret = TypedVal.undef() };
                }
                break :blk self.rt.mapEntriesArray(&c_slot) catch |err| {
                    if (err == error.OutOfMemory) {
                        self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    } else {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                    }
                    return .{ .ret = TypedVal.undef() };
                };
            };
            frame.updateRefPtr(ins.a, c_slot);
            frame.writeRef(ins.dst, .array, arr_obj);
            self.maybeGcSafepointAt(false, tctx);
        },
        .str_to_string => {
            if (frame.readTag(ins.a) == .scratch_span) {
                const arena = self.rt.activeArena();
                const meta = arena.validateScratchHandle(frame.readRaw(ins.a)) catch |err| {
                    if (err == error.SpanExpired) {
                        self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-strings");
                    } else {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                    }
                    return .{ .ret = TypedVal.undef() };
                };
                if (meta.elem_kind != rt_mod.values.SCRATCH_ELEM_U8) {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                    return .{ .ret = TypedVal.undef() };
                }
                const s: usize = meta.byte_offset;
                const obj = self.rt.allocStringUtf8(arena.buf[s .. s + @as(usize, meta.byte_len)]) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
                frame.writeRef(ins.dst, .string, obj);
                self.maybeGcSafepointAt(false, tctx);
                return .next;
            }
            const formatted = self.formatValToStringAt(frame.toTypedVal(ins.a), tctx);
            if (self.failed) return .{ .ret = TypedVal.undef() };
            frame.fromTypedVal(ins.dst, formatted);
        },
        .str_to_case => {
            var s_slot: ?*gc_mod.GcObject = frame.getStringObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-strings");
                return .{ .ret = TypedVal.undef() };
            };
            const converted = self.rt.stringCaseConvert(&s_slot, ins.imm32 != 0) catch {
                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeRef(ins.dst, .string, converted);
            self.maybeGcSafepointAt(false, tctx);
        },
        .console_log => {
            if (frame.readTag(ins.a) == .scratch_span) {
                const arena = self.rt.activeArena();
                if (arena.validateScratchHandle(frame.readRaw(ins.a))) |meta| {
                    if (meta.elem_kind == rt_mod.values.SCRATCH_ELEM_U8) {
                        const s: usize = meta.byte_offset;
                        self.rt.writeLog(ins.imm32, arena.buf[s .. s + @as(usize, meta.byte_len)]);
                        return .next;
                    }
                } else |_| {}
            }
            if (frame.getStringObj(ins.a)) |sobj| {
                self.rt.writeLog(ins.imm32, sobj.bytes);
            } else {
                const tmp = self.formatValToStringAt(frame.toTypedVal(ins.a), tctx);
                if (self.failed) return .{ .ret = TypedVal.undef() };
                if (VmInstance.getStringObj(tmp)) |ts| {
                    self.rt.writeLog(ins.imm32, ts.bytes);
                } else {
                    self.rt.writeLog(ins.imm32, "");
                }
            }
        },
        .typeof_op => {
            const tname: []const u8 = switch (frame.readTag(ins.a)) {
                .@"undefined" => "undefined",
                .@"null", .ref, .array, .span, .map, .set, .scratch_span, .vec2f, .vec3f, .vec4f, .quatf, .mat4f, .byte_reader, .byte_writer => "object",
                .bool => "boolean",
                .i32, .u32, .i64, .u64, .f32, .f64 => "number",
                .string => "string",
                .closure => "function",
            };
            const sobj = self.rt.allocStringUtf8(tname) catch {
                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeRef(ins.dst, .string, sobj);
        },
        .instanceof_op => {
            const is_inst = if (ins.imm32 == -1)
                (frame.getManagedObjWithTag(ins.a, .map) != null)
            else if (ins.imm32 == -2)
                (frame.getManagedObjWithTag(ins.a, .set) != null)
            else blk: {
                const obj = frame.getManagedObjWithTag(ins.a, .ref) orelse break :blk false;
                break :blk obj.getTypeId() == @as(u32, @bitCast(ins.imm32));
            };
            frame.writeBool(ins.dst, is_inst);
        },
        .env_new => {
            var parent_slot: ?*gc_mod.GcObject = if (ins.b == 0xFFFF) null else frame.getManagedObj(ins.b);
            const env_obj = self.rt.allocEnv(ins.a, &parent_slot) catch {
                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                return .{ .ret = TypedVal.undef() };
            };
            if (ins.b != 0xFFFF and parent_slot != null) {
                frame.updateRefPtr(ins.b, parent_slot);
            }
            frame.writeRef(ins.dst, .ref, env_obj);
            self.maybeGcSafepointAt(false, tctx);
        },
        .env_get => {
            const env_obj = frame.getManagedObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-closures");
                return .{ .ret = TypedVal.undef() };
            };
            if (ins.imm32 == -1) {
                var cur = env_obj;
                var d: u16 = 0;
                while (d < ins.b) : (d += 1) {
                    if (cur.isCompact() or cur.kind != .closure_env or cur.edges.len == 0) {
                        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-closures");
                        return .{ .ret = TypedVal.undef() };
                    }
                    cur = cur.edges[0] orelse {
                        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-closures");
                        return .{ .ret = TypedVal.undef() };
                    };
                }
                if (cur.isCompact() or cur.kind != .closure_env) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-closures");
                    return .{ .ret = TypedVal.undef() };
                }
                frame.writeRef(ins.dst, .ref, cur);
                return .next;
            }
            const val = rt_mod.R06Runtime.envGet(env_obj, ins.b, @intCast(ins.imm32)) catch {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-closures");
                return .{ .ret = TypedVal.undef() };
            };
            frame.fromTsfgVal(ins.dst, val);
        },
        .env_set => {
            const env_obj = frame.getManagedObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-closures");
                return .{ .ret = TypedVal.undef() };
            };
            self.rt.envSet(env_obj, ins.b, @intCast(ins.imm32), frame.toTsfgVal(ins.dst)) catch |err| {
                if (err == error.OutOfMemory) {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                } else {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-closures");
                }
                return .{ .ret = TypedVal.undef() };
            };
        },
        // --- v3 Managed Map<K,V> (111-116) ---
        .map_new => {
            const m_obj = self.rt.allocMap() catch {
                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeRef(ins.dst, .map, m_obj);
            self.maybeGcSafepointAt(false, tctx);
        },
        .map_get => {
            const m_obj = frame.getManagedObjWithTag(ins.a, .map) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            };
            if (m_obj.isCompact() or m_obj.kind != .map_obj) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            }
            const ktag = frame.readTag(ins.b);
            const got = (if (ktag == .i32)
                rt_mod.collection_ops.mapGetI32(m_obj, frame.readI32(ins.b))
            else if (ktag != .string and ktag.isManagedRef())
                rt_mod.collection_ops.mapGetRefGc(&self.rt.gc, m_obj, @intFromEnum(ktag), frame.getManagedObj(ins.b))
            else
                rt_mod.collection_ops.mapGetGc(&self.rt.gc, m_obj, frame.toTsfgVal(ins.b))) catch {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            };
            frame.fromTsfgVal(ins.dst, got);
        },
        .map_set => {
            const m_obj = frame.getManagedObjWithTag(ins.a, .map) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            };
            if (m_obj.isCompact() or m_obj.kind != .map_obj) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            }
            var m_slot: ?*gc_mod.GcObject = m_obj;
            const ktag = frame.readTag(ins.b);
            const set_res = if (ktag == .i32)
                self.rt.mapSetI32(&m_slot, frame.readI32(ins.b), frame.toTsfgVal(ins.dst))
            else if (ktag != .string and ktag.isManagedRef())
                self.rt.mapSetRef(&m_slot, @intFromEnum(ktag), frame.getManagedObj(ins.b), frame.toTsfgVal(ins.dst))
            else
                self.rt.mapSet(&m_slot, frame.toTsfgVal(ins.b), frame.toTsfgVal(ins.dst));
            set_res catch |err| {
                if (err == error.OutOfMemory) {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                } else {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                }
                return .{ .ret = TypedVal.undef() };
            };
            frame.updateRefPtr(ins.a, m_slot);
        },
        .map_has => {
            const m_obj = frame.getManagedObjWithTag(ins.a, .map) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            };
            if (m_obj.isCompact() or m_obj.kind != .map_obj) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            }
            const ktag = frame.readTag(ins.b);
            const found = (if (ktag == .i32)
                rt_mod.collection_ops.mapHasI32(m_obj, frame.readI32(ins.b))
            else if (ktag != .string and ktag.isManagedRef())
                rt_mod.collection_ops.mapHasRefGc(&self.rt.gc, m_obj, @intFromEnum(ktag), frame.getManagedObj(ins.b))
            else
                rt_mod.collection_ops.mapHasGc(&self.rt.gc, m_obj, frame.toTsfgVal(ins.b))) catch false;
            frame.writeBool(ins.dst, found);
        },
        .map_delete => {
            const m_obj = frame.getManagedObjWithTag(ins.a, .map) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            };
            if (m_obj.isCompact() or m_obj.kind != .map_obj) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            }
            const removed = self.rt.mapDelete(m_obj, frame.toTsfgVal(ins.b)) catch |err| {
                if (err == error.OutOfMemory) {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                } else {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                }
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeBool(ins.dst, removed);
        },
        .map_size => {
            const m_obj = frame.getManagedObjWithTag(ins.a, .map) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            };
            if (m_obj.isCompact() or m_obj.kind != .map_obj) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            }
            if (ins.imm32 == 1) {
                self.rt.mapClear(m_obj) catch |err| {
                    if (err == error.OutOfMemory) {
                        self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    } else {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                    }
                    return .{ .ret = TypedVal.undef() };
                };
                frame.writeUndef(ins.dst);
            } else {
                frame.writeU32(ins.dst, rt_mod.R06Runtime.mapSize(m_obj));
            }
        },
        // --- v3 Managed Set<T> (117-121) ---
        .set_new => {
            const s_obj = self.rt.allocSet() catch {
                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeRef(ins.dst, .set, s_obj);
            self.maybeGcSafepointAt(false, tctx);
        },
        .set_add => {
            const s_obj = frame.getManagedObjWithTag(ins.a, .set) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            };
            if (s_obj.isCompact() or s_obj.kind != .set_obj) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            }
            var s_slot: ?*gc_mod.GcObject = s_obj;
            const ktag = frame.readTag(ins.b);
            const add_res = if (ktag == .i32)
                self.rt.setAddI32(&s_slot, frame.readI32(ins.b))
            else if (ktag != .string and ktag.isManagedRef())
                self.rt.setAddRef(&s_slot, @intFromEnum(ktag), frame.getManagedObj(ins.b))
            else
                self.rt.setAdd(&s_slot, frame.toTsfgVal(ins.b));
            add_res catch |err| {
                if (err == error.OutOfMemory) {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                } else {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                }
                return .{ .ret = TypedVal.undef() };
            };
            frame.updateRefPtr(ins.a, s_slot);
        },
        .set_has => {
            const s_obj = frame.getManagedObjWithTag(ins.a, .set) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            };
            if (s_obj.isCompact() or s_obj.kind != .set_obj) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            }
            const ktag = frame.readTag(ins.b);
            const found = (if (ktag == .i32)
                rt_mod.collection_ops.setHasI32(s_obj, frame.readI32(ins.b))
            else if (ktag != .string and ktag.isManagedRef())
                rt_mod.collection_ops.setHasRefGc(&self.rt.gc, s_obj, @intFromEnum(ktag), frame.getManagedObj(ins.b))
            else
                rt_mod.collection_ops.setHasGc(&self.rt.gc, s_obj, frame.toTsfgVal(ins.b))) catch false;
            frame.writeBool(ins.dst, found);
        },
        .set_delete => {
            const s_obj = frame.getManagedObjWithTag(ins.a, .set) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            };
            if (s_obj.isCompact() or s_obj.kind != .set_obj) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            }
            const removed = self.rt.setDelete(s_obj, frame.toTsfgVal(ins.b)) catch |err| {
                if (err == error.OutOfMemory) {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                } else {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                }
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeBool(ins.dst, removed);
        },
        .set_size => {
            const s_obj = frame.getManagedObjWithTag(ins.a, .set) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            };
            if (s_obj.isCompact() or s_obj.kind != .set_obj) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                return .{ .ret = TypedVal.undef() };
            }
            if (ins.imm32 == 1) {
                self.rt.setClear(s_obj) catch |err| {
                    if (err == error.OutOfMemory) {
                        self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    } else {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-collections");
                    }
                    return .{ .ret = TypedVal.undef() };
                };
                frame.writeUndef(ins.dst);
            } else {
                frame.writeU32(ins.dst, rt_mod.R06Runtime.setSize(s_obj));
            }
        },
        else => unreachable,
    }
    return .next;
}
