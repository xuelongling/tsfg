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
const TsfgArenaMark = rt.TsfgArenaMark;
const TsfgScratchSpan = rt.TsfgScratchSpan;
const TRAP_NONE = rt.TRAP_NONE;
const TRAP_FUEL = rt.TRAP_FUEL;
const TRAP_DEPTH = rt.TRAP_DEPTH;
const TRAP_DIVIDE_ZERO = rt.TRAP_DIVIDE_ZERO;
const TRAP_BOUNDS = rt.TRAP_BOUNDS;
const TRAP_BORROW_CONFLICT = rt.TRAP_BORROW_CONFLICT;
const TRAP_SPAN_EXPIRED = rt.TRAP_SPAN_EXPIRED;
const TRAP_SPAN_READONLY = rt.TRAP_SPAN_READONLY;
const TRAP_OOM = rt.TRAP_OOM;
const TRAP_INVALID_HANDLE = rt.TRAP_INVALID_HANDLE;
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
const tsfg_rt_span_is_mutable = rt.tsfg_rt_span_is_mutable;
const tsfg_rt_span_get_unchecked = rt.tsfg_rt_span_get_unchecked;
const tsfg_rt_span_set_unchecked = rt.tsfg_rt_span_set_unchecked;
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
const tsfg_runtime_abi_version = rt.tsfg_runtime_abi_version;
const tsfg_rt_arena_mark = rt.tsfg_rt_arena_mark;
const tsfg_rt_arena_rewind = rt.tsfg_rt_arena_rewind;
const tsfg_rt_arena_reset = rt.tsfg_rt_arena_reset;
const tsfg_rt_arena_used_bytes = rt.tsfg_rt_arena_used_bytes;
const tsfg_rt_arena_peak_bytes = rt.tsfg_rt_arena_peak_bytes;
const tsfg_rt_arena_alloc_span = rt.tsfg_rt_arena_alloc_span;
const tsfg_rt_arena_span_get = rt.tsfg_rt_arena_span_get;
const tsfg_rt_arena_span_set = rt.tsfg_rt_arena_span_set;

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

test "S1 Epoch-Guarded Scratch Arena: 10,000 zero-GC frames, nested mark/rewind parent-lives/child-invalidated, and TsfgHostApi" {
    const alloc = std.testing.allocator;
    const schema = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 65536, 2, schema);
    defer eng.destroy();
    const h: ?*anyopaque = eng;

    try std.testing.expectEqual(@as(u32, 1), tsfg_runtime_abi_version());
    try std.testing.expectEqual(@as(u32, 1), rt.HOST_API_TABLE.abi_version);
    try std.testing.expectEqual(@as(u32, @sizeOf(rt.TsfgHostApi)), rt.HOST_API_TABLE.struct_size);

    // 1. 10,000 frame alloc + read/write + reset cycles with EXACT 0 GenGc allocation delta!
    const gc_next_id_before = eng.rt.gc.next_id;
    const gc_live_before = eng.rt.gc.stats.live_bytes;
    const gc_young_before = eng.rt.gc.stats.young_count;
    const gc_old_before = eng.rt.gc.stats.old_count;

    for (0..10_000) |frame| {
        tsfg_rt_reset_call(h, 1000, 32);
        const f_i32: i32 = @intCast(frame);
        const f_u32: u32 = @intCast(frame * 3 + 1);
        const f_i64: i64 = -@as(i64, @intCast(frame)) * 1_000_000_007;
        const f_u64: u64 = 0xCAFE_0000_0000_0000 | @as(u64, frame);
        const f_f32_bits: u32 = if (frame == 0) 0x8000_0000 else @bitCast(@as(f32, @floatFromInt(frame)) + 0.25);
        const f_f64_bits: u64 = if (frame == 0) 0x8000_0000_0000_0000 else @bitCast(@as(f64, @floatFromInt(frame)) * 1.125);

        const s_bool = tsfg_rt_arena_alloc_span(h, core_rt.TAG_BOOL, 2, 1);
        const s_i32 = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 4, 1);
        const s_u32 = tsfg_rt_arena_alloc_span(h, core_rt.TAG_U32, 2, 1);
        const s_i64 = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I64, 2, 1);
        const s_u64 = tsfg_rt_arena_alloc_span(h, core_rt.TAG_U64, 2, 1);
        const s_f32 = tsfg_rt_arena_alloc_span(h, core_rt.TAG_F32, 2, 1);
        const s_f64 = tsfg_rt_arena_alloc_span(h, core_rt.TAG_F64, 2, 1);

        tsfg_rt_arena_span_set(h, s_bool, 0, TsfgVal.fromBool((frame & 1) == 1));
        tsfg_rt_arena_span_set(h, s_i32, 3, TsfgVal.fromI32(f_i32));
        tsfg_rt_arena_span_set(h, s_u32, 1, TsfgVal.fromU32(f_u32));
        tsfg_rt_arena_span_set(h, s_i64, 1, TsfgVal.fromI64(f_i64));
        tsfg_rt_arena_span_set(h, s_u64, 1, TsfgVal.fromU64(f_u64));
        tsfg_rt_arena_span_set(h, s_f32, 1, TsfgVal.fromF32Bits(f_f32_bits));
        tsfg_rt_arena_span_set(h, s_f64, 1, TsfgVal.fromF64Bits(f_f64_bits));

        try std.testing.expectEqual(@as(u64, if ((frame & 1) == 1) 1 else 0), tsfg_rt_arena_span_get(h, s_bool, 0).payload);
        try std.testing.expectEqual(f_i32, tsfg_rt_arena_span_get(h, s_i32, 3).asI32());
        try std.testing.expectEqual(f_u32, tsfg_rt_arena_span_get(h, s_u32, 1).asU32());
        try std.testing.expectEqual(f_i64, tsfg_rt_arena_span_get(h, s_i64, 1).asI64());
        try std.testing.expectEqual(f_u64, tsfg_rt_arena_span_get(h, s_u64, 1).payload);
        try std.testing.expectEqual(@as(u64, f_f32_bits), tsfg_rt_arena_span_get(h, s_f32, 1).payload);
        try std.testing.expectEqual(f_f64_bits, tsfg_rt_arena_span_get(h, s_f64, 1).payload);
        try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));
        try std.testing.expect(tsfg_rt_arena_used_bytes(h) > 0);
        try std.testing.expect(tsfg_rt_arena_peak_bytes(h) >= tsfg_rt_arena_used_bytes(h));

        tsfg_rt_arena_reset(h);
        try std.testing.expectEqual(@as(usize, 0), tsfg_rt_arena_used_bytes(h));
    }

    try std.testing.expectEqual(gc_next_id_before, eng.rt.gc.next_id);
    try std.testing.expectEqual(gc_live_before, eng.rt.gc.stats.live_bytes);
    try std.testing.expectEqual(gc_young_before, eng.rt.gc.stats.young_count);
    try std.testing.expectEqual(gc_old_before, eng.rt.gc.stats.old_count);
    try std.testing.expectEqual(@as(usize, 0), tsfg_rt_arena_used_bytes(h));
    try std.testing.expect(tsfg_rt_arena_peak_bytes(h) > 0);

    // 2. Nested m1 -> s1 -> m2 -> s2 -> rewind(m2) -> s3:
    //    s1 stays valid (read & write), s3 reuses slot 1 with newer gen, s2 traps TRAP_SPAN_EXPIRED!
    tsfg_rt_reset_call(h, 1000, 32);
    const m1 = rt.HOST_API_TABLE.arena_mark(h);
    const s1 = rt.HOST_API_TABLE.arena_alloc_span(h, core_rt.TAG_I32, 4, 1);
    rt.HOST_API_TABLE.arena_span_set(h, s1, 0, TsfgVal.fromI32(101));
    rt.HOST_API_TABLE.arena_span_set(h, s1, 3, TsfgVal.fromI32(404));

    const m2 = rt.HOST_API_TABLE.arena_mark(h);
    const s2 = rt.HOST_API_TABLE.arena_alloc_span(h, core_rt.TAG_F64, 2, 1);
    rt.HOST_API_TABLE.arena_span_set(h, s2, 0, TsfgVal.fromF64Bits(@bitCast(@as(f64, 12.5))));
    try std.testing.expectEqual(@as(f64, 12.5), rt.HOST_API_TABLE.arena_span_get(h, s2, 0).asF64());

    try std.testing.expectEqual(TRAP_NONE, rt.HOST_API_TABLE.arena_rewind(h, m2));
    // Parent s1 remains completely valid after child rewind!
    try std.testing.expectEqual(@as(i32, 101), rt.HOST_API_TABLE.arena_span_get(h, s1, 0).asI32());
    rt.HOST_API_TABLE.arena_span_set(h, s1, 1, TsfgVal.fromI32(202));
    try std.testing.expectEqual(@as(i32, 202), rt.HOST_API_TABLE.arena_span_get(h, s1, 1).asI32());

    // New child s3 reuses s2's slot_index with a strictly higher born_gen
    const s3 = rt.HOST_API_TABLE.arena_alloc_span(h, core_rt.TAG_I32, 2, 1);
    try std.testing.expectEqual(s2.slot_index, s3.slot_index);
    try std.testing.expect(s3.born_gen > s2.born_gen);
    rt.HOST_API_TABLE.arena_span_set(h, s3, 0, TsfgVal.fromI32(777));
    try std.testing.expectEqual(@as(i32, 777), rt.HOST_API_TABLE.arena_span_get(h, s3, 0).asI32());
    try std.testing.expectEqual(@as(i32, 404), rt.HOST_API_TABLE.arena_span_get(h, s1, 3).asI32());
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));

    // Accessing expired s2 after slot reuse MUST trap TRAP_SPAN_EXPIRED!
    _ = rt.HOST_API_TABLE.arena_span_get(h, s2, 0);
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_get_trap(h));

    tsfg_rt_reset_call(h, 1000, 32);
    rt.HOST_API_TABLE.arena_span_set(h, s2, 0, TsfgVal.fromF64Bits(@bitCast(@as(f64, 99.0))));
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_get_trap(h));

    // Rewind to m1 invalidates BOTH s1 and s3, and renders m2 stale even after re-allocating!
    tsfg_rt_reset_call(h, 1000, 32);
    try std.testing.expectEqual(TRAP_NONE, rt.HOST_API_TABLE.arena_rewind(h, m1));
    try std.testing.expectEqual(@as(usize, 0), rt.HOST_API_TABLE.arena_used_bytes(h));

    _ = tsfg_rt_arena_span_get(h, s1, 0);
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_get_trap(h));

    tsfg_rt_reset_call(h, 1000, 32);
    _ = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 4, 1);
    _ = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 4, 1);
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_arena_rewind(h, m2));
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_get_trap(h));

    // Zero GC delta held through all nested operations too!
    try std.testing.expectEqual(gc_next_id_before, eng.rt.gc.next_id);
}

test "S1 Epoch-Guarded Scratch Arena negative traps: stale marks, managed tags/vals, readonly, bounds, and byte/slot OOM" {
    const alloc = std.testing.allocator;
    const schema = "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 128, 1, schema);
    defer eng.destroy();
    const h: ?*anyopaque = eng;

    // 1. Stale ArenaMark after reset -> TRAP_SPAN_EXPIRED
    tsfg_rt_reset_call(h, 1000, 32);
    const m_pre_reset = tsfg_rt_arena_mark(h);
    _ = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 4, 1);
    tsfg_rt_arena_reset(h);
    _ = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 4, 1);
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_arena_rewind(h, m_pre_reset));
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_get_trap(h));

    // Zeroed / forged ArenaMark -> TRAP_SPAN_EXPIRED
    tsfg_rt_reset_call(h, 1000, 32);
    const zero_mark = TsfgArenaMark{ .offset = 0, .slot_count = 0, .reserved = 0, .mark_gen = 0 };
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_arena_rewind(h, zero_mark));
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_get_trap(h));

    // Empty nested mark invalidated by outer rewind -> TRAP_SPAN_EXPIRED
    tsfg_rt_reset_call(h, 1000, 32);
    tsfg_rt_arena_reset(h);
    const m_outer = tsfg_rt_arena_mark(h);
    const m_inner = tsfg_rt_arena_mark(h);
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_arena_rewind(h, m_outer));
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_arena_rewind(h, m_inner));
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_get_trap(h));

    // 2. Managed elem_tag and non-scalar tags -> TRAP_INVALID_HANDLE
    const forbidden_tags = [_]u16{
        core_rt.TAG_UNDEFINED,
        core_rt.TAG_NULL,
        core_rt.TAG_REF,
        core_rt.TAG_CLOSURE,
        core_rt.TAG_ARRAY,
        core_rt.TAG_SPAN,
        core_rt.TAG_STRING,
        core_rt.TAG_MAP,
        core_rt.TAG_SET,
        999,
    };
    for (forbidden_tags) |bad_tag| {
        tsfg_rt_reset_call(h, 1000, 32);
        const bad_sp = tsfg_rt_arena_alloc_span(h, bad_tag, 4, 1);
        try std.testing.expectEqual(@as(u64, 0), bad_sp.born_gen);
        try std.testing.expectEqual(TRAP_INVALID_HANDLE, tsfg_rt_get_trap(h));
    }

    // 3. Writing a managed TsfgVal into a mutable scalar ScratchSpan -> TRAP_INVALID_HANDLE
    tsfg_rt_reset_call(h, 1000, 32);
    tsfg_rt_arena_reset(h);
    const obj = tsfg_rt_alloc_obj(h, 1, 1, 0).?;
    const mut_sp = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 4, 1);
    tsfg_rt_arena_span_set(h, mut_sp, 0, TsfgVal.fromManaged(core_rt.TAG_REF, @ptrCast(@alignCast(obj))));
    try std.testing.expectEqual(TRAP_INVALID_HANDLE, tsfg_rt_get_trap(h));

    // Mismatched scalar tag -> TRAP_INVALID_HANDLE
    tsfg_rt_reset_call(h, 1000, 32);
    tsfg_rt_arena_span_set(h, mut_sp, 0, TsfgVal.fromF64Bits(@bitCast(@as(f64, 1.5))));
    try std.testing.expectEqual(TRAP_INVALID_HANDLE, tsfg_rt_get_trap(h));

    // 4. Read-only ScratchSpan read succeeds (zero-init) and write traps TRAP_SPAN_READONLY
    tsfg_rt_reset_call(h, 1000, 32);
    const ro_sp = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 4, 0);
    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_arena_span_get(h, ro_sp, 0).asI32());
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));
    tsfg_rt_arena_span_set(h, ro_sp, 0, TsfgVal.fromI32(123));
    try std.testing.expectEqual(TRAP_SPAN_READONLY, tsfg_rt_get_trap(h));

    // 5. Out-of-bounds get and set -> TRAP_BOUNDS
    tsfg_rt_reset_call(h, 1000, 32);
    _ = tsfg_rt_arena_span_get(h, mut_sp, 4);
    try std.testing.expectEqual(TRAP_BOUNDS, tsfg_rt_get_trap(h));

    tsfg_rt_reset_call(h, 1000, 32);
    tsfg_rt_arena_span_set(h, mut_sp, 4, TsfgVal.fromI32(55));
    try std.testing.expectEqual(TRAP_BOUNDS, tsfg_rt_get_trap(h));

    // 6. Byte-capacity overflow & integer-mul overflow -> TRAP_OOM
    tsfg_rt_reset_call(h, 1000, 32);
    tsfg_rt_arena_reset(h);
    const oom_bytes = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 64, 1); // 256B > 128B arena
    try std.testing.expectEqual(@as(u64, 0), oom_bytes.born_gen);
    try std.testing.expectEqual(TRAP_OOM, tsfg_rt_get_trap(h));

    tsfg_rt_reset_call(h, 1000, 32);
    const oom_mul = tsfg_rt_arena_alloc_span(h, core_rt.TAG_F64, 0x4000_0000, 1);
    try std.testing.expectEqual(@as(u64, 0), oom_mul.born_gen);
    try std.testing.expectEqual(TRAP_OOM, tsfg_rt_get_trap(h));

    // 7. Slot-capacity overflow -> TRAP_OOM (128B arena has 64 preallocated metadata slots)
    tsfg_rt_reset_call(h, 1000, 32);
    tsfg_rt_arena_reset(h);
    const slot_cap = eng.rt.arena.slotCapacity();
    for (0..slot_cap) |_| {
        const sp = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 0, 1);
        try std.testing.expect(sp.born_gen != 0);
    }
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));
    const oom_slot = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 0, 1);
    try std.testing.expectEqual(@as(u64, 0), oom_slot.born_gen);
    try std.testing.expectEqual(TRAP_OOM, tsfg_rt_get_trap(h));
}

test "S1 ValueArena exact active_marks stack: expired outer mark stays TRAP_SPAN_EXPIRED after 100 inner cycles while active outer mark remains valid" {
    const alloc = std.testing.allocator;
    const schema = "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 4096, 1, schema);
    defer eng.destroy();
    const h: ?*anyopaque = eng;

    tsfg_rt_reset_call(h, 1000, 32);
    const m_active_outer = tsfg_rt_arena_mark(h);
    const s_outer = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 4, 1);
    tsfg_rt_arena_span_set(h, s_outer, 0, TsfgVal.fromI32(1234));

    const m_branch = tsfg_rt_arena_mark(h);
    const s_branch = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 2, 1);
    tsfg_rt_arena_span_set(h, s_branch, 0, TsfgVal.fromI32(5678));
    const m_expired_outer = tsfg_rt_arena_mark(h);
    _ = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 2, 1);

    // Rewinding to m_branch permanently invalidates both m_branch and m_expired_outer.
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_arena_rewind(h, m_branch));
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));

    // Run 100 inner mark/alloc/rewind cycles (far beyond the old 32-entry FIFO buffer!).
    for (0..100) |cycle| {
        const m_inner = tsfg_rt_arena_mark(h);
        const s_inner = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 2, 1);
        try std.testing.expect(s_inner.born_gen != 0);
        tsfg_rt_arena_span_set(h, s_inner, 0, TsfgVal.fromI32(@intCast(cycle)));
        try std.testing.expectEqual(@as(i32, @intCast(cycle)), tsfg_rt_arena_span_get(h, s_inner, 0).asI32());
        try std.testing.expectEqual(TRAP_NONE, tsfg_rt_arena_rewind(h, m_inner));
    }
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));

    // Re-allocate beyond m_expired_outer's old offset/slot_count so geometry alone cannot distinguish it.
    _ = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 2, 1);
    _ = tsfg_rt_arena_alloc_span(h, core_rt.TAG_I32, 2, 1);

    // Expired marks MUST still deterministically trap TRAP_SPAN_EXPIRED after 100 inner cycles.
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_arena_rewind(h, m_expired_outer));
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_get_trap(h));

    tsfg_rt_reset_call(h, 1000, 32);
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_arena_rewind(h, m_branch));
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_get_trap(h));

    // The still-active outer mark and outer span remain completely valid!
    tsfg_rt_reset_call(h, 1000, 32);
    try std.testing.expectEqual(@as(i32, 1234), tsfg_rt_arena_span_get(h, s_outer, 0).asI32());
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_arena_rewind(h, m_active_outer));
    try std.testing.expectEqual(@as(usize, 0), tsfg_rt_arena_used_bytes(h));

    // Rewinding m_active_outer a second time MUST trap TRAP_SPAN_EXPIRED.
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_arena_rewind(h, m_active_outer));
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_get_trap(h));
}

test "S5 C-ABI tsfg_rt_span_is_mutable / span_get_unchecked / span_set_unchecked and TsfgHostApi tail" {
    const alloc = std.testing.allocator;
    const schema = "sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 4096, 1, schema);
    defer eng.destroy();
    const h: ?*anyopaque = eng;

    tsfg_rt_reset_call(h, 1000, 32);
    const arr = tsfg_rt_alloc_array(h, 4).?;
    _ = tsfg_rt_array_push(h, arr, TsfgVal.fromI32(10));
    const sp_ro = tsfg_rt_alloc_span(h, arr, 1, 3, 0).?;
    const sp_mut = tsfg_rt_alloc_span(h, arr, 1, 3, 1).?;

    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_span_is_mutable(h, sp_ro));
    try std.testing.expectEqual(@as(i32, 1), tsfg_rt_span_is_mutable(h, sp_mut));
    try std.testing.expectEqual(@as(i32, 0), rt.HOST_API_TABLE.span_is_mutable(h, sp_ro));
    try std.testing.expectEqual(@as(i32, 1), rt.HOST_API_TABLE.span_is_mutable(h, sp_mut));

    tsfg_rt_span_set_unchecked(h, sp_mut, 0, TsfgVal.fromI32(77));
    rt.HOST_API_TABLE.span_set_unchecked(h, sp_mut, 2, TsfgVal.fromI32(99));
    try std.testing.expectEqual(@as(i32, 77), tsfg_rt_span_get_unchecked(h, sp_ro, 0).asI32());
    try std.testing.expectEqual(@as(i32, 99), rt.HOST_API_TABLE.span_get_unchecked(h, sp_mut, 2).asI32());
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));

    // Released span traps TRAP_SPAN_EXPIRED on span_is_mutable.
    tsfg_rt_span_release(h, sp_ro);
    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_span_is_mutable(h, sp_ro));
    try std.testing.expectEqual(TRAP_SPAN_EXPIRED, tsfg_rt_get_trap(h));
    tsfg_rt_span_release(h, sp_mut);
}

test "E5 C-ABI tsfg_ecs_* dynamic world, change_tick, deterministic CommandBuffer replay & world digest" {
    const alloc = std.testing.allocator;
    const schema = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 4096, 2, schema);
    defer eng.destroy();
    const h: ?*anyopaque = eng;

    const c_ecs = rt.c_ecs;
    const pos_id_i = c_ecs.tsfg_ecs_register_component(h, "Pos", 8, 4);
    const tag_id_i = c_ecs.tsfg_ecs_register_component(h, "Tag", 4, 4);
    try std.testing.expectEqual(@as(i32, 0), pos_id_i);
    try std.testing.expectEqual(@as(i32, 1), tag_id_i);

    const t0 = c_ecs.tsfg_ecs_change_tick(h);
    var e0: c_ecs.TsfgResourceHandle = undefined;
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_spawn(h, 1, &e0));
    try std.testing.expect(c_ecs.tsfg_ecs_change_tick(h) > t0);
    try std.testing.expectEqual(@as(usize, 1), c_ecs.tsfg_ecs_live_count(h));

    const q = c_ecs.tsfg_ecs_cmd_queue_create(h, 4).?;
    defer c_ecs.tsfg_ecs_cmd_queue_destroy(h, q);

    const pos_bytes = [_]u8{ 0, 0, 0x80, 0x3f, 0, 0, 0x00, 0x40 }; // (1.0f, 2.0f)
    const tag_bytes = [_]u8{ 7, 0, 0, 0 };
    const comp_ids = [_]u32{0};
    const payloads = [_]?[*]const u8{&pos_bytes};
    const lens = [_]usize{8};

    var ph: c_ecs.TsfgResourceHandle = undefined;
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_cmd_spawn(q, 2, 0, 1, 0, 0, &comp_ids, &payloads, &lens, 1, &ph));
    try std.testing.expectEqual(@as(u32, 0), ph.generation);
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_cmd_add_component(q, 2, 0, 1, 0, 1, ph, 1, &tag_bytes, 4));
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_cmd_despawn(q, 1, 0, 1, 1, 0, e0));
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_cmd_despawn(q, 3, 0, 1, 2, 0, e0)); // duplicate stale despawn

    var stats: c_ecs.TsfgEcsCmdReplayStats = undefined;
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_cmd_replay(h, q, &stats));
    try std.testing.expectEqual(@as(u64, 4), stats.recorded);
    try std.testing.expectEqual(@as(u64, 1), stats.spawned);
    try std.testing.expectEqual(@as(u64, 1), stats.added_components);
    try std.testing.expectEqual(@as(u64, 1), stats.despawned);
    try std.testing.expectEqual(@as(u64, 1), stats.rejected_stale);
    try std.testing.expectEqual(@as(usize, 1), c_ecs.tsfg_ecs_live_count(h));

    var digest1: [32]u8 = undefined;
    var digest2: [32]u8 = undefined;
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_world_digest(h, &digest1));
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_world_digest(h, &digest2));
    try std.testing.expectEqualSlices(u8, &digest1, &digest2);
}

test "E1/E2 C-ABI scratch/vec/byte bridge, ABI v1 tail, exception-safe rewind, and zero GenGc" {
    const alloc = std.testing.allocator;
    const schema = "sha256:11223344556677889900aabbccddeeff11223344556677889900aabbccddeeff";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 16 * 1024, 1, schema);
    defer eng.destroy();
    const h: ?*anyopaque = eng;

    try std.testing.expectEqual(@as(u32, 1), tsfg_runtime_abi_version());
    try std.testing.expectEqual(@as(u32, 1), rt.HOST_API_TABLE.abi_version);
    tsfg_rt_reset_call(h, 100000, 64);

    const gc_before = rt.tsfg_rt_gc_alloc_count(h);
    const vec_math = core_rt.vec_math;
    const bc = core_rt.binary_codec;

    // 1. 1,000 iterations of nested scratch + vec + byte codec via HOST_API_TABLE -> zero GenGc allocs!
    for (0..1000) |iter| {
        const mk = rt.HOST_API_TABLE.scratch_mark_gen(h);
        const sh = rt.HOST_API_TABLE.scratch_alloc_span_h(h, core_rt.values.SCRATCH_ELEM_U8, 16, 1);
        try std.testing.expect(sh != 0);
        try std.testing.expectEqual(@as(u32, 16), rt.HOST_API_TABLE.scratch_span_len_h(h, sh));

        const span_v = TsfgVal{ .tag = core_rt.TAG_SCRATCH_SPAN, .payload = sh };
        var bw = TsfgVal.undef();
        rt.HOST_API_TABLE.byte_view_new(h, &span_v, 1, &bw);

        const f_iter: f32 = @floatFromInt(iter % 32);
        const v_args = [_]TsfgVal{
            TsfgVal.fromF32Bits(@bitCast(f_iter)),
            TsfgVal.fromF32Bits(@bitCast(@as(f32, 2.5))),
            TsfgVal.fromF32Bits(@bitCast(@as(f32, -1.25))),
            TsfgVal.fromF32Bits(@bitCast(@as(f32, 1.0))),
        };
        var v4 = TsfgVal.undef();
        rt.HOST_API_TABLE.vec_op(h, vec_math.VEC_OP_VEC4F, &v_args, 4, &v4);
        var vx = TsfgVal.undef();
        rt.HOST_API_TABLE.vec_field_get(h, vec_math.VEC_KIND_VEC4F, 0, &v4, &vx);

        var dummy = TsfgVal.undef();
        rt.HOST_API_TABLE.byte_op(h, bc.BYTE_OP_WRITE_F32_LE, &bw, &vx, &dummy);
        rt.HOST_API_TABLE.byte_view_release(h, &bw);

        var br = TsfgVal.undef();
        rt.HOST_API_TABLE.byte_view_new(h, &span_v, 0, &br);
        var read_back = TsfgVal.undef();
        rt.HOST_API_TABLE.byte_op(h, bc.BYTE_OP_READ_F32_LE, &br, &dummy, &read_back);
        rt.HOST_API_TABLE.byte_view_release(h, &br);
        try std.testing.expectEqual(@as(u32, @bitCast(vx.asF32())), @as(u32, @bitCast(read_back.asF32())));

        try std.testing.expectEqual(TRAP_NONE, rt.HOST_API_TABLE.scratch_rewind_gen(h, mk));
    }
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));
    try std.testing.expectEqual(gc_before, rt.tsfg_rt_gc_alloc_count(h));
    try std.testing.expectEqual(@as(usize, 0), tsfg_rt_arena_used_bytes(h));

    // 2. Exception-safe rewind: even when a managed exception is active (`has_exc = true`), scratch_rewind_gen rewinds cleanly!
    const mk_exc = rt.tsfg_rt_scratch_mark_gen(h);
    _ = rt.tsfg_rt_scratch_alloc_span_h(h, core_rt.values.SCRATCH_ELEM_I32, 64, 1);
    try std.testing.expect(tsfg_rt_arena_used_bytes(h) >= 256);
    rt.tsfg_rt_throw(h, TsfgVal.fromI32(999));
    try std.testing.expectEqual(@as(i32, 1), rt.tsfg_rt_has_exc(h));
    try std.testing.expectEqual(TRAP_NONE, rt.tsfg_rt_scratch_rewind_gen(h, mk_exc));
    try std.testing.expectEqual(@as(usize, 0), tsfg_rt_arena_used_bytes(h));
    try std.testing.expectEqual(@as(i32, 999), rt.tsfg_rt_take_exc(h).asI32());
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));

    // 3. C-ABI OOB ByteWriter MUST set TRAP_BOUNDS with ZERO partial writes and unchanged offset!
    const mk_oob = rt.tsfg_rt_scratch_mark_gen(h);
    const sh_oob = rt.tsfg_rt_scratch_alloc_span_h(h, core_rt.values.SCRATCH_ELEM_U8, 6, 1);
    const sent = TsfgVal.fromU32(0xAA);
    rt.tsfg_rt_scratch_span_set_h(h, sh_oob, 4, &sent);
    rt.tsfg_rt_scratch_span_set_h(h, sh_oob, 5, &sent);
    const sp_oob_val = TsfgVal{ .tag = core_rt.TAG_SCRATCH_SPAN, .payload = sh_oob };
    var bw_oob = TsfgVal.undef();
    rt.tsfg_rt_byte_view_new(h, &sp_oob_val, 1, &bw_oob);
    var out_d = TsfgVal.undef();
    const w1 = TsfgVal.fromU32(0x12345678);
    rt.tsfg_rt_byte_op(h, bc.BYTE_OP_WRITE_U32_LE, &bw_oob, &w1, &out_d);
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));
    // Only 2 bytes left -> writeU32LE traps TRAP_BOUNDS and leaves sentinel bytes 0xAA intact!
    const w2 = TsfgVal.fromU32(0x99887766);
    rt.tsfg_rt_byte_op(h, bc.BYTE_OP_WRITE_U32_LE, &bw_oob, &w2, &out_d);
    try std.testing.expectEqual(TRAP_BOUNDS, tsfg_rt_get_trap(h));
    // Clear trap to inspect sentinel bytes and offset
    tsfg_rt_reset_call(h, 100000, 64);
    var b4 = TsfgVal.undef();
    var b5 = TsfgVal.undef();
    var off_v = TsfgVal.undef();
    rt.tsfg_rt_scratch_span_get_h(h, sh_oob, 4, &b4);
    rt.tsfg_rt_scratch_span_get_h(h, sh_oob, 5, &b5);
    rt.tsfg_rt_byte_op(h, bc.BYTE_OP_OFFSET, &bw_oob, &out_d, &off_v);
    try std.testing.expectEqual(@as(u32, 0xAA), b4.asU32());
    try std.testing.expectEqual(@as(u32, 0xAA), b5.asU32());
    try std.testing.expectEqual(@as(u32, 4), off_v.asU32());
    rt.tsfg_rt_byte_view_release(h, &bw_oob);
    try std.testing.expectEqual(TRAP_NONE, rt.tsfg_rt_scratch_rewind_gen(h, mk_oob));
    try std.testing.expectEqual(@as(usize, 0), tsfg_rt_arena_used_bytes(h));
}

