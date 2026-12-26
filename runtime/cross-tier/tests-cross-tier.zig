// SPDX-License-Identifier: MIT
//! Comprehensive Unit & Torture Test Suite for S3 Unified Zero-Copy Cross-Tier Runtime:
//!   1. Per-module `ModuleGlobalBlock` isolation (zero slot-0 collision) & zero-copy VM<->AOT unification
//!   2. Engine-wide `CrossTierRegistry` monotonic `cell_base`, VM->AOT closures & AOT->VM closures
//!      (eliminating `TRAP_INVALID_HANDLE`), and VM Module A -> VM Module B closure dispatch
//!   3. 64-round Moving-GC `AOT -> VM -> AOT` Zero-Copy Torture Test covering WTF-8 strings,
//!      packed `Array<u8>`, `@value` boxes (`ObjectKind.value_box`), `Span<T>`, closures with
//!      lexical `env_obj`, and shared `ModuleGlobalBlock` roots
//!   4. Bidirectional managed exceptions (`throw` / `try-catch`) & shared semantic fuel (`r01-t-fuel`)
//!   5. Module unload & zero-leak lifecycle verification
const std = @import("std");
const rt = @import("../tsfg-runtime.zig");
const bc = rt.bytecode;
const vm = rt.vm;
const gc = rt.gc;
const core_rt = rt.core_rt;
const TsfgEngine = rt.TsfgEngine;
const TsfgVal = rt.TsfgVal;
const TsfgAotShadowFrame = rt.TsfgAotShadowFrame;
const ModuleGlobalTable = rt.module_globals.ModuleGlobalTable;
const CrossTierRegistry = rt.cross_tier.CrossTierRegistry;
const GLOBAL_BLOCK_SHIFT = rt.module_globals.GLOBAL_BLOCK_SHIFT;
const VALUE_BOX_TYPE_ID_FLAG = rt.VALUE_BOX_TYPE_ID_FLAG;
const TRAP_NONE = rt.TRAP_NONE;
const TRAP_FUEL = rt.TRAP_FUEL;
const TRAP_TDZ = rt.TRAP_TDZ;

fn makeId(tag: u8) [32]u8 {
    var out: [32]u8 = @splat(0);
    out[0] = tag;
    return out;
}

const TEST_SCHEMA = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

// ============================================================================
// Test 1: Per-module ModuleGlobalBlock isolation & zero-copy VM <-> AOT sharing
// ============================================================================
test "S3 ModuleGlobalBlock: multi-module slot-0 isolation, VM<->AOT zero-copy sharing, and moving GC relocation" {
    const alloc = std.testing.allocator;
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    rt.tsfg_rt_reset_call(eng, 100_000, 64);

    // Allocate two distinct isolated module global blocks (block 1 and block 2) alongside Block 0.
    const blk1 = try eng.cross_tier.globals.allocBlock(2, makeId(0x11), "mod_a");
    const blk2 = try eng.cross_tier.globals.allocBlock(2, makeId(0x22), "mod_b");
    try std.testing.expect(blk1.block_idx != 0 and blk2.block_idx != 0);
    try std.testing.expect(blk1.block_idx != blk2.block_idx);

    // Write conflicting local slot 0 into Block 0, Block 1, and Block 2 via C-ABI global_set!
    rt.tsfg_rt_global_set(eng, 0, TsfgVal.fromI32(100));
    rt.tsfg_rt_global_set(eng, ModuleGlobalTable.encodeSlot(blk1.block_idx, 0), TsfgVal.fromI32(200));
    rt.tsfg_rt_global_set(eng, ModuleGlobalTable.encodeSlot(blk2.block_idx, 0), TsfgVal.fromI32(300));

    // Verify zero collision across all three blocks!
    try std.testing.expectEqual(@as(i32, 100), rt.tsfg_rt_global_get(eng, 0).asI32());
    try std.testing.expectEqual(@as(i32, 200), rt.tsfg_rt_global_get(eng, ModuleGlobalTable.encodeSlot(blk1.block_idx, 0)).asI32());
    try std.testing.expectEqual(@as(i32, 300), rt.tsfg_rt_global_get(eng, ModuleGlobalTable.encodeSlot(blk2.block_idx, 0)).asI32());

    // Uninitialized slot 1 in blk2 MUST still trigger TDZ trap!
    _ = rt.tsfg_rt_global_get(eng, ModuleGlobalTable.encodeSlot(blk2.block_idx, 1));
    try std.testing.expectEqual(TRAP_TDZ, rt.tsfg_rt_get_trap(eng));
    rt.tsfg_rt_reset_call(eng, 100_000, 64);

    // Bind a VM module onto Block 1 via CrossTierRegistry.bindCompanionVmModule and verify
    // VM OP_GLOBAL_GET/OP_GLOBAL_SET reads/writes the EXACT SAME managed string pointer as AOT!
    const hello_u16 = [_]u16{ 'h', 'i', '-', 's', '3' };
    const bc_bytes = try bc.encodeModule(alloc, .{
        .module_id = makeId(0x11),
        .abi_hash = makeId(0xA1),
        .static_schema_hash = makeId(0xB1),
        .global_count = 2,
        .const_pool_str = &.{&hello_u16},
        .force_v3 = true,
        .functions = &.{
            // fn 0: read g[0] (set by AOT), add 5, write g[0], write const_str "hi-s3" to g[1], return g[0]
            .{
                .function_id = makeId(0x31),
                .param_count = 0,
                .reg_count = 5,
                .is_exported = true,
                .name = "bumpAndStoreStr",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .global_get, .dst = 0, .imm32 = 0 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 5 },
                    .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .global_set, .a = 2, .imm32 = 0 },
                    .{ .op = .const_str, .dst = 3, .imm32 = 0 },
                    .{ .op = .global_set, .a = 3, .imm32 = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
    defer alloc.free(bc_bytes);

    var mod = try bc.verifyAndPredecode(alloc, bc_bytes, null);
    defer mod.deinit();
    const inst = try vm.VmInstance.create(eng.rt, &mod, &eng.rt.capabilities, .{});
    defer inst.destroy();
    eng.attachVmHooks(inst);

    const aot_base: u32 = 0x2000_1000;
    const comp_reg = try eng.cross_tier.bindCompanionVmModule(aot_base, blk1, &mod, inst);
    defer eng.cross_tier.unregisterModule(comp_reg.module_id);

    // Invoke VM fn 0 from AOT via `tsfg_rt_call_hot(eng, aot_base + 0, ...)`!
    var out_v = TsfgVal.undef();
    const st = rt.tsfg_rt_call_hot(eng, aot_base + 0, null, null, 0, &out_v);
    try std.testing.expectEqual(@as(i32, 0), st);
    try std.testing.expectEqual(@as(i32, 205), out_v.asI32());

    // AOT immediately sees updated scalar g[0] == 205 AND managed string g[1] in Block 1!
    try std.testing.expectEqual(@as(i32, 205), rt.tsfg_rt_global_get(eng, ModuleGlobalTable.encodeSlot(blk1.block_idx, 0)).asI32());
    const str_before = rt.tsfg_rt_global_get(eng, ModuleGlobalTable.encodeSlot(blk1.block_idx, 1));
    try std.testing.expectEqual(core_rt.TAG_STRING, str_before.tag);
    const str_obj_before = str_before.asGcPtr().?;
    const orig_str_id = str_obj_before.id;

    // Trigger moving minor GC: ModuleGlobalTable.visitRoots MUST relocate the young string in place!
    try eng.rt.gc.collectMinor();
    try std.testing.expect(eng.rt.gc.stats.objects_relocated > 0);
    const str_after = rt.tsfg_rt_global_get(eng, ModuleGlobalTable.encodeSlot(blk1.block_idx, 1));
    const str_obj_after = str_after.asGcPtr().?;
    try std.testing.expectEqual(orig_str_id, str_obj_after.id);
    try std.testing.expectEqual(@as(u32, 5), rt.tsfg_rt_string_len(str_obj_after));

    // Block 0 and Block 2 remain completely unaffected!
    try std.testing.expectEqual(@as(i32, 100), rt.tsfg_rt_global_get(eng, 0).asI32());
    try std.testing.expectEqual(@as(i32, 300), rt.tsfg_rt_global_get(eng, ModuleGlobalTable.encodeSlot(blk2.block_idx, 0)).asI32());

    eng.cross_tier.globals.releaseBlock(blk1.block_idx);
    eng.cross_tier.globals.releaseBlock(blk2.block_idx);
}

// ============================================================================
// Test 2: Cross-Tier Closures (VM -> AOT, AOT -> VM, VM Mod A -> VM Mod B)
// ============================================================================
fn nativeClosureAddEnv(
    handle: ?*anyopaque,
    env_obj: ?*anyopaque,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32 {
    if (argc < 1 or args_ptr == null or env_obj == null) return 13;
    const base_pay = rt.tsfg_rt_obj_get_scalar(env_obj, 1);
    const base_i32: i32 = @bitCast(@as(u32, @truncate(base_pay)));
    const arg_i32 = args_ptr.?[0].asI32();
    // Consume 1 unit of shared semantic fuel inside native AOT closure!
    if (rt.tsfg_rt_fuel_step(handle, 1) != 0) return TRAP_FUEL;
    if (out_val) |ov| ov.* = TsfgVal.fromI32(base_i32 +% arg_i32);
    return 0;
}

test "S3 CrossTierRegistry: VM closure -> AOT, AOT closure -> VM, and VM Mod A -> VM Mod B (zero TRAP_INVALID_HANDLE)" {
    const alloc = std.testing.allocator;
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    // Module A (VM):
    //   fn 0 (exported "makeAdder"): allocates env(1) with slot[0] = r0, returns closure(fn 1, env)
    //   fn 1 (inner closure body): params (r0=env, r1=x) -> return env[0] + x
    //   fn 2 (exported "invokeAnyClosure"): params (r0=cl, r1=x) -> call_indirect r0(r1)
    const mod_a_bytes = try bc.encodeModule(alloc, .{
        .module_id = makeId(0xA1),
        .abi_hash = makeId(0x01),
        .static_schema_hash = makeId(0x02),
        .global_count = 1,
        .force_v3 = true,
        .functions = &.{
            .{
                .function_id = makeId(0x51),
                .param_count = 1,
                .reg_count = 4,
                .is_exported = true,
                .name = "makeAdder",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .env_new, .dst = 1, .a = 1, .b = 0xFFFF },
                    .{ .op = .env_set, .a = 1, .b = 0, .dst = 0, .imm32 = 0 },
                    .{ .op = .make_closure, .dst = 2, .a = 1, .imm32 = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
            .{
                .function_id = makeId(0x52),
                .param_count = 2,
                .reg_count = 4,
                .is_exported = false,
                .name = "adderBody",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .env_get, .dst = 2, .a = 0, .b = 0, .imm32 = 0 },
                    .{ .op = .add_i32, .dst = 3, .a = 2, .b = 1 },
                    .{ .op = .ret, .a = 3 },
                },
            },
            .{
                .function_id = makeId(0x53),
                .param_count = 2,
                .reg_count = 4,
                .is_exported = true,
                .name = "invokeAnyClosure",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    // call_indirect: a=0 (closure), b=1 (1 arg in r1)
                    .{ .op = .call_indirect, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
    defer alloc.free(mod_a_bytes);

    // Module B (distinct VM module with its OWN global slot 0 = 700!):
    //   fn 0 (exported "initB"): sets its global[0] = 700, returns closure(fn 1, none)
    //   fn 1: params (r0=x) -> returns global[0] + x
    const mod_b_bytes = try bc.encodeModule(alloc, .{
        .module_id = makeId(0xB2),
        .abi_hash = makeId(0x01),
        .static_schema_hash = makeId(0x02),
        .global_count = 1,
        .force_v3 = true,
        .functions = &.{
            .{
                .function_id = makeId(0x61),
                .param_count = 0,
                .reg_count = 3,
                .is_exported = true,
                .name = "initAndMakeClosure",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 0, .imm32 = 700 },
                    .{ .op = .global_set, .a = 0, .imm32 = 0 },
                    .{ .op = .make_closure, .dst = 1, .a = 0xFFFF, .imm32 = 1 },
                    .{ .op = .ret, .a = 1 },
                },
            },
            .{
                .function_id = makeId(0x62),
                .param_count = 1,
                .reg_count = 3,
                .is_exported = false,
                .name = "addModBGlobal",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .global_get, .dst = 1, .imm32 = 0 },
                    .{ .op = .add_i32, .dst = 2, .a = 1, .b = 0 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
    defer alloc.free(mod_b_bytes);

    // Load BOTH VM modules via standard C-ABI loader (NO HotReloadRuntime.attached_vm!).
    const mh_a = rt.tsfg_engine_load_module(eng, mod_a_bytes.ptr, mod_a_bytes.len).?;
    defer rt.tsfg_engine_unload_module(eng, mh_a);
    const mh_b = rt.tsfg_engine_load_module(eng, mod_b_bytes.ptr, mod_b_bytes.len).?;
    defer rt.tsfg_engine_unload_module(eng, mh_b);

    // 1) VM closure -> AOT invocation via `tsfg_rt_call_hot`!
    var make_arg = [_]TsfgVal{TsfgVal.fromI32(40)};
    var vm_cl_val = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mh_a, "makeAdder", &make_arg, 1, &vm_cl_val));
    try std.testing.expectEqual(core_rt.TAG_CLOSURE, vm_cl_val.tag);

    const cl_obj = vm_cl_val.asGcPtr().?;
    const raw_cid: u32 = @truncate(cl_obj.scalars[0]);
    try std.testing.expect((raw_cid & 0x8000_0000) != 0);
    const cl_env: ?*anyopaque = if (cl_obj.edges.len > 0) cl_obj.edges[0] else null;

    rt.tsfg_rt_reset_call(eng, 100_000, 64);
    var call_arg = [_]TsfgVal{TsfgVal.fromI32(2)};
    var res_val = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_call_hot(eng, raw_cid, cl_env, &call_arg, 1, &res_val));
    try std.testing.expectEqual(@as(i32, 42), res_val.asI32());

    // 2) AOT closure (registered at low static ID 1, colliding with VM local fn 1!) -> VM `OP_CALL_INDIRECT`!
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_hot_native(eng, 1, &nativeClosureAddEnv));
    const aot_env = rt.tsfg_rt_alloc_env(eng, 1, null).?;
    rt.tsfg_rt_obj_set_scalar(aot_env, 0, core_rt.TAG_I32);
    rt.tsfg_rt_obj_set_scalar(aot_env, 1, 500);
    const aot_cl = rt.tsfg_rt_alloc_closure(eng, 1, aot_env).?;
    var invoke_args = [_]TsfgVal{
        TsfgVal.fromManaged(core_rt.TAG_CLOSURE, @ptrCast(@alignCast(aot_cl))),
        TsfgVal.fromI32(23),
    };
    var out_aot_cl = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mh_a, "invokeAnyClosure", &invoke_args, 2, &out_aot_cl));
    try std.testing.expectEqual(@as(i32, 523), out_aot_cl.asI32());

    // 3) Cross-VM-module closure: Module B creates a closure reading Module B's global[0]=700,
    //    and Module A executes it via OP_CALL_INDIRECT -> vmToVmThunk!
    var mod_b_cl = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mh_b, "initAndMakeClosure", null, 0, &mod_b_cl));
    try std.testing.expectEqual(core_rt.TAG_CLOSURE, mod_b_cl.tag);

    var cross_vm_args = [_]TsfgVal{ mod_b_cl, TsfgVal.fromI32(77) };
    var cross_vm_out = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mh_a, "invokeAnyClosure", &cross_vm_args, 2, &cross_vm_out));
    try std.testing.expectEqual(@as(i32, 777), cross_vm_out.asI32());
}

// ============================================================================
// Test 3: 64-Round Moving-GC `AOT -> VM -> AOT` Zero-Copy Torture Test
// ============================================================================
const TortureCheckState = struct {
    expected_str_id: u64 = 0,
    expected_bytes_id: u64 = 0,
    expected_vbox_id: u64 = 0,
    expected_span_id: u64 = 0,
    expected_env_id: u64 = 0,
    expected_global_str_id: u64 = 0,
    shared_global_slot: u32 = 0,
    inner_calls: u32 = 0,
    last_failure: ?[]const u8 = null,
};

var g_torture_state: TortureCheckState = .{};

fn innerAotForceMovingGc(
    handle: ?*anyopaque,
    env_obj: ?*anyopaque,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32 {
    const eng: *TsfgEngine = @ptrCast(@alignCast(handle orelse return 13));
    if (argc != 4 or args_ptr == null or env_obj == null) {
        g_torture_state.last_failure = "bad argc/env";
        return 13;
    }

    // Root all 5 objects in an AOT shadow frame BEFORE forcing moving minor GC!
    var frame_slots = [_]TsfgVal{
        TsfgVal.fromManaged(core_rt.TAG_REF, @ptrCast(@alignCast(env_obj.?))),
        args_ptr.?[0], // WTF-8 string
        args_ptr.?[1], // packed Array<u8>
        args_ptr.?[2], // @value box
        args_ptr.?[3], // Span<T>
    };
    var sframe = TsfgAotShadowFrame{
        .code_id = 0,
        .pc_offset = 1,
        .frame_mem = @ptrCast(&frame_slots),
        .frame_len = @sizeOf(@TypeOf(frame_slots)),
        .prev = null,
    };
    rt.tsfg_rt_push_shadow_frame(handle, &sframe);
    defer rt.tsfg_rt_pop_shadow_frame(handle, &sframe);

    // Force a genuine moving young-gen GC right inside the innermost AOT frame!
    eng.rt.gc.collectMinor() catch {
        g_torture_state.last_failure = "collectMinor failed";
        return 12;
    };

    // Reload EVERY relocated pointer from the shadow frame and verify zero-copy identity & payload!
    const env_after = frame_slots[0].asGcPtr() orelse {
        g_torture_state.last_failure = "null env after gc";
        return 13;
    };
    const str_after = frame_slots[1].asGcPtr() orelse {
        g_torture_state.last_failure = "null str after gc";
        return 13;
    };
    const bytes_after = frame_slots[2].asGcPtr() orelse {
        g_torture_state.last_failure = "null bytes after gc";
        return 13;
    };
    const vbox_after = frame_slots[3].asGcPtr() orelse {
        g_torture_state.last_failure = "null vbox after gc";
        return 13;
    };
    const span_after = frame_slots[4].asGcPtr() orelse {
        g_torture_state.last_failure = "null span after gc";
        return 13;
    };

    if (env_after.id != g_torture_state.expected_env_id) {
        g_torture_state.last_failure = "env id mismatch";
        return 13;
    }
    if (str_after.id != g_torture_state.expected_str_id or rt.tsfg_rt_string_len(str_after) != 4) {
        g_torture_state.last_failure = "str id/len mismatch";
        return 13;
    }
    if (bytes_after.id != g_torture_state.expected_bytes_id or rt.tsfg_rt_array_len(bytes_after) != 3) {
        g_torture_state.last_failure = "byte array id/len mismatch";
        return 13;
    }
    if (vbox_after.id != g_torture_state.expected_vbox_id or vbox_after.kind != .value_box or vbox_after.type_id != 77) {
        g_torture_state.last_failure = "value_box id/kind/type_id mismatch";
        return 13;
    }
    if (span_after.id != g_torture_state.expected_span_id or rt.tsfg_rt_span_len(handle, span_after) != 2) {
        g_torture_state.last_failure = "span id/len mismatch";
        return 13;
    }

    // Verify shared ModuleGlobalBlock string survived relocation cleanly!
    const gstr = rt.tsfg_rt_global_get(handle, g_torture_state.shared_global_slot);
    const gstr_obj = gstr.asGcPtr() orelse {
        g_torture_state.last_failure = "null global str after gc";
        return 13;
    };
    if (gstr_obj.id != g_torture_state.expected_global_str_id) {
        g_torture_state.last_failure = "global str id mismatch";
        return 13;
    }

    // Read fields/elements from relocated objects and return combined checksum + return the relocated @value box!
    const b1 = rt.tsfg_rt_array_get(handle, bytes_after, 1).asU32();
    const v0: u32 = @truncate(rt.tsfg_rt_obj_get_scalar(vbox_after, 2));
    const s1 = rt.tsfg_rt_span_get(handle, span_after, 1).asI32();
    const e0: u32 = @truncate(rt.tsfg_rt_obj_get_scalar(env_after, 1));
    if (b1 != 0xAB or v0 != 9001 or s1 != 44 or e0 != 33) {
        g_torture_state.last_failure = "payload mismatch after gc";
        return 13;
    }

    g_torture_state.inner_calls += 1;
    // Return the relocated string pointer directly (zero copy back through VM -> outer AOT)!
    if (out_val) |ov| ov.* = frame_slots[1];
    return 0;
}

test "S3 Torture: 64-round Moving-GC AOT -> VM -> AOT zero-copy pointer identity (string, Array<u8>, @value, Span, closure, global)" {
    const alloc = std.testing.allocator;
    const eng = try TsfgEngine.create(alloc, 8 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    g_torture_state = .{};

    // VM middle tier:
    //   fn 0 ("relayToAot"): params (r0=aot_closure, r1=str, r2=bytes, r3=vbox, r4=span)
    //     - calls r0(r1, r2, r3, r4) via OP_CALL_INDIRECT -> triggers innerAotForceMovingGc (which runs collectMinor!)
    //     - after returning from AOT, STILL reads r1 (str_len), r2 (array_len), r3 (field), r4 (array_len),
    //       and global[0] (str_len) to PROVE VM register frame roots AND ModuleGlobalBlock relocated!
    //     - returns the string pointer returned by inner AOT verbatim!
    const vm_mod_bytes = try bc.encodeModule(alloc, .{
        .module_id = makeId(0xC3),
        .abi_hash = makeId(0x01),
        .static_schema_hash = makeId(0x02),
        .global_count = 1,
        .force_v3 = true,
        .functions = &.{
            .{
                .function_id = makeId(0x71),
                .param_count = 5,
                .reg_count = 12,
                .is_exported = true,
                .name = "relayToAot",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    // call_indirect: closure in r0, 4 args in r1..r4 -> dst r5 (relocated string!)
                    .{ .op = .call_indirect, .dst = 5, .a = 0, .b = 4 },
                    // Touch EVERY surviving VM arg register AFTER inner AOT ran collectMinor()!
                    .{ .op = .str_len, .dst = 6, .a = 1 },
                    .{ .op = .array_len, .dst = 7, .a = 2 },
                    .{ .op = .array_len, .dst = 8, .a = 4 },
                    .{ .op = .global_get, .dst = 9, .imm32 = 0 },
                    .{ .op = .str_len, .dst = 10, .a = 9 },
                    .{ .op = .ret, .a = 5 },
                },
            },
        },
    });
    defer alloc.free(vm_mod_bytes);

    var comp_mod = try bc.verifyAndPredecode(alloc, vm_mod_bytes, null);
    defer comp_mod.deinit();
    const comp_inst = try vm.VmInstance.create(eng.rt, &comp_mod, &eng.rt.capabilities, .{});
    defer comp_inst.destroy();
    eng.attachVmHooks(comp_inst);

    const blk = try eng.cross_tier.globals.allocBlock(1, makeId(0xC3), "torture_mod");
    defer eng.cross_tier.globals.releaseBlock(blk.block_idx);
    const vm_cell_base: u32 = 0x2000_2000;
    const reg = try eng.cross_tier.bindCompanionVmModule(vm_cell_base, blk, &comp_mod, comp_inst);
    defer eng.cross_tier.unregisterModule(reg.module_id);

    const aot_inner_cid: u32 = 55;
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_hot_native(eng, aot_inner_cid, &innerAotForceMovingGc));

    const encoded_g0 = ModuleGlobalTable.encodeSlot(blk.block_idx, 0);
    g_torture_state.shared_global_slot = encoded_g0;

    const str_u16 = [_]u16{ 't', 's', 'f', 'g' };
    const gstr_u16 = [_]u16{ 'g', 'l', 'o', 'b', 'a', 'l' };

    for (0..64) |_| {
        rt.tsfg_rt_reset_call(eng, 1_000_000, 64);

        // Allocate fresh young-gen objects in outer AOT frame and root them in an outer shadow frame!
        const s_raw = rt.tsfg_rt_alloc_string_u16(eng, &str_u16, str_u16.len).?;
        const gs_raw = rt.tsfg_rt_alloc_string_u16(eng, &gstr_u16, gstr_u16.len).?;
        rt.tsfg_rt_global_set(eng, encoded_g0, TsfgVal.fromManaged(core_rt.TAG_STRING, @ptrCast(@alignCast(gs_raw))));

        const bytes_raw = rt.tsfg_rt_alloc_byte_array(eng, 0).?;
        _ = rt.tsfg_rt_array_push(eng, bytes_raw, TsfgVal.fromU32(0x11));
        _ = rt.tsfg_rt_array_push(eng, bytes_raw, TsfgVal.fromU32(0xAB));
        _ = rt.tsfg_rt_array_push(eng, bytes_raw, TsfgVal.fromU32(0x22));

        // Allocate `@value` box using VALUE_BOX_TYPE_ID_FLAG (bit 63)!
        const vbox_raw = rt.tsfg_rt_alloc_obj(eng, 77 | VALUE_BOX_TYPE_ID_FLAG, 3, 1).?;
        rt.tsfg_rt_obj_set_scalar(vbox_raw, 1, core_rt.TAG_U32);
        rt.tsfg_rt_obj_set_scalar(vbox_raw, 2, 9001);

        const backing_arr = rt.tsfg_rt_alloc_array(eng, 0).?;
        _ = rt.tsfg_rt_array_push(eng, backing_arr, TsfgVal.fromI32(10));
        _ = rt.tsfg_rt_array_push(eng, backing_arr, TsfgVal.fromI32(44));
        const span_raw = rt.tsfg_rt_alloc_span(eng, backing_arr, 0, 2, 0).?;

        const env_raw = rt.tsfg_rt_alloc_env(eng, 1, null).?;
        rt.tsfg_rt_obj_set_scalar(env_raw, 0, core_rt.TAG_U32);
        rt.tsfg_rt_obj_set_scalar(env_raw, 1, 33);
        const cl_raw = rt.tsfg_rt_alloc_closure(eng, aot_inner_cid, env_raw).?;

        // Snapshot stable object IDs before crossing AOT -> VM -> AOT -> collectMinor()!
        g_torture_state.expected_str_id = @as(*gc.GcObject, @ptrCast(@alignCast(s_raw))).id;
        g_torture_state.expected_bytes_id = @as(*gc.GcObject, @ptrCast(@alignCast(bytes_raw))).id;
        g_torture_state.expected_vbox_id = @as(*gc.GcObject, @ptrCast(@alignCast(vbox_raw))).id;
        g_torture_state.expected_span_id = @as(*gc.GcObject, @ptrCast(@alignCast(span_raw))).id;
        g_torture_state.expected_env_id = @as(*gc.GcObject, @ptrCast(@alignCast(env_raw))).id;
        g_torture_state.expected_global_str_id = @as(*gc.GcObject, @ptrCast(@alignCast(gs_raw))).id;

        var outer_args = [_]TsfgVal{
            TsfgVal.fromManaged(core_rt.TAG_CLOSURE, @ptrCast(@alignCast(cl_raw))),
            TsfgVal.fromManaged(core_rt.TAG_STRING, @ptrCast(@alignCast(s_raw))),
            TsfgVal.fromManaged(core_rt.TAG_ARRAY, @ptrCast(@alignCast(bytes_raw))),
            TsfgVal.fromManaged(core_rt.TAG_REF, @ptrCast(@alignCast(vbox_raw))),
            TsfgVal.fromManaged(core_rt.TAG_SPAN, @ptrCast(@alignCast(span_raw))),
        };
        var outer_frame = TsfgAotShadowFrame{
            .code_id = 0,
            .pc_offset = 1,
            .frame_mem = @ptrCast(&outer_args),
            .frame_len = @sizeOf(@TypeOf(outer_args)),
            .prev = null,
        };
        rt.tsfg_rt_push_shadow_frame(eng, &outer_frame);
        defer rt.tsfg_rt_pop_shadow_frame(eng, &outer_frame);

        var ret_val = TsfgVal.undef();
        const rc = rt.tsfg_rt_call_hot(eng, vm_cell_base + 0, null, &outer_args, 5, &ret_val);
        if (g_torture_state.last_failure) |fail_msg| {
            std.debug.print("torture failure: {s}\n", .{fail_msg});
        }
        try std.testing.expectEqual(@as(i32, 0), rc);
        try std.testing.expect(g_torture_state.last_failure == null);

        // Release span borrow using the RELOCATED span pointer from outer shadow frame!
        rt.tsfg_rt_span_release(eng, outer_args[4].asGcPtr());

        // Returned string MUST have the exact same GC object ID & pointer as relocated outer_args[1]!
        try std.testing.expectEqual(core_rt.TAG_STRING, ret_val.tag);
        const ret_obj = ret_val.asGcPtr().?;
        const outer_str_obj = outer_args[1].asGcPtr().?;
        try std.testing.expectEqual(g_torture_state.expected_str_id, ret_obj.id);
        try std.testing.expectEqual(@intFromPtr(outer_str_obj), @intFromPtr(ret_obj));
    }

    try std.testing.expectEqual(@as(u32, 64), g_torture_state.inner_calls);
    try std.testing.expect(eng.rt.gc.stats.minor_collections >= 64);
    try std.testing.expect(eng.rt.gc.stats.objects_relocated >= 64);
}

// ============================================================================
// Test 4: Bidirectional Managed Exceptions & Shared Semantic Fuel (r01-t-fuel)
// ============================================================================
fn nativeAotThrow(
    handle: ?*anyopaque,
    _: ?*anyopaque,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    _: ?*TsfgVal,
) callconv(.c) i32 {
    const code_v: i32 = if (argc > 0 and args_ptr != null) args_ptr.?[0].asI32() else 7;
    rt.tsfg_rt_throw(handle, TsfgVal.fromI32(code_v));
    return 1;
}

fn nativeAotBurnFuel(
    handle: ?*anyopaque,
    _: ?*anyopaque,
    _: ?[*]const TsfgVal,
    _: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32 {
    var i: u32 = 0;
    while (i < 10) : (i += 1) {
        if (rt.tsfg_rt_fuel_step(handle, 1) != 0) return TRAP_FUEL;
    }
    if (out_val) |ov| ov.* = TsfgVal.fromI32(1);
    return 0;
}

test "S3 Cross-Tier Exceptions (AOT<->VM try/catch) and Shared Semantic Fuel (r01-t-fuel)" {
    const alloc = std.testing.allocator;
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    const aot_throw_cid: u32 = 80;
    const aot_burn_cid: u32 = 81;
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_hot_native(eng, aot_throw_cid, &nativeAotThrow));
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_hot_native(eng, aot_burn_cid, &nativeAotBurnFuel));

    // VM module:
    //   fn 0 ("vmThrow"): throws i32(99)
    //   fn 1 ("vmCatchAot"): calls r0(r1) inside try/catch; catch adds 100 to thrown value
    //   fn 2 ("vmCallBurnLoop"): calls r0() twice in sequence
    const vm_bytes = try bc.encodeModule(alloc, .{
        .module_id = makeId(0xD4),
        .abi_hash = makeId(0x01),
        .static_schema_hash = makeId(0x02),
        .global_count = 0,
        .force_v3 = true,
        .functions = &.{
            .{
                .function_id = makeId(0x81),
                .param_count = 0,
                .reg_count = 2,
                .is_exported = true,
                .name = "vmThrow",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 0, .imm32 = 99 },
                    .{ .op = .throw_exc, .a = 0 },
                    .{ .op = .ret, .a = 0 },
                },
            },
            .{
                .function_id = makeId(0x82),
                .param_count = 2,
                .reg_count = 6,
                .is_exported = true,
                .name = "vmCatchAot",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 }, // pc 0
                    .{ .op = .call_indirect, .dst = 2, .a = 0, .b = 1 }, // pc 1 (inside try)
                    .{ .op = .ret, .a = 2 }, // pc 2
                    .{ .op = .catch_take, .dst = 3 }, // pc 3 (catch handler)
                    .{ .op = .const_i32, .dst = 4, .imm32 = 100 }, // pc 4
                    .{ .op = .add_i32, .dst = 5, .a = 3, .b = 4 }, // pc 5
                    .{ .op = .ret, .a = 5 }, // pc 6
                },
                .handlers = &.{
                    .{ .try_start = 1, .try_end = 3, .handler_pc = 3, .is_finally = false },
                },
            },
            .{
                .function_id = makeId(0x83),
                .param_count = 1,
                .reg_count = 4,
                .is_exported = true,
                .name = "vmCallBurn",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .call_indirect, .dst = 1, .a = 0, .b = 0 },
                    .{ .op = .call_indirect, .dst = 2, .a = 0, .b = 0 },
                    .{ .op = .add_i32, .dst = 3, .a = 1, .b = 2 },
                    .{ .op = .ret, .a = 3 },
                },
            },
        },
    });
    defer alloc.free(vm_bytes);

    const mh = rt.tsfg_engine_load_module(eng, vm_bytes.ptr, vm_bytes.len).?;
    defer rt.tsfg_engine_unload_module(eng, mh);

    // 1) AOT -> VM throws managed exception -> AOT catches via tsfg_rt_has_exc/take_exc!
    const mod_h: *const @import("../c-abi/loader-abi.zig").TsfgModule = @ptrCast(@alignCast(mh));
    const vm_base = mod_h.inst.?.cell_base;
    rt.tsfg_rt_reset_call(eng, 1000, 64);
    var out_v = TsfgVal.undef();
    const exc_rc = rt.tsfg_rt_call_hot(eng, vm_base + 0, null, null, 0, &out_v);
    try std.testing.expectEqual(@as(i32, 1), exc_rc);
    try std.testing.expectEqual(@as(i32, 1), rt.tsfg_rt_has_exc(eng));
    const taken = rt.tsfg_rt_take_exc(eng);
    try std.testing.expectEqual(@as(i32, 99), taken.asI32());
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_has_exc(eng));

    // 2) VM try/catch catches managed exception thrown by native AOT function!
    const cl_throw = rt.tsfg_rt_alloc_closure(eng, aot_throw_cid, null).?;
    var catch_args = [_]TsfgVal{
        TsfgVal.fromManaged(core_rt.TAG_CLOSURE, @ptrCast(@alignCast(cl_throw))),
        TsfgVal.fromI32(42),
    };
    var catch_out = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mh, "vmCatchAot", &catch_args, 2, &catch_out));
    try std.testing.expectEqual(@as(i32, 142), catch_out.asI32());

    // 3) Shared semantic fuel exhaustion across AOT -> VM -> AOT deterministically traps r01-t-fuel!
    const cl_burn = rt.tsfg_rt_alloc_closure(eng, aot_burn_cid, null).?;
    var burn_args = [_]TsfgVal{TsfgVal.fromManaged(core_rt.TAG_CLOSURE, @ptrCast(@alignCast(cl_burn)))};
    // Budget 12: VM entry consumes 1, first AOT burn consumes 10 (rem=1), second AOT burn traps on step 2!
    rt.tsfg_rt_reset_call(eng, 12, 64);
    var burn_out = TsfgVal.undef();
    const trap_rc = rt.tsfg_rt_call_hot(eng, vm_base + 2, null, &burn_args, 1, &burn_out);
    try std.testing.expectEqual(TRAP_FUEL, trap_rc);
    try std.testing.expectEqual(TRAP_FUEL, rt.tsfg_rt_get_trap(eng));
    try std.testing.expectEqual(@as(u64, 0), rt.tsfg_rt_get_fuel(eng));

    var tinfo = std.mem.zeroes(rt.TsfgTrapInfo);
    try std.testing.expect(rt.tsfg_engine_get_last_trap_info(eng, &tinfo));
    try std.testing.expectEqual(TRAP_FUEL, tinfo.trap_code);
}

// ============================================================================
// Test 5: Clean Unload & Zero-Leak Registry/GlobalTable Accounting
// ============================================================================
test "S3 CrossTierRegistry: clean unload removes all module cells and releases non-default ModuleGlobalBlocks" {
    const alloc = std.testing.allocator;
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    try std.testing.expectEqual(@as(usize, 0), eng.cross_tier.activeCellCount());
    try std.testing.expectEqual(@as(usize, 1), eng.cross_tier.globals.activeBlockCount()); // Block 0 only

    const bc_bytes = try bc.encodeModule(alloc, .{
        .module_id = makeId(0xE5),
        .abi_hash = makeId(0x01),
        .static_schema_hash = makeId(0x02),
        .global_count = 2,
        .force_v3 = true,
        .functions = &.{.{
            .function_id = makeId(0x91),
            .param_count = 0,
            .reg_count = 2,
            .is_exported = true,
            .name = "noop",
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 0, .imm32 = 1 },
                .{ .op = .ret, .a = 0 },
            },
        }},
    });
    defer alloc.free(bc_bytes);

    const mh = rt.tsfg_engine_load_module(eng, bc_bytes.ptr, bc_bytes.len).?;
    try std.testing.expectEqual(@as(usize, 1), eng.cross_tier.activeCellCount());
    try std.testing.expectEqual(@as(usize, 2), eng.cross_tier.globals.activeBlockCount());

    rt.tsfg_engine_unload_module(eng, mh);
    try std.testing.expectEqual(@as(usize, 0), eng.cross_tier.activeCellCount());
    try std.testing.expectEqual(@as(usize, 1), eng.cross_tier.globals.activeBlockCount());
}

// ============================================================================
// Test 6: VM/AOT ModuleGlobalBlock Partition, Collision Guards, Slot Limit, & findBlock
// ============================================================================
test "S3 ModuleGlobalTable: VM [1..32767] vs AOT [32768..65534] partition, collision rejection, slot>65535, and findBlock" {
    const alloc = std.testing.allocator;
    var tbl = try ModuleGlobalTable.init(alloc);
    defer tbl.deinit(null);

    // Explicitly create an AOT block at AOT_BLOCK_IDX_MIN (32768)
    const aot_blk = try tbl.ensureBlockAtIndex(rt.module_globals.AOT_BLOCK_IDX_MIN, 4, null, "libmod_a.so");
    try std.testing.expectEqual(rt.module_globals.AOT_BLOCK_IDX_MIN, aot_blk.block_idx);

    // VM allocBlock MUST stay strictly within [1..32767] even after AOT block 32768 exists!
    const vm_blk = try tbl.allocBlock(4, makeId(0x41), "shared_name");
    try std.testing.expect(vm_blk.block_idx >= rt.module_globals.VM_BLOCK_IDX_MIN);
    try std.testing.expect(vm_blk.block_idx <= rt.module_globals.VM_BLOCK_IDX_MAX);

    // Collision guard: unrelated AOT or VM module requesting an occupied block_idx fails closed
    try std.testing.expectError(
        error.GlobalBlockCollision,
        tbl.ensureBlockAtIndex(vm_blk.block_idx, 2, null, "other_aot.so"),
    );
    try std.testing.expectError(
        error.GlobalBlockCollision,
        tbl.ensureBlockAtIndex(aot_blk.block_idx, 2, null, "other_aot.so"),
    );
    // Same module identity may safely acquire an extra reference on its own AOT block
    const aot_same = try tbl.ensureBlockAtIndex(aot_blk.block_idx, 8, null, "libmod_a.so");
    try std.testing.expectEqual(aot_blk, aot_same);
    tbl.releaseBlock(aot_blk.block_idx);

    // Invalid block_idx > 65534 and slot_count > 65535 are rejected
    try std.testing.expectError(
        error.InvalidGlobalBlockIndex,
        tbl.ensureBlockAtIndex(65535, 1, null, "bad_idx"),
    );
    try std.testing.expectError(
        error.GlobalSlotLimitExceeded,
        tbl.allocBlock(65536, makeId(0x42), "too_many_globals"),
    );
    try std.testing.expectError(
        error.GlobalSlotLimitExceeded,
        vm_blk.ensureCapacitySlots(alloc, 65536),
    );

    // findBlock: non-null module_key NEVER falls back to name when key differs!
    try std.testing.expectEqual(@as(?*rt.module_globals.ModuleGlobalBlock, null), tbl.findBlock(makeId(0x99), "shared_name"));
    try std.testing.expectEqual(vm_blk, tbl.findBlock(makeId(0x41), "different_name").?);
    try std.testing.expectEqual(vm_blk, tbl.findBlock(null, "shared_name").?);

    tbl.releaseBlock(vm_blk.block_idx);
    tbl.releaseBlock(aot_blk.block_idx);
}

// ============================================================================
// Test 7: Dynamic VM Closure Unload Purge & reserveRange Wrap/Exhaustion Guard
// ============================================================================
test "S3 CrossTierRegistry: dynamic VM closures purged on unregisterModule and reserveRange avoids wrap collisions" {
    const alloc = std.testing.allocator;
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    const bc_bytes = try bc.encodeModule(alloc, .{
        .module_id = makeId(0xF1),
        .abi_hash = makeId(0x01),
        .static_schema_hash = makeId(0x02),
        .global_count = 1,
        .force_v3 = true,
        .functions = &.{
            .{
                .function_id = makeId(0xF2),
                .param_count = 1,
                .reg_count = 2,
                .is_exported = true,
                .name = "f0",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .ret, .a = 0 },
                },
            },
            .{
                .function_id = makeId(0xF3),
                .param_count = 2,
                .reg_count = 3,
                .is_exported = false,
                .name = "inner_env",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .env_get, .dst = 2, .a = 0, .b = 0, .imm32 = 0 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
    defer alloc.free(bc_bytes);

    const mh = rt.tsfg_engine_load_module(eng, bc_bytes.ptr, bc_bytes.len).?;
    const mod_h: *const @import("../c-abi/loader-abi.zig").TsfgModule = @ptrCast(@alignCast(mh));
    // Register a dynamic VM closure cell referencing this module; verify env_param_shift & owning module_id!
    const dyn_cid = try eng.cross_tier.registerOrReuseVmClosure(mod_h.mod.?, mod_h.inst.?, 1, mod_h.global_block_idx);
    const dyn_cell = eng.cross_tier.lookup(dyn_cid).?;
    try std.testing.expectEqual(mod_h.cross_tier_mod_id, dyn_cell.module_id);
    try std.testing.expect(dyn_cell.env_param_shift);

    // Unloading the module MUST purge both its module-range cells AND the dynamic closure cell!
    rt.tsfg_engine_unload_module(eng, mh);
    try std.testing.expectEqual(@as(?rt.cross_tier.CrossTierFnCell, null), eng.cross_tier.lookup(dyn_cid));
    try std.testing.expectEqual(@as(usize, 0), eng.cross_tier.activeCellCount());

    // reserveRange wrap-around collision & exhaustion test
    var reg = try CrossTierRegistry.init(alloc);
    defer reg.deinit(null);
    // Occupy [100..104) with a live AOT module
    _ = try reg.registerAotModule(100, 4, null, 0, null, "pinned");
    var cursor: u32 = 104;
    // Narrow [100..110) window: cursor=104 has 6 slots [104..110), request 4 -> returns 104
    const r1 = try reg.reserveRange(&cursor, 100, 110, 4);
    try std.testing.expectEqual(@as(u32, 104), r1);
    _ = try reg.registerAotModule(r1, 4, null, 0, null, "second");
    // Now [100..108) are live, only 2 slots [108..110) left -> requesting 4 MUST fail with CellRangeExhausted
    try std.testing.expectError(error.CellRangeExhausted, reg.reserveRange(&cursor, 100, 110, 4));
    // Requesting 2 succeeds at 108 without colliding with [100..108)
    const r2 = try reg.reserveRange(&cursor, 100, 110, 2);
    try std.testing.expectEqual(@as(u32, 108), r2);
}

// ============================================================================
// Test 8: Closure env_gc Prepending with Optional Omitted & Excess Args + Nullable C-ABI
// ============================================================================
test "S3 Cross-Tier Thunks: env_gc preserved with omitted optional args and excess args (AOT->VM & VM->VM) + nullable C-ABI" {
    const alloc = std.testing.allocator;
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    // Nullable C-ABI pointer guards on tsfg_engine_eval_i32 and tsfg_engine_load_module
    var dummy_out: i32 = 0;
    try std.testing.expectEqual(@as(i32, -1), rt.tsfg_engine_eval_i32(eng, null, 16, 0, 1, 2, &dummy_out));
    try std.testing.expectEqual(@as(i32, -1), rt.tsfg_engine_eval_i32(eng, "abcd", 4, 0, 1, 2, null));
    try std.testing.expectEqual(@as(i32, -1), rt.tsfg_engine_eval_i32(eng, "abcd", 0, 0, 1, 2, &dummy_out));
    try std.testing.expectEqual(@as(?*anyopaque, null), rt.tsfg_engine_load_module(eng, null, 16));

    // Module A:
    //   fn 0 ("makeOptAdder"): captures base in env[0], returns closure(fn 1, env)
    //   fn 1 ("optAdderBody"): params (r0=env, r1=x, r2=y_opt) ->
    //       if (typeof r2 == "undefined") r2 = 10; return env[0] + r1 + r2
    //       (encoded with eq_strict r2, undef -> br_if -> fallback 10)
    const mod_a_bytes = try bc.encodeModule(alloc, .{
        .module_id = makeId(0xA8),
        .abi_hash = makeId(0x01),
        .static_schema_hash = makeId(0x02),
        .global_count = 0,
        .force_v3 = true,
        .functions = &.{
            .{
                .function_id = makeId(0xA9),
                .param_count = 1,
                .reg_count = 4,
                .is_exported = true,
                .name = "makeOptAdder",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .env_new, .dst = 1, .a = 1, .b = 0xFFFF },
                    .{ .op = .env_set, .a = 1, .b = 0, .dst = 0, .imm32 = 0 },
                    .{ .op = .make_closure, .dst = 2, .a = 1, .imm32 = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
            .{
                .function_id = makeId(0xAA),
                .param_count = 3, // (r0=env, r1=x, r2=y_opt)
                .reg_count = 8,
                .is_exported = false,
                .name = "optAdderBody",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 }, // pc 0
                    .{ .op = .const_undef, .dst = 3 }, // pc 1
                    .{ .op = .strict_eq, .dst = 4, .a = 2, .b = 3, .imm32 = 0 }, // pc 2
                    .{ .op = .cond_br, .a = 4, .imm32 = 5 }, // pc 3: if y===undefined jump to pc 5
                    .{ .op = .br, .imm32 = 6 }, // pc 4
                    .{ .op = .const_i32, .dst = 2, .imm32 = 10 }, // pc 5: default y = 10
                    .{ .op = .env_get, .dst = 5, .a = 0, .b = 0, .imm32 = 0 }, // pc 6
                    .{ .op = .add_i32, .dst = 6, .a = 5, .b = 1 }, // pc 7
                    .{ .op = .add_i32, .dst = 7, .a = 6, .b = 2 }, // pc 8
                    .{ .op = .ret, .a = 7 }, // pc 9
                },
            },
        },
    });
    defer alloc.free(mod_a_bytes);

    // Module B: invokes arbitrary closure r0 with 1 arg (r1) OR 3 args (r1, r2, r3) via OP_CALL_INDIRECT
    const mod_b_bytes = try bc.encodeModule(alloc, .{
        .module_id = makeId(0xB8),
        .abi_hash = makeId(0x01),
        .static_schema_hash = makeId(0x02),
        .global_count = 0,
        .force_v3 = true,
        .functions = &.{
            .{
                .function_id = makeId(0xB9),
                .param_count = 2,
                .reg_count = 4,
                .is_exported = true,
                .name = "callOneArg",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .call_indirect, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
            .{
                .function_id = makeId(0xBA),
                .param_count = 4,
                .reg_count = 6,
                .is_exported = true,
                .name = "callThreeArgs",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .call_indirect, .dst = 4, .a = 0, .b = 3 },
                    .{ .op = .ret, .a = 4 },
                },
            },
        },
    });
    defer alloc.free(mod_b_bytes);

    const mh_a = rt.tsfg_engine_load_module(eng, mod_a_bytes.ptr, mod_a_bytes.len).?;
    defer rt.tsfg_engine_unload_module(eng, mh_a);
    const mh_b = rt.tsfg_engine_load_module(eng, mod_b_bytes.ptr, mod_b_bytes.len).?;
    defer rt.tsfg_engine_unload_module(eng, mh_b);

    var base_arg = [_]TsfgVal{TsfgVal.fromI32(100)};
    var cl_val = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mh_a, "makeOptAdder", &base_arg, 1, &cl_val));
    const cl_obj = cl_val.asGcPtr().?;
    const raw_cid: u32 = @truncate(cl_obj.scalars[0]);
    const cl_env: ?*anyopaque = cl_obj.edges[0];

    // 1) AOT -> VM with 1 arg (omits optional y -> defaults to 10): 100 + 5 + 10 == 115!
    rt.tsfg_rt_reset_call(eng, 100_000, 64);
    var one_arg = [_]TsfgVal{TsfgVal.fromI32(5)};
    var out_v = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_call_hot(eng, raw_cid, cl_env, &one_arg, 1, &out_v));
    try std.testing.expectEqual(@as(i32, 115), out_v.asI32());

    // 2) AOT -> VM with 3 args (excess arg 999 clamped): 100 + 5 + 20 == 125!
    rt.tsfg_rt_reset_call(eng, 100_000, 64);
    var three_args = [_]TsfgVal{ TsfgVal.fromI32(5), TsfgVal.fromI32(20), TsfgVal.fromI32(999) };
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_call_hot(eng, raw_cid, cl_env, &three_args, 3, &out_v));
    try std.testing.expectEqual(@as(i32, 125), out_v.asI32());

    // 3) VM Mod B -> VM Mod A (vmToVmThunk) with 1 arg (omits y): 100 + 7 + 10 == 117!
    var vm_one = [_]TsfgVal{ cl_val, TsfgVal.fromI32(7) };
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mh_b, "callOneArg", &vm_one, 2, &out_v));
    try std.testing.expectEqual(@as(i32, 117), out_v.asI32());

    // 4) VM Mod B -> VM Mod A (vmToVmThunk) with 3 args (excess clamped): 100 + 7 + 30 == 137!
    var vm_three = [_]TsfgVal{ cl_val, TsfgVal.fromI32(7), TsfgVal.fromI32(30), TsfgVal.fromI32(888) };
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mh_b, "callThreeArgs", &vm_three, 4, &out_v));
    try std.testing.expectEqual(@as(i32, 137), out_v.asI32());
}
