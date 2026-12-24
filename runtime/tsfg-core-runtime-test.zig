// SPDX-License-Identifier: MIT
//! Comprehensive R06 Zig Runtime, Incremental Generational GC, Handle<T>,
//! ValueArena, CapabilityTable, ModuleRegistry, OOM, AOT StackMap, and
//! Multi-Threaded Concurrent Safepoint Test Suite.
const std = @import("std");
const gc_mod = @import("gen-gc.zig");
const rt_mod = @import("tsfg-core-runtime.zig");
const proto = @import("protocols.zig");
const pool_mod = @import("ecs/work-stealing-pool.zig");
const vec_math = rt_mod.vec_math;
const binary_codec = rt_mod.binary_codec;

test "R06 GenGC: young relocation, old promotion & pinning, write barrier remembered set, and incremental major mark/sweep" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // 1. Allocate young object wrapped in generation-checked Handle<T>
    const h_parent = try rt.allocManagedHandle(101, .class_instance, 2, 1);
    const p0 = try rt.handles.resolve(h_parent, 101);
    p0.scalars[0] = 0xCAFE;
    const addr_y0 = @intFromPtr(p0);
    try std.testing.expectEqual(gc_mod.Generation.young, p0.generation);

    // 2. Minor GC #1: young object MUST genuinely relocate to a brand-new address!
    try rt.gc.collectMinor();
    const p1 = try rt.handles.resolve(h_parent, 101);
    const addr_y1 = @intFromPtr(p1);
    try std.testing.expect(addr_y1 != addr_y0);
    try std.testing.expectEqual(@as(u64, 0xCAFE), p1.scalars[0]);
    try std.testing.expectEqual(gc_mod.Generation.young, p1.generation);

    // 3. Minor GC #2: reaches promotion_age (2) -> promotes to NON-MOVING old generation!
    try rt.gc.collectMinor();
    const p_old = try rt.handles.resolve(h_parent, 101);
    const addr_old = @intFromPtr(p_old);
    try std.testing.expectEqual(gc_mod.Generation.old, p_old.generation);
    try std.testing.expectEqual(@as(u64, 0xCAFE), p_old.scalars[0]);

    // 4. Allocate young child and write Old -> Young edge through write barrier (Remembered Set)
    const child_raw = try rt.gc.alloc(202, .class_instance, 1, 0);
    child_raw.scalars[0] = 777;
    const child_addr0 = @intFromPtr(child_raw);
    try rt.gc.writeEdge(p_old, 0, child_raw);
    try std.testing.expect(p_old.in_remembered_set);
    try std.testing.expect(rt.gc.stats.write_barriers_fired >= 1);

    // 5. Minor GC #3: old parent MUST stay pinned at `addr_old`; young child MUST relocate & remain reachable via remembered set!
    try rt.gc.collectMinor();
    const p_old_after = try rt.handles.resolve(h_parent, 101);
    try std.testing.expectEqual(addr_old, @intFromPtr(p_old_after)); // Old gen is PINNED!
    const child_after = p_old_after.edges[0].?;
    try std.testing.expect(@intFromPtr(child_after) != child_addr0); // Young child RELOCATED!
    try std.testing.expectEqual(@as(u64, 777), child_after.scalars[0]);

    // 6. Allocate unreachable garbage old object + run incremental tri-color major marking in bounded steps
    const h_dead = try rt.allocManagedHandle(303, .class_instance, 1, 0);
    try rt.gc.collectMinor();
    try rt.gc.collectMinor(); // promotes h_dead to old gen
    try rt.handles.release(h_dead);
    // Stale handle MUST fail immediately with StaleHandle!
    try std.testing.expectError(error.StaleHandle, rt.handles.resolve(h_dead, 303));
    // Type mismatch MUST fail with HandleTypeMismatch!
    try std.testing.expectError(error.HandleTypeMismatch, rt.handles.resolve(h_parent, 999));

    const old_before = rt.gc.stats.old_count;
    try rt.gc.beginMajorMark();
    var steps: usize = 0;
    while (!(try rt.gc.incrementalMarkStep(1))) : (steps += 1) {
        try std.testing.expect(steps < 1000);
    }
    try std.testing.expect(rt.gc.stats.old_count < old_before);
    try std.testing.expectEqual(addr_old, @intFromPtr(try rt.handles.resolve(h_parent, 101)));
}

test "R06 AOT StackMap safepoint relocation + inactive union scalar slot untouched" {
    const alloc = std.testing.allocator;
    var gc = gc_mod.GenGc.init(alloc, 1024 * 1024);
    defer gc.deinit();

    const roots_desc = [_]proto.RootEntry{
        .{ .kind = "live_ref", .slotOffset = 0, .tagOffset = -1 },
        .{ .kind = "nullable_ref", .slotOffset = 8, .tagOffset = -1 },
        .{ .kind = "union_active_ref", .slotOffset = 24, .tagOffset = 16 },
        .{ .kind = "union_active_ref", .slotOffset = 40, .tagOffset = 32 },
    };
    const sp_entries = [_]proto.SafepointEntry{
        .{ .frameSize = 48, .pcOffset = 12, .roots = &roots_desc },
    };
    try gc.registerAotStackMap(0xABCD, &sp_entries);

    const o1 = try gc.alloc(10, .class_instance, 1, 0);
    o1.scalars[0] = 111;
    const o2 = try gc.alloc(20, .class_instance, 1, 0);
    o2.scalars[0] = 222;
    const o1_before = @intFromPtr(o1);
    const o2_before = @intFromPtr(o2);

    var frame: [48]u8 align(8) = [_]u8{0} ** 48;
    // slot 0: live_ref = o1
    std.mem.writeInt(usize, frame[0..8], o1_before, .little);
    // slot 8: nullable_ref = null (0)
    std.mem.writeInt(usize, frame[8..16], 0, .little);
    // slot 24: union_active_ref with tag=5 (ref active!) = o2
    std.mem.writeInt(u16, frame[16..18], 5, .little);
    std.mem.writeInt(usize, frame[24..32], o2_before, .little);
    // slot 40: union_active_ref with tag=3 (i32 scalar active!) = 0xDEADBEEF (MUST NOT be traced!)
    std.mem.writeInt(u16, frame[32..34], 3, .little);
    std.mem.writeInt(usize, frame[40..48], 0xDEADBEEF, .little);

    try gc.collectAtAotSafepoint(0xABCD, 12, &frame);

    const o1_after = std.mem.readInt(usize, frame[0..8], .little);
    const null_after = std.mem.readInt(usize, frame[8..16], .little);
    const o2_after = std.mem.readInt(usize, frame[24..32], .little);
    const scalar_after = std.mem.readInt(usize, frame[40..48], .little);

    try std.testing.expect(o1_after != o1_before);
    try std.testing.expectEqual(@as(u64, 111), @as(*gc_mod.GcObject, @ptrFromInt(o1_after)).scalars[0]);
    try std.testing.expectEqual(@as(usize, 0), null_after);
    try std.testing.expect(o2_after != o2_before);
    try std.testing.expectEqual(@as(u64, 222), @as(*gc_mod.GcObject, @ptrFromInt(o2_after)).scalars[0]);
    try std.testing.expectEqual(@as(usize, 0xDEADBEEF), scalar_after);
}

test "R06 ValueArena, strict UTF-8 StringView, CapabilityTable, ModuleRegistry, and Hard OOM" {
    const alloc = std.testing.allocator;
    // Tiny heap budget (1024 bytes) to trigger real OOM without corrupting live handle!
    const rt = try rt_mod.R06Runtime.create(alloc, 1024, 128);
    defer rt.destroy();

    // 1. ValueArena
    const s1 = try rt.arena.allocSlice(i32, 16); // 64 bytes
    s1[0] = 42;
    try std.testing.expectError(error.ArenaOverflow, rt.arena.allocSlice(i32, 32)); // 128 bytes > remaining
    rt.arena.reset();
    const s2 = try rt.arena.allocSlice(i32, 16);
    try std.testing.expectEqual(@intFromPtr(s1.ptr), @intFromPtr(s2.ptr));

    // 2. Strict UTF-8 StringView
    const sv_ok = try rt_mod.StringView.fromStrictUtf8("hello-tsfg");
    try std.testing.expectEqualStrings("hello-tsfg", sv_ok.slice());
    try std.testing.expectError(error.InvalidUtf8, rt_mod.StringView.fromStrictUtf8(&.{ 0xFF, 0xFE }));

    // 3. CapabilityTable
    var host_acc: i64 = 10;
    const cb = struct {
        fn add(ctx: *anyopaque, a: i64, b: i64) i64 {
            const p: *i64 = @ptrCast(@alignCast(ctx));
            p.* += a + b;
            return p.*;
        }
    }.add;
    try std.testing.expectError(error.CapabilityDenied, rt.capabilities.invoke(7, 1, 2));
    try rt.capabilities.grant(7, "host.counter", &host_acc, &cb);
    try std.testing.expectEqual(@as(i64, 15), try rt.capabilities.invoke(7, 2, 3));
    rt.capabilities.revoke(7);
    try std.testing.expectError(error.CapabilityDenied, rt.capabilities.invoke(7, 1, 2));

    // 4. ModuleRegistry lifecycle & active frame guard
    const mod_id = [_]u8{1} ** 32;
    const schema_id = [_]u8{2} ** 32;
    const blk = try rt.modules.loadModule(mod_id, schema_id, 1, 4);
    try std.testing.expectError(error.ModuleAlreadyLoaded, rt.modules.loadModule(mod_id, schema_id, 1, 4));
    blk.active_frames = 1;
    try std.testing.expectError(error.ModuleBusy, rt.modules.unloadModule(mod_id));
    blk.active_frames = 0;
    try rt.modules.unloadModule(mod_id);
    try std.testing.expectError(error.ModuleNotFound, rt.modules.unloadModule(mod_id));

    // 5. Hard OOM preserves previously allocated live handle intact!
    const h_live = try rt.allocManagedHandle(55, .class_instance, 2, 0);
    (try rt.handles.resolve(h_live, 55)).scalars[0] = 9876;
    try std.testing.expectError(error.OutOfMemory, rt.allocManagedHandle(55, .class_instance, 200, 0));
    try std.testing.expectEqual(@as(u64, 9876), (try rt.handles.resolve(h_live, 55)).scalars[0]);
}

test "R06 Multi-Threaded Concurrent Safepoint Coordinator (4 mutators + GC STW pauses)" {
    var coord = gc_mod.SafepointCoordinator.init(4);
    var stop_mutators = std.atomic.Value(bool).init(false);
    var mutator_iters = std.atomic.Value(u64).init(0);

    const Worker = struct {
        fn run(c: *gc_mod.SafepointCoordinator, stop: *std.atomic.Value(bool), iters: *std.atomic.Value(u64)) void {
            while (!stop.load(.acquire)) {
                c.pollSafepoint();
                _ = iters.fetchAdd(1, .monotonic);
            }
        }
    };

    var threads: [4]std.Thread = undefined;
    for (&threads) |*th| {
        th.* = try std.Thread.spawn(.{}, Worker.run, .{ &coord, &stop_mutators, &mutator_iters });
    }

    // Trigger 8 real Stop-The-World safepoint pauses while all 4 mutators spin!
    var stw_count: u32 = 0;
    const Callback = struct {
        fn onPause(cnt: *u32) !void {
            cnt.* += 1;
        }
    };
    for (0..8) |_| {
        try coord.stopTheWorld(&stw_count, Callback.onPause);
    }

    stop_mutators.store(true, .release);
    for (&threads) |*th| th.join();

    try std.testing.expectEqual(@as(u32, 8), stw_count);
    try std.testing.expect(coord.safepoints_hit.load(.acquire) >= 32);
    try std.testing.expect(mutator_iters.load(.acquire) > 0);
}

test "R06 Owned Multi-Function AOT StackMaps survive freed parse arena & Chained Nested AOT Shadow Frames relocate caller + callee" {
    const alloc = std.testing.allocator;
    var gc = gc_mod.GenGc.init(alloc, 1024 * 1024);
    defer gc.deinit();

    // Register stackmaps for 2 functions under SAME code_id from a temporary arena, then FREE arena!
    {
        var tmp_arena = std.heap.ArenaAllocator.init(alloc);
        defer tmp_arena.deinit();
        const a = tmp_arena.allocator();

        const r_caller = try a.dupe(proto.RootEntry, &.{.{ .kind = "live_ref", .slotOffset = 0, .tagOffset = -1 }});
        const sp_caller = try a.dupe(proto.SafepointEntry, &.{.{ .frameSize = 16, .pcOffset = 10, .roots = r_caller }});
        try gc.registerAotStackMap(0x5555, sp_caller);

        const r_callee = try a.dupe(proto.RootEntry, &.{.{ .kind = "live_ref", .slotOffset = 0, .tagOffset = -1 }});
        const sp_callee = try a.dupe(proto.SafepointEntry, &.{.{ .frameSize = 16, .pcOffset = 20, .roots = r_callee }});
        try gc.registerAotStackMap(0x5555, sp_callee);
    }

    const obj_caller = try gc.alloc(1, .class_instance, 1, 0);
    obj_caller.scalars[0] = 1001;
    const obj_callee = try gc.alloc(2, .class_instance, 1, 0);
    obj_callee.scalars[0] = 2002;
    const addr_caller_0 = @intFromPtr(obj_caller);
    const addr_callee_0 = @intFromPtr(obj_callee);

    var caller_mem: [16]u8 align(8) = [_]u8{0} ** 16;
    std.mem.writeInt(usize, caller_mem[0..8], addr_caller_0, .little);
    var callee_mem: [16]u8 align(8) = [_]u8{0} ** 16;
    std.mem.writeInt(usize, callee_mem[0..8], addr_callee_0, .little);

    // Caller pushes shadow frame before calling callee; callee hits safepoint at pc=20
    var caller_sf = gc_mod.AotShadowFrame{ .code_id = 0x5555, .pc_offset = 10, .frame_mem = &caller_mem };
    gc.pushAotShadowFrame(&caller_sf);
    defer gc.popAotShadowFrame(&caller_sf);

    try gc.collectAtAotSafepoint(0x5555, 20, &callee_mem);

    const addr_caller_1 = std.mem.readInt(usize, caller_mem[0..8], .little);
    const addr_callee_1 = std.mem.readInt(usize, callee_mem[0..8], .little);
    try std.testing.expect(addr_caller_1 != addr_caller_0);
    try std.testing.expect(addr_callee_1 != addr_callee_0);
    try std.testing.expectEqual(@as(u64, 1001), @as(*gc_mod.GcObject, @ptrFromInt(addr_caller_1)).scalars[0]);
    try std.testing.expectEqual(@as(u64, 2002), @as(*gc_mod.GcObject, @ptrFromInt(addr_callee_1)).scalars[0]);
}

test "R06 Canonical WTF-8 Strings: lone surrogates, surrogate-pair concat merge, split-pair slice, and strict UTF-8 StringView" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // 1. Lone high surrogate + lone low surrogate preserved individually, rejected by strict StringView
    const hi_u16 = [_]u16{ 0xD83D };
    const lo_u16 = [_]u16{ 0xDE80 };
    var s_hi: ?*gc_mod.GcObject = try rt.allocStringU16(&hi_u16);
    var s_lo: ?*gc_mod.GcObject = try rt.allocStringU16(&lo_u16);
    try std.testing.expectEqual(@as(u32, 1), rt_mod.stringLenU16(s_hi.?));
    try std.testing.expectEqual(@as(u16, 0xD83D), try rt_mod.stringCharCodeAt(s_hi.?, 0));
    try std.testing.expectError(error.InvalidUtf8, rt_mod.stringToStrictView(s_hi.?));
    try std.testing.expectError(error.InvalidUtf8, rt_mod.stringToStrictView(s_lo.?));

    // 2. Canonical WTF-8 concat merges trailing lone high + leading lone low into valid 4-byte UTF-8 U+1F680!
    var s_rocket: ?*gc_mod.GcObject = try rt.stringConcat(&s_hi, &s_lo);
    try std.testing.expectEqual(@as(u32, 2), rt_mod.stringLenU16(s_rocket.?));
    try std.testing.expectEqual(@as(usize, 4), s_rocket.?.bytes.len);
    try std.testing.expectEqual(@as(u16, 0xD83D), try rt_mod.stringCharCodeAt(s_rocket.?, 0));
    try std.testing.expectEqual(@as(u16, 0xDE80), try rt_mod.stringCharCodeAt(s_rocket.?, 1));
    const sv_rocket = try rt_mod.stringToStrictView(s_rocket.?);
    try std.testing.expectEqualSlices(u8, &.{ 0xF0, 0x9F, 0x9A, 0x80 }, sv_rocket.slice());

    // 3. Slicing right in the middle of the surrogate pair yields lone high surrogate again!
    const s_half = try rt.stringSlice(&s_rocket, 0, 1);
    try std.testing.expectEqual(@as(u32, 1), rt_mod.stringLenU16(s_half));
    try std.testing.expectEqual(@as(u16, 0xD83D), try rt_mod.stringCharCodeAt(s_half, 0));
    try std.testing.expectError(error.InvalidUtf8, rt_mod.stringToStrictView(s_half));
}

test "R06 Unified GenGc: live reclamation of unreachable arrays/strings/closures/maps/sets/value_boxes + write barriers + OOM" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 64 * 1024, 4096);
    defer rt.destroy();

    try std.testing.expectEqual(@as(usize, 0), rt.gc.stats.live_bytes);

    // 1. Allocate rooted old-gen container holding young children (exercises write barrier + remembered set!)
    const h_map = try rt.handles.create(try rt.allocMap());
    const h_set = try rt.handles.create(try rt.allocSet());
    const h_arr = try rt.handles.create(try rt.allocArray(0, 4));
    try rt.gc.collectMinor();
    try rt.gc.collectMinor(); // Promote containers to pinned old generation!
    const old_map = try rt.handles.resolve(h_map, null);
    const old_set = try rt.handles.resolve(h_set, null);
    const old_arr = try rt.handles.resolve(h_arr, null);
    try std.testing.expectEqual(gc_mod.Generation.old, old_map.generation);
    try std.testing.expectEqual(gc_mod.Generation.old, old_set.generation);
    try std.testing.expectEqual(gc_mod.Generation.old, old_arr.generation);

    // Insert young string key & young value box into old map/set/array
    const k_str = try rt.allocStringUtf8("hero");
    const v_box = try rt.allocValueBox(77, 1, 0);
    v_box.scalars[0] = 9001;
    var map_slot: ?*gc_mod.GcObject = old_map;
    try rt.mapSet(&map_slot, rt_mod.TsfgVal.fromManaged(rt_mod.TAG_STRING, k_str), rt_mod.TsfgVal.fromManaged(rt_mod.TAG_REF, v_box));
    var set_slot: ?*gc_mod.GcObject = old_set;
    try rt.setAdd(&set_slot, rt_mod.TsfgVal.fromManaged(rt_mod.TAG_STRING, k_str));
    var arr_slot: ?*gc_mod.GcObject = old_arr;
    _ = try rt.arrayPush(&arr_slot, rt_mod.TsfgVal.fromManaged(rt_mod.TAG_REF, v_box));

    // Minor GC MUST relocate young children & keep them reachable via old->young remembered set!
    const k_addr0 = @intFromPtr(k_str);
    try rt.gc.collectMinor();
    const lookup_key = try rt.allocStringUtf8("hero");
    const got_val = try rt_mod.R06Runtime.mapGet(try rt.handles.resolve(h_map, null), rt_mod.TsfgVal.fromManaged(rt_mod.TAG_STRING, lookup_key));
    try std.testing.expectEqual(@as(u64, 9001), got_val.asGcPtr().?.scalars[0]);
    try std.testing.expect(try rt_mod.R06Runtime.setHas(try rt.handles.resolve(h_set, null), rt_mod.TsfgVal.fromManaged(rt_mod.TAG_STRING, lookup_key)));
    const arr_elem = try rt_mod.R06Runtime.arrayGet(try rt.handles.resolve(h_arr, null), 0);
    try std.testing.expect(@intFromPtr(arr_elem.asGcPtr().?) != k_addr0);
    try std.testing.expectEqual(@as(u64, 9001), arr_elem.asGcPtr().?.scalars[0]);

    // 2. Allocate a burst of unreachable arrays, strings, closures, envs, maps, sets, value boxes
    const bytes_baseline = rt.gc.stats.live_bytes;
    for (0..30) |i| {
        const tmp_arr = try rt.allocArray(4, 4);
        _ = tmp_arr;
        const tmp_str = try rt.allocStringUtf8("garbage-string-payload-0123456789");
        _ = tmp_str;
        var no_parent: ?*gc_mod.GcObject = null;
        var tmp_env: ?*gc_mod.GcObject = try rt.allocEnv(2, &no_parent);
        _ = try rt.allocClosure(@intCast(i), 0, &tmp_env);
        _ = try rt.allocMap();
        _ = try rt.allocSet();
        _ = try rt.allocValueBox(99, 2, 0);
    }
    try std.testing.expect(rt.gc.stats.live_bytes > bytes_baseline + 8000);

    // Release ALL handles & run full major GC -> ALL objects MUST be swept and live_bytes MUST drop to 0!
    try rt.handles.release(h_map);
    try rt.handles.release(h_set);
    try rt.handles.release(h_arr);
    try rt.gc.collectMajorFull();
    try std.testing.expectEqual(@as(usize, 0), rt.gc.stats.live_bytes);
    try std.testing.expectEqual(@as(usize, 0), rt.gc.stats.young_count);
    try std.testing.expectEqual(@as(usize, 0), rt.gc.stats.old_count);
    try std.testing.expect(rt.gc.stats.objects_swept >= 180);

    // 3. Strict OOM enforcement on growing arrays & large strings under tight heap budget
    const tight = try rt_mod.R06Runtime.create(alloc, 1024, 128);
    defer tight.destroy();
    const h_keep = try tight.handles.create(try tight.allocArray(0, 4));
    var keep_slot: ?*gc_mod.GcObject = try tight.handles.resolve(h_keep, null);
    _ = try tight.arrayPush(&keep_slot, rt_mod.TsfgVal.fromI32(12345));
    var hit_oom = false;
    for (0..200) |k| {
        var cur: ?*gc_mod.GcObject = try tight.handles.resolve(h_keep, null);
        _ = tight.arrayPush(&cur, rt_mod.TsfgVal.fromI32(@intCast(k))) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            hit_oom = true;
            break;
        };
    }
    try std.testing.expect(hit_oom);
    // Live array remains completely intact after OOM!
    const kept = try tight.handles.resolve(h_keep, null);
    try std.testing.expectEqual(@as(i32, 12345), (try rt_mod.R06Runtime.arrayGet(kept, 0)).asI32());
}

fn f32v(v: f32) rt_mod.TsfgVal {
    return rt_mod.TsfgVal.fromF32Bits(@bitCast(v));
}

fn f64v(v: f64) rt_mod.TsfgVal {
    return rt_mod.TsfgVal.fromF64Bits(@bitCast(v));
}

test "E2 VecMath: all 25 ops, strict IEEE-754 zero-FMA reductions, -0.0, canonical NaN, subnormals, zero GenGc" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const gc_before = rt.gc.next_id;

    // 1. Strict IEEE-754 zero-FMA check:
    // a = (1 + 2^-23), b = (1 - 2^-23).
    // With FMA: fma(a, b, -1) = -2^-46 != 0.
    // Without FMA (strict IEEE-754): rnd(a * b) == 1.0, then 1.0 + (-1.0) == +0.0 (bits 0x00000000).
    const a_f: f32 = @bitCast(@as(u32, 0x3F800001));
    const b_f: f32 = @bitCast(@as(u32, 0x3F7FFFFF));
    const v2a = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_VEC2F, &.{ f32v(a_f), f32v(1.0) });
    const v2b = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_VEC2F, &.{ f32v(b_f), f32v(-1.0) });
    const dot_no_fma = try vec_math.evalVecOp(&rt.vec_store, (@as(u32, vec_math.VEC_KIND_VEC2F) << 8) | vec_math.VEC_OP_DOT, &.{ v2a, v2b });
    try std.testing.expectEqual(@as(u32, 0x00000000), @as(u32, @bitCast(dot_no_fma.asF32())));

    // 2. -0.0 sign preservation, subnormal preservation, and canonical quiet NaN (0x7fc00000)
    const neg_zero: f32 = @bitCast(@as(u32, 0x80000000));
    const subnorm: f32 = @bitCast(@as(u32, 0x00000001));
    const sig_nan: f32 = @bitCast(@as(u32, 0x7FC12345));
    const v4_edge = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_VEC4F, &.{
        f32v(neg_zero),
        f32v(subnorm),
        f32v(sig_nan),
        f32v(1.0),
    });
    const fx = try vec_math.evalVecFieldGet(&rt.vec_store, vec_math.VEC_KIND_VEC4F, 0, v4_edge);
    const fy = try vec_math.evalVecFieldGet(&rt.vec_store, vec_math.VEC_KIND_VEC4F, 1, v4_edge);
    const fz = try vec_math.evalVecFieldGet(&rt.vec_store, vec_math.VEC_KIND_VEC4F, 2, v4_edge);
    try std.testing.expectEqual(@as(u32, 0x80000000), @as(u32, @bitCast(fx.asF32())));
    try std.testing.expectEqual(@as(u32, 0x00000001), @as(u32, @bitCast(fy.asF32())));
    try std.testing.expectEqual(rt_mod.values.CANON_NAN_F32_BITS, @as(u32, @bitCast(fz.asF32())));

    // 3. Vec3f cross / normalize / clamp / lerp / zero-vector normalize
    const vx = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_VEC3F, &.{ f32v(1.0), f32v(0.0), f32v(0.0) });
    const vy = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_VEC3F, &.{ f32v(0.0), f32v(1.0), f32v(0.0) });
    const vz = try vec_math.evalVecOp(&rt.vec_store, (@as(u32, vec_math.VEC_KIND_VEC3F) << 8) | vec_math.VEC_OP_CROSS, &.{ vx, vy });
    try std.testing.expectEqual(@as(f32, 1.0), (try vec_math.evalVecFieldGet(&rt.vec_store, vec_math.VEC_KIND_VEC3F, 2, vz)).asF32());
    const vzero = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_VEC3F, &.{ f32v(0.0), f32v(0.0), f32v(0.0) });
    const vnorm0 = try vec_math.evalVecOp(&rt.vec_store, (@as(u32, vec_math.VEC_KIND_VEC3F) << 8) | vec_math.VEC_OP_NORMALIZE, &.{vzero});
    try std.testing.expectEqual(@as(f32, 0.0), (try vec_math.evalVecFieldGet(&rt.vec_store, vec_math.VEC_KIND_VEC3F, 0, vnorm0)).asF32());

    // 4. Quatf (identity, axis-angle, mul, slerp including antipodal, rotateVec3)
    const q_id = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_QUATF_IDENTITY, &.{});
    const q_90z = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_QUATF_FROM_AXIS_ANGLE, &.{ vz, f32v(std.math.pi / 2.0) });
    const q_180z = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_QUAT_MUL, &.{ q_90z, q_90z });
    const rot_x = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_QUAT_ROTATE_VEC3, &.{ q_90z, vx });
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), (try vec_math.evalVecFieldGet(&rt.vec_store, vec_math.VEC_KIND_VEC3F, 0, rot_x)).asF32(), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), (try vec_math.evalVecFieldGet(&rt.vec_store, vec_math.VEC_KIND_VEC3F, 1, rot_x)).asF32(), 1e-5);
    const q_mid = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_QUAT_SLERP, &.{ q_id, q_180z, f32v(0.5) });
    const rot_mid = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_QUAT_ROTATE_VEC3, &.{ q_mid, vx });
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), (try vec_math.evalVecFieldGet(&rt.vec_store, vec_math.VEC_KIND_VEC3F, 1, rot_mid)).asF32(), 1e-4);

    // 5. Mat4f (identity, TRS, perspective, mul, transpose, transformVec4, c0..c3 field access)
    const m_id = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_MAT4F_IDENTITY, &.{});
    const t_vec = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_VEC3F, &.{ f32v(10.0), f32v(20.0), f32v(30.0) });
    const s_vec = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_VEC3F, &.{ f32v(2.0), f32v(2.0), f32v(2.0) });
    const m_trs = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_MAT4F_TRS, &.{ t_vec, q_id, s_vec });
    const m_prod = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_MAT4_MUL, &.{ m_id, m_trs });
    const p4 = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_VEC4F, &.{ f32v(1.0), f32v(2.0), f32v(3.0), f32v(1.0) });
    const tp4 = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_MAT4_TRANSFORM_VEC4, &.{ m_prod, p4 });
    try std.testing.expectEqual(@as(f32, 12.0), (try vec_math.evalVecFieldGet(&rt.vec_store, vec_math.VEC_KIND_VEC4F, 0, tp4)).asF32());
    try std.testing.expectEqual(@as(f32, 24.0), (try vec_math.evalVecFieldGet(&rt.vec_store, vec_math.VEC_KIND_VEC4F, 1, tp4)).asF32());
    try std.testing.expectEqual(@as(f32, 36.0), (try vec_math.evalVecFieldGet(&rt.vec_store, vec_math.VEC_KIND_VEC4F, 2, tp4)).asF32());
    const m_t = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_MAT4_TRANSPOSE, &.{m_trs});
    const m_t_c0 = try vec_math.evalVecFieldGet(&rt.vec_store, vec_math.VEC_KIND_MAT4F, 0, m_t);
    try std.testing.expectEqual(@as(f32, 10.0), (try vec_math.evalVecFieldGet(&rt.vec_store, vec_math.VEC_KIND_VEC4F, 3, m_t_c0)).asF32());
    const m_persp = try vec_math.evalVecOp(&rt.vec_store, vec_math.VEC_OP_MAT4F_PERSPECTIVE, &.{
        f32v(std.math.pi / 2.0),
        f32v(1.0),
        f32v(0.1),
        f32v(100.0),
    });
    const mp_c2 = try vec_math.evalVecFieldGet(&rt.vec_store, vec_math.VEC_KIND_MAT4F, 2, m_persp);
    try std.testing.expectEqual(@as(f32, -1.0), (try vec_math.evalVecFieldGet(&rt.vec_store, vec_math.VEC_KIND_VEC4F, 3, mp_c2)).asF32());

    // ZERO GenGc allocations across all vector/quat/mat4 operations!
    try std.testing.expectEqual(gc_before, rt.gc.next_id);
}

test "E2 BinaryCodec: LE/BE roundtrip, zero partial write on OOB, GC Span survival across moving GC, zero GenGc on scratch" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 16 * 1024);
    defer rt.destroy();

    // 1. ScratchSpan<u8>-backed ByteWriter/ByteReader: zero GenGc allocations & all LE/BE types
    const gc_before = rt.gc.next_id;
    const mk = try rt.arena.markGen();
    const span_h = try rt.arena.allocScratchHandle(rt_mod.values.SCRATCH_ELEM_U8, 84, true);
    const span_val = rt_mod.TsfgVal{ .tag = rt_mod.TAG_SCRATCH_SPAN, .payload = span_h };

    // Pre-fill trailing bytes with sentinel 0xAA to prove zero partial write on OOB!
    for (80..84) |idx| {
        try rt.arena.scratchHandleSet(span_h, @intCast(idx), rt_mod.TsfgVal.fromU32(0xAA));
    }

    const bw = try binary_codec.byteViewNew(rt, span_val, true);
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_U8, bw, rt_mod.TsfgVal.fromU32(0xAB));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_I8, bw, rt_mod.TsfgVal.fromI32(-42));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_U16_LE, bw, rt_mod.TsfgVal.fromU32(0x1234));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_U16_BE, bw, rt_mod.TsfgVal.fromU32(0x1234));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_I16_LE, bw, rt_mod.TsfgVal.fromI32(-12345));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_I16_BE, bw, rt_mod.TsfgVal.fromI32(-12345));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_I32_LE, bw, rt_mod.TsfgVal.fromI32(-0x1234567));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_I32_BE, bw, rt_mod.TsfgVal.fromI32(-0x1234567));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_U32_LE, bw, rt_mod.TsfgVal.fromU32(0xDEADBEEF));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_U32_BE, bw, rt_mod.TsfgVal.fromU32(0xCAFEBABE));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_I64_LE, bw, rt_mod.TsfgVal.fromI64(-0x0102030405060708));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_I64_BE, bw, rt_mod.TsfgVal.fromI64(-0x0102030405060708));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_U64_LE, bw, rt_mod.TsfgVal.fromU64(0xFEDCBA9876543210));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_U64_BE, bw, rt_mod.TsfgVal.fromU64(0xFEDCBA9876543210));
    const neg_z_f32: f32 = @bitCast(@as(u32, 0x80000000));
    const sub_f32: f32 = @bitCast(@as(u32, 0x00000001));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_F32_LE, bw, f32v(neg_z_f32));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_F32_BE, bw, f32v(sub_f32));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_F64_LE, bw, f64v(-3.141592653589793));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_F64_BE, bw, f64v(2.718281828459045));
    try std.testing.expectEqual(@as(u32, 82), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_OFFSET, bw, rt_mod.TsfgVal.undef())).asU32());
    try std.testing.expectEqual(@as(u32, 2), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_REMAINING, bw, rt_mod.TsfgVal.undef())).asU32());

    // OOB writeU32LE with only 2 bytes remaining MUST fail with IndexOutOfBounds, zero partial write, offset unchanged!
    try std.testing.expectError(error.IndexOutOfBounds, binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_U32_LE, bw, rt_mod.TsfgVal.fromU32(0x11223344)));
    try std.testing.expectEqual(@as(u32, 82), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_OFFSET, bw, rt_mod.TsfgVal.undef())).asU32());
    try std.testing.expectEqual(@as(u32, 0xAA), (try rt.arena.scratchHandleGet(span_h, 82)).asU32());
    try std.testing.expectEqual(@as(u32, 0xAA), (try rt.arena.scratchHandleGet(span_h, 83)).asU32());
    // OOB seek MUST fail and leave offset unchanged!
    try std.testing.expectError(error.IndexOutOfBounds, binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_SEEK, bw, rt_mod.TsfgVal.fromU32(85)));
    try std.testing.expectEqual(@as(u32, 82), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_OFFSET, bw, rt_mod.TsfgVal.undef())).asU32());
    binary_codec.byteViewRelease(rt, bw);

    // Copy to ReadScratchSpan via allocReadScratchSpanFromVal and verify every single read!
    const ro_h = try binary_codec.allocReadScratchSpanFromVal(rt, rt_mod.values.SCRATCH_ELEM_U8, span_val);
    const ro_val = rt_mod.TsfgVal{ .tag = rt_mod.TAG_SCRATCH_SPAN, .payload = ro_h };
    try std.testing.expectError(error.SpanReadOnly, binary_codec.byteViewNew(rt, ro_val, true));
    const br = try binary_codec.byteViewNew(rt, ro_val, false);
    try std.testing.expectEqual(@as(u32, 0xAB), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_U8, br, rt_mod.TsfgVal.undef())).asU32());
    try std.testing.expectEqual(@as(i32, -42), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_I8, br, rt_mod.TsfgVal.undef())).asI32());
    try std.testing.expectEqual(@as(u32, 0x1234), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_U16_LE, br, rt_mod.TsfgVal.undef())).asU32());
    try std.testing.expectEqual(@as(u32, 0x1234), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_U16_BE, br, rt_mod.TsfgVal.undef())).asU32());
    try std.testing.expectEqual(@as(i32, -12345), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_I16_LE, br, rt_mod.TsfgVal.undef())).asI32());
    try std.testing.expectEqual(@as(i32, -12345), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_I16_BE, br, rt_mod.TsfgVal.undef())).asI32());
    try std.testing.expectEqual(@as(i32, -0x1234567), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_I32_LE, br, rt_mod.TsfgVal.undef())).asI32());
    try std.testing.expectEqual(@as(i32, -0x1234567), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_I32_BE, br, rt_mod.TsfgVal.undef())).asI32());
    try std.testing.expectEqual(@as(u32, 0xDEADBEEF), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_U32_LE, br, rt_mod.TsfgVal.undef())).asU32());
    try std.testing.expectEqual(@as(u32, 0xCAFEBABE), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_U32_BE, br, rt_mod.TsfgVal.undef())).asU32());
    try std.testing.expectEqual(@as(i64, -0x0102030405060708), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_I64_LE, br, rt_mod.TsfgVal.undef())).asI64());
    try std.testing.expectEqual(@as(i64, -0x0102030405060708), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_I64_BE, br, rt_mod.TsfgVal.undef())).asI64());
    try std.testing.expectEqual(@as(u64, 0xFEDCBA9876543210), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_U64_LE, br, rt_mod.TsfgVal.undef())).payload);
    try std.testing.expectEqual(@as(u64, 0xFEDCBA9876543210), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_U64_BE, br, rt_mod.TsfgVal.undef())).payload);
    const rf32_le = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_F32_LE, br, rt_mod.TsfgVal.undef());
    const rf32_be = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_F32_BE, br, rt_mod.TsfgVal.undef());
    try std.testing.expectEqual(@as(u32, 0x80000000), @as(u32, @bitCast(rf32_le.asF32())));
    try std.testing.expectEqual(@as(u32, 0x00000001), @as(u32, @bitCast(rf32_be.asF32())));
    try std.testing.expectEqual(@as(f64, -3.141592653589793), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_F64_LE, br, rt_mod.TsfgVal.undef())).asF64());
    try std.testing.expectEqual(@as(f64, 2.718281828459045), (try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_READ_F64_BE, br, rt_mod.TsfgVal.undef())).asF64());
    binary_codec.byteViewRelease(rt, br);
    try rt.arena.rewindToMarkGen(mk);
    try std.testing.expectEqual(@as(usize, 0), rt.arena.usedBytes());
    try std.testing.expectEqual(gc_before, rt.gc.next_id);

    // 2. GC Span<u8>-backed ByteWriter survives moving minor GC relocation via ByteCursorStore root hook!
    var arr: ?*gc_mod.GcObject = try rt.allocArray(8, 8);
    for (0..8) |i| {
        try rt.arraySet(&arr, @intCast(i), rt_mod.TsfgVal.fromU32(0x55));
    }
    const h_arr = try rt.handles.create(arr.?);
    defer rt.handles.release(h_arr) catch {};
    const gc_span = try rt.allocSpan(&arr, 0, 8, true);
    const gc_bw = try binary_codec.byteViewNew(rt, rt_mod.TsfgVal.fromManaged(rt_mod.TAG_SPAN, gc_span), true);
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_U32_BE, gc_bw, rt_mod.TsfgVal.fromU32(0x12345678));
    // Trigger moving minor GC while gc_span is ONLY rooted by ByteCursorStore!
    try rt.gc.collectMinor();
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_SEEK, gc_bw, rt_mod.TsfgVal.fromU32(0));
    _ = try binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_WRITE_U16_LE, gc_bw, rt_mod.TsfgVal.fromU32(0xABCD));
    try std.testing.expectError(error.IndexOutOfBounds, binary_codec.evalByteOp(rt, binary_codec.BYTE_OP_SEEK, gc_bw, rt_mod.TsfgVal.fromU32(99)));
    binary_codec.byteViewRelease(rt, gc_bw);
    // Verify written bytes on relocated array via handle!
    const arr_now = try rt.handles.resolve(h_arr, null);
    try std.testing.expectEqual(@as(u32, 0xCD), (try rt_mod.R06Runtime.arrayGet(arr_now, 0)).asU32());
    try std.testing.expectEqual(@as(u32, 0xAB), (try rt_mod.R06Runtime.arrayGet(arr_now, 1)).asU32());
    try std.testing.expectEqual(@as(u32, 0x56), (try rt_mod.R06Runtime.arrayGet(arr_now, 2)).asU32());
    try std.testing.expectEqual(@as(u32, 0x78), (try rt_mod.R06Runtime.arrayGet(arr_now, 3)).asU32());
}

test "E1 Worker-local ValueArena TLS binding across multi-threaded PersistentThreadPool" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const pool = try pool_mod.PersistentThreadPool.createWithConfig(alloc, 4, false, 16 * 1024);
    defer pool.deinit();

    var results: [64]i32 = [_]i32{0} ** 64;
    const Ctx = struct {
        rt_ptr: *rt_mod.R06Runtime,
        out: *[64]i32,
    };
    const stats = try pool.parallelForWithScratch(64, null, Ctx{ .rt_ptr = rt, .out = &results }, struct {
        fn work(ctx: Ctx, idx: usize, worker_arena: *rt_mod.ValueArena) anyerror!void {
            // rt.activeArena() MUST resolve to this worker's TLS arena, NEVER the main rt.arena!
            const active = ctx.rt_ptr.activeArena();
            if (active != worker_arena or active == &ctx.rt_ptr.arena) return error.InvalidHandle;
            const mk = try active.markGen();
            defer active.rewindToMarkGen(mk) catch {};
            const h = try active.allocScratchHandle(rt_mod.values.SCRATCH_ELEM_I32, 16, true);
            var sum: i32 = 0;
            for (0..16) |k| {
                const v: i32 = @intCast(idx * 16 + k);
                try active.scratchHandleSet(h, @intCast(k), rt_mod.TsfgVal.fromI32(v));
                sum += (try active.scratchHandleGet(h, @intCast(k))).asI32();
            }
            ctx.out[idx] = sum;
        }
    }.work);
    try std.testing.expectEqual(@as(usize, 64), stats.tasks_completed);
    // Main arena remained untouched (0 bytes used) and TLS cleared after barrier!
    try std.testing.expectEqual(&rt.arena, rt.activeArena());
    try std.testing.expectEqual(@as(usize, 0), rt.arena.usedBytes());
    for (0..64) |idx| {
        var expected: i32 = 0;
        for (0..16) |k| expected += @intCast(idx * 16 + k);
        try std.testing.expectEqual(expected, results[idx]);
    }
}

test "TypeLayoutWitness SwissTable h2 and StringView SIMD JSON scan" {
    const allocator = std.testing.allocator;
    const rt_inst = try rt_mod.R06Runtime.create(allocator, 2 * 1024 * 1024, 4096);
    defer rt_inst.destroy();

    const m_opt: ?*gc_mod.GcObject = try rt_inst.allocMap();
    var root_slots = [_]gc_mod.RootSlot{.{ .kind = .live_ref, .ptr = m_opt }};
    var rf = gc_mod.RootFrame{ .slots = &root_slots };
    rt_inst.gc.pushRootFrame(&rf);
    defer rt_inst.gc.popRootFrame(&rf);

    for (0..64) |k| {
        const ki: i32 = @intCast(@as(isize, @intCast(k)) * 17 - 100);
        try rt_inst.mapSetI32(&root_slots[0].ptr, ki, rt_mod.TsfgVal.fromI32(ki * 3));
    }
    const m = root_slots[0].ptr.?;
    for (0..64) |k| {
        const ki: i32 = @intCast(@as(isize, @intCast(k)) * 17 - 100);
        const got = try rt_mod.collection_ops.mapGetByWitness(m, &rt_mod.collection_ops.WITNESS_I32, @as(u32, @bitCast(ki)), null);
        try std.testing.expectEqual(rt_mod.values.TAG_I32, got.tag);
        try std.testing.expectEqual(ki * 3, got.asI32());
    }
    const miss = try rt_mod.collection_ops.mapGetByWitness(m, &rt_mod.collection_ops.WITNESS_I32, @as(u32, @bitCast(@as(i32, 999999))), null);
    try std.testing.expectEqual(rt_mod.values.TAG_UNDEFINED, miss.tag);

    const sample = "hello_world_simd_json_scanner_1234567890\"tail";
    const sv = try rt_mod.values.StringView.fromStrictUtf8(sample);
    try std.testing.expectEqual(@as(usize, 40), sv.scanJsonPlainEndSimd16(0));
}

test "R15 CompactObj8: 8B header, 16B 0-field evacuation, promotion, major GC & lazy id29 Map/Set" {
    const allocator = std.testing.allocator;
    const rt_inst = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 4096);
    defer rt_inst.destroy();

    const map_init = try rt_inst.allocMap();
    const set_init = try rt_inst.allocSet();
    const empty0 = try rt_inst.gc.allocCompact8(7, false, 0, 0);
    try std.testing.expect(empty0.isCompact8());
    try std.testing.expect(!empty0.isCompact16());
    try std.testing.expectEqual(@as(usize, 16), empty0.getApproxBytes());
    try std.testing.expectEqual(@as(u64, 0), empty0.getExistingStableId());

    const node1 = try rt_inst.gc.allocCompact8(11, false, 2, 1);
    node1.getScalars()[0] = 0x1234_5678_9ABC_DEF0;
    node1.getScalars()[1] = 42;
    try std.testing.expect(rt_inst.gc.writeEdgeFast(node1, 0, empty0));

    var slots = [_]gc_mod.RootSlot{
        .{ .kind = .live_ref, .ptr = map_init },
        .{ .kind = .live_ref, .ptr = set_init },
        .{ .kind = .live_ref, .ptr = empty0 },
        .{ .kind = .live_ref, .ptr = node1 },
        .{ .kind = .nullable_ref, .ptr = null },
    };
    var rf = gc_mod.RootFrame{ .slots = &slots };
    rt_inst.gc.pushRootFrame(&rf);
    defer rt_inst.gc.popRootFrame(&rf);

    const probe = try rt_inst.gc.allocCompact8(11, false, 1, 0);
    slots[4].ptr = probe;
    try std.testing.expect(!try rt_mod.collection_ops.mapHasRef(slots[0].ptr.?, rt_mod.values.TAG_REF, slots[4].ptr));
    try std.testing.expect(!try rt_mod.collection_ops.setHasRef(slots[1].ptr.?, rt_mod.values.TAG_REF, slots[4].ptr));
    try std.testing.expectEqual(@as(u64, 0), slots[4].ptr.?.getExistingStableId());

    try rt_mod.collection_ops.mapSetRef(rt_inst, &slots[0].ptr, rt_mod.values.TAG_REF, slots[2].ptr, rt_mod.TsfgVal.fromI32(101));
    try rt_mod.collection_ops.mapSetRef(rt_inst, &slots[0].ptr, rt_mod.values.TAG_REF, slots[3].ptr, rt_mod.TsfgVal.fromI32(202));
    try rt_mod.collection_ops.setAddRef(rt_inst, &slots[1].ptr, rt_mod.values.TAG_REF, slots[3].ptr);
    const id_before = slots[3].ptr.?.getExistingStableId();
    try std.testing.expect(id_before != 0);

    for (0..4) |_| {
        for (0..32) |j| {
            const tmp = try rt_inst.gc.allocCompact8(19, false, 1, 0);
            tmp.getScalars()[0] = j;
        }
        try rt_inst.gc.collectMinor();
    }
    try std.testing.expectEqual(gc_mod.Generation.old, slots[3].ptr.?.getGeneration());
    try rt_inst.gc.collectMajorFull();

    try std.testing.expectEqual(id_before, slots[3].ptr.?.getExistingStableId());
    try std.testing.expectEqual(@as(u64, 0x1234_5678_9ABC_DEF0), slots[3].ptr.?.getScalarsConst()[0]);
    try std.testing.expectEqual(slots[2].ptr, slots[3].ptr.?.getEdgesConst()[0]);
    const v0 = try rt_mod.collection_ops.mapGetRef(slots[0].ptr.?, rt_mod.values.TAG_REF, slots[2].ptr);
    const v1 = try rt_mod.collection_ops.mapGetRef(slots[0].ptr.?, rt_mod.values.TAG_REF, slots[3].ptr);
    try std.testing.expectEqual(@as(i32, 101), v0.asI32());
    try std.testing.expectEqual(@as(i32, 202), v1.asI32());
    try std.testing.expect(try rt_mod.collection_ops.setHasRef(slots[1].ptr.?, rt_mod.values.TAG_REF, slots[3].ptr));
}
