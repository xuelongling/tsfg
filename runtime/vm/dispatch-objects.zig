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
const ValTag = types.ValTag;
const TypedVal = types.TypedVal;
const EcsColKind = types.EcsColKind;
const RegFrame = reg_file_mod.RegFrame;
const TrapCtx = dispatch_fast.TrapCtx;
const StepOutcome = dispatch_fast.StepOutcome;

pub inline fn findCompactClassDescWithFallback(
    active_mod: *const bc.VerifiedModule,
    base_mod: *const bc.VerifiedModule,
    obj: *const gc_mod.GcObject,
) ?*const predecode.VmCompactClassDesc {
    const c8 = obj.asCompact8Const();
    if (active_mod.findCompactClassDesc(c8.type_id)) |d| {
        if (d.shape == c8.shape) return d;
    }
    if (active_mod != base_mod) {
        if (base_mod.findCompactClassDesc(c8.type_id)) |d| {
            if (d.shape == c8.shape) return d;
        }
    }
    return null;
}

pub inline fn readCompact8Field(active_mod: *const bc.VerifiedModule, base_mod: *const bc.VerifiedModule, obj: *const gc_mod.GcObject, fidx: usize) TypedVal {
    @setRuntimeSafety(false);
    const desc = findCompactClassDescWithFallback(active_mod, base_mod, obj) orelse return TypedVal.undef();
    if (fidx >= desc.fields.len) return TypedVal.undef();
    const fm = desc.fields[fidx];
    const p: [*]align(8) const u64 = @ptrCast(@alignCast(obj));
    const word = p[fm.word_offset];
    if (fm.is_edge != 0) {
        if (word == 0) return TypedVal.nullVal();
        const child: *gc_mod.GcObject = @ptrFromInt(@as(usize, @intCast(word)));
        return TypedVal.fromManaged(fm.static_tag, child);
    }
    return .{ .tag = fm.static_tag, .payload = word, .obj_ptr = null };
}

pub fn writeCompact8Field(gc: *gc_mod.GenGc, active_mod: *const bc.VerifiedModule, base_mod: *const bc.VerifiedModule, obj: *gc_mod.GcObject, fidx: usize, val_tag: ValTag, val_raw: u64) gc_mod.GcError!bool {
    const desc = findCompactClassDescWithFallback(active_mod, base_mod, obj) orelse return false;
    if (fidx >= desc.fields.len) return false;
    const fm = desc.fields[fidx];
    const p: [*]align(8) u64 = @ptrCast(@alignCast(obj));
    if (fm.is_edge != 0) {
        if (val_tag != .@"null" and val_tag != fm.static_tag) return false;
        const child: ?*gc_mod.GcObject = if (val_tag == .@"null" or val_raw == 0) null else @ptrFromInt(@as(usize, @intCast(val_raw)));
        const edge_idx: usize = @as(usize, fm.word_offset) - 1 - desc.num_scalars;
        try gc.writeEdge(obj, edge_idx, child);
        return true;
    }
    if (val_tag != fm.static_tag) return false;
    var store_val: u64 = val_raw;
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

pub fn execObjectOp(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    frame: RegFrame,
    ins: predecode.PredecodedInst,
    op_e: Op,
    tctx: TrapCtx,
) StepOutcome {
    switch (op_e) {
        .global_get => {
            const slot: u32 = @intCast(ins.imm32);
            if (self.shared_globals) |sg| {
                const gv = sg.get(slot) orelse {
                    self.trapAt(tctx, 0, 1, "r01-t-tdz", "r01-modules");
                    return .{ .ret = TypedVal.undef() };
                };
                frame.fromTsfgVal(ins.dst, gv);
            } else {
                const slot_idx: usize = slot;
                if (!self.global_init[slot_idx]) {
                    self.trapAt(tctx, 0, 1, "r01-t-tdz", "r01-modules");
                    return .{ .ret = TypedVal.undef() };
                }
                frame.fromTypedVal(ins.dst, self.globals[slot_idx]);
            }
        },
        .global_set => {
            const slot: u32 = @intCast(ins.imm32);
            if (self.shared_globals) |sg| {
                sg.set(self.rt.allocator, slot, frame.toTsfgVal(ins.a)) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
            } else {
                const slot_idx: usize = slot;
                self.globals[slot_idx] = frame.toTypedVal(ins.a);
                self.global_init[slot_idx] = true;
            }
        },
        .new_obj => {
            const tid: u32 = @bitCast(ins.imm32);
            const obj_kind: gc_mod.ObjectKind = if (active_mod.findTypeEntry(tid)) |te|
                (if (te.kind == .value or te.kind == .struct_lit or te.kind == .tuple) .value_box else .class_instance)
            else
                .class_instance;
            const field_count: usize = @max(@as(usize, ins.a) + @as(usize, ins.b), 1);
            const edge_count: usize = field_count;
            const obj = self.rt.gc.alloc(tid, obj_kind, 1 + 2 * field_count, edge_count) catch {
                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeRef(ins.dst, .ref, obj);
            self.maybeGcSafepointAt(false, tctx);
        },
        .new_obj_dyn => {
            const tid: u64 = @intCast(@as(u32, @bitCast(frame.readI32(@intCast(ins.imm32)))));
            const field_count: usize = @max(@as(usize, ins.a), 1);
            const obj = self.rt.gc.alloc(tid, .class_instance, 1 + 2 * field_count, field_count) catch {
                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeRef(ins.dst, .ref, obj);
            self.maybeGcSafepointAt(false, tctx);
        },
        .clone_obj => {
            const src0 = frame.getManagedObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-values");
                return .{ .ret = TypedVal.undef() };
            };
            if (src0.isCompact8()) {
                const c8 = src0.asCompact8Const();
                const dst_obj = self.rt.gc.allocCompact8(c8.type_id, c8.isValueBox(), c8.getNumScalars(), c8.getNumEdges()) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
                const fresh_src = frame.getManagedObj(ins.a).?.asCompact8Const();
                const s_src = fresh_src.getScalarsConst();
                const s_dst = dst_obj.asCompact8().getScalarsMut();
                if (s_src.len > 0) @memcpy(s_dst, s_src);
                const e_src = fresh_src.getEdgesConst();
                for (e_src, 0..) |e, ei| {
                    self.rt.gc.writeEdge(dst_obj, ei, e) catch {
                        self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                        return .{ .ret = TypedVal.undef() };
                    };
                }
                frame.writeRef(ins.dst, frame.readTag(ins.a), dst_obj);
                self.maybeGcSafepointAt(false, tctx);
                return .next;
            }
            if (src0.isCompact16()) {
                const c16 = src0.asCompactConst();
                const dst_obj = self.rt.gc.allocCompact(c16.type_id, c16.isValueBox(), c16.num_scalars, c16.num_edges) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
                const fresh_src = frame.getManagedObj(ins.a).?.asCompactConst();
                const s_src = fresh_src.getScalarsConst();
                const s_dst = dst_obj.asCompact().getScalarsMut();
                if (s_src.len > 0) @memcpy(s_dst, s_src);
                const e_src = fresh_src.getEdgesConst();
                for (e_src, 0..) |e, ei| {
                    self.rt.gc.writeEdge(dst_obj, ei, e) catch {
                        self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                        return .{ .ret = TypedVal.undef() };
                    };
                }
                frame.writeRef(ins.dst, frame.readTag(ins.a), dst_obj);
                self.maybeGcSafepointAt(false, tctx);
                return .next;
            }
            const dst_obj = self.rt.gc.allocFull(src0.type_id, src0.kind, src0.scalars.len, src0.edges.len, src0.bytes.len) catch {
                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                return .{ .ret = TypedVal.undef() };
            };
            // Re-read src after allocation in case minor moving GC relocated it!
            const fresh_src = frame.getManagedObj(ins.a).?;
            if (fresh_src.scalars.len > 0) @memcpy(dst_obj.scalars, fresh_src.scalars);
            if (fresh_src.bytes.len > 0) @memcpy(dst_obj.bytes, fresh_src.bytes);
            dst_obj.aux_u32 = fresh_src.aux_u32;
            dst_obj.aux_u32_2 = fresh_src.aux_u32_2;
            dst_obj.aux_u64 = fresh_src.aux_u64;
            for (fresh_src.edges, 0..) |e, ei| {
                self.rt.gc.writeEdge(dst_obj, ei, e) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
            }
            frame.writeRef(ins.dst, frame.readTag(ins.a), dst_obj);
        },
        .field_get => {
            const obj = frame.getManagedObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-references");
                return .{ .ret = TypedVal.undef() };
            };
            const fidx: usize = ins.b;
            if (obj.isCompact8()) {
                const tv = readCompact8Field(active_mod, self.mod, obj, fidx);
                frame.fromTypedVal(ins.dst, tv);
                return .next;
            }
            if (obj.isCompact()) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-references");
                return .{ .ret = TypedVal.undef() };
            }
            if (1 + 2 * fidx + 1 >= obj.scalars.len) {
                frame.writeUndef(ins.dst);
                return .next;
            }
            const raw_tag: u8 = @truncate(obj.scalars[1 + 2 * fidx]);
            const tag: ValTag = std.enums.fromInt(ValTag, raw_tag) orelse .@"undefined";
            const payload = obj.scalars[1 + 2 * fidx + 1];
            if (tag.isManagedRef()) {
                if (fidx < obj.edges.len) {
                    if (obj.edges[fidx]) |child| {
                        frame.writeRef(ins.dst, tag, child);
                    } else {
                        frame.writeNull(ins.dst);
                    }
                } else {
                    frame.writeNull(ins.dst);
                }
            } else {
                frame.fromTypedVal(ins.dst, .{ .tag = tag, .payload = payload, .obj_ptr = null });
            }
        },
        .field_set => {
            const obj = frame.getManagedObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-references");
                return .{ .ret = TypedVal.undef() };
            };
            const fidx: usize = ins.b;
            const val_tag = frame.readTag(ins.dst);
            var val_raw = frame.readRaw(ins.dst);
            if (reg_file_mod.isWideVecTag(val_tag) and reg_file_mod.isInlineVregRaw(val_raw)) {
                val_raw = self.reg_file.materializeInlineVecToStore(&self.rt.vec_store, val_tag, val_raw) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
            }
            if (obj.isCompact8()) {
                const ok = writeCompact8Field(&self.rt.gc, active_mod, self.mod, obj, fidx, val_tag, val_raw) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
                if (!ok) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-references");
                    return .{ .ret = TypedVal.undef() };
                }
                return .next;
            }
            if (obj.isCompact()) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-references");
                return .{ .ret = TypedVal.undef() };
            }
            if (1 + 2 * fidx + 1 >= obj.scalars.len or (val_tag.isManagedRef() and fidx >= obj.edges.len)) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-references");
                return .{ .ret = TypedVal.undef() };
            }
            const child = if (val_tag.isManagedRef()) frame.getManagedObj(ins.dst) else null;
            obj.scalars[1 + 2 * fidx] = @intFromEnum(val_tag);
            obj.scalars[1 + 2 * fidx + 1] = if (val_tag.isManagedRef()) (if (child) |c| c.getExistingStableId() else 0) else val_raw;
            if (val_tag.isManagedRef()) {
                self.rt.gc.writeEdge(obj, fidx, child) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
            } else if (fidx < obj.edges.len and obj.edges[fidx] != null) {
                self.rt.gc.writeEdge(obj, fidx, null) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
            }
        },
        .make_closure => {
            const local_fn_idx: u32 = @intCast(ins.imm32);
            const live_cl_id: u32 = if (self.resolveEngineCellId(active_mod, local_fn_idx)) |lid|
                lid
            else if (self.hot_dispatch_hook) |hook|
                (if (hook.register_bc_closure_fn) |reg_fn|
                    (reg_fn(hook.ctx, active_mod, local_fn_idx) orelse 0x7FFF_FFFF)
                else
                    0x7FFF_FFFF)
            else
                0x7FFF_FFFF;
            var env_slot: ?*gc_mod.GcObject = if (ins.a == 0xFFFF) null else frame.getManagedObj(ins.a);
            const cl_obj = self.rt.allocClosure(local_fn_idx, @intFromPtr(active_mod), &env_slot) catch {
                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                return .{ .ret = TypedVal.undef() };
            };
            cl_obj.scalars[0] = @as(u64, live_cl_id) | 0x80000000;
            if (ins.a != 0xFFFF and env_slot != null) {
                frame.updateRefPtr(ins.a, env_slot);
            }
            frame.writeRef(ins.dst, .closure, cl_obj);
            self.maybeGcSafepointAt(false, tctx);
        },
        .array_new => {
            const elem_count: u32 = ins.b;
            const arr_obj = (if (ins.imm32 > 0)
                self.rt.allocPackedArray(@intCast(ins.imm32), elem_count, elem_count)
            else
                self.rt.allocArray(elem_count, elem_count)) catch {
                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                return .{ .ret = TypedVal.undef() };
            };
            // Store arr_obj in dst immediately so GC keeps it rooted if writeEdge allocates
            frame.writeRef(ins.dst, .array, arr_obj);
            for (0..elem_count) |k| {
                var arr_slot: ?*gc_mod.GcObject = frame.getManagedObj(ins.dst);
                self.rt.arraySet(&arr_slot, @intCast(k), frame.toTsfgVal(ins.a + @as(u16, @intCast(k)))) catch {
                    self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                    return .{ .ret = TypedVal.undef() };
                };
                frame.updateRefPtr(ins.dst, arr_slot);
            }
            self.maybeGcSafepointAt(false, tctx);
        },
        .array_len => {
            const recv_tag = frame.readTag(ins.a);
            if (recv_tag == .scratch_span) {
                const slen = self.rt.activeArena().scratchHandleLen(frame.readRaw(ins.a)) catch |err| {
                    if (err == error.SpanExpired) {
                        self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-scratch");
                    } else {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-scratch");
                    }
                    return .{ .ret = TypedVal.undef() };
                };
                frame.writeU32(ins.dst, slen);
                return .next;
            }
            const obj = frame.getManagedObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector");
                return .{ .ret = TypedVal.undef() };
            };
            if (!obj.isCompact() and recv_tag == .array and obj.kind == .array_backing) {
                frame.writeU32(ins.dst, rt_mod.R06Runtime.arrayLen(obj));
            } else if (!obj.isCompact() and recv_tag == .span and obj.kind == .span_obj) {
                const slen = rt_mod.R06Runtime.spanLen(obj) catch |err| {
                    if (err == error.SpanExpired) {
                        self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-span");
                    } else {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-span");
                    }
                    return .{ .ret = TypedVal.undef() };
                };
                frame.writeU32(ins.dst, slen);
            } else {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector");
                return .{ .ret = TypedVal.undef() };
            }
        },
        .array_get => {
            const recv_tag = frame.readTag(ins.a);
            if (recv_tag == .scratch_span) {
                const idx_i = frame.readI64(ins.b);
                if (idx_i < 0 or idx_i > 0xFFFF_FFFF) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-scratch");
                    return .{ .ret = TypedVal.undef() };
                }
                const elem = self.rt.activeArena().scratchHandleGet(frame.readRaw(ins.a), @intCast(idx_i)) catch |err| {
                    if (err == error.SpanExpired) {
                        self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-scratch");
                    } else if (err == error.IndexOutOfBounds) {
                        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-scratch");
                    } else {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-scratch");
                    }
                    return .{ .ret = TypedVal.undef() };
                };
                frame.fromTsfgVal(ins.dst, elem);
                return .next;
            }
            const obj = frame.getManagedObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector");
                return .{ .ret = TypedVal.undef() };
            };
            const idx_i = frame.readI32(ins.b);
            if (idx_i < 0) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-vector");
                return .{ .ret = TypedVal.undef() };
            }
            const idx: u32 = @intCast(idx_i);
            if (!obj.isCompact() and recv_tag == .array and obj.kind == .array_backing) {
                const elem = rt_mod.R06Runtime.arrayGet(obj, idx) catch {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-vector");
                    return .{ .ret = TypedVal.undef() };
                };
                frame.fromTsfgVal(ins.dst, elem);
            } else if (!obj.isCompact() and recv_tag == .span and obj.kind == .span_obj) {
                const elem = rt_mod.R06Runtime.spanGet(obj, idx) catch |err| {
                    if (err == error.SpanExpired) {
                        self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-span");
                    } else {
                        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-span");
                    }
                    return .{ .ret = TypedVal.undef() };
                };
                frame.fromTsfgVal(ins.dst, elem);
            } else {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector");
                return .{ .ret = TypedVal.undef() };
            }
        },
        .array_set => {
            const recv_tag = frame.readTag(ins.a);
            if (recv_tag == .scratch_span) {
                const idx_i = frame.readI64(ins.b);
                if (idx_i < 0 or idx_i > 0xFFFF_FFFF) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-scratch");
                    return .{ .ret = TypedVal.undef() };
                }
                self.rt.activeArena().scratchHandleSet(frame.readRaw(ins.a), @intCast(idx_i), frame.toTsfgVal(ins.dst)) catch |err| {
                    switch (err) {
                        error.SpanExpired => self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-scratch"),
                        error.SpanReadOnly => self.trapAt(tctx, 0, 1, "r01-t-span-readonly", "r01-scratch"),
                        error.IndexOutOfBounds => self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-scratch"),
                        else => self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-scratch"),
                    }
                    return .{ .ret = TypedVal.undef() };
                };
                return .next;
            }
            const obj = frame.getManagedObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector");
                return .{ .ret = TypedVal.undef() };
            };
            const idx_i = frame.readI32(ins.b);
            if (!obj.isCompact() and recv_tag == .span and obj.kind == .span_obj) {
                if (!rt_mod.R06Runtime.spanIsLive(obj)) {
                    self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-span");
                    return .{ .ret = TypedVal.undef() };
                }
                if (!rt_mod.R06Runtime.spanIsMutable(obj)) {
                    self.trapAt(tctx, 0, 1, "r01-t-span-readonly", "r01-span");
                    return .{ .ret = TypedVal.undef() };
                }
                if (idx_i < 0) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-span");
                    return .{ .ret = TypedVal.undef() };
                }
                self.rt.spanSet(obj, @intCast(idx_i), frame.toTsfgVal(ins.dst)) catch |err| {
                    switch (err) {
                        error.IndexOutOfBounds => self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-span"),
                        error.OutOfMemory => self.abortAt(tctx, 0, 1, "r05-execution-abort-oom"),
                        else => self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-span"),
                    }
                    return .{ .ret = TypedVal.undef() };
                };
                return .next;
            }
            if (obj.isCompact() or recv_tag != .array or obj.kind != .array_backing) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector");
                return .{ .ret = TypedVal.undef() };
            }
            if (idx_i < 0) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-vector");
                return .{ .ret = TypedVal.undef() };
            }
            var arr_slot: ?*gc_mod.GcObject = obj;
            self.rt.arraySet(&arr_slot, @intCast(idx_i), frame.toTsfgVal(ins.dst)) catch |err| {
                switch (err) {
                    error.BorrowConflict => self.trapAt(tctx, 0, 1, "r01-t-borrow-conflict", "r01-span"),
                    error.IndexOutOfBounds => self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-vector"),
                    error.OutOfMemory => self.abortAt(tctx, 0, 1, "r05-execution-abort-oom"),
                    else => self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector"),
                }
                return .{ .ret = TypedVal.undef() };
            };
            frame.updateRefPtr(ins.a, arr_slot);
        },
        .array_push => {
            const obj = frame.getManagedObjWithTag(ins.a, .array) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector");
                return .{ .ret = TypedVal.undef() };
            };
            if (obj.isCompact() or obj.kind != .array_backing) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector");
                return .{ .ret = TypedVal.undef() };
            }
            var arr_slot: ?*gc_mod.GcObject = obj;
            const new_len = self.rt.arrayPush(&arr_slot, frame.toTsfgVal(ins.b)) catch |err| {
                switch (err) {
                    error.BorrowConflict => self.trapAt(tctx, 0, 1, "r01-t-borrow-conflict", "r01-span"),
                    error.OutOfMemory => self.abortAt(tctx, 0, 1, "r05-execution-abort-oom"),
                    else => self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector"),
                }
                return .{ .ret = TypedVal.undef() };
            };
            frame.updateRefPtr(ins.a, arr_slot);
            frame.writeU32(ins.dst, new_len);
        },
        .array_pop => {
            const obj = frame.getManagedObjWithTag(ins.a, .array) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector");
                return .{ .ret = TypedVal.undef() };
            };
            if (obj.isCompact() or obj.kind != .array_backing) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector");
                return .{ .ret = TypedVal.undef() };
            }
            const popped = self.rt.arrayPop(obj) catch |err| {
                switch (err) {
                    error.BorrowConflict => self.trapAt(tctx, 0, 1, "r01-t-borrow-conflict", "r01-span"),
                    error.OutOfMemory => self.abortAt(tctx, 0, 1, "r05-execution-abort-oom"),
                    else => self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector"),
                }
                return .{ .ret = TypedVal.undef() };
            };
            frame.fromTsfgVal(ins.dst, popped);
        },
        .span_new, .span_mut_new => {
            const arr_obj = frame.getManagedObjWithTag(ins.a, .array) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-span");
                return .{ .ret = TypedVal.undef() };
            };
            if (arr_obj.isCompact() or arr_obj.kind != .array_backing) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-span");
                return .{ .ret = TypedVal.undef() };
            }
            const st_i = frame.readI32(ins.b);
            const ln_i = frame.readI32(@intCast(ins.imm32));
            if (st_i < 0 or ln_i < 0) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-span");
                return .{ .ret = TypedVal.undef() };
            }
            var arr_slot: ?*gc_mod.GcObject = arr_obj;
            const sp_obj = self.rt.allocSpan(&arr_slot, @intCast(st_i), @intCast(ln_i), op_e == .span_mut_new) catch |err| {
                switch (err) {
                    error.IndexOutOfBounds => self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-span"),
                    error.OutOfMemory => self.abortAt(tctx, 0, 1, "r05-execution-abort-oom"),
                    else => self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-span"),
                }
                return .{ .ret = TypedVal.undef() };
            };
            frame.updateRefPtr(ins.a, arr_slot);
            self.active_borrows.append(self.rt.allocator, sp_obj) catch {
                rt_mod.R06Runtime.spanRelease(sp_obj);
                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeRef(ins.dst, .span, sp_obj);
        },
        .span_set => {
            const sp_tag = frame.readTag(ins.a);
            if (sp_tag == .scratch_span) {
                const idx_i = frame.readI64(ins.b);
                if (idx_i < 0 or idx_i > 0xFFFF_FFFF) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-scratch");
                    return .{ .ret = TypedVal.undef() };
                }
                self.rt.activeArena().scratchHandleSet(frame.readRaw(ins.a), @intCast(idx_i), frame.toTsfgVal(ins.dst)) catch |err| {
                    switch (err) {
                        error.SpanExpired => self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-scratch"),
                        error.SpanReadOnly => self.trapAt(tctx, 0, 1, "r01-t-span-readonly", "r01-scratch"),
                        error.IndexOutOfBounds => self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-scratch"),
                        else => self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-scratch"),
                    }
                    return .{ .ret = TypedVal.undef() };
                };
                return .next;
            }
            const sp_obj = frame.getManagedObjWithTag(ins.a, .span) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-span");
                return .{ .ret = TypedVal.undef() };
            };
            if (sp_obj.isCompact() or sp_obj.kind != .span_obj) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-span");
                return .{ .ret = TypedVal.undef() };
            }
            const idx_i = frame.readI32(ins.b);
            if (idx_i < 0) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-span");
                return .{ .ret = TypedVal.undef() };
            }
            self.rt.spanSet(sp_obj, @intCast(idx_i), frame.toTsfgVal(ins.dst)) catch |err| {
                switch (err) {
                    error.SpanExpired => self.trapAt(tctx, 0, 1, "r01-t-span-expired", "r01-span"),
                    error.SpanReadOnly => self.trapAt(tctx, 0, 1, "r01-t-span-readonly", "r01-span"),
                    error.IndexOutOfBounds => self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-span"),
                    error.OutOfMemory => self.abortAt(tctx, 0, 1, "r05-execution-abort-oom"),
                    else => self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-span"),
                }
                return .{ .ret = TypedVal.undef() };
            };
        },
        .span_release => {
            if (frame.getManagedObjWithTag(ins.a, .span)) |sp_obj| {
                rt_mod.R06Runtime.spanRelease(sp_obj);
            }
        },
        .assert_non_null => {
            const t = frame.readTag(ins.a);
            if (t == .@"undefined" or t == .@"null") {
                self.trapAt(tctx, 0, 1, "r01-t-narrow", "r01-unions");
                return .{ .ret = TypedVal.undef() };
            }
            frame.mov(ins.dst, ins.a);
        },
        .array_resize => {
            const obj = frame.getManagedObjWithTag(ins.a, .array) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector");
                return .{ .ret = TypedVal.undef() };
            };
            if (obj.isCompact() or obj.kind != .array_backing) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector");
                return .{ .ret = TypedVal.undef() };
            }
            const new_len_i = frame.readI32(ins.b);
            if (new_len_i < 0) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-vector");
                return .{ .ret = TypedVal.undef() };
            }
            const fill_opt: ?rt_mod.TsfgVal = if (ins.dst == 0xFFFF) null else frame.toTsfgVal(ins.dst);
            var arr_slot: ?*gc_mod.GcObject = obj;
            self.rt.arrayResize(&arr_slot, @intCast(new_len_i), fill_opt) catch |err| {
                switch (err) {
                    error.BorrowConflict => self.trapAt(tctx, 0, 1, "r01-t-borrow-conflict", "r01-span"),
                    error.IndexOutOfBounds => self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-vector"),
                    error.OutOfMemory => self.abortAt(tctx, 0, 1, "r05-execution-abort-oom"),
                    else => self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-vector"),
                }
                return .{ .ret = TypedVal.undef() };
            };
            frame.updateRefPtr(ins.a, arr_slot);
        },
        .get_type_id => {
            const obj = frame.getManagedObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-references");
                return .{ .ret = TypedVal.undef() };
            };
            frame.writeI32(ins.dst, @intCast(@as(u32, @truncate(obj.getTypeId()))));
        },
        .mark_uninit => {
            if (frame.getManagedObj(ins.a)) |obj| {
                if (!obj.isCompact() and obj.scalars.len > 0) obj.scalars[0] |= 1;
            }
        },
        .mark_init => {
            if (frame.getManagedObj(ins.a)) |obj| {
                if (!obj.isCompact() and obj.scalars.len > 0) obj.scalars[0] &= ~@as(u64, 1);
            }
        },
        .check_init => {
            const obj = frame.getManagedObj(ins.a) orelse {
                self.trapAt(tctx, 0, 1, "r01-t-tdz", "r01-references");
                return .{ .ret = TypedVal.undef() };
            };
            if (!obj.isCompact() and obj.scalars.len > 0 and (obj.scalars[0] & 1) != 0) {
                self.trapAt(tctx, 0, 1, "r01-t-tdz", "r01-references");
                return .{ .ret = TypedVal.undef() };
            }
        },
        .ecs_col_get => {
            const chunk_idx_i = frame.readI32(ins.a);
            const row_i = frame.readI32(ins.b);
            if (chunk_idx_i < 0 or @as(usize, @intCast(chunk_idx_i)) >= self.ecs_chunks.items.len) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r10-ecs");
                return .{ .ret = TypedVal.undef() };
            }
            const chunk = self.ecs_chunks.items[@intCast(chunk_idx_i)];
            const packed_u: u32 = @bitCast(ins.imm32);
            const col_idx: usize = (packed_u >> 16) & 0xFFFF;
            const field_idx: usize = packed_u & 0xFFFF;
            if (col_idx >= chunk.cols.len) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
                return .{ .ret = TypedVal.undef() };
            }
            const col = chunk.cols[col_idx];
            if (row_i < 0 or @as(usize, @intCast(row_i)) >= col.row_count) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
                return .{ .ret = TypedVal.undef() };
            }
            const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * 4;
            if (col.field_kinds.len > 0 and field_idx >= col.field_kinds.len) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
                return .{ .ret = TypedVal.undef() };
            }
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
                if (off + elem_size > fb.len) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
                    return .{ .ret = TypedVal.undef() };
                }
                break :blk fb.ptr + off;
            } else blk: {
                if (field_off + elem_size > col.stride) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
                    return .{ .ret = TypedVal.undef() };
                }
                break :blk col.ptr + row_u * col.stride + field_off;
            };
            switch (kind) {
                .bool => frame.writeBool(ins.dst, src_ptr[0] != 0),
                .i8 => frame.writeI32(ins.dst, @as(i32, @as(i8, @bitCast(src_ptr[0])))),
                .u8 => frame.writeU32(ins.dst, src_ptr[0]),
                .i16 => frame.writeI32(ins.dst, @as(i32, std.mem.readInt(i16, src_ptr[0..2], .little))),
                .u16 => frame.writeU32(ins.dst, std.mem.readInt(u16, src_ptr[0..2], .little)),
                .f32 => frame.writeF32Bits(ins.dst, std.mem.readInt(u32, src_ptr[0..4], .little)),
                .i32 => frame.writeI32(ins.dst, std.mem.readInt(i32, src_ptr[0..4], .little)),
                .u32 => frame.writeU32(ins.dst, std.mem.readInt(u32, src_ptr[0..4], .little)),
                .f64 => frame.writeF64Bits(ins.dst, std.mem.readInt(u64, src_ptr[0..8], .little)),
                .i64 => frame.writeI64(ins.dst, std.mem.readInt(i64, src_ptr[0..8], .little)),
                .u64 => frame.writeU64(ins.dst, std.mem.readInt(u64, src_ptr[0..8], .little)),
            }
        },
        .ecs_col_set => {
            const chunk_idx_i = frame.readI32(ins.a);
            const row_i = frame.readI32(ins.b);
            if (chunk_idx_i < 0 or @as(usize, @intCast(chunk_idx_i)) >= self.ecs_chunks.items.len) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r10-ecs");
                return .{ .ret = TypedVal.undef() };
            }
            const chunk = self.ecs_chunks.items[@intCast(chunk_idx_i)];
            const packed_u: u32 = @bitCast(ins.imm32);
            const col_idx: usize = (packed_u >> 16) & 0xFFFF;
            const field_idx: usize = packed_u & 0xFFFF;
            if (col_idx >= chunk.cols.len) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
                return .{ .ret = TypedVal.undef() };
            }
            const col = chunk.cols[col_idx];
            if (!col.writable) {
                self.trapAt(tctx, 0, 1, "r01-t-borrow-conflict", "r10-ecs");
                return .{ .ret = TypedVal.undef() };
            }
            if (row_i < 0 or @as(usize, @intCast(row_i)) >= col.row_count) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
                return .{ .ret = TypedVal.undef() };
            }
            const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * 4;
            if (col.field_kinds.len > 0 and field_idx >= col.field_kinds.len) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
                return .{ .ret = TypedVal.undef() };
            }
            const kind: EcsColKind = if (field_idx < col.field_kinds.len) col.field_kinds[field_idx] else .f32;
            const elem_size: usize = switch (kind) {
                .bool, .i8, .u8 => 1,
                .i16, .u16 => 2,
                .f32, .i32, .u32 => 4,
                .f64, .i64, .u64 => 8,
            };
            const row_u: usize = @intCast(row_i);
            const use_soa = field_idx < col.soa_field_buffers.len;
            const dst_ptr: [*]u8 = if (use_soa) blk: {
                const fb = col.soa_field_buffers[field_idx];
                const off = row_u * elem_size;
                if (off + elem_size > fb.len) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
                    return .{ .ret = TypedVal.undef() };
                }
                break :blk fb.ptr + off;
            } else blk: {
                if (field_off + elem_size > col.stride) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
                    return .{ .ret = TypedVal.undef() };
                }
                break :blk col.ptr + row_u * col.stride + field_off;
            };
            switch (kind) {
                .bool => dst_ptr[0] = if (frame.readRaw(ins.dst) != 0) 1 else 0,
                .i8 => dst_ptr[0] = @truncate(frame.readRaw(ins.dst)),
                .u8 => dst_ptr[0] = @truncate(frame.readRaw(ins.dst)),
                .i16 => std.mem.writeInt(i16, dst_ptr[0..2], @truncate(frame.readI32(ins.dst)), .little),
                .u16 => std.mem.writeInt(u16, dst_ptr[0..2], @truncate(frame.readU32(ins.dst)), .little),
                .f32 => std.mem.writeInt(u32, dst_ptr[0..4], @truncate(frame.readRaw(ins.dst)), .little),
                .i32 => std.mem.writeInt(i32, dst_ptr[0..4], frame.readI32(ins.dst), .little),
                .u32 => std.mem.writeInt(u32, dst_ptr[0..4], frame.readU32(ins.dst), .little),
                .f64 => std.mem.writeInt(u64, dst_ptr[0..8], frame.readRaw(ins.dst), .little),
                .i64 => std.mem.writeInt(i64, dst_ptr[0..8], frame.readI64(ins.dst), .little),
                .u64 => std.mem.writeInt(u64, dst_ptr[0..8], frame.readU64(ins.dst), .little),
            }
            if (use_soa and col.sync_aos_on_write and field_off + elem_size <= col.stride) {
                const aos_pos = row_u * col.stride + field_off;
                @memcpy(col.ptr[aos_pos..][0..elem_size], dst_ptr[0..elem_size]);
            }
        },
        else => unreachable,
    }
    return .next;
}
