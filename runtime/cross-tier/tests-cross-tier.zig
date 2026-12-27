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

// ============================================================================
// Phase 5 Tests: `fnSemanticHash`, Differential Hybrid Binding, Zero-Marshaling
// `__tsfg_ub_*` Bridge (`VM <-> AOT`), Moving-GC Safety, Fuel & Trap Parity
// ============================================================================
const P5TestCtx = struct {
    eng: *TsfgEngine,
    vm_cell: rt.cross_tier.CrossTierFnCell,
    trigger_gc: bool = false,
    expected_obj_id: u64 = 0,
    gc_relocated_seen: bool = false,
    recurse_to_vm: bool = false,
    throw_exc: bool = false,
    trap_code: i32 = 0,
};

var g_p5_ctx: ?*P5TestCtx = null;

fn p5UnboxedRotateAndRead(
    eng_raw: *anyopaque,
    scalars_base: ?[*]const u64,
    vregs_base: ?[*]const [4]f32,
    out_scalar: ?*u64,
    out_vreg: ?*align(16) [4]f32,
) callconv(.c) i32 {
    const eng: *TsfgEngine = @ptrCast(@alignCast(eng_raw));
    const ctx = g_p5_ctx orelse return 13;
    if (rt.tsfg_rt_fuel_step(eng_raw, 1) != 0) return TRAP_FUEL;
    if (ctx.trap_code != 0) {
        eng.aot.setTrap(ctx.trap_code);
        return ctx.trap_code;
    }
    if (ctx.throw_exc) {
        eng.aot.has_exc = true;
        eng.aot.exc_val = TsfgVal.fromI32(4242);
        return 1;
    }
    const v_in = vregs_base.?[0];
    const q_in = vregs_base.?[1];
    const raw_obj = scalars_base.?[0];
    const obj_before: *gc.GcObject = @ptrFromInt(@as(usize, @intCast(raw_obj)));
    const scale_bits = rt.tsfg_rt_obj_get_scalar(obj_before, 2);
    const scale_f: f32 = @bitCast(@as(u32, @truncate(scale_bits)));

    var rot = core_rt.vec_math.quatRotateVec3Arr(q_in, v_in);
    rot = core_rt.vec_math.v3ScaleArr(rot, scale_f);

    if (ctx.trigger_gc) {
        const addr_before = @intFromPtr(obj_before);
        // Allocate garbage + trigger moving minor GC while caller VmRegFile roots `obj_before`.
        _ = eng.rt.gc.alloc(77, .class_instance, 2, 0) catch return 12;
        eng.rt.gc.collectMinor() catch return 12;
        const obj_after: *gc.GcObject = @ptrFromInt(@as(usize, @intCast(scalars_base.?[0])));
        if (@intFromPtr(obj_after) != addr_before) ctx.gc_relocated_seen = true;
        std.debug.assert(obj_after.id == ctx.expected_obj_id);
        const reloaded: f32 = @bitCast(@as(u32, @truncate(rt.tsfg_rt_obj_get_scalar(obj_after, 2))));
        std.debug.assert(reloaded == scale_f);
    }

    if (ctx.recurse_to_vm) {
        ctx.recurse_to_vm = false;
        const rec_vregs = [_][4]f32{ rot, q_in };
        const rec_scalars = [_]u64{scalars_base.?[0]};
        const ptags = [_]vm.ValTag{ .vec3f, .quatf, .ref };
        var rec_out: [4]f32 align(16) = .{ 0, 0, 0, 0 };
        const rc = rt.cross_tier_thunks.callVmUnboxedFromAotEx(
            eng,
            ctx.vm_cell,
            &rec_scalars,
            &rec_vregs,
            &ptags,
            0b100,
            null,
            &rec_out,
        );
        if (rc != 0) return rc;
        rot = rec_out;
    }

    if (out_scalar) |os| os.* = 0;
    if (out_vreg) |ov| ov.* = rot;
    return 0;
}

fn p5BoxedFallbackAdd(
    handle: ?*anyopaque,
    _: ?*anyopaque,
    args_ptr: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32 {
    if (rt.tsfg_rt_fuel_step(handle, 1) != 0) return TRAP_FUEL;
    if (argc < 2 or args_ptr == null) return 13;
    if (out_val) |ov| ov.* = TsfgVal.fromI32(args_ptr.?[0].asI32() +% args_ptr.?[1].asI32() +% 1000);
    return 0;
}

fn p5UnboxedScalarI32F64(
    handle: *anyopaque,
    scalars_base: ?[*]const u64,
    _: ?[*]const [4]f32,
    out_scalar: ?*u64,
    _: ?*align(16) [4]f32,
) callconv(.c) i32 {
    if (rt.tsfg_rt_fuel_step(handle, 1) != 0) return TRAP_FUEL;
    const a: i32 = @bitCast(@as(u32, @truncate(scalars_base.?[0])));
    const b: f64 = @bitCast(scalars_base.?[1]);
    const res: i32 = a +% @as(i32, @intFromFloat(b));
    if (out_scalar) |os| os.* = @as(u32, @bitCast(res));
    return 0;
}

fn encodeP5VecModule(alloc: std.mem.Allocator, span_shift: u32, fn_name: []const u8, extra_const: ?u64, add_extra_fn: bool, scale_imm: i32) ![]u8 {
    const f64_pool_1 = [_]u64{0x3ff0_0000_0000_0000};
    const f64_pool_2 = [_]u64{ 0xdead_beef_cafe_babe, 0x3ff0_0000_0000_0000 };
    const f64_idx: i32 = if (extra_const != null) 1 else 0;
    const op_vec_rot: i32 = (@as(i32, core_rt.vec_math.VEC_KIND_VEC3F) << 8) | core_rt.vec_math.VEC_OP_QUAT_ROTATE_VEC3;
    const op_vec_scale: i32 = (@as(i32, core_rt.vec_math.VEC_KIND_VEC3F) << 8) | core_rt.vec_math.VEC_OP_SCALE;

    const fn0_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = span_shift + 0, .end = span_shift + 1 },
        .{ .op = .mov, .dst = 3, .a = 1, .start = span_shift + 1, .end = span_shift + 2 },
        .{ .op = .mov, .dst = 4, .a = 0, .start = span_shift + 1, .end = span_shift + 2 },
        .{ .op = .vec_op, .dst = 5, .a = 3, .b = 2, .imm32 = op_vec_rot, .start = span_shift + 2, .end = span_shift + 3 },
        .{ .op = .field_get, .dst = 6, .a = 2, .b = 0, .imm32 = 0, .start = span_shift + 3, .end = span_shift + 4 },
        .{ .op = .vec_op, .dst = 7, .a = 5, .b = 2, .imm32 = op_vec_scale, .start = span_shift + 4, .end = span_shift + 5 },
        .{ .op = .ret, .a = 7, .start = span_shift + 5, .end = span_shift + 6 },
    };
    const fn1_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = span_shift + 10, .end = span_shift + 11 },
        .{ .op = .const_i32, .dst = 1, .imm32 = scale_imm, .start = span_shift + 11, .end = span_shift + 12 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1, .start = span_shift + 12, .end = span_shift + 13 },
        .{ .op = .ret, .a = 2, .start = span_shift + 13, .end = span_shift + 14 },
    };
    const fn2_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = span_shift + 20, .end = span_shift + 21 },
        .{ .op = .const_f64, .dst = 0, .imm32 = f64_idx, .start = span_shift + 21, .end = span_shift + 22 },
        .{ .op = .ret, .a = 0, .start = span_shift + 22, .end = span_shift + 23 },
    };
    const fns_2 = [_]bc.RawFnSpec{
        .{
            .function_id = makeId(0xD1),
            .param_count = 3,
            .reg_count = 8,
            .ref_reg_mask = 0b100,
            .is_exported = true,
            .name = fn_name,
            .ops = &fn0_ops,
        },
        .{
            .function_id = makeId(0xD2),
            .param_count = 1,
            .reg_count = 3,
            .is_exported = true,
            .name = "gameplayRule",
            .ops = &fn1_ops,
        },
    };
    const fns_3 = [_]bc.RawFnSpec{
        fns_2[0],
        fns_2[1],
        .{
            .function_id = makeId(0xD3),
            .param_count = 0,
            .reg_count = 1,
            .is_exported = true,
            .name = "constLitFn",
            .ops = &fn2_ops,
        },
    };
    return bc.encodeModule(alloc, .{
        .module_id = makeId(if (add_extra_fn) 0xE2 else 0xE1),
        .abi_hash = makeId(0x01),
        .static_schema_hash = makeId(0x02),
        .global_count = 0,
        .const_pool_f64 = if (extra_const != null) &f64_pool_2 else &f64_pool_1,
        .force_v3 = true,
        .functions = if (add_extra_fn) &fns_3 else &fns_2,
    });
}

test "P5 computeFnSemanticHash invariance and sensitivity" {
    const alloc = std.testing.allocator;
    const bytes_a = try encodeP5VecModule(alloc, 0, "vecKernel", null, true, 10);
    defer alloc.free(bytes_a);
    // Shift SourceSpan offsets, rename fn0, shift const pool index with extra unrelated constant!
    const bytes_b = try encodeP5VecModule(alloc, 500, "vecKernelRenamed", 0xdead_beef_cafe_babe, true, 99);
    defer alloc.free(bytes_b);

    var mod_a = try bc.verifyAndPredecode(alloc, bytes_a, null);
    defer mod_a.deinit();
    var mod_b = try bc.verifyAndPredecode(alloc, bytes_b, null);
    defer mod_b.deinit();

    // Unchanged fn0 (vecKernel) and fn2 (constLitFn with shifted const_pool index) stay BIT-IDENTICAL!
    const h0_a = rt.cross_tier.computeFnSemanticHash(&mod_a, 0);
    const h0_b = rt.cross_tier.computeFnSemanticHash(&mod_b, 0);
    try std.testing.expectEqual(h0_a, h0_b);
    try std.testing.expectEqual(rt.cross_tier.computeFnSemanticHash(&mod_a, 2), rt.cross_tier.computeFnSemanticHash(&mod_b, 2));

    // Modified fn1 (gameplayRule: 10 -> 99) flips its hash!
    try std.testing.expect(rt.cross_tier.computeFnSemanticHash(&mod_a, 1) != rt.cross_tier.computeFnSemanticHash(&mod_b, 1));

    // 16-char lowercase hex round-trip
    const hex = rt.cross_tier.formatSemanticHashHex(h0_a);
    try std.testing.expectEqual(@as(usize, 16), hex.len);
    try std.testing.expectEqual(@as(?u64, h0_a), rt.cross_tier.parseSemanticHashHex(&hex));
    try std.testing.expectEqual(@as(?u64, null), rt.cross_tier.parseSemanticHashHex("INVALID"));
}

test "P5 bindHybridPatchBySemanticHash differential binding, tmeta 1.5.0, and boxed fallback" {
    const alloc = std.testing.allocator;
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    const base_bytes = try encodeP5VecModule(alloc, 0, "vecKernel", null, false, 10);
    defer alloc.free(base_bytes);
    const patch_bytes = try encodeP5VecModule(alloc, 100, "vecKernel", null, true, 42);
    defer alloc.free(patch_bytes);

    var base_mod = try bc.verifyAndPredecode(alloc, base_bytes, null);
    defer base_mod.deinit();
    const patch_inst = try eng.loadBytecodeInstance(patch_bytes, null);
    const h0 = rt.cross_tier.computeFnSemanticHash(&base_mod, 0);
    const h1_old = rt.cross_tier.computeFnSemanticHash(&base_mod, 1);

    const cands = [_]rt.HybridAotFnCandidate{
        .{
            .fn_id = 0,
            .fn_name = "vecKernel",
            .semantic_hash = h0,
            .aot_fn_ptr = &p5BoxedFallbackAdd,
            .unboxed_fn = &p5UnboxedRotateAndRead,
            .scalar_arg_count = 1,
            .vreg_arg_count = 2,
            .vreg_ret_slots = 1,
            .param_count = 3,
        },
        .{
            .fn_id = 1,
            .fn_name = "gameplayRule",
            .semantic_hash = h1_old,
            .aot_fn_ptr = &p5BoxedFallbackAdd,
            .unboxed_fn = null,
            .scalar_arg_count = 1,
            .vreg_arg_count = 0,
            .vreg_ret_slots = 0,
            .param_count = 1,
        },
    };

    // 1. Direct module comparison: fn0 unchanged -> AOT unboxed; fn1 modified -> VM; fn2 new -> VM!
    const rep = try eng.bindHybridPatchBySemanticHash(patch_inst.mod, patch_inst, &cands, null, 0x2000_0000, 2);
    try std.testing.expectEqual(@as(u32, 1), rep.aot_kept);
    try std.testing.expectEqual(@as(u32, 2), rep.vm_routed);
    try std.testing.expectEqual(@as(u32, 1), rep.unboxed_count);
    try std.testing.expectEqual(rt.cross_tier.TierKind.aot, eng.cross_tier.lookup(0x2000_0000).?.tier);
    try std.testing.expect(eng.cross_tier.lookup(0x2000_0000).?.unboxed_fn != null);
    try std.testing.expectEqual(rt.cross_tier.TierKind.vm, eng.cross_tier.lookup(0x2000_0001).?.tier);
    try std.testing.expectEqual(rt.cross_tier.TierKind.vm, eng.cross_tier.lookup(0x2000_0002).?.tier);

    // 2. `.tmeta` 1.5.0 slot-layout mismatch routes fn0 back to VM!
    const h0_hex = rt.cross_tier.formatSemanticHashHex(h0);
    const tmeta_json = try alloc.print(
        "{{\"functionHashes\":[{{\"fnIndex\":0,\"name\":\"vecKernel\",\"scalarArgCount\":2,\"semanticHash\":\"{s}\",\"vregArgCount\":2,\"vregRetSlots\":1}}]}}",
        .{h0_hex},
    );
    defer alloc.free(tmeta_json);
    const parsed_tm = try rt.hot_reload.cross_tier.parseTmetaFunctionHashesAlloc(alloc, tmeta_json);
    defer rt.hot_reload.cross_tier.freeTmetaFunctionHashes(alloc, parsed_tm);
    const rep_tm = try eng.bindHybridPatchBySemanticHash(patch_inst.mod, patch_inst, &cands, parsed_tm, 0x2000_0000, 3);
    try std.testing.expectEqual(@as(u32, 0), rep_tm.aot_kept);
    try std.testing.expectEqual(@as(u32, 3), rep_tm.vm_routed);

    // 3. Boxed fallback when `unboxed_fn == null`!
    const boxed_cell = rt.cross_tier.CrossTierFnCell{
        .fn_id = 99,
        .tier = .aot,
        .aot_fn_ptr = &p5BoxedFallbackAdd,
        .unboxed_fn = null,
        .param_count = 2,
    };
    const fb_args = [_]vm.TypedVal{ vm.TypedVal.fromI32(12), vm.TypedVal.fromI32(30) };
    var fb_out = vm.TypedVal.undef();
    var fb_scalar: u64 = 0;
    patch_inst.fuel = 100;
    const fb_res = rt.cross_tier_thunks.callAotUnboxedFromVm(eng, patch_inst, boxed_cell, null, null, &fb_scalar, null, null, &fb_args, &fb_out);
    try std.testing.expect(fb_res.handled and !fb_res.trapped and !fb_res.threw);
    try std.testing.expectEqual(@as(i32, 1042), fb_out.asI32());
    try std.testing.expectEqual(@as(i32, 1042), @as(i32, @bitCast(@as(u32, @truncate(fb_scalar)))));
    try std.testing.expectEqual(@as(u64, 99), patch_inst.fuel);
}

test "P5 unboxed VM<->AOT bridge: zero vec_store allocs, recursive moving-GC relocation, fuel, trap, exception" {
    const alloc = std.testing.allocator;
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    const mod_bytes = try encodeP5VecModule(alloc, 0, "vecKernel", null, false, 10);
    defer alloc.free(mod_bytes);
    const vm_inst = try eng.loadBytecodeInstance(mod_bytes, null);

    // Allocate a young managed object rooted in vm_inst.reg_file (regular GcObject field layout:
    // scalars[0] = flags, scalars[1] = ValTag.f32, scalars[2] = f32 bits).
    const obj = try eng.rt.gc.alloc(7, .class_instance, 3, 0);
    const scale_val: f32 = 2.0;
    obj.scalars[0] = 0;
    obj.scalars[1] = @intFromEnum(vm.ValTag.f32);
    obj.scalars[2] = @as(u32, @bitCast(scale_val));
    const orig_id = obj.id;

    // Push an active frame on vm_inst.reg_file so RefBitSet roots `obj` across moving GC!
    var ref_mask = vm.reg_file.RefBitSet.empty;
    ref_mask.set(0);
    vm_inst.reg_file.scalars[0] = @intFromPtr(obj);
    vm_inst.reg_file.tags[0] = .ref;
    vm_inst.reg_file.sp = 2;
    try vm_inst.reg_file.ensureVregCapacity(alloc, 8);
    vm_inst.reg_file.vregs[0] = .{ 1.0, 2.0, 3.0, 0.0 };
    const q90 = core_rt.vec_math.quatfFromAxisAngle(.{ .x = 0.0, .y = 0.0, .z = 1.0 }, std.math.pi * 0.5);
    vm_inst.reg_file.vregs[1] = .{ q90.x, q90.y, q90.z, q90.w };
    vm_inst.reg_file.vreg_sp = 2;
    try vm_inst.reg_file.frames.append(alloc, .{
        .base = 0,
        .may_hold_ref = &ref_mask,
        .reg_count = 2,
        .is_pure_scalar_frame = false,
        .vreg_base = 0,
        .vreg_stride = 2,
    });
    defer {
        _ = vm_inst.reg_file.frames.pop();
        vm_inst.reg_file.sp = 0;
        vm_inst.reg_file.vreg_sp = 0;
    }

    const vm_cell = rt.cross_tier.CrossTierFnCell{
        .fn_id = 0,
        .tier = .vm,
        .vm_mod = vm_inst.mod,
        .vm_inst = vm_inst,
        .local_fn_idx = 0,
        .scalar_arg_count = 1,
        .vreg_arg_count = 2,
        .vreg_ret_slots = 1,
    };
    const aot_cell = rt.cross_tier.CrossTierFnCell{
        .fn_id = 10,
        .tier = .aot,
        .unboxed_fn = &p5UnboxedRotateAndRead,
        .scalar_arg_count = 1,
        .vreg_arg_count = 2,
        .vreg_ret_slots = 1,
    };
    const scalar_ub_cell = rt.cross_tier.CrossTierFnCell{
        .fn_id = 11,
        .tier = .aot,
        .unboxed_fn = &p5UnboxedScalarI32F64,
        .scalar_arg_count = 2,
        .vreg_arg_count = 0,
        .vreg_ret_slots = 0,
    };

    var ctx = P5TestCtx{
        .eng = eng,
        .vm_cell = vm_cell,
        .trigger_gc = true,
        .expected_obj_id = orig_id,
        .recurse_to_vm = true,
    };
    g_p5_ctx = &ctx;
    defer g_p5_ctx = null;

    // 1. Recursive VM -> AOT (moving GC!) -> VM (unboxed Vec3f/Quatf/ref!) with ZERO vec_store allocs!
    eng.rt.vec_store.resetAllocCount();
    vm_inst.fuel = 50;
    var out_v: [4]f32 align(16) = .{ 0, 0, 0, 0 };
    const res = rt.cross_tier_thunks.callAotUnboxedFromVm(
        eng,
        vm_inst,
        aot_cell,
        vm_inst.reg_file.scalars.ptr,
        vm_inst.reg_file.vregs.ptr,
        null,
        &out_v,
        null,
        null,
        null,
    );
    try std.testing.expect(res.handled and !res.trapped and !res.threw);
    try std.testing.expectEqual(@as(u64, 0), eng.rt.vec_store.getAllocCount());
    try std.testing.expect(ctx.gc_relocated_seen);
    const relocated_obj: *gc.GcObject = @ptrFromInt(@as(usize, @intCast(vm_inst.reg_file.scalars[0])));
    try std.testing.expectEqual(orig_id, relocated_obj.id);
    // Double 90deg Z rotation * (2.0 * 2.0) = (-4.0, -8.0, 12.0)
    var expected = core_rt.vec_math.v3ScaleArr(core_rt.vec_math.quatRotateVec3Arr(vm_inst.reg_file.vregs[1], vm_inst.reg_file.vregs[0]), scale_val);
    expected = core_rt.vec_math.v3ScaleArr(core_rt.vec_math.quatRotateVec3Arr(vm_inst.reg_file.vregs[1], expected), scale_val);
    try std.testing.expectEqual(@as(u32, @bitCast(expected[0])), @as(u32, @bitCast(out_v[0])));
    try std.testing.expectEqual(@as(u32, @bitCast(expected[1])), @as(u32, @bitCast(out_v[1])));
    try std.testing.expectEqual(@as(u32, @bitCast(expected[2])), @as(u32, @bitCast(out_v[2])));
    try std.testing.expect(vm_inst.fuel < 50);

    // 2. Pure scalar `(i32, f64) -> i32` unboxed call
    var sc_in = [_]u64{ @as(u32, @bitCast(@as(i32, 17))), @bitCast(@as(f64, 25.0)) };
    var sc_out: u64 = 0;
    vm_inst.fuel = 10;
    const sc_res = rt.cross_tier_thunks.callAotUnboxedFromVm(eng, vm_inst, scalar_ub_cell, &sc_in, null, &sc_out, null, null, null, null);
    try std.testing.expect(sc_res.handled and !sc_res.trapped and !sc_res.threw);
    try std.testing.expectEqual(@as(i32, 42), @as(i32, @bitCast(@as(u32, @truncate(sc_out)))));
    try std.testing.expectEqual(@as(u64, 9), vm_inst.fuel);

    // 3. Fuel exhaustion (`r01-t-fuel`), trap, and managed exception propagation!
    vm_inst.fuel = 0;
    const fuel_res = rt.cross_tier_thunks.callAotUnboxedFromVm(eng, vm_inst, scalar_ub_cell, &sc_in, null, &sc_out, null, null, null, null);
    try std.testing.expect(fuel_res.trapped);
    try std.testing.expectEqualStrings("r01-t-fuel", fuel_res.trap_code);

    ctx.trigger_gc = false;
    ctx.recurse_to_vm = false;
    ctx.throw_exc = true;
    vm_inst.fuel = 10;
    const exc_res = rt.cross_tier_thunks.callAotUnboxedFromVm(eng, vm_inst, aot_cell, vm_inst.reg_file.scalars.ptr, vm_inst.reg_file.vregs.ptr, null, &out_v, null, null, null);
    try std.testing.expect(exc_res.threw);
    try std.testing.expectEqual(@as(i32, 4242), exc_res.exc_val.asI32());

    ctx.throw_exc = false;
    ctx.trap_code = c_eng_trap_bounds;
    vm_inst.fuel = 10;
    const trap_res = rt.cross_tier_thunks.callAotUnboxedFromVm(eng, vm_inst, aot_cell, vm_inst.reg_file.scalars.ptr, vm_inst.reg_file.vregs.ptr, null, &out_v, null, null, null);
    try std.testing.expect(trap_res.trapped);
    try std.testing.expectEqualStrings("r01-t-bounds", trap_res.trap_code);
}

const c_eng_trap_bounds: i32 = rt.TRAP_BOUNDS;

test "P5 TsfgAotFnMetaEntry matches compiler-aot 48B C-ABI layout" {
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(rt.TsfgAotFnMetaEntry));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(rt.TsfgAotFnMetaEntry, "semantic_hash"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(rt.TsfgAotFnMetaEntry, "fn_index"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(rt.TsfgAotFnMetaEntry, "scalar_arg_count"));
    try std.testing.expectEqual(@as(usize, 14), @offsetOf(rt.TsfgAotFnMetaEntry, "vreg_arg_count"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(rt.TsfgAotFnMetaEntry, "vreg_ret_slots"));
    try std.testing.expectEqual(@as(usize, 17), @offsetOf(rt.TsfgAotFnMetaEntry, "flags"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(rt.TsfgAotFnMetaEntry, "name"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(rt.TsfgAotFnMetaEntry, "boxed_fn"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(rt.TsfgAotFnMetaEntry, "unboxed_fn"));
}

test "P5 live VM call_direct/call_hot unboxed dispatch, is_native_cell_fn, unboxed-only fallback, and stencil parity" {
    const alloc = std.testing.allocator;
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    const op_vec_rot: i32 = (@as(i32, core_rt.vec_math.VEC_KIND_VEC3F) << 8) | core_rt.vec_math.VEC_OP_QUAT_ROTATE_VEC3;
    const op_vec_scale: i32 = (@as(i32, core_rt.vec_math.VEC_KIND_VEC3F) << 8) | core_rt.vec_math.VEC_OP_SCALE;

    // fn 0: vecKernel(v: Vec3f, q: Quatf, obj: ref) -> Vec3f
    const fn0_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .mov, .dst = 3, .a = 1 },
        .{ .op = .mov, .dst = 4, .a = 0 },
        .{ .op = .vec_op, .dst = 5, .a = 3, .b = 2, .imm32 = op_vec_rot },
        .{ .op = .field_get, .dst = 6, .a = 2, .b = 0, .imm32 = 0 },
        .{ .op = .vec_op, .dst = 7, .a = 5, .b = 2, .imm32 = op_vec_scale },
        .{ .op = .ret, .a = 7 },
    };
    // fn 1: vmHelper(x: i32) -> i32
    const fn1_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 7 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    // fn 2: callerDirect(v, q, obj) -> calls fn0 via call_direct and returns vec3f.x
    const fn2_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_direct, .dst = 3, .a = 0, .b = 3, .imm32 = 0 },
        .{ .op = .ret, .a = 3 },
    };
    // fn 3: callerHot(v, q, obj) -> calls fn0 via call_hot and returns vec3f
    const fn3_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_hot, .dst = 3, .a = 0, .b = 3, .imm32 = 0 },
        .{ .op = .ret, .a = 3 },
    };
    // fn 4: callerVmAndCheck(x) -> calls fn1 via call_direct
    const fn4_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 1 },
        .{ .op = .ret, .a = 1 },
    };
    // fn 5: ambiguousRet(flag) -> returns i32 or f64
    const fn5_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .cond_br, .a = 0, .imm32 = 4 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 1 },
        .{ .op = .ret, .a = 1 },
        .{ .op = .const_f64, .dst = 2, .imm32 = 0 },
        .{ .op = .ret, .a = 2 },
    };

    const f64_pool = [_]u64{0x3ff0_0000_0000_0000};
    const mod_bytes = try bc.encodeModule(alloc, .{
        .module_id = makeId(0xF5),
        .abi_hash = makeId(0x01),
        .static_schema_hash = makeId(0x02),
        .global_count = 0,
        .const_pool_f64 = &f64_pool,
        .force_v3 = true,
        .functions = &.{
            .{ .function_id = makeId(0xF6), .param_count = 3, .reg_count = 8, .ref_reg_mask = 0b100, .is_exported = true, .name = "vecKernel", .ops = &fn0_ops },
            .{ .function_id = makeId(0xF7), .param_count = 1, .reg_count = 3, .is_exported = true, .name = "vmHelper", .ops = &fn1_ops },
            .{ .function_id = makeId(0xF8), .param_count = 3, .reg_count = 4, .ref_reg_mask = 0b100, .is_exported = true, .name = "callerDirect", .ops = &fn2_ops },
            .{ .function_id = makeId(0xF9), .param_count = 3, .reg_count = 4, .ref_reg_mask = 0b100, .is_exported = true, .name = "callerHot", .ops = &fn3_ops },
            .{ .function_id = makeId(0xFA), .param_count = 1, .reg_count = 2, .is_exported = true, .name = "callerVmAndCheck", .ops = &fn4_ops },
            .{ .function_id = makeId(0xFB), .param_count = 1, .reg_count = 3, .is_exported = true, .name = "ambiguousRet", .ops = &fn5_ops },
        },
    });
    defer alloc.free(mod_bytes);

    const inst = try eng.loadBytecodeInstance(mod_bytes, null);
    try std.testing.expectEqual(@as(?vm.ValTag, .vec3f), rt.inferUniformRetTag(inst.mod, 0));
    try std.testing.expectEqual(@as(?vm.ValTag, .i32), rt.inferUniformRetTag(inst.mod, 1));
    try std.testing.expectEqual(@as(?vm.ValTag, null), rt.inferUniformRetTag(inst.mod, 5));

    const h0 = rt.cross_tier.computeFnSemanticHash(inst.mod, 0);
    // Unboxed-only AOT candidate (`aot_fn_ptr == null`)!
    const cands = [_]rt.HybridAotFnCandidate{.{
        .fn_id = 0,
        .fn_name = "vecKernel",
        .semantic_hash = h0,
        .aot_fn_ptr = null,
        .unboxed_fn = &p5UnboxedRotateAndRead,
        .scalar_arg_count = 1,
        .vreg_arg_count = 2,
        .vreg_ret_slots = 1,
        .param_count = 3,
    }};
    const rep = try eng.bindHybridPatchBySemanticHash(inst.mod, inst, &cands, null, 0, 2);
    try std.testing.expectEqual(@as(u32, 1), rep.aot_kept);
    try std.testing.expectEqual(@as(u32, 1), rep.unboxed_count);
    try std.testing.expectEqual(@as(?vm.ValTag, .vec3f), eng.cross_tier.lookup(0).?.ret_tag);

    // Check O(1) `is_native_cell_fn`: .aot -> true, pure intra-VM .vm -> false!
    const hook = inst.hot_dispatch_hook.?;
    try std.testing.expect(hook.is_native_cell_fn.?(hook.ctx, 0, false));
    try std.testing.expect(!hook.is_native_cell_fn.?(hook.ctx, 1, false));

    const obj = try eng.rt.gc.alloc(7, .class_instance, 3, 0);
    const scale_f: f32 = 3.0;
    obj.scalars[0] = 0;
    obj.scalars[1] = @intFromEnum(vm.ValTag.f32);
    obj.scalars[2] = @as(u32, @bitCast(scale_f));
    const v_handle = try eng.rt.vec_store.storeVec3(.{ .x = 1.0, .y = 2.0, .z = 3.0, ._pad = 0.0 });
    const q90 = core_rt.vec_math.quatfFromAxisAngle(.{ .x = 0.0, .y = 0.0, .z = 1.0 }, std.math.pi * 0.5);
    const q_handle = try eng.rt.vec_store.storeQuat(q90);
    const expected = core_rt.vec_math.v3ScaleArr(
        core_rt.vec_math.quatRotateVec3Arr(.{ q90.x, q90.y, q90.z, q90.w }, .{ 1.0, 2.0, 3.0, 0.0 }),
        scale_f,
    );

    var ctx = P5TestCtx{ .eng = eng, .vm_cell = eng.cross_tier.lookup(1).?, .trigger_gc = false, .expected_obj_id = obj.id, .recurse_to_vm = false };
    g_p5_ctx = &ctx;
    defer g_p5_ctx = null;

    const call_args = [_]vm.TypedVal{
        .{ .tag = .vec3f, .payload = v_handle },
        .{ .tag = .quatf, .payload = q_handle },
        vm.TypedVal.fromObj(obj),
    };

    // 1. Real VM `call_direct` (fused/stencil off) -> zero vec_store allocs during dispatch!
    // (Note: outer `ret` materializes the returned inline vreg to `vec_store` for TypedVal return, so check delta <= 1.)
    eng.rt.vec_store.resetAllocCount();
    const res_dir = inst.callFunction(makeId(0xF8), &call_args, .{ .semantic_fuel = 100 }, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, res_dir.status);
    try std.testing.expectEqual(vm.ValTag.vec3f, res_dir.value.tag);
    // 0 allocs inside dispatch (only 1 for outer `callFunction` returning a boxed `TypedVal` handle to Zig).
    try std.testing.expect(eng.rt.vec_store.getAllocCount() <= 1);
    const v_dir = try eng.rt.vec_store.loadVec3(res_dir.value.payload);
    try std.testing.expectEqual(@as(u32, @bitCast(expected[0])), @as(u32, @bitCast(v_dir.x)));
    try std.testing.expectEqual(@as(u32, @bitCast(expected[1])), @as(u32, @bitCast(v_dir.y)));
    try std.testing.expectEqual(@as(u32, @bitCast(expected[2])), @as(u32, @bitCast(v_dir.z)));

    // 2. Real VM `call_hot` WITH `--stencil` enabled + `hot_dispatch_hook != null`!
    eng.rt.vec_store.resetAllocCount();
    const res_hot = inst.callFunction(makeId(0xF9), &call_args, .{ .semantic_fuel = 100, .enable_stencil = true }, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, res_hot.status);
    try std.testing.expectEqual(vm.ValTag.vec3f, res_hot.value.tag);
    try std.testing.expect(eng.rt.vec_store.getAllocCount() <= 1);
    const v_hot = try eng.rt.vec_store.loadVec3(res_hot.value.payload);
    try std.testing.expectEqual(@as(u32, @bitCast(expected[0])), @as(u32, @bitCast(v_hot.x)));
    try std.testing.expectEqual(@as(u32, @bitCast(expected[1])), @as(u32, @bitCast(v_hot.y)));
    try std.testing.expectEqual(@as(u32, @bitCast(expected[2])), @as(u32, @bitCast(v_hot.z)));

    // 3. Direct `vmEngineHotDispatchHook` fallback on unboxed-only cell (`aot_fn_ptr == null`)!
    const hr_fb = hook.dispatch_fn(hook.ctx, inst, 0, null, &call_args, false);
    try std.testing.expect(hr_fb.handled and !hr_fb.trapped and !hr_fb.threw);
    try std.testing.expectEqual(vm.ValTag.vec3f, hr_fb.value.tag);
    const v_fb = try eng.rt.vec_store.loadVec3(hr_fb.value.payload);
    try std.testing.expectEqual(@as(u32, @bitCast(expected[0])), @as(u32, @bitCast(v_fb.x)));

    // 4. Intra-VM `call_direct` with `--stencil` enabled + `hot_dispatch_hook != null`!
    const res_vm = inst.callFunction(makeId(0xFA), &.{vm.TypedVal.fromI32(35)}, .{ .semantic_fuel = 100, .enable_stencil = true }, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, res_vm.status);
    try std.testing.expectEqual(@as(i32, 42), res_vm.value.asI32());
}

test "Wave 6: HybridAotFnCandidate HIR-domain guard and sibling .tmeta auto-discovery" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    const base_bytes = try encodeP5VecModule(alloc, 0, "vecKernel", null, false, 10);
    defer alloc.free(base_bytes);
    const inst = try eng.loadBytecodeInstance(base_bytes, null);
    const r05_h0 = rt.cross_tier.computeFnSemanticHash(inst.mod, 0);
    const hir_h0: u64 = 0xfeed_face_cafe_beef;

    // 1. Native `tsfg_aot_fn_meta_table` candidate (`hash_is_hir_domain = true`) without `.tmeta` MUST fail closed!
    const hir_cands_r05_collision = [_]rt.HybridAotFnCandidate{.{
        .fn_id = 0,
        .fn_name = "vecKernel",
        .semantic_hash = r05_h0,
        .hash_is_hir_domain = true,
        .aot_fn_ptr = &p5BoxedFallbackAdd,
        .unboxed_fn = &p5UnboxedRotateAndRead,
        .scalar_arg_count = 1,
        .vreg_arg_count = 2,
        .vreg_ret_slots = 1,
        .param_count = 3,
    }};
    try std.testing.expectError(
        error.HybridTmetaRequiredForNativeLib,
        eng.bindHybridPatchBySemanticHash(inst.mod, inst, &hir_cands_r05_collision, null, 0x3000_0000, 2),
    );

    // 2. Partial `.tmeta` missing `fnIndex: 0` MUST NOT compare R05 hash against an HIR-domain candidate!
    const partial_tm_json = try alloc.print(
        "{{\"functionHashes\":[{{\"fnIndex\":1,\"name\":\"gameplayRule\",\"scalarArgCount\":1,\"semanticHash\":\"{s}\",\"vregArgCount\":0,\"vregRetSlots\":0}}]}}",
        .{rt.cross_tier.formatSemanticHashHex(0x1111_2222_3333_4444)},
    );
    defer alloc.free(partial_tm_json);
    const partial_tm = try rt.hot_reload.cross_tier.parseTmetaFunctionHashesAlloc(alloc, partial_tm_json);
    defer rt.hot_reload.cross_tier.freeTmetaFunctionHashes(alloc, partial_tm);
    const rep_partial = try eng.bindHybridPatchBySemanticHash(inst.mod, inst, &hir_cands_r05_collision, partial_tm, 0x3000_0000, 3);
    try std.testing.expectEqual(@as(u32, 0), rep_partial.aot_kept);
    try std.testing.expectEqual(@as(u32, @intCast(inst.mod.functions.len)), rep_partial.vm_routed);

    // 3. Sibling `<stem>.tmeta` auto-discovery path derivation + matching HIR hash yields `aot_kept > 0`!
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sib_path = try rt.hot_reload.cross_tier.deriveSiblingTmetaPathAlloc(alloc, "mod_dir/vec_kernel.dll");
    defer alloc.free(sib_path);
    try std.testing.expectEqualStrings("mod_dir/vec_kernel.tmeta", sib_path);
    const sib_win = try rt.hot_reload.cross_tier.deriveSiblingTmetaPathAlloc(alloc, "mod_dir\\v1.2\\vec_kernel.so");
    defer alloc.free(sib_win);
    try std.testing.expectEqualStrings("mod_dir\\v1.2\\vec_kernel.tmeta", sib_win);
    const sib_nodot = try rt.hot_reload.cross_tier.deriveSiblingTmetaPathAlloc(alloc, "dir.v1/vec_kernel");
    defer alloc.free(sib_nodot);
    try std.testing.expectEqualStrings("dir.v1/vec_kernel.tmeta", sib_nodot);

    const tmeta_json = try alloc.print(
        "{{\"functionHashes\":[{{\"fnIndex\":0,\"name\":\"vecKernel\",\"scalarArgCount\":1,\"semanticHash\":\"{s}\",\"vregArgCount\":2,\"vregRetSlots\":1}}]}}",
        .{rt.cross_tier.formatSemanticHashHex(hir_h0)},
    );
    defer alloc.free(tmeta_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "vec_kernel.tmeta", .data = tmeta_json });
    const tm_bytes = try tmp.dir.readFileAlloc(io, "vec_kernel.tmeta", alloc, .limited(64 * 1024));
    defer alloc.free(tm_bytes);
    const parsed_tm = try rt.hot_reload.cross_tier.parseTmetaFunctionHashesAlloc(alloc, tm_bytes);
    defer rt.hot_reload.cross_tier.freeTmetaFunctionHashes(alloc, parsed_tm);

    const hir_cands_match = [_]rt.HybridAotFnCandidate{.{
        .fn_id = 0,
        .fn_name = "vecKernel",
        .semantic_hash = hir_h0,
        .hash_is_hir_domain = true,
        .aot_fn_ptr = &p5BoxedFallbackAdd,
        .unboxed_fn = &p5UnboxedRotateAndRead,
        .scalar_arg_count = 1,
        .vreg_arg_count = 2,
        .vreg_ret_slots = 1,
        .param_count = 3,
    }};
    const rep_ok = try eng.bindHybridPatchBySemanticHash(inst.mod, inst, &hir_cands_match, parsed_tm, 0x3000_0000, 4);
    try std.testing.expectEqual(@as(u32, 1), rep_ok.aot_kept);
    try std.testing.expectEqual(@as(u32, 1), rep_ok.unboxed_count);
    try std.testing.expectEqual(rt.cross_tier.TierKind.aot, eng.cross_tier.lookup(0x3000_0000).?.tier);

    // 4. Cross-dir regression: `dist-v1/{mod.dll,mod.tmeta}` vs `dist-v2/{mod.tbc,mod.tmeta}`
    //    AND `raw/v2.tbc` (no `raw/v2.tmeta`). Candidate auto-discovery MUST only probe beside
    //    the candidate bytecode (`dist-v2/mod.tbc` / `raw/v2.tbc`), NEVER beside `dist-v1/mod.dll`!
    try tmp.dir.createDirPath(io, "dist-v1");
    try tmp.dir.createDirPath(io, "dist-v2");
    try tmp.dir.createDirPath(io, "raw");
    const v1_tm_json = try alloc.print(
        "{{\"functionHashes\":[{{\"fnIndex\":0,\"name\":\"vecKernel\",\"scalarArgCount\":1,\"semanticHash\":\"{s}\",\"vregArgCount\":2,\"vregRetSlots\":1}}]}}",
        .{rt.cross_tier.formatSemanticHashHex(hir_h0)},
    );
    defer alloc.free(v1_tm_json);
    const v2_h0: u64 = 0xaaaa_bbbb_cccc_dddd;
    const v2_tm_json = try alloc.print(
        "{{\"functionHashes\":[{{\"fnIndex\":0,\"name\":\"vecKernel\",\"scalarArgCount\":1,\"semanticHash\":\"{s}\",\"vregArgCount\":2,\"vregRetSlots\":1}}]}}",
        .{rt.cross_tier.formatSemanticHashHex(v2_h0)},
    );
    defer alloc.free(v2_tm_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "dist-v1/mod.dll", .data = "fake-dll" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dist-v1/mod.tmeta", .data = v1_tm_json });
    try tmp.dir.writeFile(io, .{ .sub_path = "dist-v2/mod.tbc", .data = "fake-tbc" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dist-v2/mod.tmeta", .data = v2_tm_json });
    try tmp.dir.writeFile(io, .{ .sub_path = "raw/v2.tbc", .data = "fake-tbc" });

    const v2_tm = (try rt.hot_reload.cross_tier.loadSiblingTmetaHashesFromDirAlloc(alloc, io, tmp.dir, "dist-v2/mod.tbc")).?;
    defer rt.hot_reload.cross_tier.freeTmetaFunctionHashes(alloc, v2_tm);
    const rep_v2 = try eng.bindHybridPatchBySemanticHash(inst.mod, inst, &hir_cands_match, v2_tm, 0x3000_0000, 5);
    // `dist-v2/mod.tmeta` differs from `dist-v1` candidate `hir_h0`, so fn0 MUST route to VM (never poisoned by `dist-v1/mod.tmeta`).
    try std.testing.expectEqual(@as(u32, 0), rep_v2.aot_kept);
    try std.testing.expectEqual(@as(u32, @intCast(inst.mod.functions.len)), rep_v2.vm_routed);

    const raw_tm = try rt.hot_reload.cross_tier.loadSiblingTmetaHashesFromDirAlloc(alloc, io, tmp.dir, "raw/v2.tbc");
    try std.testing.expectEqual(@as(?[]rt.r04_protocols.TmetaFunctionHash, null), raw_tm);
    try std.testing.expectError(
        error.HybridTmetaRequiredForNativeLib,
        eng.bindHybridPatchBySemanticHash(inst.mod, inst, &hir_cands_match, raw_tm, 0x3000_0000, 6),
    );
}

var g_rf_fuel_inner_vm_cell: ?rt.cross_tier.CrossTierFnCell = null;
var g_rf_fuel_eng: ?*TsfgEngine = null;

fn rfUbFuelPure(eng_raw: *anyopaque, _: ?[*]const u64, _: ?[*]const [4]f32, out_s: ?*u64, _: ?*align(16) [4]f32) callconv(.c) i32 {
    const eng: *TsfgEngine = @ptrCast(@alignCast(eng_raw));
    eng.aot.fuel -|= 7;
    if (out_s) |os| os.* = 99;
    return 0;
}

fn rfUbFuelReentrant(eng_raw: *anyopaque, _: ?[*]const u64, _: ?[*]const [4]f32, out_s: ?*u64, _: ?*align(16) [4]f32) callconv(.c) i32 {
    const eng: *TsfgEngine = @ptrCast(@alignCast(eng_raw));
    eng.aot.fuel -|= 5;
    if (g_rf_fuel_inner_vm_cell) |vc| {
        var vm_out: u64 = 0;
        const rc = rt.cross_tier_thunks.callVmUnboxedFromAotEx(eng, vc, null, null, null, 0, &vm_out, null);
        if (rc != 0) return rc;
        eng.aot.fuel -|= 3;
        if (out_s) |os| os.* = vm_out + 1;
        return 0;
    }
    return rt.TRAP_INVALID_HANDLE;
}

fn rfUbNullRef(_: *anyopaque, _: ?[*]const u64, _: ?[*]const [4]f32, out_s: ?*u64, _: ?*align(16) [4]f32) callconv(.c) i32 {
    if (out_s) |os| os.* = 0;
    return 0;
}

fn rfUbBoxedNoop(_: ?*anyopaque, _: ?*anyopaque, _: ?[*]const rt.TsfgVal, _: u32, out_v: ?*rt.TsfgVal) callconv(.c) i32 {
    if (out_v) |ov| ov.* = rt.TsfgVal.fromI32(123);
    return 0;
}

fn rfUbAllocNursery(eng_raw: *anyopaque, _: ?[*]const u64, _: ?[*]const [4]f32, out_s: ?*u64, _: ?*align(16) [4]f32) callconv(.c) i32 {
    const eng: *TsfgEngine = @ptrCast(@alignCast(eng_raw));
    const obj = eng.rt.gc.alloc(17, .class_instance, 1, 0) catch return rt.TRAP_OOM;
    obj.scalars[0] = 77;
    if (out_s) |os| os.* = @intFromPtr(obj);
    return 0;
}

test "RF Finding #2: transitive Tarjan-SCC computeFnSemanticHash catches callee & cycle edits" {
    const alloc = std.testing.allocator;
    const makeMod = struct {
        fn build(a: std.mem.Allocator, leaf_val: i32, cycle_val: i32) ![]u8 {
            const leaf = [_]bc.RawOpSpec{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 0, .imm32 = leaf_val },
                .{ .op = .ret, .a = 0 },
            };
            const mid = [_]bc.RawOpSpec{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .call_direct, .dst = 0, .a = 0, .b = 0, .imm32 = 0 },
                .{ .op = .ret, .a = 0 },
            };
            const top = [_]bc.RawOpSpec{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .call_direct, .dst = 0, .a = 0, .b = 0, .imm32 = 1 },
                .{ .op = .ret, .a = 0 },
            };
            const cyc_a = [_]bc.RawOpSpec{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .call_direct, .dst = 0, .a = 0, .b = 0, .imm32 = 4 },
                .{ .op = .ret, .a = 0 },
            };
            const cyc_b = [_]bc.RawOpSpec{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 0, .imm32 = cycle_val },
                .{ .op = .call_direct, .dst = 1, .a = 0, .b = 0, .imm32 = 3 },
                .{ .op = .ret, .a = 1 },
            };
            const unrelated = [_]bc.RawOpSpec{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 0, .imm32 = 5 },
                .{ .op = .ret, .a = 0 },
            };
            return bc.encodeModule(a, .{
                .module_id = makeId(0xE1),
                .abi_hash = makeId(0x01),
                .static_schema_hash = makeId(0x02),
                .global_count = 0,
                .force_v3 = true,
                .functions = &.{
                    .{ .function_id = makeId(0xE2), .param_count = 0, .reg_count = 1, .name = "leaf", .ops = &leaf },
                    .{ .function_id = makeId(0xE3), .param_count = 0, .reg_count = 1, .name = "mid", .ops = &mid },
                    .{ .function_id = makeId(0xE4), .param_count = 0, .reg_count = 1, .name = "top", .ops = &top },
                    .{ .function_id = makeId(0xE5), .param_count = 0, .reg_count = 1, .name = "cycA", .ops = &cyc_a },
                    .{ .function_id = makeId(0xE6), .param_count = 0, .reg_count = 2, .name = "cycB", .ops = &cyc_b },
                    .{ .function_id = makeId(0xE7), .param_count = 0, .reg_count = 1, .name = "unrelated", .ops = &unrelated },
                },
            });
        }
    }.build;

    const bytes1 = try makeMod(alloc, 1, 10);
    defer alloc.free(bytes1);
    const bytes2 = try makeMod(alloc, 2, 10);
    defer alloc.free(bytes2);
    const bytes3 = try makeMod(alloc, 1, 20);
    defer alloc.free(bytes3);

    var m1 = try bc.verifyAndPredecode(alloc, bytes1, null);
    defer m1.deinit();
    var m2 = try bc.verifyAndPredecode(alloc, bytes2, null);
    defer m2.deinit();
    var m3 = try bc.verifyAndPredecode(alloc, bytes3, null);
    defer m3.deinit();

    // Leaf change flips leaf, mid, and top, while leaving cycA/cycB/unrelated identical.
    try std.testing.expect(rt.cross_tier.computeFnSemanticHash(&m1, 0) != rt.cross_tier.computeFnSemanticHash(&m2, 0));
    try std.testing.expect(rt.cross_tier.computeFnSemanticHash(&m1, 1) != rt.cross_tier.computeFnSemanticHash(&m2, 1));
    try std.testing.expect(rt.cross_tier.computeFnSemanticHash(&m1, 2) != rt.cross_tier.computeFnSemanticHash(&m2, 2));
    try std.testing.expectEqual(rt.cross_tier.computeFnSemanticHash(&m1, 3), rt.cross_tier.computeFnSemanticHash(&m2, 3));
    try std.testing.expectEqual(rt.cross_tier.computeFnSemanticHash(&m1, 5), rt.cross_tier.computeFnSemanticHash(&m2, 5));

    // Mutual-cycle change in cycB flips both cycA and cycB, leaving top/unrelated identical.
    try std.testing.expect(rt.cross_tier.computeFnSemanticHash(&m1, 3) != rt.cross_tier.computeFnSemanticHash(&m3, 3));
    try std.testing.expect(rt.cross_tier.computeFnSemanticHash(&m1, 4) != rt.cross_tier.computeFnSemanticHash(&m3, 4));
    try std.testing.expectEqual(rt.cross_tier.computeFnSemanticHash(&m1, 2), rt.cross_tier.computeFnSemanticHash(&m3, 2));
}

test "RF Finding #5: AOT->VM preserves Vec3f args when vreg_stride == 0 and unpacks VecStore return" {
    const alloc = std.testing.allocator;
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    // fn0: idVec(v: Vec3f) -> Vec3f (NO vec_op -> vreg_stride == 0!)
    const id_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .ret, .a = 0 },
    };
    const mod_bytes = try bc.encodeModule(alloc, .{
        .module_id = makeId(0xE8),
        .abi_hash = makeId(0x01),
        .static_schema_hash = makeId(0x02),
        .global_count = 0,
        .force_v3 = true,
        .functions = &.{
            .{ .function_id = makeId(0xE9), .param_count = 1, .reg_count = 1, .name = "idVec", .ops = &id_ops },
        },
    });
    defer alloc.free(mod_bytes);

    const inst = try eng.loadBytecodeInstance(mod_bytes, null);
    try std.testing.expectEqual(@as(u16, 0), inst.mod.functions[0].predecoded.vreg_stride);
    const vm_cell = rt.cross_tier.CrossTierFnCell{
        .fn_id = 0,
        .tier = .vm,
        .vm_mod = inst.mod,
        .vm_inst = inst,
        .local_fn_idx = 0,
        .scalar_arg_count = 0,
        .vreg_arg_count = 1,
        .vreg_ret_slots = 1,
    };
    const in_v = [_][4]f32{.{ 3.5, -2.25, 7.75, 99.0 }};
    const ptags = [_]vm.ValTag{.vec3f};
    var out_v: [4]f32 align(16) = .{ -1.0, -1.0, -1.0, -1.0 };
    eng.aot.fuel = 100;
    const rc = rt.cross_tier_thunks.callVmUnboxedFromAotEx(eng, vm_cell, null, &in_v, &ptags, 0, null, &out_v);
    try std.testing.expectEqual(@as(i32, 0), rc);
    try std.testing.expectEqual(@as(f32, 3.5), out_v[0]);
    try std.testing.expectEqual(@as(f32, -2.25), out_v[1]);
    try std.testing.expectEqual(@as(f32, 7.75), out_v[2]);
    try std.testing.expectEqual(@as(f32, 0.0), out_v[3]);
}

test "RF Findings #6, #7, #8, #9: nullable ref null, ret_tag guard, expectsEnv OR, fuel_consumed, nursery sync, protocols helpers" {
    const alloc = std.testing.allocator;
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    // Finding #9: shared protocols validators
    try std.testing.expect(rt.r04_protocols.isValidSemanticHash16("0123456789abcdef"));
    try std.testing.expect(!rt.r04_protocols.isValidSemanticHash16("0123456789ABCDEF"));
    try std.testing.expect(rt.r04_protocols.isValidVregRetSlots(0));
    try std.testing.expect(rt.r04_protocols.isValidVregRetSlots(1));
    try std.testing.expect(rt.r04_protocols.isValidVregRetSlots(4));
    try std.testing.expect(!rt.r04_protocols.isValidVregRetSlots(2));

    // Finding #6: nullable managed ref with raw == 0 -> .@"null" (not .ref)
    const null_tv = rt.cross_tier_thunks.buildScalarTypedVal(.ref, 0);
    try std.testing.expectEqual(vm.ValTag.@"null", null_tv.tag);
    try std.testing.expectEqual(@as(u64, 0), null_tv.payload);
    try std.testing.expectEqual(@as(?*gc.GcObject, null), null_tv.obj_ptr);

    // Build VM module with: fn0 = env-expecting closure, fn1 = fuelStep, fn2 = caller
    const env_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .env_get, .dst = 1, .a = 0, .imm32 = 0 },
        .{ .op = .ret, .a = 1 },
    };
    const fuel_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 41 },
        .{ .op = .ret, .a = 0 },
    };
    const mod_bytes = try bc.encodeModule(alloc, .{
        .module_id = makeId(0xEA),
        .abi_hash = makeId(0x01),
        .static_schema_hash = makeId(0x02),
        .global_count = 0,
        .force_v3 = true,
        .functions = &.{
            .{ .function_id = makeId(0xEB), .param_count = 1, .reg_count = 2, .ref_reg_mask = 1, .name = "closureFn", .ops = &env_ops },
            .{ .function_id = makeId(0xEC), .param_count = 0, .reg_count = 1, .name = "fuelStep", .ops = &fuel_ops },
        },
    });
    defer alloc.free(mod_bytes);
    const inst = try eng.loadBytecodeInstance(mod_bytes, null);

    // Finding #7: bindHybridPatchBySemanticHash ORs fnExpectsEnvParam(f) even if cand.env_param_shift == false
    const h0 = rt.cross_tier.computeFnSemanticHash(inst.mod, 0);
    const cands = [_]rt.HybridAotFnCandidate{.{
        .fn_id = 0,
        .fn_name = "closureFn",
        .semantic_hash = h0,
        .aot_fn_ptr = &rfUbBoxedNoop,
        .env_param_shift = false,
        .param_count = 1,
    }};
    _ = try eng.bindHybridPatchBySemanticHash(inst.mod, inst, &cands, null, 0x3000_0000, 2);
    try std.testing.expect(eng.cross_tier.lookup(0x3000_0000).?.env_param_shift);

    // Finding #6: vmEngineUnboxedDispatchHook returns .not_handled when ret_tag == null && vreg_ret_slots != 4 (even if aot_fn_ptr == null)
    try eng.cross_tier.registerAotCellUnboxed(0x3000_0010, null, .{
        .unboxed_fn = &rfUbNullRef,
        .vreg_ret_slots = 0,
        .ret_tag = null,
    }, 0, 0, 0, false, 0);
    var dummy_sc: [2]u64 = .{ 0, 0 };
    var dummy_tg: [2]vm.ValTag = .{ .i32, .i32 };
    const dummy_frame = vm.reg_file.RegFrame{
        .scalars = &dummy_sc,
        .tags = &dummy_tg,
        .len = 2,
        .may_hold_ref = &inst.mod.functions[1].predecoded.may_hold_ref,
        .is_pure_scalar = true,
    };
    const hook_res = rt.cross_tier_thunks.vmEngineUnboxedDispatchHook(eng, inst, 0x3000_0010, dummy_frame, 0, 0, 0, false);
    try std.testing.expectEqual(vm.UnboxedDispatchStatus.not_handled, hook_res.status);

    // Finding #8: pure AOT and re-entrant VM -> AOT -> VM -> AOT fuel_consumed accounting + nursery limit/sync
    const pure_cell = rt.cross_tier.CrossTierFnCell{
        .fn_id = 0x3000_0011,
        .tier = .aot,
        .unboxed_fn = &rfUbFuelPure,
        .ret_tag = .i32,
    };
    inst.fuel = 100;
    inst.fuel_consumed = 2;
    eng.rt.gc.gc_stress_mode = true;
    eng.rt.gc.eff_nursery_limit = 999999;
    var out_s: u64 = 0;
    const pr = rt.cross_tier_thunks.callAotUnboxedCellPtrFromVm(eng, inst, &pure_cell, null, null, &out_s, null, null, null, null);
    try std.testing.expect(pr.handled and !pr.trapped and !pr.threw);
    try std.testing.expectEqual(@as(u64, 93), inst.fuel);
    try std.testing.expectEqual(@as(u64, 9), inst.fuel_consumed);
    try std.testing.expectEqual(@as(usize, 0), eng.rt.gc.eff_nursery_limit);
    eng.rt.gc.gc_stress_mode = false;

    const reent_cell = rt.cross_tier.CrossTierFnCell{
        .fn_id = 0x3000_0012,
        .tier = .aot,
        .unboxed_fn = &rfUbFuelReentrant,
        .ret_tag = .i32,
    };
    g_rf_fuel_eng = eng;
    g_rf_fuel_inner_vm_cell = .{
        .fn_id = 1,
        .tier = .vm,
        .vm_mod = inst.mod,
        .vm_inst = inst,
        .local_fn_idx = 1,
    };
    defer {
        g_rf_fuel_inner_vm_cell = null;
        g_rf_fuel_eng = null;
    }
    inst.fuel = 100;
    inst.fuel_consumed = 0;
    const rr = rt.cross_tier_thunks.callAotUnboxedCellPtrFromVm(eng, inst, &reent_cell, null, null, &out_s, null, null, null, null);
    try std.testing.expect(rr.handled and !rr.trapped and !rr.threw);
    try std.testing.expectEqual(@as(u64, 42), out_s);
    // 5 (AOT) + 1 (VM fuelStep) + 3 (AOT) = 9 (zero double-counting!)
    try std.testing.expectEqual(@as(u64, 91), inst.fuel);
    try std.testing.expectEqual(@as(u64, 9), inst.fuel_consumed);

    // Nursery sync on rc == 0 exit
    const alloc_cell = rt.cross_tier.CrossTierFnCell{
        .fn_id = 0x3000_0013,
        .tier = .aot,
        .unboxed_fn = &rfUbAllocNursery,
        .ret_tag = .ref,
    };
    const ar = rt.cross_tier_thunks.callAotUnboxedCellPtrFromVm(eng, inst, &alloc_cell, null, null, &out_s, null, null, null, null);
    try std.testing.expect(ar.handled and !ar.trapped and !ar.threw);
    try std.testing.expectEqual(eng.rt.gc.young.items.len, eng.rt.gc.stats.young_count);
}

test "RF Finding #1 & #9: explicit --hybrid-tmeta parse error and $moduleInit trap handling" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    const init_trap_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .unreachable_trap },
    };
    const main_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 7 },
        .{ .op = .ret, .a = 0 },
    };
    const mod_bytes = try bc.encodeModule(alloc, .{
        .module_id = makeId(0xED),
        .abi_hash = makeId(0x01),
        .static_schema_hash = makeId(0x02),
        .global_count = 0,
        .force_v3 = true,
        .functions = &.{
            .{ .function_id = makeId(0xEE), .param_count = 0, .reg_count = 1, .name = "$moduleInit", .ops = &init_trap_ops },
            .{ .function_id = makeId(0xEF), .param_count = 0, .reg_count = 1, .name = "main", .ops = &main_ops },
        },
    });
    defer alloc.free(mod_bytes);
    const inst = try eng.loadBytecodeInstance(mod_bytes, null);

    // 1. Explicit malformed --hybrid-tmeta returns error.InvalidHybridTmeta (never swallowed!)
    try std.testing.expectError(
        error.InvalidHybridTmeta,
        eng.loadAndBindHybridCliSession(alloc, io, inst, .{
            .bytecode_path = "nonexistent.tbc",
            .in_memory_tmeta = "{not valid json",
        }),
    );

    // 2. isNonEmptyModuleInit recognizes both 2-op and 3-op mov+ret empty inits vs real trap init
    try std.testing.expect(rt.hot_reload.cross_tier.isNonEmptyModuleInit(&inst.mod.functions[0]));

    // 3. callHybridFunction propagates $moduleInit trap cleanly
    const init_out = eng.callHybridFunction(alloc, inst, 0, 0, &.{}, .{ .semantic_fuel = 100 }, null);
    try std.testing.expect(init_out.status != .ok);

    // 4. callHybridFunction dispatches top-level `main` through AOT when bound to .aot
    try eng.cross_tier.registerAotCellUnboxed(0x2000_0001, &rfUbBoxedNoop, .{
        .unboxed_fn = null,
        .ret_tag = .i32,
    }, 0, 1, 0, false, 0);
    const aot_out = eng.callHybridFunction(alloc, inst, 0x2000_0000, 1, &.{}, .{ .semantic_fuel = 100 }, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, aot_out.status);
    try std.testing.expectEqual(@as(i32, 123), aot_out.value.asI32());
}

test "RF Verifier #1: callHybridFunction arity check, ret_tag fallback, and callAotUnboxedFromTypedArgs arg-count guard" {
    const alloc = std.testing.allocator;
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    const add_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const mod_bytes = try bc.encodeModule(alloc, .{
        .module_id = makeId(0xD1),
        .abi_hash = makeId(0x01),
        .static_schema_hash = makeId(0x02),
        .global_count = 0,
        .force_v3 = true,
        .functions = &.{
            .{ .function_id = makeId(0xD2), .param_count = 2, .reg_count = 3, .name = "add2", .ops = &add_ops },
        },
    });
    defer alloc.free(mod_bytes);
    const inst = try eng.loadBytecodeInstance(mod_bytes, null);

    // 1. Wrong arity returns invalid_request / r05-request-arity (never reads uninitialized stack slots).
    const bad_arity = eng.callHybridFunction(alloc, inst, 0x2000_0000, 0, &.{vm.TypedVal.fromI32(1)}, .{ .semantic_fuel = 100 }, null);
    try std.testing.expectEqual(vm.OutcomeStatus.invalid_request, bad_arity.status);
    try std.testing.expectEqualStrings("r05-request-arity", bad_arity.code);

    // 2. Unboxed-only cell with mismatched scalar_arg_count traps instead of reading garbage stack memory.
    const ub_only_cell = rt.cross_tier.CrossTierFnCell{
        .fn_id = 0x2000_0000,
        .tier = .aot,
        .unboxed_fn = &rfUbFuelPure,
        .scalar_arg_count = 2,
        .vreg_arg_count = 0,
        .ret_tag = .i32,
    };
    const bad_sc = rt.cross_tier_thunks.callAotUnboxedFromTypedArgs(eng, inst, &ub_only_cell, &.{vm.TypedVal.fromI32(7)});
    try std.testing.expect(bad_sc.trapped);
    try std.testing.expectEqualStrings("r01-t-invalid-handle", bad_sc.trap_code);

    // 3. Mismatched scalar_arg_count with boxed fallback invokes aot_fn_ptr cleanly.
    const ub_with_fb = rt.cross_tier.CrossTierFnCell{
        .fn_id = 0x2000_0000,
        .tier = .aot,
        .aot_fn_ptr = &rfUbBoxedNoop,
        .unboxed_fn = &rfUbFuelPure,
        .scalar_arg_count = 2,
        .vreg_arg_count = 0,
        .ret_tag = .i32,
    };
    inst.fuel = 100;
    const fb_ok = rt.cross_tier_thunks.callAotUnboxedFromTypedArgs(eng, inst, &ub_with_fb, &.{vm.TypedVal.fromI32(7)});
    try std.testing.expect(fb_ok.handled and !fb_ok.trapped and !fb_ok.threw);
    try std.testing.expectEqual(@as(i32, 123), fb_ok.value.asI32());

    // 4. callHybridFunction with ret_tag == null && vreg_ret_slots == 0 && aot_fn_ptr == null falls back to VM (not .@"undefined").
    try eng.cross_tier.registerAotCellUnboxed(0x2000_0000, null, .{
        .unboxed_fn = &rfUbNullRef,
        .scalar_arg_count = 2,
        .vreg_ret_slots = 0,
        .ret_tag = null,
    }, 0, 0, 0, false, 2);
    const vm_fb = eng.callHybridFunction(alloc, inst, 0x2000_0000, 0, &.{ vm.TypedVal.fromI32(19), vm.TypedVal.fromI32(23) }, .{ .semantic_fuel = 100 }, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, vm_fb.status);
    try std.testing.expectEqual(vm.ValTag.i32, vm_fb.value.tag);
    try std.testing.expectEqual(@as(i32, 42), vm_fb.value.asI32());
}

test "RF Verifier #2: findTmetaEntry matches by name when fnIndex shifts" {
    const alloc = std.testing.allocator;
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, TEST_SCHEMA);
    defer eng.destroy();

    const ops_a = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 1 },
        .{ .op = .ret, .a = 0 },
    };
    const ops_b = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 2 },
        .{ .op = .ret, .a = 0 },
    };
    // v2 swaps indices: index 0 = "bumpCounter", index 1 = "getCounter".
    const mod_bytes = try bc.encodeModule(alloc, .{
        .module_id = makeId(0xD3),
        .abi_hash = makeId(0x01),
        .static_schema_hash = makeId(0x02),
        .global_count = 0,
        .force_v3 = true,
        .functions = &.{
            .{ .function_id = makeId(0xD4), .param_count = 0, .reg_count = 1, .name = "bumpCounter", .ops = &ops_a },
            .{ .function_id = makeId(0xD5), .param_count = 0, .reg_count = 1, .name = "getCounter", .ops = &ops_b },
        },
    });
    defer alloc.free(mod_bytes);
    const inst = try eng.loadBytecodeInstance(mod_bytes, null);

    // v1 .tmeta has shifted indices: index 0 = "getCounter" (unchanged hash), index 1 = "bumpCounter" (stale hash).
    const h_get: u64 = 0x1111_2222_3333_4444;
    const h_bump_old: u64 = 0xaaaa_bbbb_cccc_dddd;
    const tm_json = try alloc.print(
        "{{\"functionHashes\":[{{\"fnIndex\":0,\"name\":\"getCounter\",\"scalarArgCount\":0,\"semanticHash\":\"{s}\",\"vregArgCount\":0,\"vregRetSlots\":0}},{{\"fnIndex\":1,\"name\":\"bumpCounter\",\"scalarArgCount\":0,\"semanticHash\":\"{s}\",\"vregArgCount\":0,\"vregRetSlots\":0}}]}}",
        .{ rt.cross_tier.formatSemanticHashHex(h_get), rt.cross_tier.formatSemanticHashHex(h_bump_old) },
    );
    defer alloc.free(tm_json);
    const parsed_tm = try rt.hot_reload.cross_tier.parseTmetaFunctionHashesAlloc(alloc, tm_json);
    defer rt.hot_reload.cross_tier.freeTmetaFunctionHashes(alloc, parsed_tm);

    // AOT library only matches "getCounter" with h_get (must NOT cross-match index 1 -> bumpCounter!).
    const cands = [_]rt.HybridAotFnCandidate{.{
        .fn_id = 0,
        .fn_name = "getCounter",
        .semantic_hash = h_get,
        .hash_is_hir_domain = true,
        .aot_fn_ptr = &rfUbBoxedNoop,
        .scalar_arg_count = 0,
        .vreg_arg_count = 0,
        .vreg_ret_slots = 0,
    }};
    const rep = try eng.bindHybridPatchBySemanticHash(inst.mod, inst, &cands, parsed_tm, 0x3000_0000, 2);
    try std.testing.expectEqual(@as(u32, 1), rep.aot_kept);
    try std.testing.expectEqual(@as(u32, 1), rep.vm_routed);
    try std.testing.expectEqual(rt.cross_tier.TierKind.vm, eng.cross_tier.lookup(0x3000_0000).?.tier);
    try std.testing.expectEqual(rt.cross_tier.TierKind.aot, eng.cross_tier.lookup(0x3000_0001).?.tier);
}

test "RF Verifier #3: bytecode computeFnSemanticHash tracks call_vtable CHA targets and overrides" {
    const alloc = std.testing.allocator;
    const makeVtMod = struct {
        fn build(a: std.mem.Allocator, dog_val: i32, add_cat: bool) ![]u8 {
            const caller_ops = [_]bc.RawOpSpec{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .call_vtable, .dst = 1, .a = 0, .b = 1, .imm32 = 0 },
                .{ .op = .ret, .a = 1 },
            };
            const animal_ops = [_]bc.RawOpSpec{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 0, .imm32 = 1 },
                .{ .op = .ret, .a = 0 },
            };
            const dog_ops = [_]bc.RawOpSpec{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 0, .imm32 = dog_val },
                .{ .op = .ret, .a = 0 },
            };
            const cat_ops = [_]bc.RawOpSpec{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 0, .imm32 = 9 },
                .{ .op = .ret, .a = 0 },
            };
            var vt_animal = [_]u32{1};
            var vt_dog = [_]u32{2};
            var vt_cat = [_]u32{3};
            const types_2 = [_]bc.RawTypeSpec{
                .{ .numeric_type_id = 100, .kind = .class, .scalar_fields = 0, .ref_fields = 0, .vtable_fn_indices = &vt_animal },
                .{ .numeric_type_id = 101, .kind = .class, .scalar_fields = 0, .ref_fields = 0, .vtable_fn_indices = &vt_dog },
            };
            const types_3 = [_]bc.RawTypeSpec{
                .{ .numeric_type_id = 100, .kind = .class, .scalar_fields = 0, .ref_fields = 0, .vtable_fn_indices = &vt_animal },
                .{ .numeric_type_id = 101, .kind = .class, .scalar_fields = 0, .ref_fields = 0, .vtable_fn_indices = &vt_dog },
                .{ .numeric_type_id = 102, .kind = .class, .scalar_fields = 0, .ref_fields = 0, .vtable_fn_indices = &vt_cat },
            };
            const fns_3 = [_]bc.RawFnSpec{
                .{ .function_id = makeId(0xD6), .param_count = 1, .reg_count = 2, .ref_reg_mask = 1, .name = "caller", .ops = &caller_ops },
                .{ .function_id = makeId(0xD7), .param_count = 1, .reg_count = 1, .ref_reg_mask = 1, .name = "Animal#val", .ops = &animal_ops },
                .{ .function_id = makeId(0xD8), .param_count = 1, .reg_count = 1, .ref_reg_mask = 1, .name = "Dog#val", .ops = &dog_ops },
            };
            const fns_4 = [_]bc.RawFnSpec{
                .{ .function_id = makeId(0xD6), .param_count = 1, .reg_count = 2, .ref_reg_mask = 1, .name = "caller", .ops = &caller_ops },
                .{ .function_id = makeId(0xD7), .param_count = 1, .reg_count = 1, .ref_reg_mask = 1, .name = "Animal#val", .ops = &animal_ops },
                .{ .function_id = makeId(0xD8), .param_count = 1, .reg_count = 1, .ref_reg_mask = 1, .name = "Dog#val", .ops = &dog_ops },
                .{ .function_id = makeId(0xD9), .param_count = 1, .reg_count = 1, .ref_reg_mask = 1, .name = "Cat#val", .ops = &cat_ops },
            };
            return bc.encodeModule(a, .{
                .module_id = makeId(0xDA),
                .abi_hash = makeId(0x01),
                .static_schema_hash = makeId(0x02),
                .global_count = 0,
                .force_v3 = true,
                .type_table = if (add_cat) &types_3 else &types_2,
                .functions = if (add_cat) &fns_4 else &fns_3,
            });
        }
    }.build;

    const b1 = try makeVtMod(alloc, 2, false);
    defer alloc.free(b1);
    const b2 = try makeVtMod(alloc, 55, false);
    defer alloc.free(b2);
    const b3 = try makeVtMod(alloc, 2, true);
    defer alloc.free(b3);

    var m1 = try bc.verifyAndPredecode(alloc, b1, null);
    defer m1.deinit();
    var m2 = try bc.verifyAndPredecode(alloc, b2, null);
    defer m2.deinit();
    var m3 = try bc.verifyAndPredecode(alloc, b3, null);
    defer m3.deinit();

    // Editing Dog#val (reachable only via call_vtable slot 0) MUST flip caller hash!
    try std.testing.expect(rt.cross_tier.computeFnSemanticHash(&m1, 0) != rt.cross_tier.computeFnSemanticHash(&m2, 0));
    // Adding Cat subclass with vtable slot 0 MUST flip caller hash!
    try std.testing.expect(rt.cross_tier.computeFnSemanticHash(&m1, 0) != rt.cross_tier.computeFnSemanticHash(&m3, 0));
}
