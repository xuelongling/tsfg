// SPDX-License-Identifier: MIT

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const predecode = @import("predecode.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const Op = types.Op;
const ValTag = types.ValTag;
const TypedVal = types.TypedVal;
const EcsColKind = types.EcsColKind;

pub fn execObjectOp(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    regs: []TypedVal,
    ins: predecode.PredecodedInst,
    op_e: Op,
    span: bc.SourceSpan,
    pc: *usize,
) ?TypedVal {
    switch (op_e) {
        .global_get => {
            const slot: usize = @intCast(ins.imm32);
            if (!self.global_init[slot]) {
                self.setTrap("r01-t-tdz", "r01-modules", span);
                return TypedVal.undef();
            }
            regs[ins.dst] = self.globals[slot];
            pc.* += 1;
        },
        .global_set => {
            const slot: usize = @intCast(ins.imm32);
            self.globals[slot] = regs[ins.a];
            self.global_init[slot] = true;
            pc.* += 1;
        },
        .new_obj => {
            const tid: u32 = @bitCast(ins.imm32);
            const obj_kind: gc_mod.ObjectKind = if (active_mod.findTypeEntry(tid)) |te|
                (if (te.kind == .value or te.kind == .struct_lit or te.kind == .tuple) .value_box else .class_instance)
            else
                .class_instance;
            const field_count: usize = @max(@as(usize, ins.a) + @as(usize, ins.b), 1);
            const obj = self.rt.gc.alloc(tid, obj_kind, 1 + 2 * field_count, field_count) catch {
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromObj(obj);
            self.maybeGcSafepoint(false, span);
            pc.* += 1;
        },
        .new_obj_dyn => {
            const tid: u64 = @intCast(@as(u32, @bitCast(regs[@intCast(ins.imm32)].asI32())));
            const field_count: usize = @max(@as(usize, ins.a), 1);
            const obj = self.rt.gc.alloc(tid, .class_instance, 1 + 2 * field_count, field_count) catch {
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromObj(obj);
            self.maybeGcSafepoint(false, span);
            pc.* += 1;
        },
        .clone_obj => {
            const src0 = regs[ins.a].obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-values", span);
                return TypedVal.undef();
            };
            const dst_obj = self.rt.gc.allocFull(src0.type_id, src0.kind, src0.scalars.len, src0.edges.len, src0.bytes.len) catch {
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            // Re-read src after allocation in case minor GC relocated it!
            const fresh_src = regs[ins.a].obj_ptr.?;
            if (fresh_src.scalars.len > 0) @memcpy(dst_obj.scalars, fresh_src.scalars);
            if (fresh_src.bytes.len > 0) @memcpy(dst_obj.bytes, fresh_src.bytes);
            dst_obj.aux_u32 = fresh_src.aux_u32;
            dst_obj.aux_u32_2 = fresh_src.aux_u32_2;
            dst_obj.aux_u64 = fresh_src.aux_u64;
            for (fresh_src.edges, 0..) |e, ei| {
                self.rt.gc.writeEdge(dst_obj, ei, e) catch {
                    self.setAbort("r05-execution-abort-oom", span);
                    return TypedVal.undef();
                };
            }
            regs[ins.dst] = TypedVal.fromManaged(regs[ins.a].tag, dst_obj);
            pc.* += 1;
        },
        .field_get => {
            const obj = regs[ins.a].obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-references", span);
                return TypedVal.undef();
            };
            const cslot: usize = @intCast(@as(u32, @bitCast(ins.imm32)) % 64);
            _ = self.field_caches[cslot].lookup(self.effectiveCodeVersion(active_mod), obj.type_id, ins.b);
            const fidx: usize = ins.b;
            if (fidx >= obj.edges.len or 1 + 2 * fidx + 1 >= obj.scalars.len) {
                regs[ins.dst] = TypedVal.undef();
                pc.* += 1;
                return null;
            }
            const raw_tag: u8 = @truncate(obj.scalars[1 + 2 * fidx]);
            const tag: ValTag = std.enums.fromInt(ValTag, raw_tag) orelse .@"undefined";
            const payload = obj.scalars[1 + 2 * fidx + 1];
            if (tag.isManagedRef()) {
                regs[ins.dst] = if (obj.edges[fidx]) |child| TypedVal.fromManaged(tag, child) else TypedVal.nullVal();
            } else {
                regs[ins.dst] = .{ .tag = tag, .payload = payload };
            }
            pc.* += 1;
        },
        .field_set => {
            const obj = regs[ins.a].obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-references", span);
                return TypedVal.undef();
            };
            const cslot: usize = @intCast(@as(u32, @bitCast(ins.imm32)) % 64);
            _ = self.field_caches[cslot].lookup(self.effectiveCodeVersion(active_mod), obj.type_id, ins.b);
            const fidx: usize = ins.b;
            if (fidx >= obj.edges.len or 1 + 2 * fidx + 1 >= obj.scalars.len) {
                self.setTrap("r01-t-bounds", "r01-references", span);
                return TypedVal.undef();
            }
            const val = regs[ins.dst];
            obj.scalars[1 + 2 * fidx] = @intFromEnum(val.tag);
            obj.scalars[1 + 2 * fidx + 1] = val.payload;
            self.rt.gc.writeEdge(obj, fidx, if (val.tag.isManagedRef()) val.obj_ptr else null) catch {
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            pc.* += 1;
        },
        .make_closure => {
            const local_fn_idx: u32 = @intCast(ins.imm32);
            const live_cl_id: u32 = if (self.resolveLiveCellId(active_mod, local_fn_idx)) |lid|
                lid
            else if (self.hot_dispatch_hook) |hook|
                (if (hook.register_bc_closure_fn) |reg_fn|
                    (reg_fn(hook.ctx, active_mod, local_fn_idx) orelse 0x7FFF_FFFF)
                else
                    0x7FFF_FFFF)
            else
                0x7FFF_FFFF;
            var env_slot: ?*gc_mod.GcObject = if (ins.a == 0xFFFF) null else regs[ins.a].obj_ptr;
            const cl_obj = self.rt.allocClosure(local_fn_idx, @intFromPtr(active_mod), &env_slot) catch {
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            cl_obj.scalars[0] = @as(u64, live_cl_id) | 0x80000000;
            if (ins.a != 0xFFFF and env_slot != null) {
                regs[ins.a].obj_ptr = env_slot;
            }
            regs[ins.dst] = TypedVal.fromClosureObj(cl_obj);
            self.maybeGcSafepoint(false, span);
            pc.* += 1;
        },
        .array_new => {
            const elem_count: u32 = ins.b;
            const arr_obj = (if (ins.imm32 == 1)
                self.rt.allocByteArray(elem_count, elem_count)
            else
                self.rt.allocArray(elem_count, elem_count)) catch {
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            // Store arr_obj in dst immediately so GC keeps it rooted if writeEdge allocates
            regs[ins.dst] = TypedVal.fromArrayObj(arr_obj);
            for (0..elem_count) |k| {
                var arr_slot: ?*gc_mod.GcObject = regs[ins.dst].obj_ptr;
                self.rt.arraySet(&arr_slot, @intCast(k), regs[ins.a + k].toTsfgVal()) catch {
                    self.setAbort("r05-execution-abort-oom", span);
                    return TypedVal.undef();
                };
                regs[ins.dst].obj_ptr = arr_slot;
            }
            self.maybeGcSafepoint(false, span);
            pc.* += 1;
        },
        .array_len => {
            const recv = regs[ins.a];
            if (recv.tag == .scratch_span) {
                const slen = self.rt.activeArena().scratchHandleLen(recv.payload) catch |err| {
                    if (err == error.SpanExpired) {
                        self.setTrap("r01-t-span-expired", "r01-scratch", span);
                    } else {
                        self.setTrap("r01-t-invalid-handle", "r01-scratch", span);
                    }
                    return TypedVal.undef();
                };
                regs[ins.dst] = TypedVal.fromU32(slen);
                pc.* += 1;
                return null;
            }
            const obj = recv.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                return TypedVal.undef();
            };
            if (recv.tag == .array and obj.kind == .array_backing) {
                regs[ins.dst] = TypedVal.fromU32(rt_mod.R06Runtime.arrayLen(obj));
            } else if (recv.tag == .span and obj.kind == .span_obj) {
                const slen = rt_mod.R06Runtime.spanLen(obj) catch |err| {
                    if (err == error.SpanExpired) {
                        self.setTrap("r01-t-span-expired", "r01-span", span);
                    } else {
                        self.setTrap("r01-t-invalid-handle", "r01-span", span);
                    }
                    return TypedVal.undef();
                };
                regs[ins.dst] = TypedVal.fromU32(slen);
            } else {
                self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                return TypedVal.undef();
            }
            pc.* += 1;
        },
        .array_get => {
            const recv = regs[ins.a];
            if (recv.tag == .scratch_span) {
                const idx_i = regs[ins.b].asI64();
                if (idx_i < 0 or idx_i > 0xFFFF_FFFF) {
                    self.setTrap("r01-t-bounds", "r01-scratch", span);
                    return TypedVal.undef();
                }
                const elem = self.rt.activeArena().scratchHandleGet(recv.payload, @intCast(idx_i)) catch |err| {
                    if (err == error.SpanExpired) {
                        self.setTrap("r01-t-span-expired", "r01-scratch", span);
                    } else if (err == error.IndexOutOfBounds) {
                        self.setTrap("r01-t-bounds", "r01-scratch", span);
                    } else {
                        self.setTrap("r01-t-invalid-handle", "r01-scratch", span);
                    }
                    return TypedVal.undef();
                };
                regs[ins.dst] = TypedVal.fromTsfgVal(elem);
                pc.* += 1;
                return null;
            }
            const obj = recv.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                return TypedVal.undef();
            };
            const idx_i = regs[ins.b].asI32();
            if (idx_i < 0) {
                self.setTrap("r01-t-bounds", "r01-vector", span);
                return TypedVal.undef();
            }
            const idx: u32 = @intCast(idx_i);
            if (recv.tag == .array and obj.kind == .array_backing) {
                const elem = rt_mod.R06Runtime.arrayGet(obj, idx) catch {
                    self.setTrap("r01-t-bounds", "r01-vector", span);
                    return TypedVal.undef();
                };
                regs[ins.dst] = TypedVal.fromTsfgVal(elem);
            } else if (recv.tag == .span and obj.kind == .span_obj) {
                const elem = rt_mod.R06Runtime.spanGet(obj, idx) catch |err| {
                    if (err == error.SpanExpired) {
                        self.setTrap("r01-t-span-expired", "r01-span", span);
                    } else {
                        self.setTrap("r01-t-bounds", "r01-span", span);
                    }
                    return TypedVal.undef();
                };
                regs[ins.dst] = TypedVal.fromTsfgVal(elem);
            } else {
                self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                return TypedVal.undef();
            }
            pc.* += 1;
        },
        .array_set => {
            const recv = regs[ins.a];
            if (recv.tag == .scratch_span) {
                const idx_i = regs[ins.b].asI64();
                if (idx_i < 0 or idx_i > 0xFFFF_FFFF) {
                    self.setTrap("r01-t-bounds", "r01-scratch", span);
                    return TypedVal.undef();
                }
                self.rt.activeArena().scratchHandleSet(recv.payload, @intCast(idx_i), regs[ins.dst].toTsfgVal()) catch |err| {
                    switch (err) {
                        error.SpanExpired => self.setTrap("r01-t-span-expired", "r01-scratch", span),
                        error.SpanReadOnly => self.setTrap("r01-t-span-readonly", "r01-scratch", span),
                        error.IndexOutOfBounds => self.setTrap("r01-t-bounds", "r01-scratch", span),
                        else => self.setTrap("r01-t-invalid-handle", "r01-scratch", span),
                    }
                    return TypedVal.undef();
                };
                pc.* += 1;
                return null;
            }
            const obj = recv.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                return TypedVal.undef();
            };
            const idx_i = regs[ins.b].asI32();
            if (recv.tag == .span and obj.kind == .span_obj) {
                if (!rt_mod.R06Runtime.spanIsLive(obj)) {
                    self.setTrap("r01-t-span-expired", "r01-span", span);
                    return TypedVal.undef();
                }
                if (!rt_mod.R06Runtime.spanIsMutable(obj)) {
                    self.setTrap("r01-t-span-readonly", "r01-span", span);
                    return TypedVal.undef();
                }
                if (idx_i < 0) {
                    self.setTrap("r01-t-bounds", "r01-span", span);
                    return TypedVal.undef();
                }
                self.rt.spanSet(obj, @intCast(idx_i), regs[ins.dst].toTsfgVal()) catch |err| {
                    switch (err) {
                        error.IndexOutOfBounds => self.setTrap("r01-t-bounds", "r01-span", span),
                        error.OutOfMemory => self.setAbort("r05-execution-abort-oom", span),
                        else => self.setTrap("r01-t-invalid-handle", "r01-span", span),
                    }
                    return TypedVal.undef();
                };
                pc.* += 1;
                return null;
            }
            if (recv.tag != .array or obj.kind != .array_backing) {
                self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                return TypedVal.undef();
            }
            if (idx_i < 0) {
                self.setTrap("r01-t-bounds", "r01-vector", span);
                return TypedVal.undef();
            }
            var arr_slot: ?*gc_mod.GcObject = obj;
            self.rt.arraySet(&arr_slot, @intCast(idx_i), regs[ins.dst].toTsfgVal()) catch |err| {
                switch (err) {
                    error.BorrowConflict => self.setTrap("r01-t-borrow-conflict", "r01-span", span),
                    error.IndexOutOfBounds => self.setTrap("r01-t-bounds", "r01-vector", span),
                    error.OutOfMemory => self.setAbort("r05-execution-abort-oom", span),
                    else => self.setTrap("r01-t-invalid-handle", "r01-vector", span),
                }
                return TypedVal.undef();
            };
            regs[ins.a].obj_ptr = arr_slot;
            pc.* += 1;
        },
        .array_push => {
            const recv = regs[ins.a];
            const obj = recv.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                return TypedVal.undef();
            };
            if (recv.tag != .array or obj.kind != .array_backing) {
                self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                return TypedVal.undef();
            }
            var arr_slot: ?*gc_mod.GcObject = obj;
            const new_len = self.rt.arrayPush(&arr_slot, regs[ins.b].toTsfgVal()) catch |err| {
                switch (err) {
                    error.BorrowConflict => self.setTrap("r01-t-borrow-conflict", "r01-span", span),
                    error.OutOfMemory => self.setAbort("r05-execution-abort-oom", span),
                    else => self.setTrap("r01-t-invalid-handle", "r01-vector", span),
                }
                return TypedVal.undef();
            };
            regs[ins.a].obj_ptr = arr_slot;
            regs[ins.dst] = TypedVal.fromU32(new_len);
            pc.* += 1;
        },
        .array_pop => {
            const recv = regs[ins.a];
            const obj = recv.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                return TypedVal.undef();
            };
            if (recv.tag != .array or obj.kind != .array_backing) {
                self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                return TypedVal.undef();
            }
            const popped = self.rt.arrayPop(obj) catch |err| {
                switch (err) {
                    error.BorrowConflict => self.setTrap("r01-t-borrow-conflict", "r01-span", span),
                    error.OutOfMemory => self.setAbort("r05-execution-abort-oom", span),
                    else => self.setTrap("r01-t-invalid-handle", "r01-vector", span),
                }
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromTsfgVal(popped);
            pc.* += 1;
        },
        .span_new, .span_mut_new => {
            const arr_v = regs[ins.a];
            const arr_obj = arr_v.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-span", span);
                return TypedVal.undef();
            };
            if (arr_v.tag != .array or arr_obj.kind != .array_backing) {
                self.setTrap("r01-t-invalid-handle", "r01-span", span);
                return TypedVal.undef();
            }
            const st_i = regs[ins.b].asI32();
            const ln_i = regs[@intCast(ins.imm32)].asI32();
            if (st_i < 0 or ln_i < 0) {
                self.setTrap("r01-t-bounds", "r01-span", span);
                return TypedVal.undef();
            }
            var arr_slot: ?*gc_mod.GcObject = arr_obj;
            const sp_obj = self.rt.allocSpan(&arr_slot, @intCast(st_i), @intCast(ln_i), op_e == .span_mut_new) catch |err| {
                switch (err) {
                    error.IndexOutOfBounds => self.setTrap("r01-t-bounds", "r01-span", span),
                    error.OutOfMemory => self.setAbort("r05-execution-abort-oom", span),
                    else => self.setTrap("r01-t-invalid-handle", "r01-span", span),
                }
                return TypedVal.undef();
            };
            regs[ins.a].obj_ptr = arr_slot;
            self.active_borrows.append(self.rt.allocator, sp_obj) catch {
                rt_mod.R06Runtime.spanRelease(sp_obj);
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromSpanObj(sp_obj);
            pc.* += 1;
        },
        .span_set => {
            const sp_v = regs[ins.a];
            if (sp_v.tag == .scratch_span) {
                const idx_i = regs[ins.b].asI64();
                if (idx_i < 0 or idx_i > 0xFFFF_FFFF) {
                    self.setTrap("r01-t-bounds", "r01-scratch", span);
                    return TypedVal.undef();
                }
                self.rt.activeArena().scratchHandleSet(sp_v.payload, @intCast(idx_i), regs[ins.dst].toTsfgVal()) catch |err| {
                    switch (err) {
                        error.SpanExpired => self.setTrap("r01-t-span-expired", "r01-scratch", span),
                        error.SpanReadOnly => self.setTrap("r01-t-span-readonly", "r01-scratch", span),
                        error.IndexOutOfBounds => self.setTrap("r01-t-bounds", "r01-scratch", span),
                        else => self.setTrap("r01-t-invalid-handle", "r01-scratch", span),
                    }
                    return TypedVal.undef();
                };
                pc.* += 1;
                return null;
            }
            const sp_obj = sp_v.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-span", span);
                return TypedVal.undef();
            };
            if (sp_v.tag != .span or sp_obj.kind != .span_obj) {
                self.setTrap("r01-t-invalid-handle", "r01-span", span);
                return TypedVal.undef();
            }
            const idx_i = regs[ins.b].asI32();
            if (idx_i < 0) {
                self.setTrap("r01-t-bounds", "r01-span", span);
                return TypedVal.undef();
            }
            self.rt.spanSet(sp_obj, @intCast(idx_i), regs[ins.dst].toTsfgVal()) catch |err| {
                switch (err) {
                    error.SpanExpired => self.setTrap("r01-t-span-expired", "r01-span", span),
                    error.SpanReadOnly => self.setTrap("r01-t-span-readonly", "r01-span", span),
                    error.IndexOutOfBounds => self.setTrap("r01-t-bounds", "r01-span", span),
                    error.OutOfMemory => self.setAbort("r05-execution-abort-oom", span),
                    else => self.setTrap("r01-t-invalid-handle", "r01-span", span),
                }
                return TypedVal.undef();
            };
            pc.* += 1;
        },
        .span_release => {
            const sp_v = regs[ins.a];
            if (sp_v.tag == .span) {
                if (sp_v.obj_ptr) |sp_obj| {
                    rt_mod.R06Runtime.spanRelease(sp_obj);
                }
            }
            pc.* += 1;
        },
        .assert_non_null => {
            const v = regs[ins.a];
            if (v.tag == .@"undefined" or v.tag == .@"null") {
                self.setTrap("r01-t-narrow", "r01-unions", span);
                return TypedVal.undef();
            }
            regs[ins.dst] = v;
            pc.* += 1;
        },
        .array_resize => {
            const recv = regs[ins.a];
            const obj = recv.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                return TypedVal.undef();
            };
            if (recv.tag != .array or obj.kind != .array_backing) {
                self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                return TypedVal.undef();
            }
            const new_len_i = regs[ins.b].asI32();
            if (new_len_i < 0) {
                self.setTrap("r01-t-bounds", "r01-vector", span);
                return TypedVal.undef();
            }
            const fill_opt: ?rt_mod.TsfgVal = if (ins.dst == 0xFFFF) null else regs[ins.dst].toTsfgVal();
            var arr_slot: ?*gc_mod.GcObject = obj;
            self.rt.arrayResize(&arr_slot, @intCast(new_len_i), fill_opt) catch |err| {
                switch (err) {
                    error.BorrowConflict => self.setTrap("r01-t-borrow-conflict", "r01-span", span),
                    error.IndexOutOfBounds => self.setTrap("r01-t-bounds", "r01-vector", span),
                    error.OutOfMemory => self.setAbort("r05-execution-abort-oom", span),
                    else => self.setTrap("r01-t-invalid-handle", "r01-vector", span),
                }
                return TypedVal.undef();
            };
            regs[ins.a].obj_ptr = arr_slot;
            pc.* += 1;
        },
        .get_type_id => {
            const obj = regs[ins.a].obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-references", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromI32(@intCast(@as(u32, @truncate(obj.type_id))));
            pc.* += 1;
        },
        .mark_uninit => {
            if (regs[ins.a].obj_ptr) |obj| {
                if (obj.scalars.len > 0) obj.scalars[0] |= 1;
            }
            pc.* += 1;
        },
        .mark_init => {
            if (regs[ins.a].obj_ptr) |obj| {
                if (obj.scalars.len > 0) obj.scalars[0] &= ~@as(u64, 1);
            }
            pc.* += 1;
        },
        .check_init => {
            const obj = regs[ins.a].obj_ptr orelse {
                self.setTrap("r01-t-tdz", "r01-references", span);
                return TypedVal.undef();
            };
            if (obj.scalars.len > 0 and (obj.scalars[0] & 1) != 0) {
                self.setTrap("r01-t-tdz", "r01-references", span);
                return TypedVal.undef();
            }
            pc.* += 1;
        },
        .ecs_col_get => {
            const chunk_idx_i = regs[ins.a].asI32();
            const row_i = regs[ins.b].asI32();
            if (chunk_idx_i < 0 or @as(usize, @intCast(chunk_idx_i)) >= self.ecs_chunks.items.len) {
                self.setTrap("r01-t-invalid-handle", "r10-ecs", span);
                return TypedVal.undef();
            }
            const chunk = self.ecs_chunks.items[@intCast(chunk_idx_i)];
            const packed_u: u32 = @bitCast(ins.imm32);
            const col_idx: usize = (packed_u >> 16) & 0xFFFF;
            const field_idx: usize = packed_u & 0xFFFF;
            if (col_idx >= chunk.cols.len) {
                self.setTrap("r01-t-bounds", "r10-ecs", span);
                return TypedVal.undef();
            }
            const col = chunk.cols[col_idx];
            if (row_i < 0 or @as(usize, @intCast(row_i)) >= col.row_count) {
                self.setTrap("r01-t-bounds", "r10-ecs", span);
                return TypedVal.undef();
            }
            const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * 4;
            const kind: EcsColKind = if (field_idx < col.field_kinds.len) col.field_kinds[field_idx] else .f32;
            const elem_size: usize = switch (kind) {
                .f32, .i32, .u32 => 4,
                .f64, .i64, .u64 => 8,
            };
            if (field_off + elem_size > col.stride) {
                self.setTrap("r01-t-bounds", "r10-ecs", span);
                return TypedVal.undef();
            }
            const byte_pos = @as(usize, @intCast(row_i)) * col.stride + field_off;
            regs[ins.dst] = switch (kind) {
                .f32 => TypedVal.fromF32Bits(std.mem.readInt(u32, col.ptr[byte_pos..][0..4], .little)),
                .i32 => TypedVal.fromI32(std.mem.readInt(i32, col.ptr[byte_pos..][0..4], .little)),
                .u32 => TypedVal.fromU32(std.mem.readInt(u32, col.ptr[byte_pos..][0..4], .little)),
                .f64 => TypedVal.fromF64Bits(std.mem.readInt(u64, col.ptr[byte_pos..][0..8], .little)),
                .i64 => TypedVal.fromI64(std.mem.readInt(i64, col.ptr[byte_pos..][0..8], .little)),
                .u64 => TypedVal.fromU64(std.mem.readInt(u64, col.ptr[byte_pos..][0..8], .little)),
            };
            pc.* += 1;
        },
        .ecs_col_set => {
            const chunk_idx_i = regs[ins.a].asI32();
            const row_i = regs[ins.b].asI32();
            if (chunk_idx_i < 0 or @as(usize, @intCast(chunk_idx_i)) >= self.ecs_chunks.items.len) {
                self.setTrap("r01-t-invalid-handle", "r10-ecs", span);
                return TypedVal.undef();
            }
            const chunk = self.ecs_chunks.items[@intCast(chunk_idx_i)];
            const packed_u: u32 = @bitCast(ins.imm32);
            const col_idx: usize = (packed_u >> 16) & 0xFFFF;
            const field_idx: usize = packed_u & 0xFFFF;
            if (col_idx >= chunk.cols.len) {
                self.setTrap("r01-t-bounds", "r10-ecs", span);
                return TypedVal.undef();
            }
            const col = chunk.cols[col_idx];
            if (!col.writable) {
                self.setTrap("r01-t-borrow-conflict", "r10-ecs", span);
                return TypedVal.undef();
            }
            if (row_i < 0 or @as(usize, @intCast(row_i)) >= col.row_count) {
                self.setTrap("r01-t-bounds", "r10-ecs", span);
                return TypedVal.undef();
            }
            const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * 4;
            const kind: EcsColKind = if (field_idx < col.field_kinds.len) col.field_kinds[field_idx] else .f32;
            const elem_size: usize = switch (kind) {
                .f32, .i32, .u32 => 4,
                .f64, .i64, .u64 => 8,
            };
            if (field_off + elem_size > col.stride) {
                self.setTrap("r01-t-bounds", "r10-ecs", span);
                return TypedVal.undef();
            }
            const byte_pos = @as(usize, @intCast(row_i)) * col.stride + field_off;
            const v = regs[ins.dst];
            switch (kind) {
                .f32 => std.mem.writeInt(u32, col.ptr[byte_pos..][0..4], @truncate(v.payload), .little),
                .i32 => std.mem.writeInt(i32, col.ptr[byte_pos..][0..4], v.asI32(), .little),
                .u32 => std.mem.writeInt(u32, col.ptr[byte_pos..][0..4], v.asU32(), .little),
                .f64 => std.mem.writeInt(u64, col.ptr[byte_pos..][0..8], v.payload, .little),
                .i64 => std.mem.writeInt(i64, col.ptr[byte_pos..][0..8], v.asI64(), .little),
                .u64 => std.mem.writeInt(u64, col.ptr[byte_pos..][0..8], v.asU64(), .little),
            }
            pc.* += 1;
        },
        else => unreachable,
    }
    return null;
}
