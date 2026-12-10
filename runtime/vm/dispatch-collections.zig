// SPDX-License-Identifier: MIT

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const platform = @import("../tsfg-platform.zig");
const predecode = @import("predecode.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const Op = types.Op;
const ValTag = types.ValTag;
const TypedVal = types.TypedVal;

pub fn execCollectionOp(
    self: *VmInstance,
    active_mod: *const bc.VerifiedModule,
    regs: []TypedVal,
    ins: predecode.PredecodedInst,
    op_e: Op,
    span: bc.SourceSpan,
    pc: *usize,
) ?TypedVal {
    switch (op_e) {
        .const_str => {
            const units = active_mod.const_pool_str[@intCast(ins.imm32)];
            regs[ins.dst] = self.allocString(units) catch {
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            self.maybeGcSafepoint(false, span);
            pc.* += 1;
        },
        .str_len => {
            const sobj = VmInstance.getStringObj(regs[ins.a]) orelse {
                self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromI32(@intCast(rt_mod.stringLenU16(sobj)));
            pc.* += 1;
        },
        .str_concat => {
            var a_slot: ?*gc_mod.GcObject = VmInstance.getStringObj(regs[ins.a]) orelse {
                self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                return TypedVal.undef();
            };
            var b_slot: ?*gc_mod.GcObject = VmInstance.getStringObj(regs[ins.b]) orelse {
                self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                return TypedVal.undef();
            };
            const merged = self.rt.stringConcat(&a_slot, &b_slot) catch {
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromStringObj(merged);
            self.maybeGcSafepoint(false, span);
            pc.* += 1;
        },
        .str_slice => {
            var s_slot: ?*gc_mod.GcObject = VmInstance.getStringObj(regs[ins.a]) orelse {
                self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                return TypedVal.undef();
            };
            const st = regs[ins.b].asI32();
            const en = regs[@intCast(ins.imm32)].asI32();
            const sliced = self.rt.stringSlice(&s_slot, st, en) catch {
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromStringObj(sliced);
            self.maybeGcSafepoint(false, span);
            pc.* += 1;
        },
        .str_char_code_at => {
            const sobj = VmInstance.getStringObj(regs[ins.a]) orelse {
                self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                return TypedVal.undef();
            };
            const idx_i = regs[ins.b].asI32();
            if (idx_i < 0) {
                self.setTrap("r01-t-bounds", "r01-strings", span);
                return TypedVal.undef();
            }
            const cu = rt_mod.stringCharCodeAt(sobj, @intCast(idx_i)) catch {
                self.setTrap("r01-t-bounds", "r01-strings", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromI32(@intCast(cu));
            pc.* += 1;
        },
        .str_view => {
            var s_slot: ?*gc_mod.GcObject = VmInstance.getStringObj(regs[ins.a]) orelse {
                self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                return TypedVal.undef();
            };
            if (ins.imm32 != 0) {
                const lossy = self.rt.stringToLossyUtf8(&s_slot) catch {
                    self.setAbort("r05-execution-abort-oom", span);
                    return TypedVal.undef();
                };
                regs[ins.dst] = TypedVal.fromStringObj(lossy);
            } else {
                _ = rt_mod.stringToStrictView(s_slot.?) catch {
                    self.setTrap("r01-t-invalid-utf8", "r01-strings", span);
                    return TypedVal.undef();
                };
                regs[ins.dst] = regs[ins.a];
            }
            pc.* += 1;
        },
        .str_view_len => {
            const sobj = VmInstance.getStringObj(regs[ins.a]) orelse {
                self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                return TypedVal.undef();
            };
            const blen = rt_mod.stringViewByteLen(sobj) catch {
                self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromU32(blen);
            pc.* += 1;
        },
        .str_view_byte_at => {
            const sobj = VmInstance.getStringObj(regs[ins.a]) orelse {
                self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                return TypedVal.undef();
            };
            const idx_i = regs[ins.b].asI32();
            if (idx_i < 0) {
                self.setTrap("r01-t-bounds", "r01-strings", span);
                return TypedVal.undef();
            }
            const bval = rt_mod.stringViewByteAt(sobj, @intCast(idx_i)) catch |err| {
                if (err == error.IndexOutOfBounds) {
                    self.setTrap("r01-t-bounds", "r01-strings", span);
                } else {
                    self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                }
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromU32(bval);
            pc.* += 1;
        },
        .collection_entries => {
            const c_v = regs[ins.a];
            var c_slot: ?*gc_mod.GcObject = c_v.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            };
            const arr_obj = if (ins.imm32 == 1) blk: {
                if (c_v.tag != .set or c_slot.?.kind != .set_obj) {
                    self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                    return TypedVal.undef();
                }
                break :blk self.rt.setValuesArray(&c_slot) catch |err| {
                    if (err == error.OutOfMemory) {
                        self.setAbort("r05-execution-abort-oom", span);
                    } else {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                    }
                    return TypedVal.undef();
                };
            } else blk: {
                if (c_v.tag != .map or c_slot.?.kind != .map_obj) {
                    self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                    return TypedVal.undef();
                }
                break :blk self.rt.mapEntriesArray(&c_slot) catch |err| {
                    if (err == error.OutOfMemory) {
                        self.setAbort("r05-execution-abort-oom", span);
                    } else {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                    }
                    return TypedVal.undef();
                };
            };
            regs[ins.a].obj_ptr = c_slot;
            regs[ins.dst] = TypedVal.fromArrayObj(arr_obj);
            self.maybeGcSafepoint(false, span);
            pc.* += 1;
        },
        .str_to_string => {
            regs[ins.dst] = self.formatValToString(regs[ins.a], span);
            if (self.failed) return TypedVal.undef();
            pc.* += 1;
        },
        .str_to_case => {
            var s_slot: ?*gc_mod.GcObject = VmInstance.getStringObj(regs[ins.a]) orelse {
                self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                return TypedVal.undef();
            };
            const converted = self.rt.stringCaseConvert(&s_slot, ins.imm32 != 0) catch {
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromStringObj(converted);
            self.maybeGcSafepoint(false, span);
            pc.* += 1;
        },
        .console_log => {
            if (VmInstance.getStringObj(regs[ins.a])) |sobj| {
                platform.writeConsole(ins.imm32, sobj.bytes);
                platform.writeConsole(ins.imm32, "\n");
            } else {
                const tmp = self.formatValToString(regs[ins.a], span);
                if (self.failed) return TypedVal.undef();
                if (VmInstance.getStringObj(tmp)) |ts| {
                    platform.writeConsole(ins.imm32, ts.bytes);
                    platform.writeConsole(ins.imm32, "\n");
                }
            }
            pc.* += 1;
        },
        .typeof_op => {
            const v = regs[ins.a];
            const tname: []const u8 = switch (v.tag) {
                .@"undefined" => "undefined",
                .@"null", .ref, .array, .span, .map, .set, .scratch_span, .vec2f, .vec3f, .vec4f, .quatf, .mat4f, .byte_reader, .byte_writer => "object",
                .bool => "boolean",
                .i32, .u32, .i64, .u64, .f32, .f64 => "number",
                .string => "string",
                .closure => "function",
            };
            const sobj = self.rt.allocStringUtf8(tname) catch {
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromStringObj(sobj);
            pc.* += 1;
        },
        .instanceof_op => {
            const v = regs[ins.a];
            const is_inst = if (ins.imm32 == -1)
                (v.tag == .map and v.obj_ptr != null)
            else if (ins.imm32 == -2)
                (v.tag == .set and v.obj_ptr != null)
            else
                (v.tag == .ref and v.obj_ptr != null and v.obj_ptr.?.type_id == @as(u32, @bitCast(ins.imm32)));
            regs[ins.dst] = TypedVal.fromBool(is_inst);
            pc.* += 1;
        },
        .env_new => {
            var parent_slot: ?*gc_mod.GcObject = if (ins.b == 0xFFFF) null else regs[ins.b].obj_ptr;
            const env_obj = self.rt.allocEnv(ins.a, &parent_slot) catch {
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            if (ins.b != 0xFFFF and parent_slot != null) {
                regs[ins.b].obj_ptr = parent_slot;
            }
            regs[ins.dst] = TypedVal.fromObj(env_obj);
            self.maybeGcSafepoint(false, span);
            pc.* += 1;
        },
        .env_get => {
            const env_obj = regs[ins.a].obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-closures", span);
                return TypedVal.undef();
            };
            if (ins.imm32 == -1) {
                var cur = env_obj;
                var d: u16 = 0;
                while (d < ins.b) : (d += 1) {
                    if (cur.kind != .closure_env or cur.edges.len == 0) {
                        self.setTrap("r01-t-bounds", "r01-closures", span);
                        return TypedVal.undef();
                    }
                    cur = cur.edges[0] orelse {
                        self.setTrap("r01-t-bounds", "r01-closures", span);
                        return TypedVal.undef();
                    };
                }
                if (cur.kind != .closure_env) {
                    self.setTrap("r01-t-bounds", "r01-closures", span);
                    return TypedVal.undef();
                }
                regs[ins.dst] = TypedVal.fromObj(cur);
                pc.* += 1;
                return null;
            }
            const val = rt_mod.R06Runtime.envGet(env_obj, ins.b, @intCast(ins.imm32)) catch {
                self.setTrap("r01-t-bounds", "r01-closures", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromTsfgVal(val);
            pc.* += 1;
        },
        .env_set => {
            const env_obj = regs[ins.a].obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-closures", span);
                return TypedVal.undef();
            };
            self.rt.envSet(env_obj, ins.b, @intCast(ins.imm32), regs[ins.dst].toTsfgVal()) catch |err| {
                if (err == error.OutOfMemory) {
                    self.setAbort("r05-execution-abort-oom", span);
                } else {
                    self.setTrap("r01-t-bounds", "r01-closures", span);
                }
                return TypedVal.undef();
            };
            pc.* += 1;
        },
        // --- v3 Managed Map<K,V> (111-116) ---
        .map_new => {
            const m_obj = self.rt.allocMap() catch {
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromMapObj(m_obj);
            self.maybeGcSafepoint(false, span);
            pc.* += 1;
        },
        .map_get => {
            const m_v = regs[ins.a];
            const m_obj = m_v.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            };
            if (m_v.tag != .map or m_obj.kind != .map_obj) {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            }
            const got = rt_mod.R06Runtime.mapGet(m_obj, regs[ins.b].toTsfgVal()) catch {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromTsfgVal(got);
            pc.* += 1;
        },
        .map_set => {
            const m_v = regs[ins.a];
            const m_obj = m_v.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            };
            if (m_v.tag != .map or m_obj.kind != .map_obj) {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            }
            var m_slot: ?*gc_mod.GcObject = m_obj;
            self.rt.mapSet(&m_slot, regs[ins.b].toTsfgVal(), regs[ins.dst].toTsfgVal()) catch |err| {
                if (err == error.OutOfMemory) {
                    self.setAbort("r05-execution-abort-oom", span);
                } else {
                    self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                }
                return TypedVal.undef();
            };
            regs[ins.a].obj_ptr = m_slot;
            pc.* += 1;
        },
        .map_has => {
            const m_v = regs[ins.a];
            const m_obj = m_v.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            };
            if (m_v.tag != .map or m_obj.kind != .map_obj) {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            }
            const found = rt_mod.R06Runtime.mapHas(m_obj, regs[ins.b].toTsfgVal()) catch false;
            regs[ins.dst] = TypedVal.fromBool(found);
            pc.* += 1;
        },
        .map_delete => {
            const m_v = regs[ins.a];
            const m_obj = m_v.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            };
            if (m_v.tag != .map or m_obj.kind != .map_obj) {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            }
            const removed = self.rt.mapDelete(m_obj, regs[ins.b].toTsfgVal()) catch |err| {
                if (err == error.OutOfMemory) {
                    self.setAbort("r05-execution-abort-oom", span);
                } else {
                    self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                }
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromBool(removed);
            pc.* += 1;
        },
        .map_size => {
            const m_v = regs[ins.a];
            const m_obj = m_v.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            };
            if (m_v.tag != .map or m_obj.kind != .map_obj) {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            }
            if (ins.imm32 == 1) {
                self.rt.mapClear(m_obj) catch |err| {
                    if (err == error.OutOfMemory) {
                        self.setAbort("r05-execution-abort-oom", span);
                    } else {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                    }
                    return TypedVal.undef();
                };
                regs[ins.dst] = TypedVal.undef();
            } else {
                regs[ins.dst] = TypedVal.fromU32(rt_mod.R06Runtime.mapSize(m_obj));
            }
            pc.* += 1;
        },
        // --- v3 Managed Set<T> (117-121) ---
        .set_new => {
            const s_obj = self.rt.allocSet() catch {
                self.setAbort("r05-execution-abort-oom", span);
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromSetObj(s_obj);
            self.maybeGcSafepoint(false, span);
            pc.* += 1;
        },
        .set_add => {
            const s_v = regs[ins.a];
            const s_obj = s_v.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            };
            if (s_v.tag != .set or s_obj.kind != .set_obj) {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            }
            var s_slot: ?*gc_mod.GcObject = s_obj;
            self.rt.setAdd(&s_slot, regs[ins.b].toTsfgVal()) catch |err| {
                if (err == error.OutOfMemory) {
                    self.setAbort("r05-execution-abort-oom", span);
                } else {
                    self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                }
                return TypedVal.undef();
            };
            regs[ins.a].obj_ptr = s_slot;
            pc.* += 1;
        },
        .set_has => {
            const s_v = regs[ins.a];
            const s_obj = s_v.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            };
            if (s_v.tag != .set or s_obj.kind != .set_obj) {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            }
            const found = rt_mod.R06Runtime.setHas(s_obj, regs[ins.b].toTsfgVal()) catch false;
            regs[ins.dst] = TypedVal.fromBool(found);
            pc.* += 1;
        },
        .set_delete => {
            const s_v = regs[ins.a];
            const s_obj = s_v.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            };
            if (s_v.tag != .set or s_obj.kind != .set_obj) {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            }
            const removed = self.rt.setDelete(s_obj, regs[ins.b].toTsfgVal()) catch |err| {
                if (err == error.OutOfMemory) {
                    self.setAbort("r05-execution-abort-oom", span);
                } else {
                    self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                }
                return TypedVal.undef();
            };
            regs[ins.dst] = TypedVal.fromBool(removed);
            pc.* += 1;
        },
        .set_size => {
            const s_v = regs[ins.a];
            const s_obj = s_v.obj_ptr orelse {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            };
            if (s_v.tag != .set or s_obj.kind != .set_obj) {
                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                return TypedVal.undef();
            }
            if (ins.imm32 == 1) {
                self.rt.setClear(s_obj) catch |err| {
                    if (err == error.OutOfMemory) {
                        self.setAbort("r05-execution-abort-oom", span);
                    } else {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                    }
                    return TypedVal.undef();
                };
                regs[ins.dst] = TypedVal.undef();
            } else {
                regs[ins.dst] = TypedVal.fromU32(rt_mod.R06Runtime.setSize(s_obj));
            }
            pc.* += 1;
        },
        // --- v3 ECS Chunk Column Access (152-153) ---
        else => unreachable,
    }
    return null;
}
