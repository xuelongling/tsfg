// SPDX-License-Identifier: MIT

const std = @import("std");
const rt = @import("../tsfg-runtime.zig");
const bytecode = rt.bytecode;
const vm = rt.vm;
const gc = rt.gc;
const core_rt = rt.core_rt;
const r04_identity = rt.r04_identity;
const TsfgEngine = rt.TsfgEngine;
const TsfgVal = rt.TsfgVal;
const TsfgAotShadowFrame = rt.TsfgAotShadowFrame;
const TsfgStringView = rt.TsfgStringView;
const TRAP_NONE = rt.TRAP_NONE;
const TRAP_FUEL = rt.TRAP_FUEL;
const TRAP_DEPTH = rt.TRAP_DEPTH;
const TRAP_DIVIDE_ZERO = rt.TRAP_DIVIDE_ZERO;
const TRAP_BOUNDS = rt.TRAP_BOUNDS;
const TRAP_BORROW_CONFLICT = rt.TRAP_BORROW_CONFLICT;
const TRAP_SPAN_EXPIRED = rt.TRAP_SPAN_EXPIRED;
const TRAP_SPAN_READONLY = rt.TRAP_SPAN_READONLY;
const TRAP_REMAINDER_ZERO = rt.TRAP_REMAINDER_ZERO;
const TRAP_SHIFT_COUNT = rt.TRAP_SHIFT_COUNT;
const TRAP_INVALID_UTF8 = rt.TRAP_INVALID_UTF8;
const tsfg_engine_create = rt.tsfg_engine_create;
const tsfg_engine_destroy = rt.tsfg_engine_destroy;
const tsfg_engine_eval_i32 = rt.tsfg_engine_eval_i32;
const tsfg_engine_load_module = rt.tsfg_engine_load_module;
const tsfg_engine_unload_module = rt.tsfg_engine_unload_module;
const tsfg_module_eval_i32 = rt.tsfg_module_eval_i32;
const tsfg_rt_reset_call = rt.tsfg_rt_reset_call;
const tsfg_rt_get_fuel = rt.tsfg_rt_get_fuel;
const tsfg_rt_fuel_step = rt.tsfg_rt_fuel_step;
const tsfg_rt_set_trap = rt.tsfg_rt_set_trap;
const tsfg_rt_get_trap = rt.tsfg_rt_get_trap;
const tsfg_rt_push_shadow_frame = rt.tsfg_rt_push_shadow_frame;
const tsfg_rt_pop_shadow_frame = rt.tsfg_rt_pop_shadow_frame;
const tsfg_rt_gc_safepoint = rt.tsfg_rt_gc_safepoint;
const tsfg_rt_alloc_obj = rt.tsfg_rt_alloc_obj;
const tsfg_rt_obj_set_scalar = rt.tsfg_rt_obj_set_scalar;
const tsfg_rt_obj_get_scalar = rt.tsfg_rt_obj_get_scalar;
const tsfg_rt_alloc_array = rt.tsfg_rt_alloc_array;
const tsfg_rt_array_len = rt.tsfg_rt_array_len;
const tsfg_rt_array_push = rt.tsfg_rt_array_push;
const tsfg_rt_array_get = rt.tsfg_rt_array_get;
const tsfg_rt_array_pop = rt.tsfg_rt_array_pop;
const tsfg_rt_array_resize = rt.tsfg_rt_array_resize;
const tsfg_rt_alloc_span = rt.tsfg_rt_alloc_span;
const tsfg_rt_span_len = rt.tsfg_rt_span_len;
const tsfg_rt_span_get = rt.tsfg_rt_span_get;
const tsfg_rt_span_set = rt.tsfg_rt_span_set;
const tsfg_rt_span_release = rt.tsfg_rt_span_release;
const tsfg_rt_alloc_string_u16 = rt.tsfg_rt_alloc_string_u16;
const tsfg_rt_string_len = rt.tsfg_rt_string_len;
const tsfg_rt_string_char_code_at = rt.tsfg_rt_string_char_code_at;
const tsfg_rt_string_concat = rt.tsfg_rt_string_concat;
const tsfg_rt_string_to_strict_view = rt.tsfg_rt_string_to_strict_view;
const tsfg_rt_alloc_map = rt.tsfg_rt_alloc_map;
const tsfg_rt_map_set = rt.tsfg_rt_map_set;
const tsfg_rt_map_get = rt.tsfg_rt_map_get;
const tsfg_rt_map_has = rt.tsfg_rt_map_has;
const tsfg_rt_map_delete = rt.tsfg_rt_map_delete;
const tsfg_rt_map_size = rt.tsfg_rt_map_size;
const tsfg_rt_alloc_set = rt.tsfg_rt_alloc_set;
const tsfg_rt_set_add = rt.tsfg_rt_set_add;
const tsfg_rt_set_has = rt.tsfg_rt_set_has;
const tsfg_rt_set_size = rt.tsfg_rt_set_size;
const tsfg_rt_div_i32 = rt.tsfg_rt_div_i32;
const tsfg_rt_rem_i32 = rt.tsfg_rt_rem_i32;
const tsfg_rt_div_i64 = rt.tsfg_rt_div_i64;
const tsfg_rt_rem_i64 = rt.tsfg_rt_rem_i64;
const tsfg_rt_shift_check = rt.tsfg_rt_shift_check;
const tsfg_rt_register_hot_native = rt.tsfg_rt_register_hot_native;
const tsfg_rt_call_hot = rt.tsfg_rt_call_hot;

// ============================================================================
test "Unified TsfgEngine: persistent multi-frame VM + GC relocation + ECS + Profiler in ONE process" {
    const alloc = std.testing.allocator;
    const schema = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 2, schema);
    defer eng.destroy();
    eng.enableProfiling(true);

    var fid0: [32]u8 = [_]u8{0} ** 32;
    fid0[0] = 1;
    var fid1: [32]u8 = [_]u8{0} ** 32;
    fid1[0] = 2;

    const bytes = try bytecode.encodeModule(alloc, .{
        .module_id = [_]u8{7} ** 32,
        .abi_hash = [_]u8{8} ** 32,
        .static_schema_hash = [_]u8{9} ** 32,
        .global_count = 1,
        .functions = &.{
            .{
                .function_id = fid0,
                .param_count = 1,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .new_obj, .dst = 1, .a = 2, .b = 0, .imm32 = 10 },
                    .{ .op = .field_set, .a = 1, .b = 0, .dst = 0, .imm32 = 0 },
                    .{ .op = .global_set, .a = 1, .imm32 = 0 },
                    .{ .op = .ret, .a = 0 },
                },
            },
            .{
                .function_id = fid1,
                .param_count = 1,
                .reg_count = 5,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .global_get, .dst = 1, .imm32 = 0 },
                    .{ .op = .gc_safepoint },
                    .{ .op = .field_get, .dst = 2, .a = 1, .b = 0, .imm32 = 1 },
                    .{ .op = .add_i32, .dst = 3, .a = 2, .b = 0 },
                    .{ .op = .field_set, .a = 1, .b = 0, .dst = 3, .imm32 = 1 },
                    .{ .op = .ret, .a = 3 },
                },
            },
        },
    });
    defer alloc.free(bytes);

    const inst = try eng.loadBytecodeInstance(bytes, null);
    const r0 = inst.callFunction(fid0, &.{vm.TypedVal.fromI32(40)}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, r0.status);

    try eng.rt.gc.collectMinor();
    try std.testing.expect(eng.rt.gc.stats.objects_relocated >= 1);

    const r1 = inst.callFunction(fid1, &.{vm.TypedVal.fromI32(2)}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, r1.status);
    try std.testing.expectEqual(@as(i32, 42), r1.value.asI32());

    const r2 = inst.callFunction(fid1, &.{vm.TypedVal.fromI32(8)}, .{}, null);
    try std.testing.expectEqual(vm.OutcomeStatus.ok, r2.status);
    try std.testing.expectEqual(@as(i32, 50), r2.value.asI32());

    const trace_json = try eng.exportChromeTraceJsonAlloc(alloc);
    defer alloc.free(trace_json);
    try std.testing.expect(std.mem.indexOf(u8, trace_json, "\"gc_minor\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace_json, "\"vm_call\"") != null);
}

test "C-ABI tsfg_rt_*: AotShadowFrame moving-GC relocation, WTF-8 strings, collections, R01 div/rem/shift, call_hot, and leak-free eval_i32" {
    const alloc = std.testing.allocator;
    const schema = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 32768, 2, schema);
    defer eng.destroy();
    const h: ?*anyopaque = eng;

    // 1. Leak-free `tsfg_engine_eval_i32`: run 100 one-shot evals and verify vm_modules/vm_instances stay 0!
    var fid: [32]u8 = [_]u8{0} ** 32;
    fid[0] = 9;
    const bc_bytes = try bytecode.encodeModule(alloc, .{
        .module_id = [_]u8{3} ** 32,
        .abi_hash = [_]u8{4} ** 32,
        .static_schema_hash = [_]u8{5} ** 32,
        .functions = &.{.{
            .function_id = fid,
            .param_count = 2,
            .reg_count = 4,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
                .{ .op = .ret, .a = 2 },
            },
        }},
    });
    defer alloc.free(bc_bytes);

    for (0..100) |iter| {
        var out_i32: i32 = 0;
        const st = tsfg_engine_eval_i32(h, bc_bytes.ptr, bc_bytes.len, 0, @intCast(iter), 7, &out_i32);
        try std.testing.expectEqual(@as(i32, 0), st);
        try std.testing.expectEqual(@as(i32, @intCast(iter + 7)), out_i32);
    }
    try std.testing.expectEqual(@as(usize, 0), eng.vm_modules.items.len);
    try std.testing.expectEqual(@as(usize, 0), eng.vm_instances.items.len);

    // Reusable TsfgModuleHandle API
    const mh = tsfg_engine_load_module(h, bc_bytes.ptr, bc_bytes.len).?;
    defer tsfg_engine_unload_module(h, mh);
    var reused_out: i32 = 0;
    try std.testing.expectEqual(@as(i32, 0), tsfg_module_eval_i32(mh, 0, 20, 22, &reused_out));
    try std.testing.expectEqual(@as(i32, 42), reused_out);

    // 2. AotShadowFrame moving-GC relocation of objects, arrays, strings, maps, sets!
    tsfg_rt_reset_call(h, 1000, 32);
    var shadow_slots: [5]TsfgVal align(8) = [_]TsfgVal{TsfgVal.undef()} ** 5;
    var sf = TsfgAotShadowFrame{
        .code_id = 0, // packed TsfgVal frame mode
        .pc_offset = 0,
        .reserved = 0,
        .frame_mem = std.mem.sliceAsBytes(&shadow_slots).ptr,
        .frame_len = @sizeOf(@TypeOf(shadow_slots)),
        .prev = null,
    };
    tsfg_rt_push_shadow_frame(h, &sf);
    defer tsfg_rt_pop_shadow_frame(h, &sf);

    const obj0 = tsfg_rt_alloc_obj(h, 77, 2, 1).?;
    tsfg_rt_obj_set_scalar(obj0, 0, 0x1234);
    const arr0 = tsfg_rt_alloc_array(h, 0).?;
    _ = tsfg_rt_array_push(h, arr0, TsfgVal.fromI32(99));
    const u16_hi = [_]u16{ 'A', 0xD800 }; // lone surrogate preserved losslessly!
    const str0 = tsfg_rt_alloc_string_u16(h, &u16_hi, u16_hi.len).?;
    const map0 = tsfg_rt_alloc_map(h).?;
    const set0 = tsfg_rt_alloc_set(h).?;

    shadow_slots[0] = TsfgVal.fromManaged(core_rt.TAG_REF, @ptrCast(@alignCast(obj0)));
    shadow_slots[1] = TsfgVal.fromManaged(core_rt.TAG_ARRAY, @ptrCast(@alignCast(arr0)));
    shadow_slots[2] = TsfgVal.fromManaged(core_rt.TAG_STRING, @ptrCast(@alignCast(str0)));
    shadow_slots[3] = TsfgVal.fromManaged(core_rt.TAG_MAP, @ptrCast(@alignCast(map0)));
    shadow_slots[4] = TsfgVal.fromManaged(core_rt.TAG_SET, @ptrCast(@alignCast(set0)));

    tsfg_rt_map_set(h, map0, shadow_slots[2], TsfgVal.fromI32(555));
    tsfg_rt_set_add(h, set0, TsfgVal.fromI32(888));

    const before_obj = shadow_slots[0].payload;
    const before_arr = shadow_slots[1].payload;
    const before_str = shadow_slots[2].payload;
    const before_map = shadow_slots[3].payload;
    const before_set = shadow_slots[4].payload;

    // Trigger moving minor GC through C-ABI safepoint!
    tsfg_rt_gc_safepoint(h);

    // Every young object MUST have genuinely relocated to a fresh address!
    try std.testing.expect(shadow_slots[0].payload != before_obj);
    try std.testing.expect(shadow_slots[1].payload != before_arr);
    try std.testing.expect(shadow_slots[2].payload != before_str);
    try std.testing.expect(shadow_slots[3].payload != before_map);
    try std.testing.expect(shadow_slots[4].payload != before_set);

    // Every relocated object's contents & strict-UTF8 rejection MUST be intact!
    try std.testing.expectEqual(@as(u64, 0x1234), tsfg_rt_obj_get_scalar(shadow_slots[0].asGcPtr().?, 0));
    try std.testing.expectEqual(@as(i32, 99), tsfg_rt_array_get(h, shadow_slots[1].asGcPtr().?, 0).asI32());
    try std.testing.expectEqual(@as(u32, 2), tsfg_rt_string_len(shadow_slots[2].asGcPtr().?));
    try std.testing.expectEqual(@as(u32, 0xD800), tsfg_rt_string_char_code_at(h, shadow_slots[2].asGcPtr().?, 1));
    try std.testing.expectEqual(@as(i32, 555), tsfg_rt_map_get(h, shadow_slots[3].asGcPtr().?, shadow_slots[2]).asI32());
    try std.testing.expectEqual(@as(i32, 1), tsfg_rt_set_has(h, shadow_slots[4].asGcPtr().?, TsfgVal.fromI32(888)));

    // Lone surrogate fails strict StringView with TRAP_INVALID_UTF8!
    var sv: TsfgStringView = undefined;
    try std.testing.expectEqual(TRAP_INVALID_UTF8, tsfg_rt_string_to_strict_view(h, shadow_slots[2].asGcPtr().?, &sv));
    try std.testing.expectEqual(TRAP_INVALID_UTF8, tsfg_rt_get_trap(h));

    // 3. Exact R01 div / rem / shift checks (MIN / -1 == MIN, MIN % -1 == 0, /0, %0, shift OOB)
    tsfg_rt_reset_call(h, 100, 32);
    try std.testing.expectEqual(std.math.minInt(i32), tsfg_rt_div_i32(h, std.math.minInt(i32), -1));
    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_rem_i32(h, std.math.minInt(i32), -1));
    try std.testing.expectEqual(std.math.minInt(i64), tsfg_rt_div_i64(h, std.math.minInt(i64), -1));
    try std.testing.expectEqual(@as(i64, 0), tsfg_rt_rem_i64(h, std.math.minInt(i64), -1));
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));
    try std.testing.expectEqual(@as(i32, 1), tsfg_rt_shift_check(h, 31, 32));
    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_shift_check(h, 32, 32));
    try std.testing.expectEqual(TRAP_SHIFT_COUNT, tsfg_rt_get_trap(h));

    tsfg_rt_reset_call(h, 100, 32);
    _ = tsfg_rt_div_i32(h, 10, 0);
    try std.testing.expectEqual(TRAP_DIVIDE_ZERO, tsfg_rt_get_trap(h));

    tsfg_rt_reset_call(h, 100, 32);
    _ = tsfg_rt_rem_i32(h, 10, 0);
    try std.testing.expectEqual(TRAP_REMAINDER_ZERO, tsfg_rt_get_trap(h));

    // 4. Unified `tsfg_rt_call_hot` via `TsfgHotNativeFn` + live hot swap!
    tsfg_rt_reset_call(h, 100, 32);
    const HotFns = struct {
        fn v1(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            if (out) |o| o.* = TsfgVal.fromI32(x + 10);
            return 0;
        }
        fn v2(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            if (out) |o| o.* = TsfgVal.fromI32(x * 10);
            return 0;
        }
    };
    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_register_hot_native(h, 42, &HotFns.v1));
    const call_args = [_]TsfgVal{TsfgVal.fromI32(5)};
    var hot_out: TsfgVal = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_call_hot(h, 42, null, &call_args, 1, &hot_out));
    try std.testing.expectEqual(@as(i32, 15), hot_out.asI32());
    // Hot-replace cell 42 with v2
    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_register_hot_native(h, 42, &HotFns.v2));
    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_call_hot(h, 42, null, &call_args, 1, &hot_out));
    try std.testing.expectEqual(@as(i32, 50), hot_out.asI32());

    // 5. Real Span borrow tracking, readonly/expired traps, and array_resize via C-ABI
    tsfg_rt_reset_call(h, 100, 32);
    const sp_arr = tsfg_rt_alloc_array(h, 0).?;
    _ = tsfg_rt_array_push(h, sp_arr, TsfgVal.fromI32(10));
    _ = tsfg_rt_array_push(h, sp_arr, TsfgVal.fromI32(20));
    _ = tsfg_rt_array_push(h, sp_arr, TsfgVal.fromI32(30));

    const ro_sp = tsfg_rt_alloc_span(h, sp_arr, 1, 2, 0).?;
    try std.testing.expectEqual(@as(u32, 2), tsfg_rt_span_len(h, ro_sp));
    try std.testing.expectEqual(@as(i32, 20), tsfg_rt_span_get(h, ro_sp, 0).asI32());
    try std.testing.expectEqual(@as(i32, 30), tsfg_rt_array_get(h, ro_sp, 1).asI32());

    // Structural push during active borrow MUST trap TRAP_BORROW_CONFLICT!
    _ = tsfg_rt_array_push(h, sp_arr, TsfgVal.fromI32(40));
    try std.testing.expectEqual(TRAP_BORROW_CONFLICT, tsfg_rt_get_trap(h));

    // Readonly write MUST trap TRAP_SPAN_READONLY!
    tsfg_rt_reset_call(h, 100, 32);
    tsfg_rt_span_set(h, ro_sp, 0, TsfgVal.fromI32(99));
    try std.testing.expectEqual(TRAP_SPAN_READONLY, tsfg_rt_get_trap(h));

    // Release span -> expired span traps TRAP_SPAN_EXPIRED, while array push & resize succeed!
    tsfg_rt_reset_call(h, 100, 32);
    tsfg_rt_span_release(h, ro_sp);
    _ = tsfg_rt_span_get(h, ro_sp, 0);
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_get_trap(h));

    tsfg_rt_reset_call(h, 100, 32);
    _ = tsfg_rt_array_push(h, sp_arr, TsfgVal.fromI32(40));
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));
    try std.testing.expectEqual(@as(u32, 4), tsfg_rt_array_len(sp_arr));
    tsfg_rt_array_resize(h, sp_arr, 2);
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));
    try std.testing.expectEqual(@as(u32, 2), tsfg_rt_array_len(sp_arr));
    try std.testing.expectEqual(@as(i32, 20), tsfg_rt_array_get(h, sp_arr, 1).asI32());
    tsfg_rt_array_resize(h, sp_arr, 5);
    try std.testing.expectEqual(TRAP_BOUNDS, tsfg_rt_get_trap(h));
}

