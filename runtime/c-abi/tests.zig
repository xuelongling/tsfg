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

    var fid0: [32]u8 = @splat(0);
    fid0[0] = 1;
    var fid1: [32]u8 = @splat(0);
    fid1[0] = 2;

    const bytes = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(7)),
        .abi_hash = @as([32]u8, @splat(8)),
        .static_schema_hash = @as([32]u8, @splat(9)),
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
    var fid: [32]u8 = @splat(0);
    fid[0] = 9;
    const bc_bytes = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(3)),
        .abi_hash = @as([32]u8, @splat(4)),
        .static_schema_hash = @as([32]u8, @splat(5)),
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
    var shadow_slots: [5]TsfgVal align(8) = @splat(TsfgVal.undef());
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

test "RC2 #1 Regression: 100 consecutive dynamic hot callbacks inside active AOT call preserve max_depth with 0 TRAP_DEPTH" {
    const alloc = std.testing.allocator;
    const schema = "sha256:2222222222222222222222222222222222222222222222222222222222222222";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 4096, 1, schema);
    defer eng.destroy();
    const h: ?*anyopaque = eng;

    const DynCb = struct {
        fn inc(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            if (out) |o| o.* = TsfgVal.fromI32(x + 1);
            return 0;
        }
        fn trapper(eng_raw: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, _: ?*TsfgVal) callconv(.c) i32 {
            tsfg_rt_set_trap(eng_raw, TRAP_BOUNDS);
            return TRAP_BOUNDS;
        }
    };

    const dyn_id = rt.tsfg_rt_register_dynamic_hot_fn(h, &DynCb.inc);
    try std.testing.expect(dyn_id >= 0x1000_0000 and dyn_id != 0xFFFF_FFFF);
    const trap_dyn_id = rt.tsfg_rt_register_dynamic_hot_fn(h, &DynCb.trapper);
    try std.testing.expect(trap_dyn_id >= 0x1000_0000 and trap_dyn_id != 0xFFFF_FFFF);

    // Simulate direct C host -> AOT DLL call (`unified_call_depth == 0`) with active AOT frame (`cur_depth == 1`).
    tsfg_rt_reset_call(h, 100_000, 64);
    eng.aot.cur_depth = 1;
    defer eng.aot.cur_depth = 0;

    for (0..100) |i| {
        const args = [_]TsfgVal{TsfgVal.fromI32(@intCast(i))};
        var out_v = TsfgVal.undef();
        const rc = tsfg_rt_call_hot(h, dyn_id, null, &args, 1, &out_v);
        try std.testing.expectEqual(@as(i32, 0), rc);
        try std.testing.expectEqual(@as(i32, @intCast(i + 1)), out_v.asI32());
        try std.testing.expectEqual(@as(u32, 64), eng.aot.max_depth);
        try std.testing.expectEqual(@as(u32, 1), eng.aot.cur_depth);
        try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));
    }

    // Also verify trap inside nested dynamic hot callback is NOT wiped by reset_call and max_depth stays 64!
    var trap_out = TsfgVal.undef();
    const trc = tsfg_rt_call_hot(h, trap_dyn_id, null, null, 0, &trap_out);
    try std.testing.expectEqual(TRAP_BOUNDS, trc);
    try std.testing.expectEqual(TRAP_BOUNDS, tsfg_rt_get_trap(h));
    try std.testing.expectEqual(@as(u32, 64), eng.aot.max_depth);
    try std.testing.expectEqual(@as(u32, 1), eng.aot.cur_depth);
}

test "RC2 #2/#3/#4/#6/#10: Host FFI (VM+AOT), OP_CALL_HOST, module_call/find_export, fuel/trap/exc sync, profile JSON, lossy UTF-8" {
    const alloc = std.testing.allocator;
    const schema = "sha256:3333333333333333333333333333333333333333333333333333333333333333";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 16 * 1024, 1, schema);
    defer eng.destroy();
    const h: ?*anyopaque = eng;

    // 1. TsfgHostApi ABI v1 tail stability check (slot #97 at offset 784, slot #98 at offset 792, struct_size 824)
    try std.testing.expectEqual(@as(u32, 1), rt.HOST_API_TABLE.abi_version);
    try std.testing.expectEqual(@as(u32, 824), rt.HOST_API_TABLE.struct_size);
    try std.testing.expectEqual(@as(usize, 784), @offsetOf(rt.TsfgHostApi, "call_host_fn"));
    try std.testing.expectEqual(@as(usize, 792), @offsetOf(rt.TsfgHostApi, "scratch_write_op"));

    // 2. Host Native Import Registry (AOT + VM parity)
    const HostFns = struct {
        fn hostAdd(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const a = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            const b = if (argc >= 2 and args != null) args.?[1].asI32() else 0;
            if (out) |o| o.* = TsfgVal.fromI32(a + b);
            return 0;
        }
        fn hostThrow(eng_raw: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, _: ?*TsfgVal) callconv(.c) i32 {
            rt.tsfg_rt_throw(eng_raw, TsfgVal.fromI32(909));
            return 1;
        }
        fn hostReadScratch(eng_raw: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            if (argc < 1 or args == null or args.?[0].tag != core_rt.TAG_SCRATCH_SPAN) {
                tsfg_rt_set_trap(eng_raw, TRAP_INVALID_HANDLE);
                return TRAP_INVALID_HANDLE;
            }
            const sh = args.?[0].payload;
            const len = rt.tsfg_rt_scratch_span_len_h(eng_raw, sh);
            var sum: i32 = 0;
            for (0..len) |idx| {
                var elem = TsfgVal.undef();
                rt.tsfg_rt_scratch_span_get_h(eng_raw, sh, @intCast(idx), &elem);
                sum += elem.asI32();
            }
            if (out) |o| o.* = TsfgVal.fromI32(sum);
            return 0;
        }
        fn closureMul(_: ?*anyopaque, env_raw: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const factor: i32 = if (env_raw != null) @intCast(@as(i64, @bitCast(tsfg_rt_obj_get_scalar(env_raw, 0)))) else 1;
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            if (out) |o| o.* = TsfgVal.fromI32(x * factor);
            return 0;
        }
    };

    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_host_fn(h, "hostAdd", &HostFns.hostAdd));
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_host_fn(h, "hostThrow", &HostFns.hostThrow));
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_host_fn(h, "hostReadScratch", &HostFns.hostReadScratch));

    tsfg_rt_reset_call(h, 100_000, 64);
    const aot_args = [_]TsfgVal{ TsfgVal.fromI32(19), TsfgVal.fromI32(23) };
    var aot_out = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.HOST_API_TABLE.call_host_fn(h, "hostAdd", 7, &aot_args, 2, &aot_out));
    try std.testing.expectEqual(@as(i32, 42), aot_out.asI32());
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));

    // Unregistered host fn traps TRAP_INVALID_HANDLE
    try std.testing.expectEqual(TRAP_INVALID_HANDLE, rt.tsfg_rt_call_host_fn(h, "noSuchFn", 8, null, 0, &aot_out));
    try std.testing.expectEqual(TRAP_INVALID_HANDLE, tsfg_rt_get_trap(h));

    // 3. Build a v3 module testing:
    //    fn 0 (internal, not exported): helper
    //    fn 1 (exported "addViaHost"): OP_CALL_HOST "hostAdd"(r0, r1)
    //    fn 2 (exported "burnFuel"): loops r0 times burning loop fuel
    //    fn 3 (exported "divZero"): divides r0 / 0 -> TRAP_DIVIDE_ZERO
    //    fn 4 (exported "callClosure"): invokes closure r0 with arg r1
    //    fn 5 (exported "tryHostThrow"): try { hostThrow() } catch (e) { return e }
    //    fn 6 (exported "uncaughtThrow"): throw 777
    //    fn 7 (exported "scratchHost"): withScratch -> alloc u8[3] -> OP_CALL_HOST "hostReadScratch" -> rewind (0 GC!)
    //    fn 8 (exported "callMissingHost"): OP_CALL_HOST "missingFn" -> TRAP_INVALID_HANDLE
    const str_host_add = [_]u16{ 'h', 'o', 's', 't', 'A', 'd', 'd' };
    const str_host_throw = [_]u16{ 'h', 'o', 's', 't', 'T', 'h', 'r', 'o', 'w' };
    const str_host_scratch = [_]u16{ 'h', 'o', 's', 't', 'R', 'e', 'a', 'd', 'S', 'c', 'r', 'a', 't', 'c', 'h' };
    const str_missing = [_]u16{ 'm', 'i', 's', 's', 'i', 'n', 'g', 'F', 'n' };

    var fids: [9][32]u8 = undefined;
    for (&fids, 0..) |*f, idx| {
        f.* = @as([32]u8, @splat(0));
        f[0] = @intCast(idx + 1);
    }

    const bc_bytes = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x44)),
        .abi_hash = @as([32]u8, @splat(0x55)),
        .static_schema_hash = @as([32]u8, @splat(0x66)),
        .const_pool_str = &.{ &str_host_add, &str_host_throw, &str_host_scratch, &str_missing },
        .force_v3 = true,
        .functions = &.{
            .{
                .function_id = fids[0],
                .param_count = 0,
                .reg_count = 2,
                .is_exported = false,
                .name = "internalOnly",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 0, .imm32 = 1 },
                    .{ .op = .ret, .a = 0 },
                },
            },
            .{
                .function_id = fids[1],
                .param_count = 2,
                .reg_count = 4,
                .is_exported = true,
                .name = "addViaHost",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .call_host, .dst = 2, .a = 0, .b = 2, .imm32 = 0 },
                    .{ .op = .ret, .a = 2 },
                },
            },
            .{
                .function_id = fids[2],
                .param_count = 1,
                .reg_count = 5,
                .is_exported = true,
                .name = "burnFuel",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 }, // pc 0
                    .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, // pc 1: i = 0
                    .{ .op = .const_i32, .dst = 2, .imm32 = 1 }, // pc 2: one = 1
                    .{ .op = .fuel, .a = 2 }, // pc 3: loop header
                    .{ .op = .lt_i32, .dst = 3, .a = 1, .b = 0 }, // pc 4: i < n
                    .{ .op = .bool_not, .dst = 4, .a = 3 }, // pc 5
                    .{ .op = .cond_br, .a = 4, .imm32 = 9 }, // pc 6: exit
                    .{ .op = .add_i32, .dst = 1, .a = 1, .b = 2 }, // pc 7: i++
                    .{ .op = .br, .imm32 = 3 }, // pc 8: backedge
                    .{ .op = .ret, .a = 1 }, // pc 9
                },
            },
            .{
                .function_id = fids[3],
                .param_count = 1,
                .reg_count = 3,
                .is_exported = true,
                .name = "divZero",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 0 },
                    .{ .op = .div_i32, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
            .{
                .function_id = fids[4],
                .param_count = 2,
                .reg_count = 4,
                .is_exported = true,
                .name = "callClosure",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .call_indirect, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
            .{
                .function_id = fids[5],
                .param_count = 0,
                .reg_count = 3,
                .is_exported = true,
                .name = "tryHostThrow",
                .handlers = &.{.{ .try_start = 1, .try_end = 2, .handler_pc = 3, .is_finally = false }},
                .ops = &.{
                    .{ .op = .fuel, .a = 1 }, // pc 0
                    .{ .op = .call_host, .dst = 0, .a = 0, .b = 0, .imm32 = 1 }, // pc 1
                    .{ .op = .ret, .a = 0 }, // pc 2
                    .{ .op = .catch_take, .dst = 1 }, // pc 3
                    .{ .op = .ret, .a = 1 }, // pc 4
                },
            },
            .{
                .function_id = fids[6],
                .param_count = 0,
                .reg_count = 2,
                .is_exported = true,
                .name = "uncaughtThrow",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 0, .imm32 = 777 },
                    .{ .op = .throw_exc, .a = 0 },
                },
            },
            .{
                .function_id = fids[7],
                .param_count = 0,
                .reg_count = 8,
                .is_exported = true,
                .name = "scratchHost",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .scratch_mark, .dst = 0 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 3 },
                    .{ .op = .scratch_alloc_span, .dst = 2, .a = 1, .b = core_rt.values.SCRATCH_ELEM_U8, .imm32 = 1 },
                    .{ .op = .const_i32, .dst = 3, .imm32 = 0 },
                    .{ .op = .const_i32, .dst = 4, .imm32 = 10 },
                    .{ .op = .scratch_span_set, .a = 2, .b = 3, .dst = 4 },
                    .{ .op = .const_i32, .dst = 3, .imm32 = 1 },
                    .{ .op = .const_i32, .dst = 4, .imm32 = 20 },
                    .{ .op = .scratch_span_set, .a = 2, .b = 3, .dst = 4 },
                    .{ .op = .const_i32, .dst = 3, .imm32 = 2 },
                    .{ .op = .const_i32, .dst = 4, .imm32 = 30 },
                    .{ .op = .scratch_span_set, .a = 2, .b = 3, .dst = 4 },
                    .{ .op = .call_host, .dst = 5, .a = 2, .b = 1, .imm32 = 2 },
                    .{ .op = .scratch_rewind, .a = 0 },
                    .{ .op = .ret, .a = 5 },
                },
            },
            .{
                .function_id = fids[8],
                .param_count = 0,
                .reg_count = 2,
                .is_exported = true,
                .name = "callMissingHost",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .call_host, .dst = 0, .a = 0, .b = 0, .imm32 = 3 },
                    .{ .op = .ret, .a = 0 },
                },
            },
        },
    });
    defer alloc.free(bc_bytes);

    rt.tsfg_engine_enable_profiling(h, 1);
    const mod = tsfg_engine_load_module(h, bc_bytes.ptr, bc_bytes.len).?;
    defer tsfg_engine_unload_module(h, mod);

    // tsfg_module_find_export: finds exported, rejects non-exported & missing
    var found_idx: u32 = 999;
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_find_export(mod, "addViaHost", &found_idx));
    try std.testing.expectEqual(@as(u32, 1), found_idx);
    try std.testing.expectEqual(@as(i32, -2), rt.tsfg_module_find_export(mod, "internalOnly", &found_idx));
    try std.testing.expectEqual(@as(i32, -2), rt.tsfg_module_find_export(mod, "doesNotExist", &found_idx));

    // tsfg_module_call -> OP_CALL_HOST "hostAdd"
    tsfg_rt_reset_call(h, 100_000, 64);
    var vm_out = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod, "addViaHost", &aot_args, 2, &vm_out));
    try std.testing.expectEqual(@as(i32, 42), vm_out.asI32());
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));

    // #3: Custom fuel > 4097 (10,000 iterations) succeeds in BOTH tsfg_module_eval_i32 & tsfg_module_call!
    tsfg_rt_reset_call(h, 25_000, 64);
    var loop_i32: i32 = 0;
    try std.testing.expectEqual(@as(i32, 0), tsfg_module_eval_i32(mod, 2, 10_000, 0, &loop_i32));
    try std.testing.expectEqual(@as(i32, 10_000), loop_i32);
    try std.testing.expect(tsfg_rt_get_fuel(h) < 15_000 and tsfg_rt_get_fuel(h) > 14_000);

    // Fuel exhaustion propagates exact TRAP_FUEL!
    tsfg_rt_reset_call(h, 5, 64);
    try std.testing.expectEqual(@as(i32, 2), tsfg_module_eval_i32(mod, 2, 100, 0, &loop_i32));
    try std.testing.expectEqual(TRAP_FUEL, tsfg_rt_get_trap(h));

    // Divide-by-zero propagates exact TRAP_DIVIDE_ZERO!
    tsfg_rt_reset_call(h, 1000, 64);
    const dz_args = [_]TsfgVal{TsfgVal.fromI32(10)};
    try std.testing.expectEqual(@as(i32, 2), rt.tsfg_module_call(mod, "divZero", &dz_args, 1, &vm_out));
    try std.testing.expectEqual(TRAP_DIVIDE_ZERO, tsfg_rt_get_trap(h));

    // Unregistered OP_CALL_HOST propagates TRAP_INVALID_HANDLE!
    tsfg_rt_reset_call(h, 1000, 64);
    try std.testing.expectEqual(@as(i32, 2), rt.tsfg_module_call(mod, "callMissingHost", null, 0, &vm_out));
    try std.testing.expectEqual(TRAP_INVALID_HANDLE, tsfg_rt_get_trap(h));

    // Try/catch in VM catches exception thrown by host FFI callback!
    tsfg_rt_reset_call(h, 1000, 64);
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod, "tryHostThrow", null, 0, &vm_out));
    try std.testing.expectEqual(@as(i32, 909), vm_out.asI32());
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_has_exc(h));

    // Uncaught VM exception propagates to tsfg_rt_has_exc / tsfg_rt_take_exc!
    tsfg_rt_reset_call(h, 1000, 64);
    try std.testing.expectEqual(@as(i32, 1), rt.tsfg_module_call(mod, "uncaughtThrow", null, 0, &vm_out));
    try std.testing.expectEqual(@as(i32, 1), rt.tsfg_rt_has_exc(h));
    try std.testing.expectEqual(@as(i32, 777), rt.tsfg_rt_take_exc(h).asI32());

    // #4: VM persistent module invokes closures from BOTH register_hot_native AND register_dynamic_hot_fn!
    tsfg_rt_reset_call(h, 100_000, 64);
    const env_obj = tsfg_rt_alloc_obj(h, 1, 1, 0).?;
    tsfg_rt_obj_set_scalar(env_obj, 0, 7);
    try std.testing.expectEqual(@as(i32, 0), tsfg_rt_register_hot_native(h, 500, &HostFns.closureMul));
    const cl_hot = rt.tsfg_rt_alloc_closure(h, 500, env_obj).?;
    const cl_hot_args = [_]TsfgVal{
        TsfgVal.fromManaged(core_rt.TAG_CLOSURE, @ptrCast(@alignCast(cl_hot))),
        TsfgVal.fromI32(6),
    };
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod, "callClosure", &cl_hot_args, 2, &vm_out));
    try std.testing.expectEqual(@as(i32, 42), vm_out.asI32());

    const dyn_mul_id = rt.tsfg_rt_register_dynamic_hot_fn(h, &HostFns.closureMul);
    const cl_dyn = rt.tsfg_rt_alloc_closure(h, dyn_mul_id, env_obj).?;
    const cl_dyn_args = [_]TsfgVal{
        TsfgVal.fromManaged(core_rt.TAG_CLOSURE, @ptrCast(@alignCast(cl_dyn))),
        TsfgVal.fromI32(9),
    };
    for (0..100) |_| {
        try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod, "callClosure", &cl_dyn_args, 2, &vm_out));
        try std.testing.expectEqual(@as(i32, 63), vm_out.asI32());
        try std.testing.expectEqual(@as(u32, 64), eng.aot.max_depth);
    }

    // #9 parity in VM: ScratchSpan<u8> passed through OP_CALL_HOST with 0 GC allocs!
    tsfg_rt_reset_call(h, 100_000, 64);
    const gc_before_scratch = rt.tsfg_rt_gc_alloc_count(h);
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod, "scratchHost", null, 0, &vm_out));
    try std.testing.expectEqual(@as(i32, 60), vm_out.asI32());
    try std.testing.expectEqual(gc_before_scratch, rt.tsfg_rt_gc_alloc_count(h));
    try std.testing.expectEqual(@as(usize, 0), tsfg_rt_arena_used_bytes(h));

    // Unregister host fn cleanly
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_host_fn(h, "hostAdd", null));
    tsfg_rt_reset_call(h, 1000, 64);
    try std.testing.expectEqual(@as(i32, 2), rt.tsfg_module_call(mod, "addViaHost", &aot_args, 2, &vm_out));
    try std.testing.expectEqual(TRAP_INVALID_HANDLE, tsfg_rt_get_trap(h));

    // 4. #6: tsfg_engine_export_profile_json + tsfg_engine_free_buffer
    tsfg_rt_gc_safepoint(h);
    var json_ptr: ?[*]u8 = null;
    var json_len: usize = 0;
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_engine_export_profile_json(h, &json_ptr, &json_len));
    try std.testing.expect(json_ptr != null and json_len > 0);
    try std.testing.expectEqual(@as(u8, 0), json_ptr.?[json_len]);
    const json_slice = json_ptr.?[0..json_len];
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_slice, .{});
    defer parsed.deinit();
    const events = parsed.value.object.get("traceEvents").?.array.items;
    try std.testing.expect(events.len >= 2);
    try std.testing.expect(std.mem.indexOf(u8, json_slice, "\"vm_call\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_slice, "\"gc_minor\"") != null);
    rt.tsfg_engine_free_buffer(h, json_ptr, json_len);

    // 5. #10: tsfg_rt_string_copy_utf8_lossy — zero GC allocs, non-trapping, lone surrogates -> U+FFFD
    tsfg_rt_reset_call(h, 1000, 64);
    const u16_surr = [_]u16{ 'A', 0xD800, 'B', 0xDC00, 'C' };
    const surr_str = tsfg_rt_alloc_string_u16(h, &u16_surr, u16_surr.len).?;
    const gc_before_lossy = rt.tsfg_rt_gc_alloc_count(h);

    const needed = rt.tsfg_rt_string_copy_utf8_lossy(surr_str, null, 0);
    try std.testing.expectEqual(@as(usize, 9), needed);

    var full_buf: [16]u8 = @splat(0xCC);
    const written = rt.tsfg_rt_string_copy_utf8_lossy(surr_str, &full_buf, full_buf.len);
    try std.testing.expectEqual(@as(usize, 9), written);
    const expected_utf8 = [_]u8{ 'A', 0xEF, 0xBF, 0xBD, 'B', 0xEF, 0xBF, 0xBD, 'C' };
    try std.testing.expectEqualSlices(u8, &expected_utf8, full_buf[0..9]);
    try std.testing.expectEqual(@as(u8, 0), full_buf[9]);

    // Truncated buffer does not overrun and still returns total needed bytes
    var trunc_buf: [4]u8 = @splat(0xDD);
    try std.testing.expectEqual(@as(usize, 9), rt.tsfg_rt_string_copy_utf8_lossy(surr_str, &trunc_buf, 3));
    try std.testing.expectEqualSlices(u8, &.{ 'A', 0xEF, 0xBF }, trunc_buf[0..3]);
    try std.testing.expectEqual(@as(u8, 0xDD), trunc_buf[3]);

    // Zero GC allocations and TRAP_NONE!
    try std.testing.expectEqual(gc_before_lossy, rt.tsfg_rt_gc_alloc_count(h));
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));
}

test "RC3 P0+P1: get_host_api, user_data, alloc_string_utf8, trap_info, format_exc, scratch_bytes, scratch_write_op, byte_writer utf8/reset, auto-init, reentrant budget" {
    const alloc = std.testing.allocator;
    const schema = "sha256:4444444444444444444444444444444444444444444444444444444444444444";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 32 * 1024, 1, schema);
    defer eng.destroy();
    const h: ?*anyopaque = eng;

    // 1. tsfg_runtime_get_host_api
    const api = rt.tsfg_runtime_get_host_api();
    try std.testing.expectEqual(@as(u32, 1), api.abi_version);
    try std.testing.expectEqual(@as(u32, 824), api.struct_size);
    try std.testing.expectEqual(&rt.HOST_API_TABLE, api);

    // 2. Engine user_data
    var sentinel: u64 = 0xCAFE_BABE;
    try std.testing.expectEqual(@as(?*anyopaque, null), rt.tsfg_engine_get_user_data(h));
    rt.tsfg_engine_set_user_data(h, &sentinel);
    try std.testing.expectEqual(@as(?*anyopaque, &sentinel), rt.tsfg_engine_get_user_data(h));

    // 3. Symmetric UTF-8 string alloc + lossy copy roundtrip (ASCII + CJK + Emoji)
    const utf8_in = "你好🚀Dong";
    const s_obj = rt.tsfg_rt_alloc_string_utf8(h, utf8_in.ptr, @intCast(utf8_in.len)).?;
    try std.testing.expectEqual(@as(u32, 8), tsfg_rt_string_len(s_obj)); // 2 CJK + 2 UTF-16 surrogates + 4 ASCII
    var s_out: [32]u8 = @splat(0);
    const s_len = rt.tsfg_rt_string_copy_utf8_lossy(s_obj, &s_out, s_out.len);
    try std.testing.expectEqual(utf8_in.len, s_len);
    try std.testing.expectEqualSlices(u8, utf8_in, s_out[0..s_len]);

    // 4. Trap code names
    try std.testing.expectEqualStrings("none", std.mem.span(rt.tsfg_trap_code_name(TRAP_NONE)));
    try std.testing.expectEqualStrings("r01-t-fuel", std.mem.span(rt.tsfg_trap_code_name(TRAP_FUEL)));
    try std.testing.expectEqualStrings("r01-t-bounds", std.mem.span(rt.tsfg_trap_code_name(TRAP_BOUNDS)));
    try std.testing.expectEqualStrings("unknown-trap", std.mem.span(rt.tsfg_trap_code_name(999)));

    // 5. Exception formatting (Error object, string, primitive; zero GC allocs)
    const err_obj = tsfg_rt_alloc_obj(h, 1, 0, 2).?;
    const err_name = rt.tsfg_rt_alloc_string_utf8(h, "TypeError", 9).?;
    const err_msg = rt.tsfg_rt_alloc_string_utf8(h, "bad input", 9).?;
    rt.tsfg_rt_obj_set_ref(h, err_obj, 0, err_name);
    rt.tsfg_rt_obj_set_ref(h, err_obj, 1, err_msg);

    const gc_before_fmt = rt.tsfg_rt_gc_alloc_count(h);
    var fmt_buf: [64]u8 = @splat(0);
    const err_val = TsfgVal{ .tag = core_rt.TAG_REF, .payload = @intFromPtr(err_obj) };
    const need_err = rt.tsfg_rt_format_exception_utf8(h, err_val, null, 0);
    try std.testing.expectEqual(@as(usize, 20), need_err);
    const got_err = rt.tsfg_rt_format_exception_utf8(h, err_val, &fmt_buf, fmt_buf.len);
    try std.testing.expectEqual(@as(usize, 20), got_err);
    try std.testing.expectEqualStrings("TypeError: bad input", fmt_buf[0..got_err]);
    try std.testing.expectEqual(@as(u8, 0), fmt_buf[got_err]);

    const got_num = rt.tsfg_rt_format_exception_utf8(h, TsfgVal.fromI32(-42), &fmt_buf, fmt_buf.len);
    try std.testing.expectEqualStrings("-42", fmt_buf[0..got_num]);
    try std.testing.expectEqual(gc_before_fmt, rt.tsfg_rt_gc_alloc_count(h));

    // 6. Array u8 fast bulk copy & byte_array_data
    const arr = tsfg_rt_alloc_array(h, 0).?;
    _ = tsfg_rt_array_push(h, arr, TsfgVal.fromU32(0x11));
    _ = tsfg_rt_array_push(h, arr, TsfgVal.fromU32(0x22));
    _ = tsfg_rt_array_push(h, arr, TsfgVal.fromU32(0xAB));
    var ba_len: u32 = 99;
    try std.testing.expectEqual(@as(?[*]const u8, null), rt.tsfg_rt_byte_array_data(arr, &ba_len));
    try std.testing.expectEqual(@as(u32, 0), ba_len);
    var copy_buf: [8]u8 = @splat(0);
    try std.testing.expectEqual(@as(usize, 3), rt.tsfg_rt_array_copy_u8(arr, &copy_buf, copy_buf.len));
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0xAB }, copy_buf[0..3]);

    // 7. Zero-copy ScratchSpan<u8> bytes + scratch_write_op + ByteWriter writeUtf8/reset (0 GC allocs!)
    const gc_before_scratch = rt.tsfg_rt_gc_alloc_count(h);
    const mark = rt.tsfg_rt_scratch_mark_gen(h);
    const sh = rt.tsfg_rt_scratch_alloc_span_h(h, core_rt.values.SCRATCH_ELEM_U8, 32, 1);

    const v_u8 = TsfgVal.fromU32(0x7F);
    const v_u32 = TsfgVal.fromU32(0x12345678);
    const v_str = TsfgVal{ .tag = core_rt.TAG_STRING, .payload = @intFromPtr(s_obj) };
    const off1 = rt.tsfg_rt_scratch_write_op(h, core_rt.binary_codec.SCRATCH_WRITE_OP_U8, sh, 0, &v_u8);
    try std.testing.expectEqual(@as(u32, 1), off1);
    const off2 = rt.tsfg_rt_scratch_write_op(h, core_rt.binary_codec.SCRATCH_WRITE_OP_U32_LE, sh, off1, &v_u32);
    try std.testing.expectEqual(@as(u32, 5), off2);
    const ulen = rt.tsfg_rt_scratch_write_op(h, core_rt.binary_codec.SCRATCH_WRITE_OP_UTF8, sh, off2, &v_str);
    try std.testing.expectEqual(@as(u32, @intCast(utf8_in.len)), ulen);

    var span_len: u32 = 0;
    const raw_ptr = rt.tsfg_rt_scratch_span_bytes(h, sh, &span_len).?;
    try std.testing.expectEqual(@as(u32, 32), span_len);
    try std.testing.expectEqual(@as(u8, 0x7F), raw_ptr[0]);
    try std.testing.expectEqual(@as(u32, 0x12345678), std.mem.readInt(u32, raw_ptr[1..5], .little));
    try std.testing.expectEqualSlices(u8, utf8_in, raw_ptr[5 .. 5 + utf8_in.len]);

    // ByteWriter WRITE_UTF8 + RESET on same ScratchSpan<u8>
    const span_val = TsfgVal{ .tag = core_rt.TAG_SCRATCH_SPAN, .payload = sh };
    var bw_val = TsfgVal.undef();
    rt.tsfg_rt_byte_view_new(h, &span_val, 1, &bw_val);
    var bw_out = TsfgVal.undef();
    rt.tsfg_rt_byte_op(h, core_rt.binary_codec.BYTE_OP_WRITE_UTF8, &bw_val, &v_str, &bw_out);
    try std.testing.expectEqual(@as(u32, @intCast(utf8_in.len)), bw_out.asU32());
    try std.testing.expectEqualSlices(u8, utf8_in, raw_ptr[0..utf8_in.len]);
    rt.tsfg_rt_byte_op(h, core_rt.binary_codec.BYTE_OP_RESET, &bw_val, null, &bw_out);
    rt.tsfg_rt_byte_op(h, core_rt.binary_codec.BYTE_OP_OFFSET, &bw_val, null, &bw_out);
    try std.testing.expectEqual(@as(u32, 0), bw_out.asU32());
    rt.tsfg_rt_byte_view_release(h, &bw_val);

    try std.testing.expectEqual(TRAP_NONE, rt.tsfg_rt_scratch_rewind_gen(h, mark));
    // Expired handle MUST return NULL from scratch_span_bytes without trapping!
    try std.testing.expectEqual(@as(?[*]const u8, null), rt.tsfg_rt_scratch_span_bytes(h, sh, &span_len));
    try std.testing.expectEqual(@as(u32, 0), span_len);
    try std.testing.expectEqual(TRAP_NONE, tsfg_rt_get_trap(h));
    try std.testing.expectEqual(gc_before_scratch, rt.tsfg_rt_gc_alloc_count(h));

    // 8. Auto-init (`TSFG_LOAD_AUTO_INIT`), idempotent `tsfg_module_run_init`, `set_call_budget`, & `TsfgTrapInfo`
    const bc_bytes = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x51)),
        .abi_hash = @as([32]u8, @splat(0x52)),
        .static_schema_hash = @as([32]u8, @splat(0x53)),
        .code_version = 1,
        .global_count = 1,
        .force_v3 = true,
        .functions = &.{
            .{
                .function_id = @as([32]u8, @splat(0x61)),
                .param_count = 0,
                .reg_count = 2,
                .is_exported = false,
                .name = "$moduleInit",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 0, .imm32 = 777 },
                    .{ .op = .global_set, .a = 0, .imm32 = 0 },
                    .{ .op = .ret, .a = 0xFFFF },
                },
            },
            .{
                .function_id = @as([32]u8, @splat(0x62)),
                .param_count = 0,
                .reg_count = 2,
                .is_exported = true,
                .name = "getGlobal",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .global_get, .dst = 0, .imm32 = 0 },
                    .{ .op = .ret, .a = 0 },
                },
            },
            .{
                .function_id = @as([32]u8, @splat(0x63)),
                .param_count = 0,
                .reg_count = 3,
                .is_exported = true,
                .name = "trapDivZero",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 0, .imm32 = 10 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 0 },
                    .{ .op = .div_i32, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
    defer alloc.free(bc_bytes);

    rt.tsfg_engine_set_call_budget(h, 50_000, 32);
    const mod = rt.tsfg_engine_load_module_ex(h, bc_bytes.ptr, bc_bytes.len, core_rt.TSFG_LOAD_AUTO_INIT).?;
    defer rt.tsfg_engine_unload_module(h, mod);

    // Calling run_init again is a no-op (idempotent)
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_run_init(h, mod));

    // Call without manual tsfg_rt_reset_call!
    var out_v = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod, "getGlobal", null, 0, &out_v));
    try std.testing.expectEqual(@as(i32, 777), out_v.asI32());

    // Trigger trap and inspect TsfgTrapInfo (exact code, pc, trap_name, function_name, message)
    try std.testing.expectEqual(@as(i32, 2), rt.tsfg_module_call(mod, "trapDivZero", null, 0, &out_v));
    var tinfo = core_rt.TsfgTrapInfo{};
    try std.testing.expect(rt.tsfg_engine_get_last_trap_info(h, &tinfo));
    try std.testing.expectEqual(TRAP_DIVIDE_ZERO, tinfo.trap_code);
    try std.testing.expectEqual(@as(u32, 3), tinfo.pc);
    try std.testing.expectEqualStrings("r01-t-divide-zero", std.mem.span(tinfo.trap_name.?));
    try std.testing.expectEqualStrings("trapDivZero", std.mem.span(tinfo.function_name.?));
    const msg_cstr: [*:0]const u8 = @ptrCast(&tinfo.message[0]);
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(msg_cstr), "trapDivZero") != null);

    // Next top-level call automatically resets trap state and succeeds!
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod, "getGlobal", null, 0, &out_v));
    try std.testing.expectEqual(@as(i32, 777), out_v.asI32());
    try std.testing.expect(!rt.tsfg_engine_get_last_trap_info(h, &tinfo));
}

const TestLogCapture = struct {
    count: u32 = 0,
    last_level: i32 = -1,
    last_len: usize = 0,
    last_buf: [256]u8 = @splat(0),

    fn onLog(
        _: ?*anyopaque,
        level: i32,
        msg_utf8: [*]const u8,
        byte_len: u32,
        user_data: ?*anyopaque,
    ) callconv(.c) void {
        const self: *TestLogCapture = @ptrCast(@alignCast(user_data.?));
        self.count += 1;
        self.last_level = level;
        const n = @min(@as(usize, byte_len), self.last_buf.len);
        if (n > 0) @memcpy(self.last_buf[0..n], msg_utf8[0..n]);
        self.last_len = n;
    }
};

test "P2 1.3: TSFGDBG1 line tables, multi-frame VM backtrace, log callback, and engine stats" {
    const alloc = std.testing.allocator;
    const h = rt.tsfg_engine_create(4 * 1024 * 1024, 65536, 1).?;
    defer rt.tsfg_engine_destroy(h);

    // 1. Initial engine stats snapshot
    var stats0 = core_rt.TsfgEngineStats{};
    try std.testing.expect(rt.tsfg_engine_get_stats(h, &stats0));
    try std.testing.expectEqual(@as(u32, 0), stats0.loaded_module_count);
    try std.testing.expectEqual(@as(u64, 0), stats0.total_fuel_consumed);

    // 2. Encode v3 module WITH trailing TSFGDBG1 debug line table & 2-frame call chain (`outer` -> `inner`)
    const msg_u16 = [_]u16{ 'h', 'e', 'l', 'l', 'o', '-', 'l', 'o', 'g' };
    const bc_dbg = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x71)),
        .abi_hash = @as([32]u8, @splat(0x72)),
        .static_schema_hash = @as([32]u8, @splat(0x73)),
        .code_version = 1,
        .const_pool_str = &.{&msg_u16},
        .debug_files = &.{"src/diag_demo.ts"},
        .force_v3 = true,
        .functions = &.{
            .{
                .function_id = @as([32]u8, @splat(0x81)),
                .param_count = 2,
                .reg_count = 4,
                .is_exported = false,
                .name = "inner",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_str, .dst = 2, .imm32 = 0 },
                    .{ .op = .console_log, .a = 2, .imm32 = 1 }, // warn
                    .{ .op = .div_i32, .dst = 3, .a = 0, .b = 1 }, // PC 3 -> line 12, col 10
                    .{ .op = .ret, .a = 3 },
                },
                .debug_lines = &.{
                    .{ .pc = 0, .file_id = 0, .line = 10, .column = 1 },
                    .{ .pc = 2, .file_id = 0, .line = 11, .column = 3 },
                    .{ .pc = 3, .file_id = 0, .line = 12, .column = 10 },
                },
            },
            .{
                .function_id = @as([32]u8, @splat(0x82)),
                .param_count = 1,
                .reg_count = 4,
                .is_exported = true,
                .name = "outer",
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .mov, .dst = 1, .a = 0 },
                    .{ .op = .const_i32, .dst = 2, .imm32 = 0 },
                    .{ .op = .call_direct, .dst = 3, .a = 1, .b = 2, .imm32 = 0 }, // PC 3 -> line 25, col 10
                    .{ .op = .ret, .a = 3 },
                },
                .debug_lines = &.{
                    .{ .pc = 0, .file_id = 0, .line = 24, .column = 1 },
                    .{ .pc = 3, .file_id = 0, .line = 25, .column = 10 },
                },
            },
        },
    });
    defer alloc.free(bc_dbg);

    // Register log callback and load module
    var cap = TestLogCapture{};
    rt.tsfg_engine_set_log_callback(h, &TestLogCapture.onLog, &cap);

    const mod = rt.tsfg_engine_load_module(h, bc_dbg.ptr, bc_dbg.len).?;
    defer rt.tsfg_engine_unload_module(h, mod);

    var stats1 = core_rt.TsfgEngineStats{};
    try std.testing.expect(rt.tsfg_engine_get_stats(h, &stats1));
    try std.testing.expectEqual(@as(u32, 1), stats1.loaded_module_count);

    // Call outer(42) -> logs "hello-log" at level 1 (warn), then traps div-by-zero in inner!
    const arg0 = TsfgVal.fromI32(42);
    var out_v = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 2), rt.tsfg_module_call(mod, "outer", @ptrCast(&arg0), 1, &out_v));

    // Verify log callback captured VM console.warn output
    try std.testing.expectEqual(@as(u32, 1), cap.count);
    try std.testing.expectEqual(@as(i32, 1), cap.last_level);
    try std.testing.expectEqualStrings("hello-log", cap.last_buf[0..cap.last_len]);

    // Verify AOT/C-ABI tsfg_rt_console_write also routes through the same callback
    rt.tsfg_rt_reset_call(h, 10_000, 32);
    const s_obj = rt.tsfg_rt_alloc_string_utf8(h, "aot-msg".ptr, 7);
    rt.tsfg_rt_console_write(h, s_obj, 2);
    try std.testing.expectEqual(@as(u32, 2), cap.count);
    try std.testing.expectEqual(@as(i32, 2), cap.last_level);
    try std.testing.expectEqualStrings("aot-msg", cap.last_buf[0..cap.last_len]);

    // Re-trigger trap and verify TsfgTrapInfo has real file, line, column, and 2-frame backtrace
    try std.testing.expectEqual(@as(i32, 2), rt.tsfg_module_call(mod, "outer", @ptrCast(&arg0), 1, &out_v));
    var tinfo = core_rt.TsfgTrapInfo{};
    try std.testing.expect(rt.tsfg_engine_get_last_trap_info(h, &tinfo));
    try std.testing.expectEqual(TRAP_DIVIDE_ZERO, tinfo.trap_code);
    try std.testing.expectEqual(@as(u32, 12), tinfo.line);
    try std.testing.expectEqual(@as(u32, 10), tinfo.column);
    try std.testing.expectEqualStrings("src/diag_demo.ts", std.mem.span(tinfo.file.?));
    try std.testing.expectEqualStrings("inner", std.mem.span(tinfo.function_name.?));
    try std.testing.expectEqual(@as(u32, 2), tinfo.frame_count);
    try std.testing.expectEqualStrings("inner", std.mem.span(tinfo.frames[0].function_name.?));
    try std.testing.expectEqualStrings("src/diag_demo.ts", std.mem.span(tinfo.frames[0].file.?));
    try std.testing.expectEqual(@as(u32, 12), tinfo.frames[0].line);
    try std.testing.expectEqual(@as(u32, 10), tinfo.frames[0].column);
    try std.testing.expectEqual(@as(u32, 3), tinfo.frames[0].pc);
    try std.testing.expectEqualStrings("outer", std.mem.span(tinfo.frames[1].function_name.?));
    try std.testing.expectEqualStrings("src/diag_demo.ts", std.mem.span(tinfo.frames[1].file.?));
    try std.testing.expectEqual(@as(u32, 25), tinfo.frames[1].line);
    try std.testing.expectEqual(@as(u32, 10), tinfo.frames[1].column);
    try std.testing.expectEqual(@as(u32, 3), tinfo.frames[1].pc);

    // Verify stats reflect allocations, heap bytes, and fuel consumed
    var stats2 = core_rt.TsfgEngineStats{};
    try std.testing.expect(rt.tsfg_engine_get_stats(h, &stats2));
    try std.testing.expect(stats2.gc_alloc_count > 0);
    try std.testing.expect(stats2.gc_heap_bytes > 0);
    try std.testing.expect(stats2.total_fuel_consumed >= 4);
}

test "Phase 2.2: packed Array<u8> zero-copy byte_array_data, Span/ByteWriter fast-path, GC survival, and >=10x memory footprint reduction" {
    const alloc = std.testing.allocator;
    const schema = "sha256:6666666666666666666666666666666666666666666666666666666666666666";
    const eng = try TsfgEngine.create(alloc, 16 * 1024 * 1024, 64 * 1024, 1, schema);
    defer eng.destroy();
    const h: ?*anyopaque = eng;

    // 1. Empty packed Array<u8> returns non-null sentinel pointer with len 0
    const empty_ba = rt.tsfg_rt_alloc_byte_array(h, 0).?;
    var len_out: u32 = 123;
    const empty_ptr = rt.tsfg_rt_byte_array_data(empty_ba, &len_out);
    try std.testing.expect(empty_ptr != null);
    try std.testing.expectEqual(@as(u32, 0), len_out);

    // 2. Generic Array<i32> returns null from tsfg_rt_byte_array_data
    const generic_arr = tsfg_rt_alloc_array(h, 2).?;
    try std.testing.expectEqual(@as(?[*]const u8, null), rt.tsfg_rt_byte_array_data(generic_arr, &len_out));
    try std.testing.expectEqual(@as(u32, 0), len_out);

    // 3. Push / set / get / pop on packed Array<u8>
    const ba = rt.tsfg_rt_alloc_byte_array(h, 0).?;
    _ = tsfg_rt_array_push(h, ba, TsfgVal.fromU32(0x10));
    _ = tsfg_rt_array_push(h, ba, TsfgVal.fromU32(0x20));
    _ = tsfg_rt_array_push(h, ba, TsfgVal.fromU32(0x1FF)); // truncates to 0xFF
    try std.testing.expectEqual(@as(u32, 3), tsfg_rt_array_len(ba));
    try std.testing.expectEqual(@as(u32, 0x10), tsfg_rt_array_get(h, ba, 0).asU32());
    try std.testing.expectEqual(@as(u32, 0x20), tsfg_rt_array_get(h, ba, 1).asU32());
    try std.testing.expectEqual(@as(u32, 0xFF), tsfg_rt_array_get(h, ba, 2).asU32());
    rt.tsfg_rt_array_set(h, ba, 1, TsfgVal.fromU32(0xAB));
    try std.testing.expectEqual(@as(u32, 0xFF), rt.tsfg_rt_array_pop(h, ba).asU32());
    try std.testing.expectEqual(@as(u32, 2), tsfg_rt_array_len(ba));

    // Zero-copy direct pointer check (0 GC allocations!)
    const gc_before_ptr = rt.tsfg_rt_gc_alloc_count(h);
    const direct_ptr = rt.tsfg_rt_byte_array_data(ba, &len_out).?;
    try std.testing.expectEqual(@as(u32, 2), len_out);
    try std.testing.expectEqualSlices(u8, &.{ 0x10, 0xAB }, direct_ptr[0..2]);
    try std.testing.expectEqual(gc_before_ptr, rt.tsfg_rt_gc_alloc_count(h));

    // 4. Span<u8> + ByteWriter writeU32LE + writeUtf8 direct fast-path into packed Array<u8>
    const utf8_msg = "Hello🚀";
    const s_obj = rt.tsfg_rt_alloc_string_utf8(h, utf8_msg.ptr, @intCast(utf8_msg.len)).?;
    const ba2 = rt.tsfg_rt_alloc_byte_array(h, 32).?;
    const sp = rt.tsfg_rt_alloc_span(h, ba2, 4, 24, 1).?;
    const sp_val = TsfgVal{ .tag = core_rt.TAG_SPAN, .payload = @intFromPtr(sp) };
    var bw = TsfgVal.undef();
    rt.tsfg_rt_byte_view_new(h, &sp_val, 1, &bw);
    var dummy = TsfgVal.undef();
    const u32_val = TsfgVal.fromU32(0xDEADBEEF);
    rt.tsfg_rt_byte_op(h, core_rt.binary_codec.BYTE_OP_WRITE_U32_LE, &bw, &u32_val, &dummy);
    const str_val = TsfgVal{ .tag = core_rt.TAG_STRING, .payload = @intFromPtr(s_obj) };
    var written = TsfgVal.undef();
    rt.tsfg_rt_byte_op(h, core_rt.binary_codec.BYTE_OP_WRITE_UTF8, &bw, &str_val, &written);
    try std.testing.expectEqual(@as(u32, @intCast(utf8_msg.len)), written.asU32());
    rt.tsfg_rt_byte_view_release(h, &bw);

    // Zero-copy read via live Span<u8>
    var sp_len_out: u32 = 0;
    const sp_ptr = rt.tsfg_rt_byte_array_data(sp, &sp_len_out).?;
    try std.testing.expectEqual(@as(u32, 24), sp_len_out);
    try std.testing.expectEqual(@as(u32, 0xDEADBEEF), std.mem.readInt(u32, sp_ptr[0..4], .little));
    try std.testing.expectEqualSlices(u8, utf8_msg, sp_ptr[4 .. 4 + utf8_msg.len]);
    rt.tsfg_rt_span_release(h, sp);

    // Expired span must return null
    try std.testing.expectEqual(@as(?[*]const u8, null), rt.tsfg_rt_byte_array_data(sp, &sp_len_out));

    // 5. Minor GC evacuation preserves packed byte contents & flag
    var root_slots: [1]TsfgVal align(8) = .{.{ .tag = core_rt.TAG_ARRAY, .payload = @intFromPtr(ba2) }};
    var sf = TsfgAotShadowFrame{
        .code_id = 0,
        .pc_offset = 0,
        .reserved = 0,
        .frame_mem = std.mem.sliceAsBytes(&root_slots).ptr,
        .frame_len = @sizeOf(@TypeOf(root_slots)),
        .prev = null,
    };
    tsfg_rt_push_shadow_frame(h, &sf);
    try eng.rt.gc.collectMinor();
    tsfg_rt_pop_shadow_frame(h, &sf);
    const moved_ba2 = root_slots[0].asGcPtr().?;
    var after_gc_len: u32 = 0;
    const after_gc_ptr = rt.tsfg_rt_byte_array_data(moved_ba2, &after_gc_len).?;
    try std.testing.expectEqual(@as(u32, 32), after_gc_len);
    try std.testing.expectEqual(@as(u32, 0xDEADBEEF), std.mem.readInt(u32, after_gc_ptr[4..8], .little));
    try std.testing.expectEqualSlices(u8, utf8_msg, after_gc_ptr[8 .. 8 + utf8_msg.len]);

    // 6. 1 MiB packed Array<u8> memory footprint vs generic Array<i32> (>= 10x smaller!)
    const eng_packed = try TsfgEngine.create(alloc, 32 * 1024 * 1024, 64 * 1024, 1, schema);
    defer eng_packed.destroy();
    const eng_generic = try TsfgEngine.create(alloc, 64 * 1024 * 1024, 64 * 1024, 1, schema);
    defer eng_generic.destroy();

    const one_mib: u32 = 1024 * 1024;
    _ = rt.tsfg_rt_alloc_byte_array(eng_packed, one_mib).?;
    _ = tsfg_rt_alloc_array(eng_generic, one_mib).?;

    var st_packed = core_rt.TsfgEngineStats{};
    var st_generic = core_rt.TsfgEngineStats{};
    try std.testing.expect(rt.tsfg_engine_get_stats(eng_packed, &st_packed));
    try std.testing.expect(rt.tsfg_engine_get_stats(eng_generic, &st_generic));
    try std.testing.expect(st_packed.gc_heap_bytes <= 2 * 1024 * 1024);
    try std.testing.expect(st_generic.gc_heap_bytes >= st_packed.gc_heap_bytes * 10);
}

test "tsfg_engine_load_static_hot_module_ex: fail-closed validation, multi-module global isolation, and multi-table .tpak patch + rollback" {
    const alloc = std.testing.allocator;
    const tpak_wire = @import("../hot-reload/tpak-wire.zig");
    const host_types = @import("../core/host-types.zig");
    const hr_abi = @import("hot-reload-abi.zig");

    const StaticTestFns = struct {
        var alpha_table: [1]?*anyopaque = .{null};
        var beta_table: [1]?*anyopaque = .{null};

        fn alphaInit(eng: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, _: ?*TsfgVal) callconv(.c) i32 {
            rt.tsfg_rt_global_set(eng, 0, TsfgVal.fromI32(10));
            return 0;
        }
        fn betaInit(eng: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, _: ?*TsfgVal) callconv(.c) i32 {
            rt.tsfg_rt_global_set(eng, 0, TsfgVal.fromI32(100));
            return 0;
        }
        fn alphaImpl(eng: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            const g = rt.tsfg_rt_global_get(eng, 0).asI32();
            if (out) |ov| ov.* = TsfgVal.fromI32(x + g);
            return 0;
        }
        fn betaImpl(eng: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            const g = rt.tsfg_rt_global_get(eng, 0).asI32();
            if (out) |ov| ov.* = TsfgVal.fromI32(x * 2 + g);
            return 0;
        }
        fn alphaStub(eng: ?*anyopaque, env: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const fp: core_rt.TsfgHotNativeFn = @ptrFromInt(@intFromPtr(@atomicLoad(?*anyopaque, &alpha_table[0], .acquire).?));
            return fp(eng, env, args, argc, out);
        }
        fn betaStub(eng: ?*anyopaque, env: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const fp: core_rt.TsfgHotNativeFn = @ptrFromInt(@intFromPtr(@atomicLoad(?*anyopaque, &beta_table[0], .acquire).?));
            return fp(eng, env, args, argc, out);
        }
    };

    // Reset process-global test tables in case test is repeated
    StaticTestFns.alpha_table[0] = @ptrFromInt(@intFromPtr(&StaticTestFns.alphaImpl));
    StaticTestFns.beta_table[0] = @ptrFromInt(@intFromPtr(&StaticTestFns.betaImpl));

    const sig_sha: [32]u8 = @splat(0xAB);
    const sig_hash64 = tpak_wire.sigHash64FromDigest(sig_sha);

    const alpha_descs = [_]host_types.TsfgPatchRedirectEntry{.{
        .fn_id = 0,
        .param_count = 1,
        .sig_hash = sig_hash64,
        .fn_name = "alphaCompute",
        .original_fn_ptr = @ptrFromInt(@intFromPtr(&StaticTestFns.alphaImpl)),
    }};
    const beta_descs = [_]host_types.TsfgPatchRedirectEntry{.{
        .fn_id = 0,
        .param_count = 1,
        .sig_hash = sig_hash64,
        .fn_name = "betaCompute",
        .original_fn_ptr = @ptrFromInt(@intFromPtr(&StaticTestFns.betaImpl)),
    }};
    const alpha_exports = [_]core_rt.TsfgHotExportEntry{.{
        .name = "alphaCompute",
        .fn_ptr = &StaticTestFns.alphaStub,
    }};
    const beta_exports = [_]core_rt.TsfgHotExportEntry{.{
        .name = "betaCompute",
        .fn_ptr = &StaticTestFns.betaStub,
    }};
    const alpha_inits = [_]core_rt.TsfgHotNativeFn{&StaticTestFns.alphaInit};
    const beta_inits = [_]core_rt.TsfgHotNativeFn{&StaticTestFns.betaInit};

    const alpha_desc = core_rt.TsfgHotModuleDesc{
        .magic = core_rt.TSFG_HOT_MODULE_DESC_MAGIC,
        .version = core_rt.TSFG_HOT_MODULE_DESC_VERSION,
        .export_count = 1,
        .init_count = 1,
        .exports = &alpha_exports,
        .init_fns = &alpha_inits,
    };
    const beta_desc = core_rt.TsfgHotModuleDesc{
        .magic = core_rt.TSFG_HOT_MODULE_DESC_MAGIC,
        .version = core_rt.TSFG_HOT_MODULE_DESC_VERSION,
        .export_count = 1,
        .init_count = 1,
        .exports = &beta_exports,
        .init_fns = &beta_inits,
    };

    const eng = rt.tsfg_engine_create(4 * 1024 * 1024, 256 * 1024, 1).?;
    defer rt.tsfg_engine_destroy(eng);

    // 1. Fail-closed invalid inputs
    try std.testing.expect(rt.tsfg_engine_load_static_hot_module_ex(null, null, 0) == null);
    try std.testing.expect(rt.tsfg_engine_load_static_hot_module_ex(eng, null, 0) == null);
    var bad_bind = core_rt.TsfgStaticHotModuleBind{
        .struct_size = @sizeOf(core_rt.TsfgStaticHotModuleBind) - 4,
        .desc = &alpha_desc,
    };
    try std.testing.expect(rt.tsfg_engine_load_static_hot_module_ex(eng, &bad_bind, 0) == null);
    var bad_magic_desc = alpha_desc;
    bad_magic_desc.magic = 0xDEADBEEF;
    var bad_magic_bind = core_rt.TsfgStaticHotModuleBind{ .desc = &bad_magic_desc };
    try std.testing.expect(rt.tsfg_engine_load_static_hot_module_ex(eng, &bad_magic_bind, 0) == null);
    var bad_redir_bind = core_rt.TsfgStaticHotModuleBind{
        .desc = &alpha_desc,
        .patch_redirect_table = &StaticTestFns.alpha_table,
        .patch_redirect_descs = null,
        .patch_redirect_count = 1,
    };
    try std.testing.expect(rt.tsfg_engine_load_static_hot_module_ex(eng, &bad_redir_bind, 0) == null);

    // 2. Load BOTH static modules with AUTO_INIT and independent PatchRedirectTables
    const alpha_bind = core_rt.TsfgStaticHotModuleBind{
        .struct_size = @sizeOf(core_rt.TsfgStaticHotModuleBind),
        .desc = &alpha_desc,
        .patch_redirect_table = &StaticTestFns.alpha_table,
        .patch_redirect_descs = &alpha_descs,
        .patch_redirect_count = 1,
    };
    const beta_bind = core_rt.TsfgStaticHotModuleBind{
        .struct_size = @sizeOf(core_rt.TsfgStaticHotModuleBind),
        .desc = &beta_desc,
        .patch_redirect_table = &StaticTestFns.beta_table,
        .patch_redirect_descs = &beta_descs,
        .patch_redirect_count = 1,
    };
    const mod_a = rt.tsfg_engine_load_static_hot_module_ex(eng, &alpha_bind, core_rt.TSFG_LOAD_AUTO_INIT).?;
    const mod_b = rt.tsfg_engine_load_static_hot_module_ex(eng, &beta_bind, core_rt.TSFG_LOAD_AUTO_INIT).?;

    // Verify isolated globals (alpha global[0] == 10, beta global[0] == 100)
    const arg5 = [_]TsfgVal{TsfgVal.fromI32(5)};
    var out_a = TsfgVal.undef();
    var out_b = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod_a, "alphaCompute", &arg5, 1, &out_a));
    try std.testing.expectEqual(@as(i32, 15), out_a.asI32());
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod_b, "betaCompute", &arg5, 1, &out_b));
    try std.testing.expectEqual(@as(i32, 110), out_b.asI32());

    // 3. Build a signed .tpak overriding alphaCompute (slot 0) to return (x + 1000 + global[0])
    const bc = @import("../tsfg-bytecode.zig");
    const kp = std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@as([32]u8, @splat(0x55))) catch unreachable;
    const base_hash: [32]u8 = @splat(0x11);
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_set_tpak_public_key(eng, &kp.public_key.bytes));
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_set_tpak_base_hash(eng, &base_hash));

    // Patch bytecode: fuel(1); r1 = global_get(0); r2 = const 1000; r3 = r0 + r1; r4 = r3 + r2; ret r4
    const patch_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .global_get, .dst = 1, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 1000 },
        .{ .op = .add_i32, .dst = 3, .a = 0, .b = 1 },
        .{ .op = .add_i32, .dst = 4, .a = 3, .b = 2 },
        .{ .op = .ret, .a = 4 },
    };
    const patch_fns = [_]bc.RawFnSpec{.{
        .function_id = @as([32]u8, @splat(0x77)),
        .name = "alphaCompute",
        .param_count = 1,
        .reg_count = 5,
        .is_exported = true,
        .sig_hash = sig_sha,
        .ops = &patch_ops,
    }};
    const patch_tbc = try bc.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x21)),
        .abi_hash = @as([32]u8, @splat(0x33)),
        .static_schema_hash = @as([32]u8, @splat(0)),
        .global_count = 1,
        .functions = &patch_fns,
        .force_v3 = true,
    });
    defer alloc.free(patch_tbc);

    const tpak_entries = [_]tpak_wire.TpakBuildEntry{.{
        .module_name = "mod_alpha",
        .fn_name = "alphaCompute",
        .slot_id = 0,
        .function_id = 0,
        .patch_fn_idx = 0,
        .param_count = 1,
        .sig_hash = sig_hash64,
        .sig_sha256 = sig_sha,
        .bytecode_bytes = patch_tbc,
    }};
    const tpak_bytes = try tpak_wire.encodeTpakAlloc(alloc, .{
        .patch_epoch = 1,
        .base_build_hash = base_hash,
        .entries = &tpak_entries,
    }, kp);
    defer alloc.free(tpak_bytes);

    var st = host_types.TsfgTpakStatus{};
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_mount_tpak(eng, tpak_bytes.ptr, tpak_bytes.len, &st));
    try std.testing.expectEqual(@as(u32, 1), st.has_active_tpak);

    // alphaCompute now executes patched VM bytecode reading alpha's isolated global[0] == 10 -> 5 + 10 + 1000 = 1015!
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod_a, "alphaCompute", &arg5, 1, &out_a));
    try std.testing.expectEqual(@as(i32, 1015), out_a.asI32());
    // betaCompute remains 100% native and unaffected -> 5 * 2 + 100 = 110!
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod_b, "betaCompute", &arg5, 1, &out_b));
    try std.testing.expectEqual(@as(i32, 110), out_b.asI32());

    // 4. Rollback restores alphaCompute cleanly to native 15!
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_rollback_tpak(eng, &st));
    try std.testing.expectEqual(@as(u32, 0), st.has_active_tpak);
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod_a, "alphaCompute", &arg5, 1, &out_a));
    try std.testing.expectEqual(@as(i32, 15), out_a.asI32());

    // 5. Unload alpha while beta stays alive and callable
    rt.tsfg_engine_unload_module(eng, mod_a);
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod_b, "betaCompute", &arg5, 1, &out_b));
    try std.testing.expectEqual(@as(i32, 110), out_b.asI32());
    rt.tsfg_engine_unload_module(eng, mod_b);
}

test "tsfg_engine_load_static_hot_module_ex regressions: 64K cell stride (>272 & fail-closed OOB) and unbind vbase-reuse zero stale vslot" {
    const alloc = std.testing.allocator;
    const tpak_wire = @import("../hot-reload/tpak-wire.zig");
    const host_types = @import("../core/host-types.zig");
    const hr_abi = @import("hot-reload-abi.zig");

    const RegFns = struct {
        var tbl_a: [1]?*anyopaque = .{null};
        var tbl_b: [1]?*anyopaque = .{null};
        var tbl_c: [1]?*anyopaque = .{null};

        fn highIdxFn(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            if (out) |ov| ov.* = TsfgVal.fromI32(x + 500);
            return 0;
        }
        fn modAEntry(eng: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            // Register and call local fn_id = 500 (> 272 old stride!) without colliding with mod B
            if (rt.tsfg_rt_register_hot_native(eng, 500, &highIdxFn) != 0) return -11;
            // Out-of-bounds local fn_id = 65536 MUST fail closed!
            if (rt.tsfg_rt_register_hot_native(eng, 65536, &highIdxFn) == 0) return -12;
            if (rt.tsfg_rt_alloc_closure(eng, 65536, null) != null) return -13;
            rt.tsfg_rt_clear_trap_if_idle(eng);
            // Reset trap set by OOB alloc_closure before invoking valid fn_id = 500
            const eng_mod = @import("engine.zig");
            const eng_ptr: *eng_mod.TsfgEngine = @ptrCast(@alignCast(eng.?));
            eng_ptr.aot.trap_code = eng_mod.TRAP_NONE;
            var res = TsfgVal.undef();
            const rc = rt.tsfg_rt_call_hot(eng, 500, null, args, argc, &res);
            if (rc != 0) return rc;
            if (out) |ov| ov.* = res;
            return 0;
        }
        fn modBEntry(eng: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            // modB local fn_id = 0 must NEVER be overwritten by modA's fn_id = 500
            if (rt.tsfg_rt_register_hot_native(eng, 0, &modBLocal0) != 0) return -21;
            var res = TsfgVal.undef();
            const rc = rt.tsfg_rt_call_hot(eng, 0, null, args, argc, &res);
            if (rc != 0) return rc;
            if (out) |ov| ov.* = res;
            return 0;
        }
        fn modBLocal0(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            if (out) |ov| ov.* = TsfgVal.fromI32(x + 77);
            return 0;
        }
        fn modCEntry(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            if (out) |ov| ov.* = TsfgVal.fromI32(x + 333);
            return 0;
        }
        fn stubA(eng: ?*anyopaque, env: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const fp: core_rt.TsfgHotNativeFn = @ptrFromInt(@intFromPtr(@atomicLoad(?*anyopaque, &tbl_a[0], .acquire).?));
            return fp(eng, env, args, argc, out);
        }
        fn stubB(eng: ?*anyopaque, env: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const fp: core_rt.TsfgHotNativeFn = @ptrFromInt(@intFromPtr(@atomicLoad(?*anyopaque, &tbl_b[0], .acquire).?));
            return fp(eng, env, args, argc, out);
        }
        fn stubC(eng: ?*anyopaque, env: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const fp: core_rt.TsfgHotNativeFn = @ptrFromInt(@intFromPtr(@atomicLoad(?*anyopaque, &tbl_c[0], .acquire).?));
            return fp(eng, env, args, argc, out);
        }
    };

    RegFns.tbl_a[0] = @ptrFromInt(@intFromPtr(&RegFns.modAEntry));
    RegFns.tbl_b[0] = @ptrFromInt(@intFromPtr(&RegFns.modBEntry));
    RegFns.tbl_c[0] = @ptrFromInt(@intFromPtr(&RegFns.modCEntry));

    const sig_sha: [32]u8 = @splat(0xCD);
    const sig_hash64 = tpak_wire.sigHash64FromDigest(sig_sha);

    const descs_a = [_]host_types.TsfgPatchRedirectEntry{.{
        .fn_id = 0,
        .param_count = 1,
        .sig_hash = sig_hash64,
        .fn_name = "fnA",
        .original_fn_ptr = @ptrFromInt(@intFromPtr(&RegFns.modAEntry)),
    }};
    const descs_b = [_]host_types.TsfgPatchRedirectEntry{.{
        .fn_id = 0,
        .param_count = 1,
        .sig_hash = sig_hash64,
        .fn_name = "fnB",
        .original_fn_ptr = @ptrFromInt(@intFromPtr(&RegFns.modBEntry)),
    }};
    const descs_c = [_]host_types.TsfgPatchRedirectEntry{.{
        .fn_id = 0,
        .param_count = 1,
        .sig_hash = sig_hash64,
        .fn_name = "fnC",
        .original_fn_ptr = @ptrFromInt(@intFromPtr(&RegFns.modCEntry)),
    }};

    const exp_a = [_]core_rt.TsfgHotExportEntry{.{ .name = "fnA", .fn_ptr = &RegFns.stubA }};
    const exp_b = [_]core_rt.TsfgHotExportEntry{.{ .name = "fnB", .fn_ptr = &RegFns.stubB }};
    const exp_c = [_]core_rt.TsfgHotExportEntry{.{ .name = "fnC", .fn_ptr = &RegFns.stubC }};
    const desc_a = core_rt.TsfgHotModuleDesc{
        .magic = core_rt.TSFG_HOT_MODULE_DESC_MAGIC,
        .version = core_rt.TSFG_HOT_MODULE_DESC_VERSION,
        .export_count = 1,
        .init_count = 0,
        .exports = &exp_a,
        .init_fns = null,
    };
    const desc_b = core_rt.TsfgHotModuleDesc{
        .magic = core_rt.TSFG_HOT_MODULE_DESC_MAGIC,
        .version = core_rt.TSFG_HOT_MODULE_DESC_VERSION,
        .export_count = 1,
        .init_count = 0,
        .exports = &exp_b,
        .init_fns = null,
    };
    const desc_c = core_rt.TsfgHotModuleDesc{
        .magic = core_rt.TSFG_HOT_MODULE_DESC_MAGIC,
        .version = core_rt.TSFG_HOT_MODULE_DESC_VERSION,
        .export_count = 1,
        .init_count = 0,
        .exports = &exp_c,
        .init_fns = null,
    };

    const eng = rt.tsfg_engine_create(4 * 1024 * 1024, 256 * 1024, 1).?;
    defer rt.tsfg_engine_destroy(eng);

    const bind_a = core_rt.TsfgStaticHotModuleBind{
        .struct_size = @sizeOf(core_rt.TsfgStaticHotModuleBind),
        .desc = &desc_a,
        .patch_redirect_table = &RegFns.tbl_a,
        .patch_redirect_descs = &descs_a,
        .patch_redirect_count = 1,
    };
    const bind_b = core_rt.TsfgStaticHotModuleBind{
        .struct_size = @sizeOf(core_rt.TsfgStaticHotModuleBind),
        .desc = &desc_b,
        .patch_redirect_table = &RegFns.tbl_b,
        .patch_redirect_descs = &descs_b,
        .patch_redirect_count = 1,
    };
    const bind_c = core_rt.TsfgStaticHotModuleBind{
        .struct_size = @sizeOf(core_rt.TsfgStaticHotModuleBind),
        .desc = &desc_c,
        .patch_redirect_table = &RegFns.tbl_c,
        .patch_redirect_descs = &descs_c,
        .patch_redirect_count = 1,
    };

    const ma = rt.tsfg_engine_load_static_hot_module_ex(eng, &bind_a, 0).?;
    const mb = rt.tsfg_engine_load_static_hot_module_ex(eng, &bind_b, 0).?;

    // Blocker 2 check: fn_id = 500 in modA works cleanly AND does NOT overwrite modB's local cell 0;
    // fn_id = 65536 fails closed.
    const arg3 = [_]TsfgVal{TsfgVal.fromI32(3)};
    var ov = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mb, "fnB", &arg3, 1, &ov));
    try std.testing.expectEqual(@as(i32, 80), ov.asI32());
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(ma, "fnA", &arg3, 1, &ov));
    try std.testing.expectEqual(@as(i32, 503), ov.asI32());
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mb, "fnB", &arg3, 1, &ov));
    try std.testing.expectEqual(@as(i32, 80), ov.asI32());

    // Blocker 3 check: mount .tpak patching fnA (vbase 0), unload modA (must clear stale resolved_vslot!),
    // then load modC (reusing vbase 0) and confirm eng2 patching modC does NOT trigger modA's stale patch in eng1!
    const bc = @import("../tsfg-bytecode.zig");
    const kp = std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@as([32]u8, @splat(0x66))) catch unreachable;
    const base_hash: [32]u8 = @splat(0x22);
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_set_tpak_public_key(eng, &kp.public_key.bytes));
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_set_tpak_base_hash(eng, &base_hash));

    const patch_ops_a = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 9000 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const patch_fns_a = [_]bc.RawFnSpec{.{
        .function_id = @as([32]u8, @splat(0x88)),
        .name = "fnA",
        .param_count = 1,
        .reg_count = 3,
        .is_exported = true,
        .sig_hash = sig_sha,
        .ops = &patch_ops_a,
    }};
    const patch_tbc_a = try bc.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x31)),
        .abi_hash = @as([32]u8, @splat(0x33)),
        .static_schema_hash = @as([32]u8, @splat(0)),
        .functions = &patch_fns_a,
        .force_v3 = true,
    });
    defer alloc.free(patch_tbc_a);

    const tpak_a_entries = [_]tpak_wire.TpakBuildEntry{.{
        .module_name = "modA",
        .fn_name = "fnA",
        .slot_id = 0,
        .function_id = 0,
        .patch_fn_idx = 0,
        .param_count = 1,
        .sig_hash = sig_hash64,
        .sig_sha256 = sig_sha,
        .bytecode_bytes = patch_tbc_a,
    }};
    const tpak_a_bytes = try tpak_wire.encodeTpakAlloc(alloc, .{
        .patch_epoch = 1,
        .base_build_hash = base_hash,
        .entries = &tpak_a_entries,
    }, kp);
    defer alloc.free(tpak_a_bytes);

    var st = host_types.TsfgTpakStatus{};
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_mount_tpak(eng, tpak_a_bytes.ptr, tpak_a_bytes.len, &st));
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(ma, "fnA", &arg3, 1, &ov));
    try std.testing.expectEqual(@as(i32, 9003), ov.asI32());

    // Unload modA -> frees vbase=0 and MUST clear stale resolved_vslot on eng's active_tpak!
    rt.tsfg_engine_unload_module(eng, ma);

    // Load modC in eng (reuses global vbase=0!) AND also load + patch modC in eng2
    const mc1 = rt.tsfg_engine_load_static_hot_module_ex(eng, &bind_c, 0).?;
    const eng2 = rt.tsfg_engine_create(4 * 1024 * 1024, 256 * 1024, 1).?;
    defer rt.tsfg_engine_destroy(eng2);
    const mc2 = rt.tsfg_engine_load_static_hot_module_ex(eng2, &bind_c, 0).?;
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_set_tpak_public_key(eng2, &kp.public_key.bytes));
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_set_tpak_base_hash(eng2, &base_hash));

    const patch_ops_c = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 4000 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const patch_fns_c = [_]bc.RawFnSpec{.{
        .function_id = @as([32]u8, @splat(0x89)),
        .name = "fnC",
        .param_count = 1,
        .reg_count = 3,
        .is_exported = true,
        .sig_hash = sig_sha,
        .ops = &patch_ops_c,
    }};
    const patch_tbc_c = try bc.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x32)),
        .abi_hash = @as([32]u8, @splat(0x33)),
        .static_schema_hash = @as([32]u8, @splat(0)),
        .functions = &patch_fns_c,
        .force_v3 = true,
    });
    defer alloc.free(patch_tbc_c);

    const tpak_c_entries = [_]tpak_wire.TpakBuildEntry{.{
        .module_name = "modC",
        .fn_name = "fnC",
        .slot_id = 0,
        .function_id = 0,
        .patch_fn_idx = 0,
        .param_count = 1,
        .sig_hash = sig_hash64,
        .sig_sha256 = sig_sha,
        .bytecode_bytes = patch_tbc_c,
    }};
    const tpak_c_bytes = try tpak_wire.encodeTpakAlloc(alloc, .{
        .patch_epoch = 1,
        .base_build_hash = base_hash,
        .entries = &tpak_c_entries,
    }, kp);
    defer alloc.free(tpak_c_bytes);

    var st2 = host_types.TsfgTpakStatus{};
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_mount_tpak(eng2, tpak_c_bytes.ptr, tpak_c_bytes.len, &st2));

    // eng2 sees modC's patch (4003), while eng1 (which enters the shared trampoline on vbase=0!)
    // MUST NOT match stale fnA's 9003 — it MUST fall back cleanly to modC's native 336!
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mc2, "fnC", &arg3, 1, &ov));
    try std.testing.expectEqual(@as(i32, 4003), ov.asI32());
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mc1, "fnC", &arg3, 1, &ov));
    try std.testing.expectEqual(@as(i32, 336), ov.asI32());

    rt.tsfg_engine_unload_module(eng2, mc2);
    rt.tsfg_engine_unload_module(eng, mc1);
    rt.tsfg_engine_unload_module(eng, mb);
}

test "tsfg_engine_load_static_hot_module_ex RC6 P0 #1: @interpreted -> AOT + .tpak patch + env_param_shift + V1 compat" {
    const alloc = std.testing.allocator;
    const bc = @import("../tsfg-bytecode.zig");
    const tpak_wire = @import("../hot-reload/tpak-wire.zig");
    const host_types = @import("../core/host-types.zig");
    const hr_abi = @import("hot-reload-abi.zig");
    const eng_mod = @import("engine.zig");

    const P01 = struct {
        var redir_tbl: [1]?*anyopaque = .{null};

        fn initFn(eng: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out: ?*TsfgVal) callconv(.c) i32 {
            rt.tsfg_rt_global_set(eng, 0, TsfgVal.fromI32(10));
            if (out) |ov| ov.* = TsfgVal.undef();
            return 0;
        }
        fn interpEntry(eng: ?*anyopaque, env: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            // Static AOT wrapper calling @interpreted fn 0 via local cell 0
            return rt.tsfg_rt_call_hot(eng, 0, env, args, argc, out);
        }
        fn aotStepOrig(eng: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            const g = rt.tsfg_rt_global_get(eng, 0).asI32();
            if (out) |ov| ov.* = TsfgVal.fromI32(x + 200 + g);
            return 0;
        }
        fn aotStepStub(eng: ?*anyopaque, env: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const fp: core_rt.TsfgHotNativeFn = @ptrFromInt(@intFromPtr(@atomicLoad(?*anyopaque, &redir_tbl[0], .acquire).?));
            return fp(eng, env, args, argc, out);
        }
        fn envAotFn(_: ?*anyopaque, env: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            if (env == null) return eng_mod.TRAP_INVALID_HANDLE;
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            if (out) |ov| ov.* = TsfgVal.fromI32(x + 333);
            return 0;
        }
        fn callEnvInterpEntry(eng: ?*anyopaque, env: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            // Calls @interpreted fn 3 which constructs an env and calls local fn 2 via OP_CALL_DIRECT
            return rt.tsfg_rt_call_hot(eng, 3, env, args, argc, out);
        }
        fn reRegisterEnvCell(eng: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out: ?*TsfgVal) callconv(.c) i32 {
            // Simulates AOT closure-alloc calling tsfg_rt_register_hot_native on already-registered fn 2
            const rc = rt.tsfg_rt_register_hot_native(eng, 2, &envAotFn);
            if (out) |ov| ov.* = TsfgVal.fromI32(rc);
            return 0;
        }
        fn getFn(idx: u32) callconv(.c) ?*anyopaque {
            return switch (idx) {
                1 => @ptrFromInt(@intFromPtr(&aotStepStub)),
                2 => @ptrFromInt(@intFromPtr(&envAotFn)),
                else => null,
            };
        }
    };
    P01.redir_tbl[0] = @ptrFromInt(@intFromPtr(&P01.aotStepOrig));

    const sig_sha: [32]u8 = @splat(0x5A);
    const sig_hash64 = tpak_wire.sigHash64FromDigest(sig_sha);

    // Companion bytecode:
    //   fn 0 (@interpreted interp(x)): calls OP_CALL_DIRECT 1 (aotStep) -> returns result!
    //   fn 1 (stale base bytecode for aotStep): returns x + 111 (MUST NEVER execute when AOT cell 1 is registered!)
    //   fn 2 (env-capturing AOT stub metadata): uses env_get r0, 0 so fnExpectsEnvParam == true
    //   fn 3 (@interpreted callEnv(x)): allocates env r1, calls OP_CALL_DIRECT 2 with (r1, r0)
    const fn0_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 1 },
        .{ .op = .ret, .a = 1 },
    };
    const fn1_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 111 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const fn2_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .env_get, .dst = 2, .a = 0, .imm32 = 0 },
        .{ .op = .ret, .a = 2 },
    };
    const fn3_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .env_new, .dst = 1, .a = 1, .b = 0xFFFF, .imm32 = 0 },
        .{ .op = .mov, .dst = 2, .a = 0 },
        .{ .op = .call_direct, .dst = 3, .a = 1, .b = 2, .imm32 = 2 },
        .{ .op = .ret, .a = 3 },
    };
    const comp_fns = [_]bc.RawFnSpec{
        .{ .function_id = @as([32]u8, @splat(0x01)), .name = "interp", .param_count = 1, .reg_count = 2, .is_exported = true, .ops = &fn0_ops },
        .{ .function_id = @as([32]u8, @splat(0x02)), .name = "aotStep", .param_count = 1, .reg_count = 3, .is_exported = true, .sig_hash = sig_sha, .ops = &fn1_ops },
        .{ .function_id = @as([32]u8, @splat(0x03)), .name = "envAot", .param_count = 2, .reg_count = 3, .is_exported = false, .ops = &fn2_ops },
        .{ .function_id = @as([32]u8, @splat(0x04)), .name = "callEnv", .param_count = 1, .reg_count = 4, .is_exported = true, .ops = &fn3_ops },
    };
    const comp_tbc = try bc.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0xA1)),
        .abi_hash = @as([32]u8, @splat(0xA2)),
        .static_schema_hash = @as([32]u8, @splat(0)),
        .global_count = 1,
        .functions = &comp_fns,
        .force_v3 = true,
    });
    defer alloc.free(comp_tbc);

    const redir_descs = [_]host_types.TsfgPatchRedirectEntry{.{
        .fn_id = 1,
        .param_count = 1,
        .sig_hash = sig_hash64,
        .fn_name = "aotStep",
        .original_fn_ptr = @ptrFromInt(@intFromPtr(&P01.aotStepOrig)),
    }};
    const exports = [_]core_rt.TsfgHotExportEntry{
        .{ .name = "interp", .fn_ptr = &P01.interpEntry },
        .{ .name = "aotStep", .fn_ptr = &P01.aotStepStub },
        .{ .name = "callEnv", .fn_ptr = &P01.callEnvInterpEntry },
        .{ .name = "reRegEnv", .fn_ptr = &P01.reRegisterEnvCell },
    };
    const inits = [_]core_rt.TsfgHotNativeFn{&P01.initFn};
    const mod_desc = core_rt.TsfgHotModuleDesc{
        .magic = core_rt.TSFG_HOT_MODULE_DESC_MAGIC,
        .version = core_rt.TSFG_HOT_MODULE_DESC_VERSION,
        .export_count = exports.len,
        .init_count = 1,
        .exports = &exports,
        .init_fns = &inits,
    };

    const eng = rt.tsfg_engine_create(4 * 1024 * 1024, 256 * 1024, 1).?;
    defer rt.tsfg_engine_destroy(eng);
    const eng_ptr: *eng_mod.TsfgEngine = @ptrCast(@alignCast(eng));

    // V2 validation: aot_fn_reserved != 0 or aot_fn_count > 0 without aot_get_fn MUST fail closed.
    var bad_resv = core_rt.TsfgStaticHotModuleBind{
        .desc = &mod_desc,
        .aot_fn_reserved = 1,
    };
    try std.testing.expect(rt.tsfg_engine_load_static_hot_module_ex(eng, &bad_resv, 0) == null);
    var bad_getfn = core_rt.TsfgStaticHotModuleBind{
        .desc = &mod_desc,
        .aot_fn_count = 4,
        .aot_get_fn = null,
    };
    try std.testing.expect(rt.tsfg_engine_load_static_hot_module_ex(eng, &bad_getfn, 0) == null);

    // Backwards-compatible V1 struct_size MUST remain accepted!
    const v1_bind = host_types.TsfgStaticHotModuleBindV1{
        .desc = &mod_desc,
    };
    const v1_mod = rt.tsfg_engine_load_static_hot_module_ex(eng, @ptrCast(&v1_bind), core_rt.TSFG_LOAD_AUTO_INIT).?;
    rt.tsfg_engine_unload_module(eng, v1_mod);

    // Load V2 module with aot_fn_count + aot_get_fn + companion_tbc + module_name
    const v2_bind = core_rt.TsfgStaticHotModuleBind{
        .desc = &mod_desc,
        .patch_redirect_table = &P01.redir_tbl,
        .patch_redirect_descs = &redir_descs,
        .patch_redirect_count = 1,
        .companion_tbc_ptr = comp_tbc.ptr,
        .companion_tbc_len = comp_tbc.len,
        .module_name = "mod_p01",
        .aot_fn_count = 4,
        .aot_get_fn = &P01.getFn,
    };
    const mod = rt.tsfg_engine_load_static_hot_module_ex(eng, &v2_bind, core_rt.TSFG_LOAD_AUTO_INIT).?;
    defer rt.tsfg_engine_unload_module(eng, mod);

    const arg5 = [_]TsfgVal{TsfgVal.fromI32(5)};
    var out = TsfgVal.undef();
    // 1. @interpreted interp(5) -> AOT aotStep(5) = 5 + 200 + 10 = 215 (NOT stale VM 116!)
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod, "interp", &arg5, 1, &out));
    try std.testing.expectEqual(@as(i32, 215), out.asI32());

    // 2. Direct VM->AOT call to env-capturing fn 2 works AND re-registering same AOT cell
    //    preserves env_param_shift without bumping cross_tier.generation (P0 #1 + P2 #10)!
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod, "callEnv", &arg5, 1, &out));
    try std.testing.expectEqual(@as(i32, 338), out.asI32());
    const gen_before = eng_ptr.cross_tier.generation;
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod, "reRegEnv", null, 0, &out));
    try std.testing.expectEqual(@as(i32, 0), out.asI32());
    try std.testing.expectEqual(gen_before, eng_ptr.cross_tier.generation);
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod, "callEnv", &arg5, 1, &out));
    try std.testing.expectEqual(@as(i32, 338), out.asI32());

    // 3. Mount signed .tpak patching aotStep -> x + 9000 + global[0]
    const kp = std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@as([32]u8, @splat(0x71))) catch unreachable;
    const base_hash: [32]u8 = @splat(0x44);
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_set_tpak_public_key(eng, &kp.public_key.bytes));
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_set_tpak_base_hash(eng, &base_hash));

    const patch_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .global_get, .dst = 1, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 9000 },
        .{ .op = .add_i32, .dst = 3, .a = 0, .b = 1 },
        .{ .op = .add_i32, .dst = 4, .a = 3, .b = 2 },
        .{ .op = .ret, .a = 4 },
    };
    const patch_fns = [_]bc.RawFnSpec{.{
        .function_id = @as([32]u8, @splat(0x91)),
        .name = "aotStep",
        .param_count = 1,
        .reg_count = 5,
        .is_exported = true,
        .sig_hash = sig_sha,
        .ops = &patch_ops,
    }};
    const patch_tbc = try bc.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x92)),
        .abi_hash = @as([32]u8, @splat(0x93)),
        .static_schema_hash = @as([32]u8, @splat(0)),
        .global_count = 1,
        .functions = &patch_fns,
        .force_v3 = true,
    });
    defer alloc.free(patch_tbc);

    const tpak_entries = [_]tpak_wire.TpakBuildEntry{.{
        .module_name = "mod_p01",
        .fn_name = "aotStep",
        .slot_id = 0,
        .function_id = 0,
        .patch_fn_idx = 0,
        .param_count = 1,
        .sig_hash = sig_hash64,
        .sig_sha256 = sig_sha,
        .bytecode_bytes = patch_tbc,
    }};
    const tpak_bytes = try tpak_wire.encodeTpakAlloc(alloc, .{
        .patch_epoch = 1,
        .base_build_hash = base_hash,
        .entries = &tpak_entries,
    }, kp);
    defer alloc.free(tpak_bytes);

    var st = host_types.TsfgTpakStatus{};
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_mount_tpak(eng, tpak_bytes.ptr, tpak_bytes.len, &st));

    // @interpreted interp(5) MUST now invoke the .tpak-patched aotStep -> 5 + 10 + 9000 = 9015!
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod, "interp", &arg5, 1, &out));
    try std.testing.expectEqual(@as(i32, 9015), out.asI32());

    // Rollback restores @interpreted -> native AOT 215!
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_rollback_tpak(eng, &st));
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mod, "interp", &arg5, 1, &out));
    try std.testing.expectEqual(@as(i32, 215), out.asI32());
}

test "tsfg_engine_load_static_hot_module_ex RC6 P0 #2 & P0 #3 & P1 #4-#6: multi-module .tpak, patch cell_base & escaping closure, scope & fail-closed" {
    const alloc = std.testing.allocator;
    const bc = @import("../tsfg-bytecode.zig");
    const tpak_wire = @import("../hot-reload/tpak-wire.zig");
    const host_types = @import("../core/host-types.zig");
    const hr_abi = @import("hot-reload-abi.zig");
    const eng_mod = @import("engine.zig");

    const P023 = struct {
        var tbl_alpha: [1]?*anyopaque = .{null};
        var tbl_beta: [1]?*anyopaque = .{null};
        var tbl_charlie: [1]?*anyopaque = .{null};

        fn initAlpha(eng: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out: ?*TsfgVal) callconv(.c) i32 {
            rt.tsfg_rt_global_set(eng, 0, TsfgVal.fromI32(42));
            if (out) |ov| ov.* = TsfgVal.undef();
            return 0;
        }
        fn initBeta(eng: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out: ?*TsfgVal) callconv(.c) i32 {
            rt.tsfg_rt_global_set(eng, 0, TsfgVal.fromI32(84));
            if (out) |ov| ov.* = TsfgVal.undef();
            return 0;
        }
        fn alphaUpdateOrig(eng: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            if (out) |ov| ov.* = TsfgVal.fromI32(x + rt.tsfg_rt_global_get(eng, 0).asI32());
            return 0;
        }
        fn betaUpdateOrig(eng: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            if (out) |ov| ov.* = TsfgVal.fromI32(x * 2 + rt.tsfg_rt_global_get(eng, 0).asI32());
            return 0;
        }
        fn charlieUpdateOrig(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            if (out) |ov| ov.* = TsfgVal.fromI32(x + 500);
            return 0;
        }
        fn stubAlpha(eng: ?*anyopaque, env: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const fp: core_rt.TsfgHotNativeFn = @ptrFromInt(@intFromPtr(@atomicLoad(?*anyopaque, &tbl_alpha[0], .acquire).?));
            return fp(eng, env, args, argc, out);
        }
        fn stubBeta(eng: ?*anyopaque, env: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const fp: core_rt.TsfgHotNativeFn = @ptrFromInt(@intFromPtr(@atomicLoad(?*anyopaque, &tbl_beta[0], .acquire).?));
            return fp(eng, env, args, argc, out);
        }
        fn stubCharlie(eng: ?*anyopaque, env: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const fp: core_rt.TsfgHotNativeFn = @ptrFromInt(@intFromPtr(@atomicLoad(?*anyopaque, &tbl_charlie[0], .acquire).?));
            return fp(eng, env, args, argc, out);
        }
        fn decoyBlock0Cell1(_: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out: ?*TsfgVal) callconv(.c) i32 {
            if (out) |ov| ov.* = TsfgVal.fromI32(777777);
            return 0;
        }
        fn block0Cell7(_: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out: ?*TsfgVal) callconv(.c) i32 {
            if (out) |ov| ov.* = TsfgVal.fromI32(555);
            return 0;
        }
        fn hostProbeFn(eng: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const g0 = rt.tsfg_rt_global_get(eng, 0).asI32();
            var c7 = TsfgVal.undef();
            const rc = rt.tsfg_rt_call_hot(eng, 7, null, null, 0, &c7);
            if (rc != 0) return rc;
            if (out) |ov| ov.* = TsfgVal.fromI32(g0 + c7.asI32());
            return 0;
        }
        fn alphaCallHostProbe(eng: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const name = "hostProbe";
            var hv = TsfgVal.undef();
            const rc = rt.tsfg_rt_call_host_fn(eng, name.ptr, name.len, null, 0, &hv);
            if (rc != 0) return rc;
            // Verify alpha's own global[0] (42) is restored after host callback returns!
            const own_g0 = rt.tsfg_rt_global_get(eng, 0).asI32();
            if (out) |ov| ov.* = TsfgVal.fromI32(hv.asI32() * 100 + own_g0);
            return 0;
        }
        fn alphaCallUnregisteredLocal7(eng: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out: ?*TsfgVal) callconv(.c) i32 {
            // P1 #4: local fn_id 7 is NOT registered in alpha -> MUST trap TRAP_INVALID_HANDLE, NOT hit Block 0 cell 7!
            return rt.tsfg_rt_call_hot(eng, 7, null, null, 0, out);
        }
        fn betaInvokeClosure(eng: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            if (argc < 2 or args == null) return eng_mod.TRAP_INVALID_HANDLE;
            const cl_ptr = args.?[0].asGcPtr() orelse return eng_mod.TRAP_INVALID_HANDLE;
            const fn_id: u32 = @truncate(cl_ptr.scalars[0]);
            const env_obj: ?*anyopaque = if (cl_ptr.edges.len > 0) cl_ptr.edges[0] else null;
            return rt.tsfg_rt_call_hot(eng, fn_id, env_obj, args.? + 1, 1, out);
        }
    };
    P023.tbl_alpha[0] = @ptrFromInt(@intFromPtr(&P023.alphaUpdateOrig));
    P023.tbl_beta[0] = @ptrFromInt(@intFromPtr(&P023.betaUpdateOrig));
    P023.tbl_charlie[0] = @ptrFromInt(@intFromPtr(&P023.charlieUpdateOrig));

    const sig_sha: [32]u8 = @splat(0xE1);
    const sig_hash64 = tpak_wire.sigHash64FromDigest(sig_sha);

    const descs_alpha = [_]host_types.TsfgPatchRedirectEntry{.{
        .fn_id = 0,
        .param_count = 1,
        .sig_hash = sig_hash64,
        .fn_name = "update",
        .original_fn_ptr = @ptrFromInt(@intFromPtr(&P023.alphaUpdateOrig)),
    }};
    const descs_beta = [_]host_types.TsfgPatchRedirectEntry{.{
        .fn_id = 0,
        .param_count = 1,
        .sig_hash = sig_hash64,
        .fn_name = "update",
        .original_fn_ptr = @ptrFromInt(@intFromPtr(&P023.betaUpdateOrig)),
    }};
    const descs_charlie = [_]host_types.TsfgPatchRedirectEntry{.{
        .fn_id = 0,
        .param_count = 1,
        .sig_hash = sig_hash64,
        .fn_name = "update",
        .original_fn_ptr = @ptrFromInt(@intFromPtr(&P023.charlieUpdateOrig)),
    }};

    const exp_alpha = [_]core_rt.TsfgHotExportEntry{
        .{ .name = "update", .fn_ptr = &P023.stubAlpha },
        .{ .name = "callHostProbe", .fn_ptr = &P023.alphaCallHostProbe },
        .{ .name = "callUnreg7", .fn_ptr = &P023.alphaCallUnregisteredLocal7 },
    };
    const exp_beta = [_]core_rt.TsfgHotExportEntry{
        .{ .name = "update", .fn_ptr = &P023.stubBeta },
        .{ .name = "invokeClosure", .fn_ptr = &P023.betaInvokeClosure },
    };
    const exp_charlie = [_]core_rt.TsfgHotExportEntry{
        .{ .name = "update", .fn_ptr = &P023.stubCharlie },
    };
    const inits_a = [_]core_rt.TsfgHotNativeFn{&P023.initAlpha};
    const inits_b = [_]core_rt.TsfgHotNativeFn{&P023.initBeta};

    const desc_alpha = core_rt.TsfgHotModuleDesc{ .magic = core_rt.TSFG_HOT_MODULE_DESC_MAGIC, .version = core_rt.TSFG_HOT_MODULE_DESC_VERSION, .export_count = exp_alpha.len, .init_count = 1, .exports = &exp_alpha, .init_fns = &inits_a };
    const desc_beta = core_rt.TsfgHotModuleDesc{ .magic = core_rt.TSFG_HOT_MODULE_DESC_MAGIC, .version = core_rt.TSFG_HOT_MODULE_DESC_VERSION, .export_count = exp_beta.len, .init_count = 1, .exports = &exp_beta, .init_fns = &inits_b };
    const desc_charlie = core_rt.TsfgHotModuleDesc{ .magic = core_rt.TSFG_HOT_MODULE_DESC_MAGIC, .version = core_rt.TSFG_HOT_MODULE_DESC_VERSION, .export_count = exp_charlie.len, .init_count = 0, .exports = &exp_charlie, .init_fns = null };

    const eng = rt.tsfg_engine_create(4 * 1024 * 1024, 256 * 1024, 1).?;
    defer rt.tsfg_engine_destroy(eng);
    const eng_ptr: *eng_mod.TsfgEngine = @ptrCast(@alignCast(eng));

    // Seed Block 0 global[0] = 1000, Block 0 cell 1 = decoy (777777), Block 0 cell 7 = 555, and host fn "hostProbe".
    rt.tsfg_rt_global_set(eng, 0, TsfgVal.fromI32(1000));
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_hot_native(eng, 1, &P023.decoyBlock0Cell1));
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_hot_native(eng, 7, &P023.block0Cell7));
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_host_fn(eng, "hostProbe", &P023.hostProbeFn));

    // P1 #5: Pre-bind tbl_alpha as primary AND load static module with the SAME tbl_alpha -> deduplicated to 1 entry!
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_bind_patch_redirect_table(eng, &P023.tbl_alpha, &descs_alpha, 1));
    const bind_alpha = core_rt.TsfgStaticHotModuleBind{
        .desc = &desc_alpha,
        .patch_redirect_table = &P023.tbl_alpha,
        .patch_redirect_descs = &descs_alpha,
        .patch_redirect_count = 1,
        .module_name = "mod_alpha",
    };
    const bind_beta = core_rt.TsfgStaticHotModuleBind{
        .desc = &desc_beta,
        .patch_redirect_table = &P023.tbl_beta,
        .patch_redirect_descs = &descs_beta,
        .patch_redirect_count = 1,
        .module_name = "mod_beta",
    };
    const bind_charlie = core_rt.TsfgStaticHotModuleBind{
        .desc = &desc_charlie,
        .patch_redirect_table = &P023.tbl_charlie,
        .patch_redirect_descs = &descs_charlie,
        .patch_redirect_count = 1,
        .module_name = "mod_charlie",
    };

    const ma = rt.tsfg_engine_load_static_hot_module_ex(eng, &bind_alpha, core_rt.TSFG_LOAD_AUTO_INIT).?;
    try std.testing.expectEqual(@as(u32, 1), eng_ptr.hot.tpak.bound_table_count);
    // Unbind primary table; static ref keeps tbl_alpha alive cleanly!
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_bind_patch_redirect_table(eng, null, null, 0));
    try std.testing.expectEqual(@as(u32, 1), eng_ptr.hot.tpak.bound_table_count);

    // P1 #6: Host callback invoked from mod_alpha sees Block 0 (1000 + 555 = 1555), and mod_alpha keeps 42!
    var out = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(ma, "callHostProbe", null, 0, &out));
    try std.testing.expectEqual(@as(i32, 155542), out.asI32());

    // P1 #4: Unregistered local fn_id 7 inside mod_alpha fails closed with TRAP_INVALID_HANDLE (NOT Block 0's 555)!
    const trap_st = rt.tsfg_module_call(ma, "callUnreg7", null, 0, &out);
    try std.testing.expect(trap_st != 0);
    try std.testing.expectEqual(eng_mod.TRAP_INVALID_HANDLE, rt.tsfg_rt_get_trap(eng));

    const mb = rt.tsfg_engine_load_static_hot_module_ex(eng, &bind_beta, core_rt.TSFG_LOAD_AUTO_INIT).?;

    // P0 #2 & P0 #3: Build ONE .tpak patching BOTH mod_alpha::update (slot 0, fid 0) AND mod_beta::update (slot 0, fid 0)!
    // mod_alpha patch calls local helper (fn_idx 1 — colliding with Block 0 decoy cell 1!) and returns an ESCAPING closure (fn_idx 2)
    // that reads mod_alpha's isolated global[0] (42) even when invoked from mod_beta!
    const kp = std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@as([32]u8, @splat(0x72))) catch unreachable;
    const base_hash: [32]u8 = @splat(0x55);
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_set_tpak_public_key(eng, &kp.public_key.bytes));
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_set_tpak_base_hash(eng, &base_hash));

    // Alpha patch module:
    //   fn 0 (update(x)): r1 = call_direct 1 (x); r2 = env_new(1); env_set r2[0]=r1; r3 = make_closure(2, r2); ret r3
    //   fn 1 (helper(x)): r1 = 10; r2 = x * r1; ret r2
    //   fn 2 (closure(env, y)): r2 = env_get(r0, 0); r3 = global_get(0); r4 = r2 + r1; r5 = r4 + r3; ret r5
    const a_fn0 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 1 },
        .{ .op = .env_new, .dst = 2, .a = 1, .b = 0xFFFF, .imm32 = 0 },
        .{ .op = .env_set, .dst = 1, .a = 2, .b = 0, .imm32 = 0 },
        .{ .op = .make_closure, .dst = 3, .a = 2, .imm32 = 2 },
        .{ .op = .ret, .a = 3 },
    };
    const a_fn1 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 10 },
        .{ .op = .mul_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const a_fn2 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .env_get, .dst = 2, .a = 0, .imm32 = 0 },
        .{ .op = .global_get, .dst = 3, .imm32 = 0 },
        .{ .op = .add_i32, .dst = 4, .a = 2, .b = 1 },
        .{ .op = .add_i32, .dst = 5, .a = 4, .b = 3 },
        .{ .op = .ret, .a = 5 },
    };
    const alpha_patch_fns = [_]bc.RawFnSpec{
        .{ .function_id = @as([32]u8, @splat(0xB1)), .name = "update", .param_count = 1, .reg_count = 4, .is_exported = true, .sig_hash = sig_sha, .ops = &a_fn0 },
        .{ .function_id = @as([32]u8, @splat(0xB2)), .name = "helper", .param_count = 1, .reg_count = 3, .is_exported = false, .ops = &a_fn1 },
        .{ .function_id = @as([32]u8, @splat(0xB3)), .name = "closure", .param_count = 2, .reg_count = 6, .is_exported = false, .ops = &a_fn2 },
    };
    const alpha_patch_tbc = try bc.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0xB0)),
        .abi_hash = @as([32]u8, @splat(0xB9)),
        .static_schema_hash = @as([32]u8, @splat(0)),
        .global_count = 1,
        .functions = &alpha_patch_fns,
        .force_v3 = true,
    });
    defer alloc.free(alpha_patch_tbc);

    // Beta patch module: update(x) => x + global[0] + 2000
    const b_fn0 = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .global_get, .dst = 1, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 2000 },
        .{ .op = .add_i32, .dst = 3, .a = 0, .b = 1 },
        .{ .op = .add_i32, .dst = 4, .a = 3, .b = 2 },
        .{ .op = .ret, .a = 4 },
    };
    const beta_patch_fns = [_]bc.RawFnSpec{.{
        .function_id = @as([32]u8, @splat(0xC1)),
        .name = "update",
        .param_count = 1,
        .reg_count = 5,
        .is_exported = true,
        .sig_hash = sig_sha,
        .ops = &b_fn0,
    }};
    const beta_patch_tbc = try bc.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0xC0)),
        .abi_hash = @as([32]u8, @splat(0xC9)),
        .static_schema_hash = @as([32]u8, @splat(0)),
        .global_count = 1,
        .functions = &beta_patch_fns,
        .force_v3 = true,
    });
    defer alloc.free(beta_patch_tbc);

    // Duplicate (same module, same slot_id) MUST still be rejected by encodeTpakAlloc!
    const dup_same_mod = [_]tpak_wire.TpakBuildEntry{
        .{ .module_name = "mod_alpha", .fn_name = "update", .slot_id = 0, .function_id = 0, .patch_fn_idx = 0, .param_count = 1, .sig_hash = sig_hash64, .sig_sha256 = sig_sha, .bytecode_bytes = alpha_patch_tbc },
        .{ .module_name = "mod_alpha", .fn_name = "update2", .slot_id = 0, .function_id = 1, .patch_fn_idx = 0, .param_count = 1, .sig_hash = sig_hash64, .sig_sha256 = sig_sha, .bytecode_bytes = alpha_patch_tbc },
    };
    try std.testing.expectError(error.InvalidFormat, tpak_wire.encodeTpakAlloc(alloc, .{ .patch_epoch = 1, .base_build_hash = base_hash, .entries = &dup_same_mod }, kp));

    // Single .tpak patching BOTH mod_alpha (slot 0, fid 0) and mod_beta (slot 0, fid 0)!
    const dual_entries = [_]tpak_wire.TpakBuildEntry{
        .{ .module_name = "mod_alpha", .fn_name = "update", .slot_id = 0, .function_id = 0, .patch_fn_idx = 0, .param_count = 1, .sig_hash = sig_hash64, .sig_sha256 = sig_sha, .bytecode_bytes = alpha_patch_tbc },
        .{ .module_name = "mod_beta", .fn_name = "update", .slot_id = 0, .function_id = 0, .patch_fn_idx = 0, .param_count = 1, .sig_hash = sig_hash64, .sig_sha256 = sig_sha, .bytecode_bytes = beta_patch_tbc },
    };
    const dual_tpak = try tpak_wire.encodeTpakAlloc(alloc, .{
        .patch_epoch = 1,
        .base_build_hash = base_hash,
        .entries = &dual_entries,
    }, kp);
    defer alloc.free(dual_tpak);

    var st = host_types.TsfgTpakStatus{};
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_mount_tpak(eng, dual_tpak.ptr, dual_tpak.len, &st));
    try std.testing.expectEqual(@as(u32, 1), st.has_active_tpak);

    // Call mod_beta.update(5) -> 5 + 84 + 2000 = 2089!
    const arg5 = [_]TsfgVal{TsfgVal.fromI32(5)};
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mb, "update", &arg5, 1, &out));
    try std.testing.expectEqual(@as(i32, 2089), out.asI32());

    // Call mod_alpha.update(3) -> calls local helper(3)=30 (NOT Block 0 decoy 777777!) & returns escaping closure!
    const arg3 = [_]TsfgVal{TsfgVal.fromI32(3)};
    var cl_val = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(ma, "update", &arg3, 1, &cl_val));
    try std.testing.expectEqual(@as(u16, 6), cl_val.tag); // TSFG_TAG_CLOSURE

    // Invoke the escaping closure FROM INSIDE mod_beta (whose active_static_global_block_idx is mod_beta=84,
    // while Block 0 is 1000) -> closure MUST read mod_alpha's 42: 30 + 5 + 42 = 77!
    const invoke_args = [_]TsfgVal{ cl_val, TsfgVal.fromI32(5) };
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mb, "invokeClosure", &invoke_args, 2, &out));
    try std.testing.expectEqual(@as(i32, 77), out.asI32());

    // P0 #2(b) & (c): Load unrelated mod_charlie exporting `update` at slot 0 -> NEVER unpatches mod_alpha/mod_beta
    // and NEVER hijacks mod_charlie (even after unloading mod_alpha)!
    const mc = rt.tsfg_engine_load_static_hot_module_ex(eng, &bind_charlie, 0).?;
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mc, "update", &arg5, 1, &out));
    try std.testing.expectEqual(@as(i32, 505), out.asI32());
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mb, "update", &arg5, 1, &out));
    try std.testing.expectEqual(@as(i32, 2089), out.asI32());

    rt.tsfg_engine_unload_module(eng, ma);
    // Reload mod_charlie after unloading mod_alpha -> still native 505, NOT hijacked by mod_alpha's patch!
    rt.tsfg_engine_unload_module(eng, mc);
    const mc2 = rt.tsfg_engine_load_static_hot_module_ex(eng, &bind_charlie, 0).?;
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(mc2, "update", &arg5, 1, &out));
    try std.testing.expectEqual(@as(i32, 505), out.asI32());

    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_rollback_tpak(eng, &st));
    rt.tsfg_engine_unload_module(eng, mc2);
    rt.tsfg_engine_unload_module(eng, mb);
}

test "tsfg_engine_load_static_hot_module_ex RC6 blocker regression: primary+static table_ptr unload/reload rebinds .tpak to fresh ModuleGlobalBlock" {
    const alloc = std.testing.allocator;
    const bc = @import("../tsfg-bytecode.zig");
    const tpak_wire = @import("../hot-reload/tpak-wire.zig");
    const host_types = @import("../core/host-types.zig");
    const hr_abi = @import("hot-reload-abi.zig");

    const ReloadState = struct {
        var tbl: [1]?*anyopaque = .{null};
        var next_init_val: i32 = 11;

        fn initMod(eng: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out: ?*TsfgVal) callconv(.c) i32 {
            rt.tsfg_rt_global_set(eng, 0, TsfgVal.fromI32(next_init_val));
            if (out) |ov| ov.* = TsfgVal.undef();
            return 0;
        }
        fn computeOrig(eng: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const x = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            if (out) |ov| ov.* = TsfgVal.fromI32(x + rt.tsfg_rt_global_get(eng, 0).asI32());
            return 0;
        }
        fn stub(eng: ?*anyopaque, env: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const fp: core_rt.TsfgHotNativeFn = @ptrFromInt(@intFromPtr(@atomicLoad(?*anyopaque, &tbl[0], .acquire).?));
            return fp(eng, env, args, argc, out);
        }
    };
    ReloadState.tbl[0] = @ptrFromInt(@intFromPtr(&ReloadState.computeOrig));
    ReloadState.next_init_val = 11;

    const sig_sha: [32]u8 = @splat(0xF2);
    const sig_hash64 = tpak_wire.sigHash64FromDigest(sig_sha);
    const descs = [_]host_types.TsfgPatchRedirectEntry{.{
        .fn_id = 0,
        .param_count = 1,
        .sig_hash = sig_hash64,
        .fn_name = "compute",
        .original_fn_ptr = @ptrFromInt(@intFromPtr(&ReloadState.computeOrig)),
    }};
    const exports = [_]core_rt.TsfgHotExportEntry{.{ .name = "compute", .fn_ptr = &ReloadState.stub }};
    const inits = [_]core_rt.TsfgHotNativeFn{&ReloadState.initMod};
    const mod_desc = core_rt.TsfgHotModuleDesc{
        .magic = core_rt.TSFG_HOT_MODULE_DESC_MAGIC,
        .version = core_rt.TSFG_HOT_MODULE_DESC_VERSION,
        .export_count = 1,
        .init_count = 1,
        .exports = &exports,
        .init_fns = &inits,
    };

    const eng = rt.tsfg_engine_create(4 * 1024 * 1024, 256 * 1024, 1).?;
    defer rt.tsfg_engine_destroy(eng);

    // Seed Block 0 global[0] = 9999 so any fallback to Block 0 is immediately caught!
    rt.tsfg_rt_global_set(eng, 0, TsfgVal.fromI32(9999));

    // 1. Bind `tbl` as primary (`is_primary = true, static_ref_count = 0`).
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_bind_patch_redirect_table(eng, &ReloadState.tbl, &descs, 1));

    const bind_a = core_rt.TsfgStaticHotModuleBind{
        .desc = &mod_desc,
        .patch_redirect_table = &ReloadState.tbl,
        .patch_redirect_descs = &descs,
        .patch_redirect_count = 1,
        .module_name = "mod_a",
    };

    // 2. Load static `mod_a` (Block 1, g[0]=11), then unload it (`static_ref_count` 1->0 while `is_primary=true`!).
    const m1 = rt.tsfg_engine_load_static_hot_module_ex(eng, &bind_a, core_rt.TSFG_LOAD_AUTO_INIT).?;
    rt.tsfg_engine_unload_module(eng, m1);

    // 3. Reload static `mod_a` (Block 2, g[0]=22). `bt.global_block_idx` MUST update to Block 2 (NOT stay stuck on freed Block 1!).
    ReloadState.next_init_val = 22;
    const m2 = rt.tsfg_engine_load_static_hot_module_ex(eng, &bind_a, core_rt.TSFG_LOAD_AUTO_INIT).?;

    // 4. Build and mount `.tpak` returning x + global[0] + 1000.
    const kp = std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@as([32]u8, @splat(0x73))) catch unreachable;
    const base_hash: [32]u8 = @splat(0x66);
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_set_tpak_public_key(eng, &kp.public_key.bytes));
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_set_tpak_base_hash(eng, &base_hash));

    const patch_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .global_get, .dst = 1, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 1000 },
        .{ .op = .add_i32, .dst = 3, .a = 0, .b = 1 },
        .{ .op = .add_i32, .dst = 4, .a = 3, .b = 2 },
        .{ .op = .ret, .a = 4 },
    };
    const patch_fns = [_]bc.RawFnSpec{.{
        .function_id = @as([32]u8, @splat(0xD1)),
        .name = "compute",
        .param_count = 1,
        .reg_count = 5,
        .is_exported = true,
        .sig_hash = sig_sha,
        .ops = &patch_ops,
    }};
    const patch_tbc = try bc.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0xD0)),
        .abi_hash = @as([32]u8, @splat(0xD9)),
        .static_schema_hash = @as([32]u8, @splat(0)),
        .global_count = 1,
        .functions = &patch_fns,
        .force_v3 = true,
    });
    defer alloc.free(patch_tbc);

    const entries = [_]tpak_wire.TpakBuildEntry{.{
        .module_name = "mod_a",
        .fn_name = "compute",
        .slot_id = 0,
        .function_id = 0,
        .patch_fn_idx = 0,
        .param_count = 1,
        .sig_hash = sig_hash64,
        .sig_sha256 = sig_sha,
        .bytecode_bytes = patch_tbc,
    }};
    const tpak_bytes = try tpak_wire.encodeTpakAlloc(alloc, .{
        .patch_epoch = 1,
        .base_build_hash = base_hash,
        .entries = &entries,
    }, kp);
    defer alloc.free(tpak_bytes);

    var st = host_types.TsfgTpakStatus{};
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_mount_tpak(eng, tpak_bytes.ptr, tpak_bytes.len, &st));

    const arg5 = [_]TsfgVal{TsfgVal.fromI32(5)};
    var out = TsfgVal.undef();
    // Must read Block 2 (22): 5 + 22 + 1000 = 1027 (NOT Block 0's 9999 or stale Block 1's 11!)
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(m2, "compute", &arg5, 1, &out));
    try std.testing.expectEqual(@as(i32, 1027), out.asI32());

    // 5. Unload `m2` and reload `m3` (Block 3, g[0]=33) while `.tpak` stays mounted and `is_primary=true`!
    //    Active `.tpak` MUST rebind cleanly to Block 3!
    rt.tsfg_engine_unload_module(eng, m2);
    ReloadState.next_init_val = 33;
    const m3 = rt.tsfg_engine_load_static_hot_module_ex(eng, &bind_a, core_rt.TSFG_LOAD_AUTO_INIT).?;
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(m3, "compute", &arg5, 1, &out));
    try std.testing.expectEqual(@as(i32, 1038), out.asI32());

    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_rollback_tpak(eng, &st));
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_module_call(m3, "compute", &arg5, 1, &out));
    try std.testing.expectEqual(@as(i32, 38), out.asI32());

    rt.tsfg_engine_unload_module(eng, m3);
    try std.testing.expectEqual(@as(i32, 0), hr_abi.tsfg_engine_bind_patch_redirect_table(eng, null, null, 0));
}

test "iOS/restricted dynamic native library capability gate fails closed with diagnostic trap" {
    const alloc = std.testing.allocator;
    const loader_abi = @import("loader-abi.zig");
    const platform = @import("../tsfg-platform.zig");
    const schema = "sha256:9999999999999999999999999999999999999999999999999999999999999999";

    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 32 * 1024, 1, schema);
    defer eng.destroy();

    // Host query export matches compile-time platform capability policy
    const expected_u32: u32 = if (platform.isDynamicNativeCodeAllowed()) 1 else 0;
    try std.testing.expectEqual(expected_u32, rt.tsfg_runtime_dynamic_native_code_allowed());

    // Allowed platform passes policy gate with zero traps
    try loader_abi.enforceDynamicNativeLoadAllowed(eng, true);
    try std.testing.expectEqual(rt.TRAP_NONE, rt.tsfg_rt_get_trap(eng));

    // Restricted platform (iOS / Wasm) MUST fail closed with CapabilityDenied + exact diagnostic message
    try std.testing.expectError(
        error.CapabilityDenied,
        loader_abi.enforceDynamicNativeLoadAllowed(eng, false),
    );
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, rt.tsfg_rt_get_trap(eng));

    var info = core_rt.TsfgTrapInfo{};
    try std.testing.expect(rt.tsfg_engine_get_last_trap_info(eng, &info));
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, info.trap_code);
    try std.testing.expectEqualStrings("r01-t-capability-denied", std.mem.span(info.trap_name.?));
    try std.testing.expectEqualStrings("tsfg_engine_load_hot_library", std.mem.span(info.function_name.?));
    try std.testing.expectEqualStrings(
        "dynamic native library loading is disabled on this platform (use static AOT + .tpak)",
        std.mem.sliceTo(&info.message, 0),
    );

    // Even when a prior trap is active, diagnostic trap keeps trap_code and last_trap_info synchronized
    rt.tsfg_rt_clear_trap_if_idle(eng);
    eng.aot.clearLastTrapInfo();
    eng.aot.setTrap(rt.TRAP_DIVIDE_ZERO);
    try std.testing.expectEqual(rt.TRAP_DIVIDE_ZERO, rt.tsfg_rt_get_trap(eng));
    try std.testing.expectError(
        error.CapabilityDenied,
        loader_abi.enforceDynamicNativeLoadAllowedFor(eng, false, "tsfg_engine_stage_batch_reload"),
    );
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, rt.tsfg_rt_get_trap(eng));
    var batch_info = core_rt.TsfgTrapInfo{};
    try std.testing.expect(rt.tsfg_engine_get_last_trap_info(eng, &batch_info));
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, batch_info.trap_code);
    try std.testing.expectEqualStrings("tsfg_engine_stage_batch_reload", std.mem.span(batch_info.function_name.?));
}

test "Track C Map/Set: single-pass collisions, tombstone reuse, in-place compaction, drain reset, SameValueZero, and GC stress" {
    const alloc = std.testing.allocator;
    const rt_inst = try core_rt.R06Runtime.create(alloc, 4 * 1024 * 1024, 4096);
    defer rt_inst.destroy();
    const col = core_rt.collection_ops;

    const m0 = try col.allocMap(rt_inst);
    const s0 = try col.allocSet(rt_inst);
    var slots = [_]gc.RootSlot{
        .{ .kind = .live_ref, .ptr = m0 },
        .{ .kind = .live_ref, .ptr = s0 },
        .{ .kind = .nullable_ref, .ptr = null },
        .{ .kind = .nullable_ref, .ptr = null },
    };
    var rf = gc.RootFrame{ .slots = &slots };
    rt_inst.gc.pushRootFrame(&rf);
    defer rt_inst.gc.popRootFrame(&rf);

    // 1. Insert 200 i32 keys to guarantee collisions & multiple grows (4->8->...->256), then delete 150 creating tombstones
    for (0..200) |i| {
        const ki: i32 = @intCast(i);
        try col.mapSetI32(rt_inst, &slots[0].ptr, ki, TsfgVal.fromI32(ki * 7 + 1));
        try col.setAddI32(rt_inst, &slots[1].ptr, ki);
    }
    try std.testing.expectEqual(@as(u32, 200), col.mapSize(slots[0].ptr.?));
    try std.testing.expectEqual(@as(u32, 200), col.setSize(slots[1].ptr.?));

    for (0..150) |i| {
        const ki: i32 = @intCast(i);
        try std.testing.expect(try col.mapDelete(rt_inst, slots[0].ptr.?, TsfgVal.fromI32(ki)));
        try std.testing.expect(!try col.mapDelete(rt_inst, slots[0].ptr.?, TsfgVal.fromI32(ki)));
        try std.testing.expect(try col.setDelete(rt_inst, slots[1].ptr.?, TsfgVal.fromI32(ki)));
        try std.testing.expect(!try col.setDelete(rt_inst, slots[1].ptr.?, TsfgVal.fromI32(ki)));
    }
    try std.testing.expectEqual(@as(u32, 50), col.mapSize(slots[0].ptr.?));
    try std.testing.expectEqual(@as(u32, 50), col.setSize(slots[1].ptr.?));

    // Re-insert 400 churn cycles (forces in-place tombstone-only compaction without unbounded growth)
    const cap_before = slots[0].ptr.?.edges.len / 2;
    const set_cap_before = slots[1].ptr.?.edges.len;
    for (0..400) |round| {
        const add_k: i32 = @intCast(1000 + round);
        const del_k: i32 = @intCast(1000 + round - 1);
        try col.mapSetI32(rt_inst, &slots[0].ptr, add_k, TsfgVal.fromI32(add_k + 3));
        try col.setAddI32(rt_inst, &slots[1].ptr, add_k);
        if (round > 0) {
            try std.testing.expect(try col.mapDelete(rt_inst, slots[0].ptr.?, TsfgVal.fromI32(del_k)));
            try std.testing.expect(try col.setDelete(rt_inst, slots[1].ptr.?, TsfgVal.fromI32(del_k)));
        }
    }
    // Live size stays 51 -> capacity must stay bounded (never doubled on pure tombstone churn!)
    try std.testing.expectEqual(@as(u32, 51), col.mapSize(slots[0].ptr.?));
    try std.testing.expectEqual(@as(u32, 51), col.setSize(slots[1].ptr.?));
    try std.testing.expectEqual(cap_before, slots[0].ptr.?.edges.len / 2);
    try std.testing.expectEqual(set_cap_before, slots[1].ptr.?.edges.len);

    // Remaining keys 150..200 and 1399 must all be intact; deleted keys must miss
    for (150..200) |i| {
        const ki: i32 = @intCast(i);
        try std.testing.expectEqual(ki * 7 + 1, (try col.mapGetI32(slots[0].ptr.?, ki)).asI32());
        try std.testing.expect(try col.setHasI32(slots[1].ptr.?, ki));
    }
    try std.testing.expectEqual(@as(i32, 1402), (try col.mapGetI32(slots[0].ptr.?, 1399)).asI32());
    try std.testing.expect(try col.setHasI32(slots[1].ptr.?, 1399));
    try std.testing.expect(!try col.mapHasI32(slots[0].ptr.?, 0));
    try std.testing.expect(!try col.setHasI32(slots[1].ptr.?, 0));

    // Drain to zero -> buckets & tombstones must fully reset to 0!
    for (150..200) |i| {
        const ki: i32 = @intCast(i);
        try std.testing.expect(try col.mapDelete(rt_inst, slots[0].ptr.?, TsfgVal.fromI32(ki)));
        try std.testing.expect(try col.setDelete(rt_inst, slots[1].ptr.?, TsfgVal.fromI32(ki)));
    }
    try std.testing.expect(try col.mapDelete(rt_inst, slots[0].ptr.?, TsfgVal.fromI32(1399)));
    try std.testing.expect(try col.setDelete(rt_inst, slots[1].ptr.?, TsfgVal.fromI32(1399)));
    try std.testing.expectEqual(@as(u32, 0), slots[0].ptr.?.aux_u32);
    try std.testing.expectEqual(@as(u32, 0), slots[0].ptr.?.aux_u32_2);
    try std.testing.expectEqual(@as(u64, 0), slots[0].ptr.?.aux_u64);
    try std.testing.expectEqual(@as(u32, 0), slots[1].ptr.?.aux_u32);
    try std.testing.expectEqual(@as(u32, 0), slots[1].ptr.?.aux_u32_2);
    try std.testing.expectEqual(@as(u64, 0), slots[1].ptr.?.aux_u64);

    // 2. SameValueZero: f64 3.0 key found & updated by mapSetI32(3) and setHasI32(3)
    const f3 = TsfgVal.fromF64Bits(@bitCast(@as(f64, 3.0)));
    try col.mapSet(rt_inst, &slots[0].ptr, f3, TsfgVal.fromI32(30));
    try col.setAdd(rt_inst, &slots[1].ptr, f3);
    try std.testing.expect(try col.mapHasI32(slots[0].ptr.?, 3));
    try std.testing.expect(try col.setHasI32(slots[1].ptr.?, 3));
    try col.mapSetI32(rt_inst, &slots[0].ptr, 3, TsfgVal.fromI32(300));
    try std.testing.expectEqual(@as(u32, 1), col.mapSize(slots[0].ptr.?));
    try std.testing.expectEqual(@as(i32, 300), (try col.mapGet(slots[0].ptr.?, f3)).asI32());
    try col.mapClear(rt_inst, slots[0].ptr.?);
    try col.setClear(rt_inst, slots[1].ptr.?);

    // 3. Old-gen Map/Set with young CompactObj8 keys & values under gc_stress_mode + incremental major mark
    try rt_inst.gc.collectMinor();
    try rt_inst.gc.collectMinor(); // Promote containers to old gen
    try std.testing.expectEqual(gc.Generation.old, slots[0].ptr.?.getGeneration());
    try std.testing.expectEqual(gc.Generation.old, slots[1].ptr.?.getGeneration());

    const obj_a = try rt_inst.gc.allocCompact8(5, false, 1, 0);
    obj_a.getScalars()[0] = 111;
    slots[2].ptr = obj_a;
    // Lazy id29==0 fast-miss must NOT assign an id
    try std.testing.expect(!try col.mapHasRef(slots[0].ptr.?, core_rt.TAG_REF, slots[2].ptr));
    try std.testing.expect(!try col.setHasRef(slots[1].ptr.?, core_rt.TAG_REF, slots[2].ptr));
    try std.testing.expectEqual(@as(u64, 0), slots[2].ptr.?.getExistingStableId());

    const obj_b = try rt_inst.gc.allocCompact8(5, false, 1, 0);
    obj_b.getScalars()[0] = 222;
    slots[3].ptr = obj_b;

    rt_inst.gc.gc_stress_mode = true;
    defer rt_inst.gc.gc_stress_mode = false;
    try rt_inst.gc.beginMajorMark();
    try col.mapSetRef(rt_inst, &slots[0].ptr, core_rt.TAG_REF, slots[2].ptr, TsfgVal.fromManaged(core_rt.TAG_REF, slots[3].ptr.?));
    try col.setAddRef(rt_inst, &slots[1].ptr, core_rt.TAG_REF, slots[2].ptr);
    try rt_inst.gc.collectMinor();
    var steps: usize = 0;
    while (!(try rt_inst.gc.incrementalMarkStep(1))) : (steps += 1) {
        try std.testing.expect(steps < 10000);
    }
    try std.testing.expect(try col.setHasRef(slots[1].ptr.?, core_rt.TAG_REF, slots[2].ptr));
    const got_b = try col.mapGetRef(slots[0].ptr.?, core_rt.TAG_REF, slots[2].ptr);
    try std.testing.expectEqual(@as(u64, 222), got_b.asGcPtr().?.getScalarsConst()[0]);
    try std.testing.expect(try col.mapDelete(rt_inst, slots[0].ptr.?, TsfgVal.fromManaged(core_rt.TAG_REF, slots[2].ptr.?)));
    try std.testing.expect(try col.setDelete(rt_inst, slots[1].ptr.?, TsfgVal.fromManaged(core_rt.TAG_REF, slots[2].ptr.?)));
    try std.testing.expectEqual(@as(u32, 0), col.mapSize(slots[0].ptr.?));
    try std.testing.expectEqual(@as(u32, 0), col.setSize(slots[1].ptr.?));
}

test "Track C Array fast paths: packed i32, packed ref, promotion to boxed, borrow guard, and old->young GC stress" {
    const alloc = std.testing.allocator;
    const rt_inst = try core_rt.R06Runtime.create(alloc, 4 * 1024 * 1024, 4096);
    defer rt_inst.destroy();
    const arr_ops = core_rt.array_ops;

    const a_i32 = try arr_ops.allocPackedArray(rt_inst, @intFromEnum(arr_ops.PackedArrayKind.i32), 0, 0);
    const a_ref = try arr_ops.allocPackedArray(rt_inst, @intCast(arr_ops.ARRAY_FLAG_PACKED_REF), 0, 0);
    const a_box = try arr_ops.allocArray(rt_inst, 0, 0);
    const elem0 = try rt_inst.gc.allocCompact8(9, false, 1, 0);
    elem0.getScalars()[0] = 42;
    var slots = [_]gc.RootSlot{
        .{ .kind = .live_ref, .ptr = a_i32 },
        .{ .kind = .live_ref, .ptr = a_ref },
        .{ .kind = .live_ref, .ptr = a_box },
        .{ .kind = .live_ref, .ptr = elem0 },
        .{ .kind = .nullable_ref, .ptr = null },
    };
    var rf = gc.RootFrame{ .slots = &slots };
    rt_inst.gc.pushRootFrame(&rf);
    defer rt_inst.gc.popRootFrame(&rf);

    // 1. Packed i32 push/set/get/pop across growth boundaries
    for (0..64) |i| {
        const len = try arr_ops.arrayPush(rt_inst, &slots[0].ptr, TsfgVal.fromI32(@intCast(i * 3)));
        try std.testing.expectEqual(@as(u32, @intCast(i + 1)), len);
    }
    try arr_ops.arraySet(rt_inst, &slots[0].ptr, 10, TsfgVal.fromI32(-77));
    try std.testing.expectEqual(@as(i32, -77), (try arr_ops.arrayGet(slots[0].ptr.?, 10)).asI32());
    try std.testing.expectEqual(@as(i32, 63 * 3), (try arr_ops.arrayPop(rt_inst, slots[0].ptr.?)).asI32());
    try std.testing.expectEqual(@as(u32, 63), arr_ops.arrayLen(slots[0].ptr.?));

    // Active span borrow blocks growth (BorrowConflict)
    const sp = try arr_ops.allocSpan(rt_inst, &slots[0].ptr, 0, 4, false);
    slots[4].ptr = sp;
    try std.testing.expectError(error.BorrowConflict, arr_ops.arrayPush(rt_inst, &slots[0].ptr, TsfgVal.fromI32(1)));
    arr_ops.spanRelease(slots[4].ptr.?);
    slots[4].ptr = null;

    // 2. Promote containers to old gen, push young CompactObj8 under minor GC + major mark, then test PACKED_REF -> boxed promotion
    try rt_inst.gc.collectMinor();
    try rt_inst.gc.collectMinor();
    try std.testing.expectEqual(gc.Generation.old, slots[1].ptr.?.getGeneration());
    try std.testing.expectEqual(gc.Generation.old, slots[2].ptr.?.getGeneration());

    for (0..20) |i| {
        const y = try rt_inst.gc.allocCompact8(9, false, 1, 0);
        y.getScalars()[0] = 1000 + i;
        slots[4].ptr = y;
        _ = try arr_ops.arrayPush(rt_inst, &slots[1].ptr, TsfgVal.fromManaged(core_rt.TAG_REF, slots[4].ptr.?));
        _ = try arr_ops.arrayPush(rt_inst, &slots[2].ptr, TsfgVal.fromManaged(core_rt.TAG_REF, slots[4].ptr.?));
    }
    try rt_inst.gc.collectMinor();
    for (0..20) |i| {
        const r1 = try arr_ops.arrayGet(slots[1].ptr.?, @intCast(i));
        const r2 = try arr_ops.arrayGet(slots[2].ptr.?, @intCast(i));
        try std.testing.expectEqual(@as(u64, 1000 + i), r1.asGcPtr().?.getScalarsConst()[0]);
        try std.testing.expectEqual(@as(u64, 1000 + i), r2.asGcPtr().?.getScalarsConst()[0]);
    }
    // Store scalar i32 into PACKED_REF -> transparent promotion to .boxed preserving all prior refs!
    _ = try arr_ops.arrayPush(rt_inst, &slots[1].ptr, TsfgVal.fromI32(999));
    try std.testing.expectEqual(@as(u64, 0), slots[1].ptr.?.aux_u64);
    try std.testing.expectEqual(@as(u32, 21), arr_ops.arrayLen(slots[1].ptr.?));
    try std.testing.expectEqual(@as(u64, 1000), (try arr_ops.arrayGet(slots[1].ptr.?, 0)).asGcPtr().?.getScalarsConst()[0]);
    try std.testing.expectEqual(@as(i32, 999), (try arr_ops.arrayGet(slots[1].ptr.?, 20)).asI32());
    // Overwrite boxed ref slot with scalar clears stale edge safely
    try arr_ops.arraySet(rt_inst, &slots[2].ptr, 0, TsfgVal.fromI32(7));
    try std.testing.expectEqual(@as(?*gc.GcObject, null), slots[2].ptr.?.edges[0]);
    try std.testing.expectEqual(@as(i32, 7), (try arr_ops.arrayGet(slots[2].ptr.?, 0)).asI32());
}

test "Track C Wave 1b: CompactObj8 id29 overflow ext_c8_ids in Map/Set & C-ABI across Moving-GC and major sweep" {
    const alloc = std.testing.allocator;
    const schema = "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee";
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 4096, 1, schema);
    defer eng.destroy();
    const h: ?*anyopaque = eng;
    const col = core_rt.collection_ops;

    // Force id29 overflow so every newly keyed CompactObj8 routes through `ext_c8_ids`
    eng.rt.gc.next_c8_id = gc.CompactObj8.EXT_ID29_SENTINEL;

    const m0 = try col.allocMap(eng.rt);
    const s0 = try col.allocSet(eng.rt);
    const o1 = try eng.rt.gc.allocCompact8(7, false, 1, 0);
    const o2 = try eng.rt.gc.allocCompact8(7, false, 1, 0);
    const o3 = try eng.rt.gc.allocCompact8(7, false, 1, 0);
    const o_miss = try eng.rt.gc.allocCompact8(7, false, 1, 0);
    o1.getScalars()[0] = 1;
    o2.getScalars()[0] = 2;
    o3.getScalars()[0] = 3;

    var slots = [_]gc.RootSlot{
        .{ .kind = .live_ref, .ptr = m0 },
        .{ .kind = .live_ref, .ptr = s0 },
        .{ .kind = .live_ref, .ptr = o1 },
        .{ .kind = .live_ref, .ptr = o2 },
        .{ .kind = .live_ref, .ptr = o3 },
        .{ .kind = .live_ref, .ptr = o_miss },
    };
    var rf = gc.RootFrame{ .slots = &slots };
    eng.rt.gc.pushRootFrame(&rf);
    defer eng.rt.gc.popRootFrame(&rf);

    try col.mapSetRef(eng.rt, &slots[0].ptr, core_rt.TAG_REF, slots[2].ptr, TsfgVal.fromI32(10));
    try col.mapSetRef(eng.rt, &slots[0].ptr, core_rt.TAG_REF, slots[3].ptr, TsfgVal.fromI32(20));
    try col.mapSetRef(eng.rt, &slots[0].ptr, core_rt.TAG_REF, slots[4].ptr, TsfgVal.fromI32(30));
    try col.setAddRef(eng.rt, &slots[1].ptr, core_rt.TAG_REF, slots[2].ptr);
    try col.setAddRef(eng.rt, &slots[1].ptr, core_rt.TAG_REF, slots[3].ptr);
    try col.setAddRef(eng.rt, &slots[1].ptr, core_rt.TAG_REF, slots[4].ptr);

    try std.testing.expectEqual(@as(u32, 3), col.mapSize(slots[0].ptr.?));
    try std.testing.expectEqual(@as(u32, 3), col.setSize(slots[1].ptr.?));
    const id1 = eng.rt.gc.getExistingStableId(slots[2].ptr.?);
    const id2 = eng.rt.gc.getExistingStableId(slots[3].ptr.?);
    const id3 = eng.rt.gc.getExistingStableId(slots[4].ptr.?);
    try std.testing.expect(id1 != 0 and id2 != 0 and id3 != 0);
    try std.testing.expect(id1 != id2 and id2 != id3 and id1 != id3);

    // Relocate across minor GC and promote to old gen
    try eng.rt.gc.collectMinor();
    try eng.rt.gc.collectMinor();
    try std.testing.expectEqual(id1, eng.rt.gc.getExistingStableId(slots[2].ptr.?));
    try std.testing.expectEqual(id2, eng.rt.gc.getExistingStableId(slots[3].ptr.?));
    try std.testing.expectEqual(id3, eng.rt.gc.getExistingStableId(slots[4].ptr.?));

    // Verify `*Gc` & C-ABI lookups distinguish all 3 overflowed objects and miss unassigned key
    try std.testing.expectEqual(@as(i32, 10), (try col.mapGetRefGc(&eng.rt.gc, slots[0].ptr.?, core_rt.TAG_REF, slots[2].ptr)).asI32());
    try std.testing.expectEqual(@as(i32, 20), (try col.mapGetRefGc(&eng.rt.gc, slots[0].ptr.?, core_rt.TAG_REF, slots[3].ptr)).asI32());
    try std.testing.expectEqual(@as(i32, 30), (try col.mapGetRefGc(&eng.rt.gc, slots[0].ptr.?, core_rt.TAG_REF, slots[4].ptr)).asI32());
    try std.testing.expect(!try col.mapHasRefGc(&eng.rt.gc, slots[0].ptr.?, core_rt.TAG_REF, slots[5].ptr));
    try std.testing.expectEqual(@as(i32, 20), rt.tsfg_rt_map_get_ref(h, slots[0].ptr, core_rt.TAG_REF, slots[3].ptr).asI32());
    try std.testing.expectEqual(@as(i32, 1), rt.tsfg_rt_set_has_ref(h, slots[1].ptr, core_rt.TAG_REF, slots[4].ptr));
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_set_has_ref(h, slots[1].ptr, core_rt.TAG_REF, slots[5].ptr));
    try std.testing.expect(try col.mapDelete(eng.rt, slots[0].ptr.?, TsfgVal.fromManaged(core_rt.TAG_REF, slots[3].ptr.?)));
    try std.testing.expect(try col.setDelete(eng.rt, slots[1].ptr.?, TsfgVal.fromManaged(core_rt.TAG_REF, slots[3].ptr.?)));
    try std.testing.expect(!try col.mapHasRefGc(&eng.rt.gc, slots[0].ptr.?, core_rt.TAG_REF, slots[3].ptr));
    try std.testing.expect(try col.mapHasRefGc(&eng.rt.gc, slots[0].ptr.?, core_rt.TAG_REF, slots[2].ptr));
    try std.testing.expect(try col.mapHasRefGc(&eng.rt.gc, slots[0].ptr.?, core_rt.TAG_REF, slots[4].ptr));
    try eng.rt.gc.collectMajorFull();
    try std.testing.expectEqual(@as(i32, 30), (try col.mapGetRefGc(&eng.rt.gc, slots[0].ptr.?, core_rt.TAG_REF, slots[4].ptr)).asI32());
}

test "Track C Wave 2: 32B/16B SIMD + SWAR string scans, zero-copy slice views, lazy hash, and Map/Set string fast paths" {
    const alloc = std.testing.allocator;
    const rt_inst = try core_rt.R06Runtime.create(alloc, 4 * 1024 * 1024, 4096);
    defer rt_inst.destroy();
    const sops = core_rt.string_ops;
    const col = core_rt.collection_ops;

    // 1. 32B/16B SIMD + 8B SWAR scanners across sizes >32, 16..31, 8..15, <8
    const ws_buf = "                                    \t\r\n  {key}";
    const sv_ws = try TsfgStringView.fromStrictUtf8(ws_buf);
    try std.testing.expectEqual(@as(usize, 41), sv_ws.skipJsonWhitespaceSimd(0));
    try std.testing.expectEqual(@as(usize, 41), sv_ws.skipJsonWhitespaceSimd(36));

    const plain_buf = "abcdefghijklmnopqrstuvwxyz0123456789_ABCDEFGHIJKLMNO\"escaped\\end";
    const sv_p = try TsfgStringView.fromStrictUtf8(plain_buf);
    try std.testing.expectEqual(@as(usize, 52), sv_p.scanJsonPlainEndSimd(0));
    try std.testing.expectEqual(@as(usize, 52), sv_p.scanJsonPlainEndSimd(37)); // 15-byte 8B SWAR + scalar path
    try std.testing.expectEqual(@as(usize, 60), sv_p.scanJsonPlainEndSimd(53)); // 7-byte tail to backslash
    try std.testing.expectEqual(@as(usize, 52), TsfgStringView.findByteSimd(plain_buf, 0, '"'));
    try std.testing.expectEqual(@as(usize, 41), TsfgStringView.findSubstrSimd(plain_buf, "EFGH", 0).?);
    try std.testing.expect(TsfgStringView.findSubstrSimd(plain_buf, "MISSING", 0) == null);

    // 2. Lazy hash + empty-operand zero-alloc concat + zero-copy stringSliceView + old-gen zero-copy heap slice
    var s_empty: ?*gc.GcObject = try sops.allocStringUtf8(rt_inst, "");
    var s_long: ?*gc.GcObject = try sops.allocStringUtf8(rt_inst, "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_tail_segment_0123456789");
    try std.testing.expectEqual(@as(u64, 0), s_long.?.aux_u64); // lazy hash stays 0 until hashed!
    try std.testing.expectEqual(s_long.?, try sops.stringConcat(rt_inst, &s_empty, &s_long));
    try std.testing.expectEqual(s_long.?, try sops.stringConcat(rt_inst, &s_long, &s_empty));

    const view = try sops.stringSliceView(s_long.?, 10, 36);
    try std.testing.expectEqualStrings("abcdefghijklmnopqrstuvwxyz", view.slice());
    try std.testing.expectEqual(@intFromPtr(s_long.?.bytes.ptr + 10), @intFromPtr(view.ptr));

    // Promote s_long to old gen -> slice >= 64B with <=4x retention creates zero-copy edge-backed slice!
    var slots = [_]gc.RootSlot{
        .{ .kind = .live_ref, .ptr = s_long },
        .{ .kind = .nullable_ref, .ptr = null },
        .{ .kind = .nullable_ref, .ptr = null },
        .{ .kind = .nullable_ref, .ptr = null },
    };
    var rf = gc.RootFrame{ .slots = &slots };
    rt_inst.gc.pushRootFrame(&rf);
    defer rt_inst.gc.popRootFrame(&rf);
    try rt_inst.gc.collectMinor();
    try rt_inst.gc.collectMinor();
    try std.testing.expectEqual(gc.Generation.old, slots[0].ptr.?.getGeneration());

    const zslice = try sops.stringSlice(rt_inst, &slots[0].ptr, 10, 82);
    slots[1].ptr = zslice;
    try std.testing.expectEqual(@as(usize, 1), zslice.edges.len);
    try std.testing.expectEqual(slots[0].ptr.?, zslice.edges[0].?);
    try std.testing.expectEqual(@intFromPtr(slots[0].ptr.?.bytes.ptr + 10), @intFromPtr(zslice.bytes.ptr));
    try rt_inst.gc.collectMinor();
    try std.testing.expectEqualStrings(slots[0].ptr.?.bytes[10..82], slots[1].ptr.?.bytes);
    try std.testing.expectEqual(@as(u32, 41), try sops.stringSkipJsonWhitespace(try sops.allocStringUtf8(rt_inst, ws_buf), 0));
    try std.testing.expectEqual(@as(u32, 52), try sops.stringScanJsonPlainEnd(try sops.allocStringUtf8(rt_inst, plain_buf), 0));

    // 3. Dedicated Map<string, i32> / Set<string> fast paths with 32B equality, collisions & tombstones
    slots[2].ptr = try col.allocMap(rt_inst);
    slots[3].ptr = try col.allocSet(rt_inst);
    const k_a = try sops.allocStringUtf8(rt_inst, "feature_collection_key_alpha_0123456789");
    const k_a2 = try sops.allocStringUtf8(rt_inst, "feature_collection_key_alpha_0123456789");
    const k_b = try sops.allocStringUtf8(rt_inst, "feature_collection_key_bravo_0123456789");
    try col.mapSet(rt_inst, &slots[2].ptr, TsfgVal.fromManaged(core_rt.TAG_STRING, k_a), TsfgVal.fromI32(11));
    try col.mapSet(rt_inst, &slots[2].ptr, TsfgVal.fromManaged(core_rt.TAG_STRING, k_b), TsfgVal.fromI32(22));
    try col.setAdd(rt_inst, &slots[3].ptr, TsfgVal.fromManaged(core_rt.TAG_STRING, k_a));
    try std.testing.expectEqual(@as(i32, 11), (try col.mapGetGc(&rt_inst.gc, slots[2].ptr.?, TsfgVal.fromManaged(core_rt.TAG_STRING, k_a2))).asI32());
    try std.testing.expect(try col.setHasGc(&rt_inst.gc, slots[3].ptr.?, TsfgVal.fromManaged(core_rt.TAG_STRING, k_a2)));
    try std.testing.expect(try col.mapDelete(rt_inst, slots[2].ptr.?, TsfgVal.fromManaged(core_rt.TAG_STRING, k_a2)));
    try std.testing.expect(try col.setDelete(rt_inst, slots[3].ptr.?, TsfgVal.fromManaged(core_rt.TAG_STRING, k_a2)));
    try std.testing.expectEqual(@as(i32, 22), (try col.mapGetGc(&rt_inst.gc, slots[2].ptr.?, TsfgVal.fromManaged(core_rt.TAG_STRING, k_b))).asI32());
    try std.testing.expect(!try col.setHasGc(&rt_inst.gc, slots[3].ptr.?, TsfgVal.fromManaged(core_rt.TAG_STRING, k_a)));
}

test "Track C Wave 3a: allocSet 2/4 growth to 8/16, tombstones, and zero-RootFrame setValuesArray" {
    const alloc = std.testing.allocator;
    const rt_inst = try core_rt.R06Runtime.create(alloc, 4 * 1024 * 1024, 4096);
    defer rt_inst.destroy();
    const col = core_rt.collection_ops;

    var s_slot: ?*gc.GcObject = try col.allocSet(rt_inst);
    try std.testing.expectEqual(@as(usize, 2), s_slot.?.edges.len);
    try std.testing.expectEqual(@as(usize, 16), s_slot.?.bytes.len);

    // Empty setValuesArray returns empty PACKED_I32
    const empty_vals = try col.setValuesArray(rt_inst, &s_slot);
    try std.testing.expectEqual(@as(u64, 6), empty_vals.aux_u64);
    try std.testing.expectEqual(@as(u32, 0), empty_vals.aux_u32);

    // Insert 2 elements in initial 2/4 table, then force grow to 8/16 on 3rd insert
    try col.setAddI32(rt_inst, &s_slot, 11);
    try col.setAddI32(rt_inst, &s_slot, 22);
    try std.testing.expectEqual(@as(usize, 2), s_slot.?.edges.len);
    try col.setAddI32(rt_inst, &s_slot, 33);
    try std.testing.expectEqual(@as(usize, 8), s_slot.?.edges.len);
    try std.testing.expectEqual(@as(usize, 64), s_slot.?.bytes.len);
    try std.testing.expect(try col.setDelete(rt_inst, s_slot.?, TsfgVal.fromI32(22)));
    try col.setAddI32(rt_inst, &s_slot, 44);
    try std.testing.expectEqual(@as(u32, 3), col.setSize(s_slot.?));

    const vals = try col.setValuesArray(rt_inst, &s_slot);
    try std.testing.expectEqual(@as(u64, 6), vals.aux_u64);
    try std.testing.expectEqual(@as(u32, 3), vals.aux_u32);
    try std.testing.expectEqual(@as(i32, 11), std.mem.readInt(i32, vals.bytes[0..4], .little));
    try std.testing.expectEqual(@as(i32, 33), std.mem.readInt(i32, vals.bytes[4..8], .little));
    try std.testing.expectEqual(@as(i32, 44), std.mem.readInt(i32, vals.bytes[8..12], .little));
}

test "Track C Wave 4a: immutable ASCII string singletons under GC and mapRehashAndGrow with zero-tombstone deleted slot" {
    const alloc = std.testing.allocator;
    const rt_inst = try core_rt.R06Runtime.create(alloc, 4 * 1024 * 1024, 4096);
    defer rt_inst.destroy();
    const sops = core_rt.string_ops;
    const col = core_rt.collection_ops;

    // 1. Static empty & 1-byte ASCII singletons: pointer identity, zero GC heap alloc, non-zero cached Wyhash, GC-safe
    const young_before = rt_inst.gc.young.items.len;
    const e1 = try sops.allocStringUtf8(rt_inst, "");
    const e2 = try sops.allocStringU16(rt_inst, &.{});
    const a1 = try sops.allocStringUtf8(rt_inst, "a");
    const a2 = try sops.allocStringU16(rt_inst, &.{'a'});
    const src = try sops.allocStringUtf8(rt_inst, "ab");
    var src_slot: ?*gc.GcObject = src;
    const s_empty = try sops.stringSlice(rt_inst, &src_slot, 1, 1);
    const s_a = try sops.stringSlice(rt_inst, &src_slot, 0, 1);
    try std.testing.expectEqual(e1, e2);
    try std.testing.expectEqual(e1, s_empty);
    try std.testing.expectEqual(a1, a2);
    try std.testing.expectEqual(a1, s_a);
    try std.testing.expectEqual(young_before + 1, rt_inst.gc.young.items.len); // only "ab" allocated
    try std.testing.expect(e1.aux_u64 != 0 and a1.aux_u64 != 0);
    try std.testing.expectEqual(e1.aux_u64, sops.stringHash(e1));
    try std.testing.expectEqual(a1.aux_u64, sops.stringHash(a1));
    try std.testing.expect(!e1.isCompact8() and !a1.isCompact8());

    var slots = [_]gc.RootSlot{
        .{ .kind = .live_ref, .ptr = e1 },
        .{ .kind = .live_ref, .ptr = a1 },
        .{ .kind = .nullable_ref, .ptr = try col.allocMap(rt_inst) },
        .{ .kind = .nullable_ref, .ptr = try col.allocSet(rt_inst) },
    };
    var rf = gc.RootFrame{ .slots = &slots };
    rt_inst.gc.pushRootFrame(&rf);
    defer rt_inst.gc.popRootFrame(&rf);

    try col.mapSet(rt_inst, &slots[2].ptr, TsfgVal.fromManaged(core_rt.TAG_STRING, e1), TsfgVal.fromI32(1));
    try col.mapSet(rt_inst, &slots[2].ptr, TsfgVal.fromManaged(core_rt.TAG_STRING, a1), TsfgVal.fromI32(2));
    try col.setAddI32(rt_inst, &slots[3].ptr, 7);
    try std.testing.expectEqual(@as(u32, 1), col.setSize(slots[3].ptr.?));
    try std.testing.expect(try col.setHasI32(slots[3].ptr.?, 7));

    try rt_inst.gc.collectMinor();
    try rt_inst.gc.collectMajorFull();
    try std.testing.expectEqual(e1, slots[0].ptr.?);
    try std.testing.expectEqual(a1, slots[1].ptr.?);
    try std.testing.expectEqual(@as(i32, 1), (try col.mapGetGc(&rt_inst.gc, slots[2].ptr.?, TsfgVal.fromManaged(core_rt.TAG_STRING, e2))).asI32());
    try std.testing.expectEqual(@as(i32, 2), (try col.mapGetGc(&rt_inst.gc, slots[2].ptr.?, TsfgVal.fromManaged(core_rt.TAG_STRING, a2))).asI32());

    // 2. mapRehashAndGrow with `aux_u64 == 0` and `aux_u32 < aux_u32_2` (deleted slot whose bucket restored to EMPTY)
    var m_slot: ?*gc.GcObject = try col.allocMap(rt_inst);
    try col.mapSetI32(rt_inst, &m_slot, 10, TsfgVal.fromI32(100));
    try col.mapSetI32(rt_inst, &m_slot, 20, TsfgVal.fromI32(200));
    try col.mapSetI32(rt_inst, &m_slot, 30, TsfgVal.fromI32(300));
    // Delete keys until at least one deletion leaves aux_u32 < aux_u32_2 with aux_u64 == 0
    _ = try col.mapDelete(rt_inst, m_slot.?, TsfgVal.fromI32(20));
    m_slot.?.aux_u64 = 0; // force zero-tombstone state when slot compaction is still required
    try std.testing.expect(m_slot.?.aux_u32 < m_slot.?.aux_u32_2);
    // Insert enough new keys to trigger mapRehashAndGrow and compact out TAG_DELETED_SLOT
    try col.mapSetI32(rt_inst, &m_slot, 40, TsfgVal.fromI32(400));
    try col.mapSetI32(rt_inst, &m_slot, 50, TsfgVal.fromI32(500));
    try col.mapSetI32(rt_inst, &m_slot, 60, TsfgVal.fromI32(600));
    try std.testing.expectEqual(m_slot.?.aux_u32, m_slot.?.aux_u32_2);
    try std.testing.expectEqual(@as(u32, 5), col.mapSize(m_slot.?));
    try std.testing.expectEqual(@as(i32, 100), (try col.mapGetI32(m_slot.?, 10)).asI32());
    try std.testing.expectEqual(core_rt.TAG_UNDEFINED, (try col.mapGetI32(m_slot.?, 20)).tag);
    try std.testing.expectEqual(@as(i32, 300), (try col.mapGetI32(m_slot.?, 30)).asI32());
    try std.testing.expectEqual(@as(i32, 600), (try col.mapGetI32(m_slot.?, 60)).asI32());
}

test "R16 Review Regressions: 500-round Moving-GC + gc_stress, RegionArena half-open rewind, trap enter, stringSlice view, lazy id, resize shrink" {
    const alloc = std.testing.allocator;
    const h = rt.tsfg_engine_create(4 * 1024 * 1024, 100000, 0) orelse return error.OutOfMemory;
    defer rt.tsfg_engine_destroy(h);
    const eng = @as(*TsfgEngine, @ptrCast(@alignCast(h)));
    const col = core_rt.collection_ops;
    const sops = core_rt.string_ops;

    // 1. tsfg_rt_region_enter must NOT return null when trap_code != 0 (otherwise rewind wipes outer live scope).
    const m0 = rt.tsfg_rt_region_enter(h);
    const outer_arr = rt.tsfg_rt_region_alloc_array(h, 0) orelse return error.OutOfMemory;
    const m_live = rt.tsfg_rt_region_enter(h);
    try std.testing.expect(m_live != null);
    eng.aot.trap_code = 1;
    const m_under_trap = rt.tsfg_rt_region_enter(h);
    try std.testing.expect(m_under_trap != null);
    try std.testing.expectEqual(m_live, m_under_trap);
    rt.tsfg_rt_region_rewind(h, m_under_trap, null);
    eng.aot.trap_code = 0;
    try std.testing.expect(eng.rt.gc.region.contains(@ptrCast(@alignCast(outer_arr))));
    rt.tsfg_rt_region_rewind(h, m0, null);

    // 2. Inline-style GcObject with id == 0 gets lazy stable ID in getOrAssignStableId (Map/Set ref keys).
    const r_obj: *gc.GcObject = @ptrCast(@alignCast(rt.tsfg_rt_region_alloc_array(h, 0) orelse return error.OutOfMemory));
    r_obj.id = 0;
    var key_map: ?*gc.GcObject = try col.allocMap(eng.rt);
    var key_set: ?*gc.GcObject = try col.allocSet(eng.rt);
    try col.mapSetRef(eng.rt, &key_map, core_rt.TAG_ARRAY, r_obj, TsfgVal.fromI32(77));
    try col.setAddRef(eng.rt, &key_set, core_rt.TAG_ARRAY, r_obj);
    try std.testing.expect(r_obj.id != 0);
    try std.testing.expectEqual(@as(i32, 77), (try col.mapGetRefGc(&eng.rt.gc, key_map.?, core_rt.TAG_ARRAY, r_obj)).asI32());
    try std.testing.expect(try col.setHasRefGc(&eng.rt.gc, key_set.?, core_rt.TAG_ARRAY, r_obj));
    rt.tsfg_rt_region_rewind(h, m0, null);

    // 3. Adjacent chunk boundary: rewind to chunk 0 end must match chunk 0, never a top-down adjacent chunk 1.
    const raw_buf = try alloc.alignedAlloc(u8, .@"16", 8192);
    defer alloc.free(raw_buf);
    var adj_arena: gc.nursery_mod.RegionArena = .{};
    try adj_arena.active_chunks.append(alloc, .{ .buf = raw_buf[4096..8192], .used_bytes = 4096, .has_edges = false });
    try adj_arena.active_chunks.append(alloc, .{ .buf = raw_buf[0..4096], .used_bytes = 0, .has_edges = false });
    adj_arena.prev_chunks_used = 4096;
    adj_arena.cur_ptr = @alignCast(raw_buf[0..4096].ptr + 128);
    // Target is start of chunk 0 == exact upper end of adjacent chunk 1.
    const saved_ch0_start: [*]align(8) u8 = @alignCast(raw_buf[4096..8192].ptr);
    var dummy_gc = gc.GenGc.init(alloc, 1024 * 1024);
    defer dummy_gc.deinit();
    try adj_arena.rewind(&dummy_gc, saved_ch0_start, null);
    try std.testing.expectEqual(@as(usize, 1), adj_arena.active_chunks.items.len);
    try std.testing.expectEqual(saved_ch0_start, adj_arena.cur_ptr.?);
    adj_arena.active_chunks.clearRetainingCapacity();
    adj_arena.spare_chunks.clearRetainingCapacity();
    adj_arena.deinit(alloc);

    // 4. Region detached shrink does not underflow gc.stats.live_bytes.
    const live_before_shrink = eng.rt.gc.stats.live_bytes;
    const mk_sh = rt.tsfg_rt_region_enter(h);
    var sh_slot: ?*gc.GcObject = try eng.rt.gc.allocRegionArray(0);
    _ = try eng.rt.gc.resizePayload(&sh_slot, 40, 20, 0);
    _ = try eng.rt.gc.resizePayload(&sh_slot, 4, 2, 0);
    try std.testing.expect(sh_slot.?.approx_bytes >= sh_slot.?.block_bytes);
    rt.tsfg_rt_region_rewind(h, mk_sh, null);
    try std.testing.expectEqual(live_before_shrink, eng.rt.gc.stats.live_bytes);

    // 5. Zero-copy stringSlice view stays <= 160B across Minor GC & promotion (no full byte copy explosion).
    var big_src_buf: [2048]u8 = undefined;
    @memset(&big_src_buf, 'x');
    const big_parent = try sops.allocStringUtf8(eng.rt, &big_src_buf);
    var view_roots = [_]gc.RootSlot{
        .{ .kind = .live_ref, .ptr = big_parent },
        .{ .kind = .nullable_ref, .ptr = null },
    };
    var view_frame = gc.RootFrame{ .slots = &view_roots };
    eng.rt.gc.pushRootFrame(&view_frame);
    defer eng.rt.gc.popRootFrame(&view_frame);
    try eng.rt.gc.collectMinor();
    try eng.rt.gc.collectMinor();
    const view_obj = try sops.stringSlice(eng.rt, &view_roots[0].ptr, 10, 1510);
    view_roots[1].ptr = view_obj;
    const parent_bytes_ptr = view_roots[0].ptr.?.bytes.ptr;
    try eng.rt.gc.collectMinor();
    try eng.rt.gc.collectMinor();
    try std.testing.expectEqual(parent_bytes_ptr + 10, view_roots[1].ptr.?.bytes.ptr);
    try std.testing.expect(view_roots[1].ptr.?.block_bytes <= 256);

    // 6. 500-round Moving-GC + tsfg_rt_set_gc_stress(h, 1) stress loop.
    rt.tsfg_rt_set_gc_stress(h, 1);
    defer rt.tsfg_rt_set_gc_stress(h, 0);
    try std.testing.expect(eng.rt.gc.gc_stress_mode);
    const keep_map: ?*gc.GcObject = try col.allocMap(eng.rt);
    const keep_set: ?*gc.GcObject = try col.allocSet(eng.rt);
    var keep_roots = [_]gc.RootSlot{
        .{ .kind = .nullable_ref, .ptr = keep_map },
        .{ .kind = .nullable_ref, .ptr = keep_set },
    };
    var keep_frame = gc.RootFrame{ .slots = &keep_roots };
    eng.rt.gc.pushRootFrame(&keep_frame);
    defer eng.rt.gc.popRootFrame(&keep_frame);
    for (0..500) |round| {
        const rm = rt.tsfg_rt_region_enter(h);
        const r_arr = try eng.rt.gc.allocRegionArray(0);
        const young_c8 = try eng.rt.gc.allocCompact8(7, false, 1, 1);
        young_c8.getScalars()[0] = @intCast(round);
        try eng.rt.gc.writeEdge(r_arr, 0, young_c8);
        try col.mapSetI32(eng.rt, &keep_roots[0].ptr, @intCast(round % 64), TsfgVal.fromI32(@intCast(round)));
        try col.setAddI32(eng.rt, &keep_roots[1].ptr, @intCast(round % 64));
        if (round % 5 == 0) try eng.rt.gc.collectMinor();
        try std.testing.expectEqual(@as(u64, round), r_arr.edges[0].?.getScalars()[0]);
        rt.tsfg_rt_region_rewind(h, rm, null);
    }
    try std.testing.expectEqual(@as(u32, 64), col.mapSize(keep_roots[0].ptr.?));
    try std.testing.expectEqual(@as(u32, 64), col.setSize(keep_roots[1].ptr.?));
    try std.testing.expect(eng.rt.gc.stats.minor_collections >= 500);
}

// ============================================================================
// Wave 3 P1-B: Multi-Tenant UGC Compartment Isolation Tests (Spec Ch.5)
// ============================================================================
test "Wave 3 P1-B: TsfgCompartment isolated GenGc OOM, fuel, call depth, O(1) teardown, and ABI layouts" {
    const alloc = std.testing.allocator;
    const c_comp = rt.c_compartment;
    const c_eng = @import("engine.zig");
    const comp_core = @import("compartment.zig");

    comptime {
        if (@sizeOf(c_eng.FastAotHeader) != 280) @compileError("FastAotHeader != 280 B");
        if (@offsetOf(c_eng.FastAotHeader, "rsv2") != 232) @compileError("FastAotHeader.rsv2 != 232");
        if (@offsetOf(c_eng.FastAotHeader, "rsv3") != 240) @compileError("FastAotHeader.rsv3 != 240");
        if (@offsetOf(c_eng.FastAotHeader, "rsv4") != 248) @compileError("FastAotHeader.rsv4 != 248");
        if (@sizeOf(rt.TsfgHostApi) != 824) @compileError("TsfgHostApi != 824 B (102 slots)");
        if (@sizeOf(c_comp.TsfgCompartmentPolicy) != 120) @compileError("TsfgCompartmentPolicy != 120 B");
        if (@sizeOf(c_comp.TsfgCompartmentStats) != 224) @compileError("TsfgCompartmentStats != 224 B");
        const fn_slot_bytes = @sizeOf(rt.TsfgHostApi) - 8;
        if (fn_slot_bytes / @sizeOf(*const anyopaque) != 102) @compileError("TsfgHostApi slot count != 102");
    }

    const schema = "sha256:7777777777777777777777777777777777777777777777777777777777777777";
    const eng = try TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, schema);
    defer eng.destroy();
    const eng_h: ?*anyopaque = eng;

    const main_live_before = eng.rt.gc.stats.live_bytes;
    const main_next_id_before = eng.rt.gc.next_id;

    // 1. Isolated GenGc max_heap_bytes: tiny compartment heap trips TRAP_OOM (12) without hurting main GC.
    const oom_pol = c_comp.TsfgCompartmentPolicy{
        .struct_size = @sizeOf(c_comp.TsfgCompartmentPolicy),
        .max_heap_bytes = 256,
        .arena_bytes = 4096,
        .frame_fuel_limit = 5000,
        .max_call_depth = 16,
    };
    const comp_oom = c_comp.tsfg_compartment_create(eng_h, &oom_pol).?;
    var st_code: u32 = 99;
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_get_status(comp_oom, &st_code));
    try std.testing.expectEqual(c_comp.TSFG_COMPARTMENT_ACTIVE, st_code);

    var fid_oom: [32]u8 = @splat(0);
    fid_oom[0] = 0x11;
    const bc_oom = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x21)),
        .abi_hash = @as([32]u8, @splat(0x22)),
        .static_schema_hash = @as([32]u8, @splat(0x23)),
        .functions = &.{.{
            .function_id = fid_oom,
            .param_count = 0,
            .reg_count = 4,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .new_obj, .dst = 0, .a = 64, .b = 0, .imm32 = 1 },
                .{ .op = .ret, .a = 0 },
            },
        }},
    });
    defer alloc.free(bc_oom);

    const mod_oom = c_comp.tsfg_compartment_load_module(comp_oom, bc_oom.ptr, bc_oom.len).?;
    var out_i32: i32 = 123;
    const oom_rc = c_comp.tsfg_compartment_call_i32(comp_oom, mod_oom, 0, 0, 0, &out_i32);
    try std.testing.expectEqual(TRAP_OOM, oom_rc);
    try std.testing.expectEqual(@as(i32, 1), c_comp.tsfg_compartment_is_tripped(comp_oom));
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_get_status(comp_oom, &st_code));
    try std.testing.expectEqual(c_comp.TSFG_COMPARTMENT_FAULTED, st_code);
    // Faulted compartment refuses reset_frame (fail-closed)
    try std.testing.expect(c_comp.tsfg_compartment_reset_frame(comp_oom) != 0);

    // Main engine GC completely untouched and healthy!
    try std.testing.expectEqual(main_live_before, eng.rt.gc.stats.live_bytes);
    try std.testing.expectEqual(main_next_id_before, eng.rt.gc.next_id);
    const main_obj = try eng.rt.gc.alloc(5, .class_instance, 2, 0);
    try std.testing.expect(main_obj.getScalars().len == 2);

    // O(1) bulk teardown of faulted compartment (zero leaks under testing.allocator)
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_unload(comp_oom));
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_get_status(comp_oom, &st_code));
    try std.testing.expectEqual(c_comp.TSFG_COMPARTMENT_UNLOADED, st_code);
    const comp_oom_ptr: *comp_core.Compartment = @ptrCast(@alignCast(comp_oom));
    try std.testing.expect(comp_oom_ptr.rt == null);
    c_comp.tsfg_compartment_destroy(comp_oom);

    // 2. frame_fuel_limit + reset_frame + healthy second compartment isolation
    const fuel_pol = c_comp.TsfgCompartmentPolicy{
        .struct_size = @sizeOf(c_comp.TsfgCompartmentPolicy),
        .max_heap_bytes = 256 * 1024,
        .frame_fuel_limit = 5,
        .max_call_depth = 16,
    };
    const comp_fuel = c_comp.tsfg_compartment_create(eng_h, &fuel_pol).?;
    defer c_comp.tsfg_compartment_destroy(comp_fuel);

    const ok_pol = c_comp.TsfgCompartmentPolicy{
        .struct_size = @sizeOf(c_comp.TsfgCompartmentPolicy),
        .max_heap_bytes = 256 * 1024,
        .frame_fuel_limit = 1000,
        .max_call_depth = 16,
    };
    const comp_ok = c_comp.tsfg_compartment_create(eng_h, &ok_pol).?;
    defer c_comp.tsfg_compartment_destroy(comp_ok);

    var fid_loop: [32]u8 = @splat(0);
    fid_loop[0] = 0x12;
    const bc_loop = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x24)),
        .abi_hash = @as([32]u8, @splat(0x25)),
        .static_schema_hash = @as([32]u8, @splat(0x26)),
        .functions = &.{.{
            .function_id = fid_loop,
            .param_count = 1,
            .reg_count = 4,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 1, .imm32 = 0 },
                .{ .op = .fuel, .a = 2 },
                .{ .op = .lt_i32, .dst = 2, .a = 1, .b = 0 },
                .{ .op = .cond_br, .a = 2, .imm32 = 6 },
                .{ .op = .ret, .a = 1 },
                .{ .op = .const_i32, .dst = 3, .imm32 = 1 },
                .{ .op = .add_i32, .dst = 1, .a = 1, .b = 3 },
                .{ .op = .br, .imm32 = 2 },
            },
        }},
    });
    defer alloc.free(bc_loop);

    const mod_fuel = c_comp.tsfg_compartment_load_module(comp_fuel, bc_loop.ptr, bc_loop.len).?;
    const mod_ok = c_comp.tsfg_compartment_load_module(comp_ok, bc_loop.ptr, bc_loop.len).?;

    // Within budget + reset_frame works cleanly
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_call_i32(comp_fuel, mod_fuel, 0, 2, 0, &out_i32));
    try std.testing.expectEqual(@as(i32, 2), out_i32);
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_reset_frame(comp_fuel));
    // Exceeding frame_fuel_limit trips TRAP_FUEL (1)
    try std.testing.expectEqual(TRAP_FUEL, c_comp.tsfg_compartment_call_i32(comp_fuel, mod_fuel, 0, 100, 0, &out_i32));
    try std.testing.expectEqual(@as(i32, 1), c_comp.tsfg_compartment_is_tripped(comp_fuel));

    // Sibling compartment remains unaffected in the same frame!
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_call_i32(comp_ok, mod_ok, 0, 10, 0, &out_i32));
    try std.testing.expectEqual(@as(i32, 10), out_i32);
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_is_tripped(comp_ok));

    // 3. max_call_depth trips TRAP_DEPTH (2)
    const depth_pol = c_comp.TsfgCompartmentPolicy{
        .struct_size = @sizeOf(c_comp.TsfgCompartmentPolicy),
        .max_heap_bytes = 256 * 1024,
        .frame_fuel_limit = 5000,
        .max_call_depth = 3,
    };
    const comp_depth = c_comp.tsfg_compartment_create(eng_h, &depth_pol).?;
    defer c_comp.tsfg_compartment_destroy(comp_depth);

    var fid_rec: [32]u8 = @splat(0);
    fid_rec[0] = 0x13;
    const bc_rec = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x27)),
        .abi_hash = @as([32]u8, @splat(0x28)),
        .static_schema_hash = @as([32]u8, @splat(0x29)),
        .functions = &.{.{
            .function_id = fid_rec,
            .param_count = 1,
            .reg_count = 4,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 1, .imm32 = 1 },
                .{ .op = .sub_i32, .dst = 2, .a = 0, .b = 1 },
                .{ .op = .call_direct, .dst = 3, .a = 2, .b = 1, .imm32 = 0 },
                .{ .op = .ret, .a = 3 },
            },
        }},
    });
    defer alloc.free(bc_rec);

    const mod_depth = c_comp.tsfg_compartment_load_module(comp_depth, bc_rec.ptr, bc_rec.len).?;
    try std.testing.expectEqual(TRAP_DEPTH, c_comp.tsfg_compartment_call_i32(comp_depth, mod_depth, 0, 10, 0, &out_i32));
    try std.testing.expectEqual(@as(i32, 1), c_comp.tsfg_compartment_is_tripped(comp_depth));

    // Reject wrong struct_size on create and stats
    var bad_pol = depth_pol;
    bad_pol.struct_size = 4;
    try std.testing.expect(c_comp.tsfg_compartment_create(eng_h, &bad_pol) == null);
    var bad_stats = c_comp.TsfgCompartmentStats{ .struct_size = 4 };
    try std.testing.expect(c_comp.tsfg_compartment_stats(comp_depth, &bad_stats) != 0);
}

test "Wave 3 P1-B: TsfgCompartment capabilities (r05-verify-cap-denied), ECS masks, and cross-compartment ref barrier" {
    const alloc = std.testing.allocator;
    const c_comp = rt.c_compartment;
    const comp_core = @import("compartment.zig");
    const verifier = @import("../bytecode/verifier.zig");

    const schema = "sha256:8888888888888888888888888888888888888888888888888888888888888888";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 65536, 1, schema);
    defer eng.destroy();
    const eng_h: ?*anyopaque = eng;

    const CapCb = struct {
        fn cb(_: *anyopaque, a: i64, b: i64) i64 {
            return a + b;
        }
    };
    var dummy_ctx: u8 = 0;
    try eng.rt.capabilities.grant(1, "uiDrawText", &dummy_ctx, &CapCb.cb);
    try eng.rt.capabilities.grant(2, "netSendPacket", &dummy_ctx, &CapCb.cb);

    const HostFns = struct {
        fn uiDraw(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const v = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
            if (out) |o| o.* = TsfgVal.fromI32(v + 100);
            return 0;
        }
    };
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_host_fn(eng_h, "uiDrawText", &HostFns.uiDraw));

    const allowed_hosts = [_]?[*:0]const u8{"uiDrawText"};
    const read_ids = [_]u32{ 1, 7, 63, 64, 1024 };
    const write_ids = [_]u32{ 7, 200 };
    const pol = c_comp.TsfgCompartmentPolicy{
        .struct_size = @sizeOf(c_comp.TsfgCompartmentPolicy),
        .max_heap_bytes = 256 * 1024,
        .frame_fuel_limit = 5000,
        .max_call_depth = 16,
        .allowed_host_fns = &allowed_hosts,
        .allowed_host_fn_count = allowed_hosts.len,
        .allowed_ecs_read = &read_ids,
        .allowed_ecs_read_count = read_ids.len,
        .allowed_ecs_write = &write_ids,
        .allowed_ecs_write_count = write_ids.len,
    };
    const comp_h = c_comp.tsfg_compartment_create(eng_h, &pol).?;
    defer c_comp.tsfg_compartment_destroy(comp_h);

    // Non-destructive capability & ECS access mask checks (both <64 bitmask and >=64 sorted set)
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_check_capability(comp_h, "uiDrawText"));
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_check_capability(comp_h, "netSendPacket"));
    var err_buf: [256]u8 = undefined;
    const elen = c_comp.tsfg_compartment_get_last_error(comp_h, &err_buf, err_buf.len);
    try std.testing.expect(std.mem.indexOf(u8, err_buf[0..elen], "r05-verify-cap-denied") != null);

    // Forbidden registration on compartment rejected cleanly
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_register_host_fn(comp_h, "fsWriteSave", &HostFns.uiDraw));

    // ECS read/write allow-lists
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_check_ecs_access(comp_h, 1, 0));
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_check_ecs_access(comp_h, 64, 0));
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_check_ecs_access(comp_h, 1024, 0));
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_check_ecs_access(comp_h, 2, 0));
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_check_ecs_access(comp_h, 2048, 0));
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_check_ecs_access(comp_h, 7, 1));
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_check_ecs_access(comp_h, 200, 1));
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_check_ecs_access(comp_h, 1, 1));
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_check_ecs_access(comp_h, 64, 1));

    // Load-time rejection via `required_capabilities` emits exact `r05-verify-cap-denied`
    var fid_cap: [32]u8 = @splat(0);
    fid_cap[0] = 0x31;
    const bc_cap_denied = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x31)),
        .abi_hash = @as([32]u8, @splat(0x32)),
        .static_schema_hash = @as([32]u8, @splat(0x33)),
        .required_capabilities = &.{ 1, 2 },
        .functions = &.{.{
            .function_id = fid_cap,
            .param_count = 0,
            .reg_count = 2,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .ret, .a = 0 },
            },
        }},
    });
    defer alloc.free(bc_cap_denied);

    var verified_cap = try bytecode.verifyAndPredecode(alloc, bc_cap_denied, null);
    defer verified_cap.deinit();
    const allow_ids = [_]u32{1};
    const vres = verifier.verifyRequiredCapabilities(&verified_cap, &allow_ids);
    try std.testing.expect(!vres.ok);
    try std.testing.expectEqualStrings("r05-verify-cap-denied", vres.code);
    try std.testing.expectEqual(@as(u32, 2), vres.denied_cap_id);

    try std.testing.expect(c_comp.tsfg_compartment_load_module(comp_h, bc_cap_denied.ptr, bc_cap_denied.len) == null);
    const elen2 = c_comp.tsfg_compartment_get_last_error(comp_h, &err_buf, err_buf.len);
    try std.testing.expect(std.mem.indexOf(u8, err_buf[0..elen2], "r05-verify-cap-denied") != null);

    // Load-time rejection via `Op.call_host` unauthorized target emits exact `r05-verify-cap-denied`
    const s_net = [_]u16{ 'n', 'e', 't', 'S', 'e', 'n', 'd', 'P', 'a', 'c', 'k', 'e', 't' };
    const bc_call_host_denied = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x34)),
        .abi_hash = @as([32]u8, @splat(0x35)),
        .static_schema_hash = @as([32]u8, @splat(0x36)),
        .const_pool_str = &.{&s_net},
        .force_v3 = true,
        .functions = &.{.{
            .function_id = fid_cap,
            .param_count = 0,
            .reg_count = 2,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .call_host, .dst = 0, .a = 0, .b = 0, .imm32 = 0 },
                .{ .op = .ret, .a = 0 },
            },
        }},
    });
    defer alloc.free(bc_call_host_denied);
    try std.testing.expect(c_comp.tsfg_compartment_load_module(comp_h, bc_call_host_denied.ptr, bc_call_host_denied.len) == null);
    const elen3 = c_comp.tsfg_compartment_get_last_error(comp_h, &err_buf, err_buf.len);
    try std.testing.expect(std.mem.indexOf(u8, err_buf[0..elen3], "r05-verify-cap-denied") != null);

    // Allowed `Op.call_host` executes cleanly, and dynamic unauthorized `call_host` hook trips with `r05-verify-cap-denied`
    const s_ui = [_]u16{ 'u', 'i', 'D', 'r', 'a', 'w', 'T', 'e', 'x', 't' };
    const bc_ok_host = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x37)),
        .abi_hash = @as([32]u8, @splat(0x38)),
        .static_schema_hash = @as([32]u8, @splat(0x39)),
        .const_pool_str = &.{&s_ui},
        .force_v3 = true,
        .functions = &.{.{
            .function_id = fid_cap,
            .param_count = 1,
            .reg_count = 4,
            .is_exported = true,
            .name = "draw",
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .call_host, .dst = 1, .a = 0, .b = 1, .imm32 = 0 },
                .{ .op = .ret, .a = 1 },
            },
        }},
    });
    defer alloc.free(bc_ok_host);
    const ok_mod = c_comp.tsfg_compartment_load_module(comp_h, bc_ok_host.ptr, bc_ok_host.len).?;
    var call_out: TsfgVal = TsfgVal.undef();
    const call_arg = [_]TsfgVal{TsfgVal.fromI32(23)};
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_call(comp_h, ok_mod, "draw", &call_arg, 1, &call_out));
    try std.testing.expectEqual(@as(i32, 123), call_out.asI32());

    // Passing a managed GC reference from host into compartment MUST be rejected!
    const host_obj = try eng.rt.gc.alloc(99, .class_instance, 1, 0);
    const bad_arg = [_]TsfgVal{TsfgVal.fromManaged(core_rt.TAG_REF, host_obj)};
    try std.testing.expectEqual(TRAP_INVALID_HANDLE, c_comp.tsfg_compartment_call(comp_h, ok_mod, "draw", &bad_arg, 1, &call_out));
    try std.testing.expectEqual(@as(i32, 1), c_comp.tsfg_compartment_is_tripped(comp_h));

    // Separate compartment dynamic `call_host` hook denial directly emits `r05-verify-cap-denied` + trips
    const comp_dyn = c_comp.tsfg_compartment_create(eng_h, &pol).?;
    defer c_comp.tsfg_compartment_destroy(comp_dyn);
    const dyn_mod = c_comp.tsfg_compartment_load_module(comp_dyn, bc_ok_host.ptr, bc_ok_host.len).?;
    const dyn_cm: *comp_core.CompartmentModule = @ptrCast(@alignCast(dyn_mod));
    const hook = dyn_cm.inst.host_fn_hook.?;
    const hr = hook.call_fn(hook.ctx, dyn_cm.inst, &s_net, &.{});
    try std.testing.expect(hr.handled and hr.trapped);
    try std.testing.expectEqualStrings("r05-verify-cap-denied", hr.trap_code);
    try std.testing.expectEqual(@as(i32, 1), c_comp.tsfg_compartment_is_tripped(comp_dyn));
}

test "Wave 3 P1-B: ADR-0017 tripwire skips catch/finally, discards pending hooks, fires rollback token, and auto-unloads" {
    const alloc = std.testing.allocator;
    const c_comp = rt.c_compartment;

    const schema = "sha256:9999999999999999999999999999999999999999999999999999999999999999";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 65536, 1, schema);
    defer eng.destroy();
    const eng_h: ?*anyopaque = eng;

    const HookState = struct {
        comp_h: ?*anyopaque = null,
        handler_ran: u32 = 0,
        discard_calls: u32 = 0,
        rollback_calls: u32 = 0,
        rollback_token_seen: u64 = 0,
        fault_calls: u32 = 0,
        fault_code_seen: i32 = 0,
        fault_reason_buf: [128]u8 = @splat(0),
        fault_reason_len: usize = 0,

        fn onDiscard(ud: ?*anyopaque) callconv(.c) void {
            const st: *@This() = @ptrCast(@alignCast(ud.?));
            st.discard_calls += 1;
        }
        fn onRollback(ud: ?*anyopaque, token: u64) callconv(.c) void {
            const st: *@This() = @ptrCast(@alignCast(ud.?));
            st.rollback_calls += 1;
            st.rollback_token_seen = token;
        }
        fn onFault(ud: ?*anyopaque, trap_code: i32, reason_ptr: [*]const u8, reason_len: usize, _: u32, _: u32) callconv(.c) void {
            const st: *@This() = @ptrCast(@alignCast(ud.?));
            st.fault_calls += 1;
            st.fault_code_seen = trap_code;
            const n = @min(reason_len, st.fault_reason_buf.len);
            @memcpy(st.fault_reason_buf[0..n], reason_ptr[0..n]);
            st.fault_reason_len = n;
        }
        fn markHandler(_: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out: ?*TsfgVal) callconv(.c) i32 {
            // Look up via engine user_data so callback stays context-free
            if (out) |o| o.* = TsfgVal.fromI32(1);
            return 0;
        }
        fn tripNow(e: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, _: ?*TsfgVal) callconv(.c) i32 {
            const eng_ptr: *TsfgEngine = @ptrCast(@alignCast(e.?));
            const st: *@This() = @ptrCast(@alignCast(eng_ptr.user_data.?));
            _ = c_comp.tsfg_compartment_trip(st.comp_h, rt.TRAP_FUEL, "r01-t-fuel");
            return 0;
        }
        fn markHandlerWithUd(e: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const eng_ptr: *TsfgEngine = @ptrCast(@alignCast(e.?));
            const st: *@This() = @ptrCast(@alignCast(eng_ptr.user_data.?));
            st.handler_ran += 1;
            if (out) |o| o.* = TsfgVal.fromI32(1);
            return 0;
        }
    };
    var hs = HookState{};
    rt.tsfg_engine_set_user_data(eng_h, &hs);
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_host_fn(eng_h, "tripNow", &HookState.tripNow));
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_host_fn(eng_h, "markHandler", &HookState.markHandlerWithUd));

    const allowed_hosts = [_]?[*:0]const u8{ "tripNow", "markHandler" };
    const pol = c_comp.TsfgCompartmentPolicy{
        .struct_size = @sizeOf(c_comp.TsfgCompartmentPolicy),
        .max_heap_bytes = 256 * 1024,
        .frame_fuel_limit = 5000,
        .max_call_depth = 16,
        .allowed_host_fns = &allowed_hosts,
        .allowed_host_fn_count = allowed_hosts.len,
        .max_consecutive_faults = 1, // auto-transition faulted -> unloaded!
        .callback_user_data = &hs,
        .discard_pending_fn = &HookState.onDiscard,
        .rollback_fn = &HookState.onRollback,
        .fault_callback_fn = &HookState.onFault,
        .mod_name = "untrusted_mod.tbc",
    };
    const comp_h = c_comp.tsfg_compartment_create(eng_h, &pol).?;
    defer c_comp.tsfg_compartment_destroy(comp_h);
    hs.comp_h = comp_h;
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_set_rollback_token(comp_h, 0xCAFE_BABE_1234_5678));

    // try { call_host("tripNow"); } catch { call_host("markHandler"); } finally { call_host("markHandler"); }
    const s_trip = [_]u16{ 't', 'r', 'i', 'p', 'N', 'o', 'w' };
    const s_mark = [_]u16{ 'm', 'a', 'r', 'k', 'H', 'a', 'n', 'd', 'l', 'e', 'r' };
    var fid_tw: [32]u8 = @splat(0);
    fid_tw[0] = 0x41;
    const bc_tw = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x41)),
        .abi_hash = @as([32]u8, @splat(0x42)),
        .static_schema_hash = @as([32]u8, @splat(0x43)),
        .const_pool_str = &.{ &s_trip, &s_mark },
        .force_v3 = true,
        .functions = &.{.{
            .function_id = fid_tw,
            .param_count = 0,
            .reg_count = 4,
            .is_exported = true,
            .name = "run",
            .handlers = &.{
                .{ .try_start = 1, .try_end = 2, .handler_pc = 3, .is_finally = false },
                .{ .try_start = 1, .try_end = 2, .handler_pc = 5, .is_finally = true },
            },
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .call_host, .dst = 0, .a = 0, .b = 0, .imm32 = 0 }, // pc 1: tripwire!
                .{ .op = .ret, .a = 0 },
                .{ .op = .call_host, .dst = 1, .a = 0, .b = 0, .imm32 = 1 }, // pc 3: catch handler (MUST SKIP)
                .{ .op = .ret, .a = 1 },
                .{ .op = .call_host, .dst = 2, .a = 0, .b = 0, .imm32 = 1 }, // pc 5: finally handler (MUST SKIP)
                .{ .op = .ret, .a = 2 },
            },
        }},
    });
    defer alloc.free(bc_tw);

    const mod_tw = c_comp.tsfg_compartment_load_module(comp_h, bc_tw.ptr, bc_tw.len).?;
    var tw_out: TsfgVal = TsfgVal.undef();
    try std.testing.expectEqual(TRAP_FUEL, c_comp.tsfg_compartment_call(comp_h, mod_tw, "run", null, 0, &tw_out));

    // User catch AND finally handlers MUST have been skipped completely!
    try std.testing.expectEqual(@as(u32, 0), hs.handler_ran);
    // Discard, rollback (with exact SnapshotRing token), and fault telemetry each fired once!
    try std.testing.expectEqual(@as(u32, 1), hs.discard_calls);
    try std.testing.expectEqual(@as(u32, 1), hs.rollback_calls);
    try std.testing.expectEqual(@as(u64, 0xCAFE_BABE_1234_5678), hs.rollback_token_seen);
    try std.testing.expectEqual(@as(u32, 1), hs.fault_calls);
    try std.testing.expectEqual(TRAP_FUEL, hs.fault_code_seen);
    try std.testing.expectEqualStrings("r01-t-fuel", hs.fault_reason_buf[0..hs.fault_reason_len]);

    // max_consecutive_faults == 1 auto-transitioned compartment to UNLOADED while preserving stats!
    var st_final: u32 = 0;
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_get_status(comp_h, &st_final));
    try std.testing.expectEqual(c_comp.TSFG_COMPARTMENT_UNLOADED, st_final);
    var stats = c_comp.TsfgCompartmentStats{ .struct_size = @sizeOf(c_comp.TsfgCompartmentStats) };
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_stats(comp_h, &stats));
    try std.testing.expectEqual(c_comp.TSFG_COMPARTMENT_UNLOADED, stats.state);
    try std.testing.expectEqual(@as(u32, 1), stats.is_tripped);
    try std.testing.expectEqual(@as(u32, 1), stats.fault_count);
    try std.testing.expectEqual(TRAP_FUEL, stats.last_trap_code);
    try std.testing.expectEqual(@as(u64, 1), stats.rollback_count);
    try std.testing.expectEqual(@as(u64, 1), stats.discard_count);
    try std.testing.expectEqual(@as(u32, 0), stats.loaded_modules);

    // Idempotent second trip does not double-fire discard/rollback/fault callbacks.
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_trip(comp_h, TRAP_OOM, "r05-execution-abort-oom"));
    try std.testing.expectEqual(@as(u32, 1), hs.discard_calls);
    try std.testing.expectEqual(@as(u32, 1), hs.rollback_calls);
    try std.testing.expectEqual(@as(u32, 1), hs.fault_calls);
}

test "Wave 3 P1-B: load-time bytecode ECS op guard & .tmeta ecsSystems/CommandBuffer policy (r05-verify-cap-denied)" {
    const alloc = std.testing.allocator;
    const c_comp = rt.c_compartment;
    const c_ecs = rt.c_ecs;

    const schema = "sha256:abababababababababababababababababababababababababababababababab";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 65536, 1, schema);
    defer eng.destroy();
    const eng_h: ?*anyopaque = eng;

    // Register real engine components: CombatLog (0 -> unused or skip), CombatLog=1, Health=2
    _ = c_ecs.tsfg_ecs_register_component(eng_h, "Placeholder", 4, 4);
    try std.testing.expectEqual(@as(i32, 1), c_ecs.tsfg_ecs_register_component(eng_h, "CombatLog", 8, 4));
    try std.testing.expectEqual(@as(i32, 2), c_ecs.tsfg_ecs_register_component(eng_h, "Health", 4, 4));

    // Read-only Damage Meter: allowed_ecs_read=[1, 2], allowed_ecs_write=[]
    const ro_reads = [_]u32{ 1, 2 };
    const dm_pol = c_comp.TsfgCompartmentPolicy{
        .struct_size = @sizeOf(c_comp.TsfgCompartmentPolicy),
        .max_heap_bytes = 256 * 1024,
        .frame_fuel_limit = 5000,
        .max_call_depth = 16,
        .allowed_ecs_read = &ro_reads,
        .allowed_ecs_read_count = ro_reads.len,
        .allowed_ecs_write = null,
        .allowed_ecs_write_count = 0,
    };
    const comp_dm = c_comp.tsfg_compartment_create(eng_h, &dm_pol).?;
    defer c_comp.tsfg_compartment_destroy(comp_dm);

    // Zero-ECS compartment: allowed_ecs_read=[], allowed_ecs_write=[]
    const zero_pol = c_comp.TsfgCompartmentPolicy{
        .struct_size = @sizeOf(c_comp.TsfgCompartmentPolicy),
        .max_heap_bytes = 256 * 1024,
        .frame_fuel_limit = 5000,
        .max_call_depth = 16,
    };
    const comp_zero = c_comp.tsfg_compartment_create(eng_h, &zero_pol).?;
    defer c_comp.tsfg_compartment_destroy(comp_zero);

    var fid: [32]u8 = @splat(0);
    fid[0] = 0x51;
    var err_buf: [256]u8 = undefined;

    // 1. Bytecode write ops rejected on read-only Damage Meter: ecs_col_set, macro_soa_ecs (store), vcol_add_f32
    const bc_set = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x51)),
        .abi_hash = @as([32]u8, @splat(0x52)),
        .static_schema_hash = @as([32]u8, @splat(0x53)),
        .force_v3 = true,
        .functions = &.{.{
            .function_id = fid,
            .param_count = 2,
            .reg_count = 4,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .ecs_col_set, .dst = 0, .a = 0, .b = 1, .imm32 = 0 },
                .{ .op = .ret, .a = 0 },
            },
        }},
    });
    defer alloc.free(bc_set);
    try std.testing.expect(c_comp.tsfg_compartment_load_module(comp_dm, bc_set.ptr, bc_set.len) == null);
    var elen = c_comp.tsfg_compartment_get_last_error(comp_dm, &err_buf, err_buf.len);
    try std.testing.expect(std.mem.indexOf(u8, err_buf[0..elen], "r05-verify-cap-denied") != null);

    const bc_macro_w = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x54)),
        .abi_hash = @as([32]u8, @splat(0x52)),
        .static_schema_hash = @as([32]u8, @splat(0x53)),
        .force_v3 = true,
        .functions = &.{.{
            .function_id = fid,
            .param_count = 2,
            .reg_count = 4,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .macro_soa_ecs, .dst = 2, .a = 0, .b = 1, .imm32 = bytecode.packSoaMacro(@intFromEnum(bytecode.MacroSoaEcs.soa_load_add_store_f32), 0, 0, 0, 0) },
                .{ .op = .ret, .a = 2 },
            },
        }},
    });
    defer alloc.free(bc_macro_w);
    try std.testing.expect(c_comp.tsfg_compartment_load_module(comp_dm, bc_macro_w.ptr, bc_macro_w.len) == null);
    elen = c_comp.tsfg_compartment_get_last_error(comp_dm, &err_buf, err_buf.len);
    try std.testing.expect(std.mem.indexOf(u8, err_buf[0..elen], "r05-verify-cap-denied") != null);

    const bc_vcol = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x55)),
        .abi_hash = @as([32]u8, @splat(0x52)),
        .static_schema_hash = @as([32]u8, @splat(0x53)),
        .force_v3 = true,
        .functions = &.{.{
            .function_id = fid,
            .param_count = 1,
            .reg_count = 4,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .vcol_add_f32, .dst = bytecode.packVcolDst(0, 0, false), .a = 0, .b = 0xFFFF, .imm32 = bytecode.packVcolSrc(0, 0, 1, 0) },
                .{ .op = .ret, .a = 0 },
            },
        }},
    });
    defer alloc.free(bc_vcol);
    try std.testing.expect(c_comp.tsfg_compartment_load_module(comp_dm, bc_vcol.ptr, bc_vcol.len) == null);
    elen = c_comp.tsfg_compartment_get_last_error(comp_dm, &err_buf, err_buf.len);
    try std.testing.expect(std.mem.indexOf(u8, err_buf[0..elen], "r05-verify-cap-denied") != null);

    // 2. Read-only bytecode ECS ops pass Damage Meter but are rejected on Zero-ECS compartment
    const bc_get = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x56)),
        .abi_hash = @as([32]u8, @splat(0x52)),
        .static_schema_hash = @as([32]u8, @splat(0x53)),
        .force_v3 = true,
        .functions = &.{.{
            .function_id = fid,
            .param_count = 2,
            .reg_count = 4,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .ecs_col_get, .dst = 2, .a = 0, .b = 1, .imm32 = 0 },
                .{ .op = .ret, .a = 2 },
            },
        }},
    });
    defer alloc.free(bc_get);
    try std.testing.expect(c_comp.tsfg_compartment_load_module(comp_dm, bc_get.ptr, bc_get.len) != null);
    try std.testing.expect(c_comp.tsfg_compartment_load_module(comp_zero, bc_get.ptr, bc_get.len) == null);
    elen = c_comp.tsfg_compartment_get_last_error(comp_zero, &err_buf, err_buf.len);
    try std.testing.expect(std.mem.indexOf(u8, err_buf[0..elen], "r05-verify-cap-denied") != null);

    const bc_len = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x57)),
        .abi_hash = @as([32]u8, @splat(0x52)),
        .static_schema_hash = @as([32]u8, @splat(0x53)),
        .force_v3 = true,
        .functions = &.{.{
            .function_id = fid,
            .param_count = 1,
            .reg_count = 4,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .ecs_chunk_len, .dst = 1, .a = 0, .b = 0, .imm32 = 0 },
                .{ .op = .ret, .a = 1 },
            },
        }},
    });
    defer alloc.free(bc_len);
    try std.testing.expect(c_comp.tsfg_compartment_load_module(comp_zero, bc_len.ptr, bc_len.len) == null);
    elen = c_comp.tsfg_compartment_get_last_error(comp_zero, &err_buf, err_buf.len);
    try std.testing.expect(std.mem.indexOf(u8, err_buf[0..elen], "r05-verify-cap-denied") != null);

    // 3. `.tmeta` per-component & CommandBuffer policy checks on read-only Damage Meter
    const tmeta_ok =
        \\{"ecsSystems":[{"name":"meter","accesses":[{"component":"CombatLog","componentId":"1","access":"read"},{"component":"Health","componentId":"sha256:health","access":"lookup_read"}]}]}
    ;
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_verify_tmeta(comp_dm, tmeta_ok.ptr, tmeta_ok.len));
    try std.testing.expect(c_comp.tsfg_compartment_load_module_with_tmeta(comp_dm, bc_get.ptr, bc_get.len, tmeta_ok.ptr, tmeta_ok.len) != null);

    const tmeta_write_health =
        \\{"ecsSystems":[{"name":"cheat","accesses":[{"component":"Health","componentId":"2","access":"write"}]}]}
    ;
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_verify_tmeta(comp_dm, tmeta_write_health.ptr, tmeta_write_health.len));
    elen = c_comp.tsfg_compartment_get_last_error(comp_dm, &err_buf, err_buf.len);
    try std.testing.expect(std.mem.indexOf(u8, err_buf[0..elen], "r05-verify-cap-denied") != null);
    try std.testing.expect(c_comp.tsfg_compartment_load_module_with_tmeta(comp_dm, bc_get.ptr, bc_get.len, tmeta_write_health.ptr, tmeta_write_health.len) == null);

    const tmeta_lookup_write =
        \\{"ecsSystems":[{"name":"lookupCheat","accesses":[{"component":"Health","componentId":"2","access":"lookup_write"}]}]}
    ;
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_verify_tmeta(comp_dm, tmeta_lookup_write.ptr, tmeta_lookup_write.len));

    const tmeta_cmd =
        \\{"ecsSystems":[{"name":"despawner","commandParam":"cmds","accesses":[{"component":"Health","componentId":"2","access":"read"}]}]}
    ;
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_verify_tmeta(comp_dm, tmeta_cmd.ptr, tmeta_cmd.len));
    elen = c_comp.tsfg_compartment_get_last_error(comp_dm, &err_buf, err_buf.len);
    try std.testing.expect(std.mem.indexOf(u8, err_buf[0..elen], "r05-verify-cap-denied") != null);

    const tmeta_bad_json = "{not valid json";
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_verify_tmeta(comp_dm, tmeta_bad_json.ptr, tmeta_bad_json.len));

    const tmeta_unknown_comp =
        \\{"ecsSystems":[{"name":"mystery","accesses":[{"component":"SecretVault","componentId":"sha256:secret","access":"read"}]}]}
    ;
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_verify_tmeta(comp_dm, tmeta_unknown_comp.ptr, tmeta_unknown_comp.len));

    // Read-only macro_soa_ecs passes Damage Meter, fails Zero-ECS
    const bc_macro_r = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x58)),
        .abi_hash = @as([32]u8, @splat(0x52)),
        .static_schema_hash = @as([32]u8, @splat(0x53)),
        .force_v3 = true,
        .functions = &.{.{
            .function_id = fid,
            .param_count = 2,
            .reg_count = 4,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .macro_soa_ecs, .dst = 2, .a = 0, .b = 1, .imm32 = bytecode.packSoaMacro(@intFromEnum(bytecode.MacroSoaEcs.soa_load2_add_i32), 0, 0, 1, 0) },
                .{ .op = .ret, .a = 2 },
            },
        }},
    });
    defer alloc.free(bc_macro_r);
    try std.testing.expect(c_comp.tsfg_compartment_load_module(comp_dm, bc_macro_r.ptr, bc_macro_r.len) != null);
    try std.testing.expect(c_comp.tsfg_compartment_load_module(comp_zero, bc_macro_r.ptr, bc_macro_r.len) == null);
}

test "Compartment regressions: re-entrant destroy in on_trip_cb, Op.host_call trip trampoline, canonical tsfg.tmeta queries rejection, and trap code/AOT preservation" {
    const alloc = std.testing.allocator;
    const c_comp = rt.c_compartment;
    const c_ecs = rt.c_ecs;

    const schema = "sha256:cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 65536, 1, schema);
    defer eng.destroy();
    const eng_h: ?*anyopaque = eng;

    _ = c_ecs.tsfg_ecs_register_component(eng_h, "Pos", 8, 4);
    _ = c_ecs.tsfg_ecs_register_component(eng_h, "Health", 4, 4);

    // 1. Canonical tsfg.tmeta envelope: empty .tmeta denied, queries[] write/read/commandBuffer & ecsV3 fail-closed
    const ro_reads = [_]u32{0};
    const q_pol = c_comp.TsfgCompartmentPolicy{
        .struct_size = @sizeOf(c_comp.TsfgCompartmentPolicy),
        .max_heap_bytes = 256 * 1024,
        .frame_fuel_limit = 5000,
        .max_call_depth = 16,
        .allowed_ecs_read = &ro_reads,
        .allowed_ecs_read_count = ro_reads.len,
    };
    const comp_q = c_comp.tsfg_compartment_create(eng_h, &q_pol).?;
    defer c_comp.tsfg_compartment_destroy(comp_q);

    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_verify_tmeta(comp_q, null, 0));

    const env_ok =
        \\{"family":"tsfg.tmeta","payload":"{\"components\":[\"Pos\"],\"queries\":[{\"name\":\"reader\",\"reads\":[\"Pos\"],\"writes\":[]}]}"}
    ;
    try std.testing.expectEqual(@as(i32, 0), c_comp.tsfg_compartment_verify_tmeta(comp_q, env_ok.ptr, env_ok.len));

    const env_write_denied =
        \\{"family":"tsfg.tmeta","payload":"{\"components\":[\"Pos\",\"Health\"],\"queries\":[{\"name\":\"mutator\",\"reads\":[\"Pos\"],\"writes\":[\"Health\"]}]}"}
    ;
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_verify_tmeta(comp_q, env_write_denied.ptr, env_write_denied.len));

    const env_cmd_denied =
        \\{"family":"tsfg.tmeta","payload":"{\"queries\":[{\"name\":\"spawner\",\"reads\":[\"Pos\"],\"commandBuffer\":true}]}"}
    ;
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_verify_tmeta(comp_q, env_cmd_denied.ptr, env_cmd_denied.len));

    const env_bad_entry =
        \\{"family":"tsfg.tmeta","payload":"{\"ecsSystems\":[{\"name\":\"bad\",\"accesses\":[{\"component\":\"Pos\",\"access\":\"mystery\"}]}]}"}
    ;
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_verify_tmeta(comp_q, env_bad_entry.ptr, env_bad_entry.len));

    const env_v3_obs_denied =
        \\{"family":"tsfg.tmeta","payload":"{\"ecsV3\":{\"observers\":[{\"component\":\"Health\"}]}}"}
    ;
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_verify_tmeta(comp_q, env_v3_obs_denied.ptr, env_v3_obs_denied.len));

    // 2. Op.host_call trip trampoline blocks execution after trip and rejects direct tripped invoke
    const CapState = struct {
        comp_h: ?*anyopaque = null,
        calls: u32 = 0,
        fn cb(ctx: *anyopaque, a0: i64, a1: i64) i64 {
            const st: *@This() = @ptrCast(@alignCast(ctx));
            st.calls += 1;
            _ = c_comp.tsfg_compartment_trip(st.comp_h, TRAP_FUEL, "r01-t-fuel");
            return a0 + a1;
        }
    };
    var cap_st = CapState{};
    try eng.rt.capabilities.grant(7, "tripCap", &cap_st, &CapState.cb);

    const allowed_cap = [_]?[*:0]const u8{"tripCap"};
    const cap_pol = c_comp.TsfgCompartmentPolicy{
        .struct_size = @sizeOf(c_comp.TsfgCompartmentPolicy),
        .max_heap_bytes = 256 * 1024,
        .frame_fuel_limit = 5000,
        .max_call_depth = 16,
        .allowed_host_fns = &allowed_cap,
        .allowed_host_fn_count = allowed_cap.len,
    };
    const comp_cap = c_comp.tsfg_compartment_create(eng_h, &cap_pol).?;
    defer c_comp.tsfg_compartment_destroy(comp_cap);
    cap_st.comp_h = comp_cap;

    var fid_cap: [32]u8 = @splat(0);
    fid_cap[0] = 0x61;
    const bc_cap = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x61)),
        .abi_hash = @as([32]u8, @splat(0x62)),
        .static_schema_hash = @as([32]u8, @splat(0x63)),
        .force_v3 = true,
        .functions = &.{.{
            .function_id = fid_cap,
            .param_count = 2,
            .reg_count = 4,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .host_call, .dst = 2, .a = 0, .b = 1, .imm32 = 7 },
                .{ .op = .ret, .a = 2 },
            },
        }},
    });
    defer alloc.free(bc_cap);
    const mod_cap = c_comp.tsfg_compartment_load_module(comp_cap, bc_cap.ptr, bc_cap.len).?;
    var cap_out: i32 = 0;
    try std.testing.expectEqual(TRAP_FUEL, c_comp.tsfg_compartment_call_i32(comp_cap, mod_cap, 0, 3, 4, &cap_out));
    try std.testing.expectEqual(@as(u32, 1), cap_st.calls);
    const comp_cap_ptr: *@import("compartment.zig").Compartment = @ptrCast(@alignCast(comp_cap));
    try std.testing.expectError(error.CapabilityDenied, comp_cap_ptr.rt.?.capabilities.invoke(7, 1, 2));
    try std.testing.expectEqual(@as(u32, 1), cap_st.calls);

    // 3. Re-entrant destroy inside on_trip_cb + preserve TRAP_CAPABILITY_DENIED (17) + save/restore parent AOT trap state
    const ReentState = struct {
        comp_h: ?*anyopaque = null,
        on_trip_fired: u32 = 0,
        fn onFault(ud: ?*anyopaque, trap_code: i32, _: [*]const u8, _: usize, _: u32, _: u32) callconv(.c) void {
            const st: *@This() = @ptrCast(@alignCast(ud.?));
            st.on_trip_fired += 1;
            if (trap_code == TRAP_FUEL) {
                c_comp.tsfg_compartment_destroy(st.comp_h);
            }
        }
        fn clobberAot(e: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out: ?*TsfgVal) callconv(.c) i32 {
            const eng_ptr: *TsfgEngine = @ptrCast(@alignCast(e.?));
            eng_ptr.aot.trap_code = TRAP_BOUNDS;
            eng_ptr.aot.has_exc = true;
            eng_ptr.aot.exc_val = TsfgVal.fromI32(999);
            if (out) |o| o.* = TsfgVal.fromI32(77);
            return 0;
        }
    };
    eng.aot.trap_code = TRAP_NONE;
    eng.aot.has_exc = false;
    eng.aot.exc_val = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_host_fn(eng_h, "clobberAot", &ReentState.clobberAot));

    const allowed_reent = [_]?[*:0]const u8{"clobberAot"};
    var rs = ReentState{};
    const reent_pol = c_comp.TsfgCompartmentPolicy{
        .struct_size = @sizeOf(c_comp.TsfgCompartmentPolicy),
        .max_heap_bytes = 256 * 1024,
        .frame_fuel_limit = 2,
        .max_call_depth = 16,
        .allowed_host_fns = &allowed_reent,
        .allowed_host_fn_count = allowed_reent.len,
        .callback_user_data = &rs,
        .fault_callback_fn = &ReentState.onFault,
    };
    const comp_reent = c_comp.tsfg_compartment_create(eng_h, &reent_pol).?;
    rs.comp_h = comp_reent;

    const s_clobber = [_]u16{ 'c', 'l', 'o', 'b', 'b', 'e', 'r', 'A', 'o', 't' };
    var fid_reent: [32]u8 = @splat(0);
    fid_reent[0] = 0x64;
    const bc_reent = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x64)),
        .abi_hash = @as([32]u8, @splat(0x65)),
        .static_schema_hash = @as([32]u8, @splat(0x66)),
        .const_pool_str = &.{&s_clobber},
        .force_v3 = true,
        .functions = &.{.{
            .function_id = fid_reent,
            .param_count = 0,
            .reg_count = 2,
            .is_exported = true,
            .name = "run",
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .call_host, .dst = 0, .a = 0, .b = 0, .imm32 = 0 },
                .{ .op = .fuel, .a = 2 },
                .{ .op = .fuel, .a = 2 },
                .{ .op = .ret, .a = 0 },
            },
        }},
    });
    defer alloc.free(bc_reent);
    const mod_reent = c_comp.tsfg_compartment_load_module(comp_reent, bc_reent.ptr, bc_reent.len).?;
    var reent_out: TsfgVal = TsfgVal.undef();
    try std.testing.expectEqual(TRAP_FUEL, c_comp.tsfg_compartment_call(comp_reent, mod_reent, "run", null, 0, &reent_out));
    try std.testing.expectEqual(@as(u32, 1), rs.on_trip_fired);
    try std.testing.expectEqual(TRAP_NONE, eng.aot.trap_code);
    try std.testing.expect(!eng.aot.has_exc);
    // Destroyed compartment was unregistered immediately from parent engine.
    try std.testing.expectEqual(@as(usize, 2), eng.compartments.items.len);

    // 4. Mid-call dynamic capability denial preserves TRAP_CAPABILITY_DENIED (17), not TRAP_INVALID_HANDLE (13)
    const comp_dyn = c_comp.tsfg_compartment_create(eng_h, &cap_pol).?;
    defer c_comp.tsfg_compartment_destroy(comp_dyn);
    const s_denied = [_]u16{ 'd', 'e', 'n', 'i', 'e', 'd', 'F', 'n' };
    var fid_dyn: [32]u8 = @splat(0);
    fid_dyn[0] = 0x67;
    const bc_dyn = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x67)),
        .abi_hash = @as([32]u8, @splat(0x68)),
        .static_schema_hash = @as([32]u8, @splat(0x69)),
        .const_pool_str = &.{&s_denied},
        .force_v3 = true,
        .functions = &.{.{
            .function_id = fid_dyn,
            .param_count = 0,
            .reg_count = 2,
            .is_exported = true,
            .name = "run",
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .call_host, .dst = 0, .a = 0, .b = 0, .imm32 = 0 },
                .{ .op = .ret, .a = 0 },
            },
        }},
    });
    defer alloc.free(bc_dyn);
    // Note: load_module statically verifies call_host allow-list, so test finishVmCall preservation
    // directly when a host function trips with TRAP_CAPABILITY_DENIED mid-call.
    const DenyMidCall = struct {
        comp_h: ?*anyopaque = null,
        fn denyNow(_: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, _: ?*TsfgVal) callconv(.c) i32 {
            return rt.TRAP_CAPABILITY_DENIED;
        }
    };
    _ = DenyMidCall{};
    try std.testing.expectEqual(@as(i32, 0), rt.tsfg_rt_register_host_fn(eng_h, "denyNow", &DenyMidCall.denyNow));
    const allowed_deny = [_]?[*:0]const u8{"denyNow"};
    const deny_pol = c_comp.TsfgCompartmentPolicy{
        .struct_size = @sizeOf(c_comp.TsfgCompartmentPolicy),
        .max_heap_bytes = 256 * 1024,
        .frame_fuel_limit = 5000,
        .max_call_depth = 16,
        .allowed_host_fns = &allowed_deny,
        .allowed_host_fn_count = allowed_deny.len,
    };
    const comp_deny = c_comp.tsfg_compartment_create(eng_h, &deny_pol).?;
    defer c_comp.tsfg_compartment_destroy(comp_deny);
    const s_deny = [_]u16{ 'd', 'e', 'n', 'y', 'N', 'o', 'w' };
    var fid_d2: [32]u8 = @splat(0);
    fid_d2[0] = 0x6A;
    const bc_d2 = try bytecode.encodeModule(alloc, .{
        .module_id = @as([32]u8, @splat(0x6A)),
        .abi_hash = @as([32]u8, @splat(0x6B)),
        .static_schema_hash = @as([32]u8, @splat(0x6C)),
        .const_pool_str = &.{&s_deny},
        .force_v3 = true,
        .functions = &.{.{
            .function_id = fid_d2,
            .param_count = 0,
            .reg_count = 2,
            .is_exported = true,
            .name = "run",
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .call_host, .dst = 0, .a = 0, .b = 0, .imm32 = 0 },
                .{ .op = .ret, .a = 0 },
            },
        }},
    });
    defer alloc.free(bc_d2);
    const mod_deny = c_comp.tsfg_compartment_load_module(comp_deny, bc_d2.ptr, bc_d2.len).?;
    var deny_out: TsfgVal = TsfgVal.undef();
    try std.testing.expectEqual(rt.TRAP_CAPABILITY_DENIED, c_comp.tsfg_compartment_call(comp_deny, mod_deny, "run", null, 0, &deny_out));
    try std.testing.expect(c_comp.tsfg_compartment_load_module(comp_dyn, bc_dyn.ptr, bc_dyn.len) == null);
}

test "Wave P4-1a: TsfgProfilerHooks C-ABI, GC/ECS/GPU/compartment telemetry, Perfetto JSON, and replay C-ABI" {
    const alloc = std.testing.allocator;
    const profiler = @import("../tsfg-profiler.zig");
    const c_eng = @import("engine.zig");
    const c_ecs = @import("ecs-abi.zig");
    const c_comp = @import("compartment-abi.zig");
    const ecs = @import("../ecs-jobs.zig");

    const schema = "sha256:9999999999999999999999999999999999999999999999999999999999999999";
    const eng = try TsfgEngine.create(alloc, 1024 * 1024, 65536, 1, schema);
    defer eng.destroy();
    const eng_h: ?*anyopaque = eng;

    const RecorderCtx = struct {
        zone_begins: usize = 0,
        zone_ends: usize = 0,
        counters: usize = 0,
        frame_marks: usize = 0,
        saw_gc_minor: bool = false,
        saw_gpu_pass: bool = false,
        saw_ecs_sys: bool = false,
        saw_ecs_rows: u64 = 0,
        saw_comp_fuel: bool = false,

        fn onBegin(ud: ?*anyopaque, name: [*]const u8, name_len: u32, cat: [*:0]const u8, _: u32, extra: u64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.zone_begins += 1;
            const n = name[0..name_len];
            const c = std.mem.span(cat);
            if (std.mem.eql(u8, c, "gc") and std.mem.eql(u8, n, "gc_minor")) self.saw_gc_minor = true;
            if (std.mem.eql(u8, c, "gpu") and std.mem.eql(u8, n, "gpu.boids_pass")) self.saw_gpu_pass = true;
            if (std.mem.eql(u8, c, "ecs") and std.mem.eql(u8, n, "move_sys")) {
                self.saw_ecs_sys = true;
                self.saw_ecs_rows = extra;
            }
        }
        fn onEnd(ud: ?*anyopaque, _: [*]const u8, _: u32, _: u32, _: u64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.zone_ends += 1;
        }
        fn onCounter(ud: ?*anyopaque, name: [*]const u8, name_len: u32, _: i64, _: u32) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.counters += 1;
            if (std.mem.eql(u8, name[0..name_len], "compartment.fuel_remaining")) self.saw_comp_fuel = true;
        }
        fn onFrame(ud: ?*anyopaque, _: u32, _: u64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.frame_marks += 1;
        }
    };

    var rec_ctx = RecorderCtx{};
    var bad_hooks = profiler.TsfgProfilerHooks{ .struct_size = 8 };
    try std.testing.expectEqual(@as(i32, -2), c_eng.tsfg_engine_set_profiler_hooks(eng_h, &bad_hooks));

    const hooks = profiler.TsfgProfilerHooks{
        .struct_size = @sizeOf(profiler.TsfgProfilerHooks),
        .user_ctx = &rec_ctx,
        .on_zone_begin = &RecorderCtx.onBegin,
        .on_zone_end = &RecorderCtx.onEnd,
        .on_counter = &RecorderCtx.onCounter,
        .on_frame_mark = &RecorderCtx.onFrame,
    };
    try std.testing.expectEqual(@as(i32, 0), c_eng.tsfg_engine_set_profiler_hooks(eng_h, &hooks));

    // GC minor evacuation fires hooks even when internal JSON TraceRecorder is disabled.
    _ = try eng.rt.gc.allocCompact8(7, false, 1, 0);
    try eng.rt.gc.collectMinor();
    try std.testing.expect(rec_ctx.saw_gc_minor);

    // GPU pass timestamp helper + compartment fuel/memory counters + frame mark.
    c_eng.tsfg_profiler_record_zone(eng_h, "gpu", "gpu.boids_pass", 42_000, 1024);
    try std.testing.expect(rec_ctx.saw_gpu_pass);

    const pol = c_comp.TsfgCompartmentPolicy{
        .struct_size = @sizeOf(c_comp.TsfgCompartmentPolicy),
        .max_heap_bytes = 256 * 1024,
        .frame_fuel_limit = 5000,
        .max_call_depth = 16,
    };
    const comp = c_comp.tsfg_compartment_create(eng_h, &pol).?;
    defer c_comp.tsfg_compartment_destroy(comp);
    c_eng.tsfg_profiler_emit_compartment_counters(eng_h);
    try std.testing.expect(rec_ctx.saw_comp_fuel);
    c_eng.tsfg_profiler_frame_mark(eng_h, 7, 16_666_000);
    try std.testing.expectEqual(@as(usize, 1), rec_ctx.frame_marks);

    // Profiled stage pipeline passes exact matching entity row count in extra_u64.
    const pos_cid = try eng.dynamic_world.registerComponentSchema("Pos", &.{.{ .name = "x", .kind = .f32 }});
    const mask = ecs.DynamicEcsWorld.maskFor(pos_cid);
    const e0 = try eng.dynamic_world.spawn(mask);
    _ = try eng.dynamic_world.spawn(mask);
    _ = try eng.dynamic_world.spawn(mask);
    try eng.dynamic_world.setFieldF32(e0, pos_cid, 0, 1.0);
    var resources = ecs.ResourceStore.init(alloc);
    defer resources.deinit();
    const Sys = struct {
        fn run(_: ?*anyopaque, _: *ecs.DynamicEcsWorld, _: *ecs.ResourceStore) ecs.EcsError!void {}
    };
    const sys_descs = [_]ecs.StageSystemDesc{
        .{ .name = "move_sys", .stage = .Update, .accesses = &.{.{ .comp_id = pos_cid, .access = .write }}, .run_fn = &Sys.run },
    };
    var sched = try ecs.buildStageSchedule(alloc, &sys_descs, null);
    defer sched.deinit();
    eng.rt.trace.setEnabled(true);
    _ = try ecs.executeStagePipelineProfiled(&eng.dynamic_world, &resources, &sched, &eng.rt.trace);
    try std.testing.expect(rec_ctx.saw_ecs_sys);
    try std.testing.expectEqual(@as(u64, 3), rec_ctx.saw_ecs_rows);
    try std.testing.expectEqual(rec_ctx.zone_begins, rec_ctx.zone_ends);

    // Detach cleanly -> zero further callbacks invoked.
    const begins_before = rec_ctx.zone_begins;
    try std.testing.expectEqual(@as(i32, 0), c_eng.tsfg_engine_set_profiler_hooks(eng_h, null));
    eng.rt.trace.setEnabled(false);
    c_eng.tsfg_profiler_record_zone(eng_h, "gpu", "ignored", 10, 0);
    try std.testing.expectEqual(begins_before, rec_ctx.zone_begins);

    // Perfetto JSON writer emits valid JSON with displayTimeUnit=ns and X/C/i events.
    var json_buf: std.Io.Writer.Allocating = .init(alloc);
    defer json_buf.deinit();
    const sample_events = [_]profiler.TraceEvent{
        .{ .category = "ecs", .name = "move_sys", .ts_us = 10, .dur_us = 25, .pid = 1, .tid = 2, .detail_i64 = 3, .ph = 'X' },
        .{ .category = "counter", .name = "compartment.fuel_remaining", .ts_us = 15, .dur_us = 0, .pid = 1, .tid = 0, .detail_i64 = 5000, .ph = 'C' },
        .{ .category = "frame", .name = "frame_mark", .ts_us = 16666, .dur_us = 0, .pid = 1, .tid = 0, .detail_i64 = 7, .ph = 'i' },
    };
    try profiler.writePerfettoJson(&json_buf.writer, &sample_events);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_buf.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("ns", parsed.value.object.get("displayTimeUnit").?.string);
    try std.testing.expectEqual(@as(usize, 3), parsed.value.object.get("traceEvents").?.array.items.len);

    // C-ABI ReplayRing lifecycle + .treplay export & decode round-trip.
    const replay_h = c_ecs.tsfg_ecs_replay_create(eng_h, 600, 0xCAFE_1234, 1).?;
    defer c_ecs.tsfg_ecs_replay_destroy(eng_h, replay_h);
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_replay_capture_base(eng_h, replay_h));
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_replay_record_event(replay_h, 0, 1, 77, "fire", 4));
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_replay_record_frame(eng_h, replay_h, 0));
    var h0: u64 = 0;
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_replay_get_frame_hash(replay_h, 0, &h0));
    try std.testing.expectEqual(eng.dynamic_world.stateHash(), h0);

    try eng.dynamic_world.setFieldF32(e0, pos_cid, 0, 99.0);
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_replay_record_frame(eng_h, replay_h, 1));
    try std.testing.expectEqual(@as(u32, 2), c_ecs.tsfg_ecs_replay_active_frames(replay_h));
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_replay_restore_frame(eng_h, replay_h, 0));
    try std.testing.expectEqual(@as(f32, 1.0), try eng.dynamic_world.getFieldF32(e0, pos_cid, 0));

    var out_ptr: ?[*]u8 = null;
    var out_len: usize = 0;
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_replay_export(eng_h, replay_h, &out_ptr, &out_len));
    defer rt.tsfg_engine_free_buffer(eng_h, out_ptr, out_len + 0);
    var decoded = try ecs.decodeTReplay(alloc, out_ptr.?[0..out_len]);
    defer decoded.deinit();
    try std.testing.expectEqual(@as(u64, 0xCAFE_1234), decoded.world_seed);
    try std.testing.expectEqual(@as(usize, 1), decoded.events.len);
    try std.testing.expectEqualStrings("fire", decoded.events[0].raw_bytes);
}

test "Wave P4-1a: ReplayRing .treplay encode/decode round-trip, hierarchical digest diff, and 100k x 600f bench" {
    const alloc = std.testing.allocator;
    const ecs = @import("../ecs-jobs.zig");
    const profiler = @import("../tsfg-profiler.zig");

    var world = ecs.DynamicEcsWorld.init(alloc);
    defer world.deinit();
    const stats_cid = try world.registerComponentSchema("Stats", &.{
        .{ .name = "hp", .kind = .i32 },
        .{ .name = "speed", .kind = .f32 },
    });
    const mask = ecs.DynamicEcsWorld.maskFor(stats_cid);
    const e0 = try world.spawn(mask);
    const e1 = try world.spawn(mask);
    try world.setFieldI32(e0, stats_cid, 0, 100);
    try world.setFieldF32(e0, stats_cid, 1, 3.5);
    try world.setFieldI32(e1, stats_cid, 0, 200);
    try world.setFieldF32(e1, stats_cid, 1, 7.0);

    var ring = try ecs.ReplayRing.init(alloc, ecs.DEFAULT_REPLAY_RING_CAP, 0xDEAD_BEEF_CAFE_BABE, .full_hierarchy);
    defer ring.deinitWithWorld(&world);
    try ring.captureBaseSnapshot(&world);

    const sys_specs = [_]ecs.SystemCaptureSpec{.{ .name = "damage_sys", .comp_ids = &.{stats_cid} }};
    const stage_specs = [_]ecs.StageCaptureSpec{.{ .name = "FixedUpdate", .systems = &sys_specs }};
    try ring.recordFrameWithSpecs(&world, 0, &.{
        .{ .event_kind = .input, .key_or_id = 42, .raw_bytes = "jump" },
    }, &stage_specs);
    try world.setFieldI32(e1, stats_cid, 0, 201);
    try ring.recordFrameWithSpecs(&world, 1, &.{
        .{ .event_kind = .host_call, .key_or_id = 9, .raw_bytes = "hit" },
    }, &stage_specs);

    const encoded = try ring.exportTReplay(alloc);
    defer alloc.free(encoded);
    try std.testing.expectEqualStrings(ecs.TREPLAY_MAGIC, encoded[0..8]);
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, encoded[8..12], .little));

    var decoded = try ecs.decodeTReplay(alloc, encoded);
    defer decoded.deinit();
    try std.testing.expectEqual(@as(u32, 0), decoded.start_frame);
    try std.testing.expectEqual(@as(u32, 2), decoded.frame_count);
    try std.testing.expectEqual(@as(u64, 0xDEAD_BEEF_CAFE_BABE), decoded.world_seed);
    try std.testing.expectEqual(ecs.ReplayDigestMode.full_hierarchy, decoded.digest_mode);
    try std.testing.expectEqual(@as(usize, 2), decoded.events.len);
    try std.testing.expectEqualStrings("jump", decoded.events[0].raw_bytes);
    try std.testing.expectEqualStrings("hit", decoded.events[1].raw_bytes);

    var restored = try decoded.restoreBaseSnapshot(alloc);
    defer restored.deinit();
    try std.testing.expectEqual(decoded.digests[0].frame_hash, restored.stateHash());

    const diff = ecs.findFirstDivergentField(&decoded.digests[0], &decoded.digests[1]).?;
    try std.testing.expectEqualStrings("FixedUpdate", diff.stage_name);
    try std.testing.expectEqualStrings("damage_sys", diff.system_name);
    try std.testing.expectEqual(e1.index, diff.entity_index);
    try std.testing.expectEqualStrings("hp", diff.field_name);
    try std.testing.expectEqual(@as(?u32, 0), diff.first_diff_bit);

    try ring.restoreFrame(&world, 0);
    try std.testing.expectEqual(decoded.digests[0].frame_hash, world.stateHash());
    try std.testing.expectEqual(@as(i32, 200), try world.getFieldI32(e1, stats_cid, 0));

    var bad = try alloc.dupe(u8, encoded);
    defer alloc.free(bad);
    bad[0] = 'X';
    try std.testing.expectError(error.InvalidMagic, ecs.decodeTReplay(alloc, bad));
    bad[0] = 'T';
    std.mem.writeInt(u32, bad[8..12], 99, .little);
    try std.testing.expectError(error.UnsupportedVersion, ecs.decodeTReplay(alloc, bad));
    std.mem.writeInt(u32, bad[8..12], 1, .little);
    std.mem.writeInt(u32, bad[44..48], 1, .little);
    try std.testing.expectError(error.CorruptReplay, ecs.decodeTReplay(alloc, bad));
    try std.testing.expectError(error.CorruptReplay, ecs.decodeTReplay(alloc, encoded[0 .. encoded.len - 1]));

    // 100k-entity 600-frame overhead measurement (digest_mode == .none).
    var big_world = ecs.DynamicEcsWorld.init(alloc);
    defer big_world.deinit();
    const pos_cid = try big_world.registerComponentSchema("Position", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const big_mask = ecs.DynamicEcsWorld.maskFor(pos_cid);
    const total_entities: usize = 100_000;
    var first_entity: ecs.EntityHandle = undefined;
    for (0..total_entities) |i| {
        const e = try big_world.spawn(big_mask);
        if (i == 0) first_entity = e;
        if (i % 1000 == 0) try big_world.setFieldF32(e, pos_cid, 0, @floatFromInt(i));
    }
    var big_ring = try ecs.ReplayRing.init(alloc, ecs.DEFAULT_REPLAY_RING_CAP, 1337, .none);
    defer big_ring.deinitWithWorld(&big_world);
    const frame_count: u32 = 600;
    const t0 = profiler.nowTicks();
    var f: u32 = 0;
    while (f < frame_count) : (f += 1) try big_ring.recordFrame(&big_world, f, &.{});
    const elapsed_ns = profiler.ticksToNs(profiler.nowTicks() - t0);
    const us_per_frame = @as(f64, @floatFromInt(elapsed_ns)) / (@as(f64, @floatFromInt(frame_count)) * 1000.0);
    std.debug.print("\n[p4-1a bench] ReplayRing 100k x 600f (digest=none): {d:.3} us/frame ({d} ns/frame total={d} us)\n", .{
        us_per_frame, elapsed_ns / frame_count, elapsed_ns / 1000,
    });
    try std.testing.expectEqual(@as(usize, ecs.DEFAULT_REPLAY_RING_CAP), big_ring.activeFrameCount());
    try std.testing.expect((elapsed_ns / frame_count) < 50_000);

    const t1 = profiler.nowTicks();
    var f2: u32 = 600;
    while (f2 < 1200) : (f2 += 1) {
        try big_ring.recordFrame(&big_world, f2, &.{.{ .event_kind = .input, .key_or_id = f2, .raw_bytes = "in" }});
        try big_world.setFieldF32(first_entity, pos_cid, 0, @floatFromInt(f2));
    }
    const cow_ns = profiler.ticksToNs(profiler.nowTicks() - t1);
    const cow_us_per_frame = @as(f64, @floatFromInt(cow_ns)) / (@as(f64, @floatFromInt(frame_count)) * 1000.0);
    std.debug.print("[p4-1a bench] ReplayRing 100k x 600f (1 chunk CoW + event/f): {d:.3} us/frame ({d} ns/frame total={d} us)\n", .{
        cow_us_per_frame, cow_ns / frame_count, cow_ns / 1000,
    });
    try std.testing.expectEqual(@as(usize, ecs.DEFAULT_REPLAY_RING_CAP), big_ring.activeFrameCount());
    try std.testing.expectError(error.FrameNotFound, big_ring.restoreFrame(&big_world, 599));
    try std.testing.expect((cow_ns / frame_count) < 50_000);
}

test "Wave P4-3c: zero-copy 100k Mat4f column span iterator, 16B alignment, min_changed_tick, zero alloc, and borrow guard" {
    const CountingAlloc = struct {
        backing: std.mem.Allocator,
        alloc_calls: usize = 0,
        resize_calls: usize = 0,
        remap_calls: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }
        const vtable = std.mem.Allocator.VTable{
            .alloc = allocFn,
            .resize = resizeFn,
            .remap = remapFn,
            .free = freeFn,
        };
        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.alloc_calls += 1;
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }
        fn resizeFn(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.resize_calls += 1;
            return self.backing.rawResize(buf, alignment, new_len, ret_addr);
        }
        fn remapFn(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.remap_calls += 1;
            return self.backing.rawRemap(buf, alignment, new_len, ret_addr);
        }
        fn freeFn(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(buf, alignment, ret_addr);
        }
    };

    var counter = CountingAlloc{ .backing = std.testing.allocator };
    const alloc = counter.allocator();
    const schema = "sha256:4343434343434343434343434343434343434343434343434343434343434343";
    const eng = try TsfgEngine.create(alloc, 2 * 1024 * 1024, 4096, 1, schema);
    defer eng.destroy();
    const h: ?*anyopaque = eng;

    const ecs = @import("../ecs-jobs.zig");
    const c_ecs = rt.c_ecs;
    const mat4_cid = try eng.dynamic_world.registerComponentSchema("Mat4f", &.{
        .{ .name = "m", .kind = .fixed_blob, .byte_size = 64, .align_bytes = 16 },
    });
    const tag_cid = try eng.dynamic_world.registerComponentSchema("RenderTag", &.{
        .{ .name = "kind", .kind = .i32 },
    });
    const raw_cid = @as(u32, @intCast(c_ecs.tsfg_ecs_register_component(h, "Mat4Raw", 64, 16)));
    const extra_cid = try eng.dynamic_world.registerComponentSchema("ExtraFlag", &.{
        .{ .name = "flag", .kind = .u32 },
    });

    const mask_a = ecs.DynamicEcsWorld.maskFor(mat4_cid);
    const mask_b = mask_a | ecs.DynamicEcsWorld.maskFor(tag_cid);
    const total_a: usize = 60_000;
    const total_b: usize = 40_000;
    const total_entities: usize = total_a + total_b;
    const expected_chunks: u32 = ((total_a + ecs.CHUNK_CAP - 1) / ecs.CHUNK_CAP) + ((total_b + ecs.CHUNK_CAP - 1) / ecs.CHUNK_CAP);

    var first_entity: ecs.EntityHandle = undefined;
    var mat_bytes: [64]u8 = @splat(0);
    for ([_]usize{ 0, 5, 10, 15 }) |diag| {
        std.mem.writeInt(u32, mat_bytes[diag * 4 ..][0..4], @bitCast(@as(f32, 1.0)), .little);
    }

    for (0..total_a) |i| {
        const e = try eng.dynamic_world.spawn(mask_a);
        if (i == 0) first_entity = e;
        if (i == 0 or i == 10_000 or i == total_a - 1) {
            std.mem.writeInt(u32, mat_bytes[12 * 4 ..][0..4], @bitCast(@as(f32, @floatFromInt(i))), .little);
            std.mem.writeInt(u32, mat_bytes[13 * 4 ..][0..4], @bitCast(-@as(f32, @floatFromInt(i))), .little);
            try eng.dynamic_world.setFieldValue(e, mat4_cid, 0, .{ .fixed_blob = &mat_bytes });
        }
    }
    for (0..total_b) |i| {
        const e = try eng.dynamic_world.spawn(mask_b);
        if (i == 0 or i == total_b - 1) {
            std.mem.writeInt(u32, mat_bytes[12 * 4 ..][0..4], @bitCast(@as(f32, @floatFromInt(total_a + i))), .little);
            std.mem.writeInt(u32, mat_bytes[13 * 4 ..][0..4], @bitCast(-@as(f32, @floatFromInt(total_a + i))), .little);
            try eng.dynamic_world.setFieldValue(e, mat4_cid, 0, .{ .fixed_blob = &mat_bytes });
        }
    }

    // Arg validation checks
    const NoopCtx = struct {
        fn visit(_: *const c_ecs.TsfgEcsColumnSpanView, _: ?*anyopaque) callconv(.c) i32 {
            return 0;
        }
    };
    var bad_chunks: u32 = 99;
    var bad_rows: u64 = 99;
    try std.testing.expectEqual(@as(i32, -1), c_ecs.tsfg_ecs_iter_component_columns_ro(null, mat4_cid, 0, &NoopCtx.visit, null, &bad_chunks, &bad_rows));
    try std.testing.expectEqual(@as(u32, 0), bad_chunks);
    try std.testing.expectEqual(@as(u64, 0), bad_rows);
    try std.testing.expectEqual(@as(i32, -2), c_ecs.tsfg_ecs_iter_component_columns_ro(h, mat4_cid, 0, null, null, &bad_chunks, &bad_rows));
    try std.testing.expectEqual(@as(i32, -2), c_ecs.tsfg_ecs_iter_component_columns_ro(h, 63, 0, &NoopCtx.visit, null, &bad_chunks, &bad_rows));

    // Full 100k-entity zero-copy, zero-alloc scan + read-borrow guard check on first chunk
    const ScanCtx = struct {
        eng: *TsfgEngine,
        mat4_cid: u32,
        extra_cid: u32,
        seen_rows: u64 = 0,
        seen_chunks: u32 = 0,
        saw_arch0: bool = false,
        saw_arch1: bool = false,
        saw_entity0_value: bool = false,
        checked_borrow_guard: bool = false,
        stop_after_one: bool = false,
        bad_align: bool = false,
        bad_identity: bool = false,
        borrow_guard_ok: bool = false,

        fn visit(view: *const c_ecs.TsfgEcsColumnSpanView, raw_ctx: ?*anyopaque) callconv(.c) i32 {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            if (view.struct_size != @sizeOf(c_ecs.TsfgEcsColumnSpanView)) return -10;
            if (view.comp_id != self.mat4_cid or view.elem_stride != 64 or view.field_count != 1) return -11;
            if (view.soa_columns == null or view.soa_column_strides == null) return -12;
            if (view.soa_column_strides.?[0] != 64) return -13;
            const soa0 = view.soa_columns.?[0];
            if ((@intFromPtr(soa0) & 15) != 0) self.bad_align = true;
            if (view.aos_data == null or (@intFromPtr(view.aos_data.?) & 15) != 0) self.bad_align = true;
            if (view.archetype_id == 0) self.saw_arch0 = true;
            if (view.archetype_id == 1) self.saw_arch1 = true;

            // Verify zero-copy pointer identity against the actual backing archetype chunk column!
            var matched_chunk = false;
            const arch = &self.eng.dynamic_world.archetypes.items[view.archetype_id];
            for (arch.chunks.items) |ch| {
                if (ch.chunk_id == view.chunk_id) {
                    const col = ch.findColumnConst(self.mat4_cid).?;
                    if (col.field_buffers[0].ptr != soa0 or col.data.ptr != view.aos_data.?) {
                        self.bad_identity = true;
                    }
                    if (!self.checked_borrow_guard) {
                        self.checked_borrow_guard = true;
                        const e0 = view.entities[0];
                        const eh = ecs.EntityHandle{ .index = e0.index, .generation = e0.generation };
                        const has_comp_b = self.eng.dynamic_world.hasActiveBorrowsForComponent(self.mat4_cid);
                        const has_any_b = self.eng.dynamic_world.hasAnyActiveBorrows();
                        const despawn_res = self.eng.dynamic_world.despawn(eh);
                        const add_res = self.eng.dynamic_world.addComponent(eh, self.extra_cid, null);
                        const col_mut = ch.findColumn(self.mat4_cid).?;
                        const wr_res = col_mut.acquireWrite();
                        const c_despawn_rc = c_ecs.tsfg_ecs_despawn(self.eng, e0);
                        self.borrow_guard_ok = has_comp_b and has_any_b and
                            (despawn_res == error.BorrowConflict) and
                            (add_res == error.BorrowConflict) and
                            (wr_res == error.BorrowConflict) and
                            (c_despawn_rc == -2);
                    }
                    matched_chunk = true;
                    break;
                }
            }
            if (!matched_chunk) return -14;

            if (view.entities[0].index == 0) {
                const tx_bits = std.mem.readInt(u32, soa0[12 * 4 ..][0..4], .little);
                const ty_bits = std.mem.readInt(u32, soa0[13 * 4 ..][0..4], .little);
                const tx: f32 = @bitCast(tx_bits);
                const ty: f32 = @bitCast(ty_bits);
                if (tx == 0.0 and ty == 0.0 and view.aos_data.?[0..64].len == 64) {
                    const m00: f32 = @bitCast(std.mem.readInt(u32, soa0[0..4], .little));
                    self.saw_entity0_value = (m00 == 1.0);
                }
            }

            self.seen_chunks += 1;
            self.seen_rows += view.row_count;
            if (self.stop_after_one) return 42;
            return 0;
        }
    };

    var ctx = ScanCtx{ .eng = eng, .mat4_cid = mat4_cid, .extra_cid = extra_cid };
    const allocs_before = counter.alloc_calls;
    const resizes_before = counter.resize_calls;
    const remaps_before = counter.remap_calls;
    var chunks_out: u32 = 0;
    var rows_out: u64 = 0;
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_iter_component_columns_ro(h, mat4_cid, 0, &ScanCtx.visit, &ctx, &chunks_out, &rows_out));
    try std.testing.expectEqual(allocs_before, counter.alloc_calls);
    try std.testing.expectEqual(resizes_before, counter.resize_calls);
    try std.testing.expectEqual(remaps_before, counter.remap_calls);
    try std.testing.expectEqual(expected_chunks, chunks_out);
    try std.testing.expectEqual(@as(u64, total_entities), rows_out);
    try std.testing.expectEqual(expected_chunks, ctx.seen_chunks);
    try std.testing.expectEqual(@as(u64, total_entities), ctx.seen_rows);
    try std.testing.expect(ctx.saw_arch0 and ctx.saw_arch1);
    try std.testing.expect(ctx.saw_entity0_value);
    try std.testing.expect(!ctx.bad_align);
    try std.testing.expect(!ctx.bad_identity);
    try std.testing.expect(ctx.borrow_guard_ok);
    try std.testing.expect(!eng.dynamic_world.hasAnyActiveBorrows());

    // min_changed_tick filters strictly to dirty chunks only
    const dirty_cutoff = c_ecs.tsfg_ecs_advance_tick(h);
    std.mem.writeInt(u32, mat_bytes[12 * 4 ..][0..4], @bitCast(@as(f32, 777.0)), .little);
    try eng.dynamic_world.setFieldValue(first_entity, mat4_cid, 0, .{ .fixed_blob = &mat_bytes });
    var dirty_ctx = ScanCtx{ .eng = eng, .mat4_cid = mat4_cid, .extra_cid = extra_cid };
    var dirty_chunks: u32 = 0;
    var dirty_rows: u64 = 0;
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_iter_component_columns_ro(h, mat4_cid, dirty_cutoff, &ScanCtx.visit, &dirty_ctx, &dirty_chunks, &dirty_rows));
    try std.testing.expectEqual(@as(u32, 1), dirty_chunks);
    try std.testing.expectEqual(@as(u64, ecs.CHUNK_CAP), dirty_rows);
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_iter_component_columns_ro(h, mat4_cid, dirty_cutoff + 1000, &ScanCtx.visit, &dirty_ctx, &dirty_chunks, &dirty_rows));
    try std.testing.expectEqual(@as(u32, 0), dirty_chunks);
    try std.testing.expectEqual(@as(u64, 0), dirty_rows);

    // Early stop propagates visitor return code and releases read borrow
    var stop_ctx = ScanCtx{ .eng = eng, .mat4_cid = mat4_cid, .extra_cid = extra_cid, .stop_after_one = true };
    try std.testing.expectEqual(@as(i32, 42), c_ecs.tsfg_ecs_iter_component_columns_ro(h, mat4_cid, 0, &ScanCtx.visit, &stop_ctx, &chunks_out, &rows_out));
    try std.testing.expectEqual(@as(u32, 1), chunks_out);
    try std.testing.expectEqual(@as(u64, ecs.CHUNK_CAP), rows_out);
    try std.testing.expect(!eng.dynamic_world.hasAnyActiveBorrows());

    // Pre-existing active write borrow causes -3 BorrowConflict cleanly
    const first_col = eng.dynamic_world.archetypes.items[0].chunks.items[0].findColumn(mat4_cid).?;
    try first_col.acquireWrite();
    try std.testing.expectEqual(@as(i32, -3), c_ecs.tsfg_ecs_iter_component_columns_ro(h, mat4_cid, 0, &NoopCtx.visit, null, &chunks_out, &rows_out));
    first_col.releaseWrite();

    // Raw-byte AoS Mat4f component (field_count == 0, 16B-aligned aos_data)
    var raw_e: c_ecs.TsfgResourceHandle = undefined;
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_spawn(h, ecs.DynamicEcsWorld.maskFor(raw_cid), &raw_e));
    const RawCheck = struct {
        ok: bool = false,
        fn visit(view: *const c_ecs.TsfgEcsColumnSpanView, raw_ctx: ?*anyopaque) callconv(.c) i32 {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            self.ok = (view.field_count == 0) and (view.soa_columns == null) and (view.soa_column_strides == null) and
                (view.elem_stride == 64) and (view.aos_data != null) and ((@intFromPtr(view.aos_data.?) & 15) == 0);
            return 0;
        }
    };
    var raw_check = RawCheck{};
    try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_iter_component_columns_ro(h, raw_cid, 0, &RawCheck.visit, &raw_check, &chunks_out, &rows_out));
    try std.testing.expect(raw_check.ok);
    try std.testing.expectEqual(@as(u32, 1), chunks_out);
    try std.testing.expectEqual(@as(u64, 1), rows_out);
}
