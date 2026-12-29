// SPDX-License-Identifier: MIT
//! Cross-Platform High-Resolution Runtime Profiler & Chrome Trace Event Collector.
//! Uses Win32 `QueryPerformanceCounter` on Windows and `clock_gettime(CLOCK_MONOTONIC)` on Linux
//! to capture real microsecond timestamps and durations across GC, VM, AOT, Hot-Reload, ECS/Jobs, and Vulkan GPU.
const std = @import("std");
const platform = @import("tsfg-platform.zig");

pub fn nowTicks() i64 {
    return platform.monotonicTicks();
}

pub fn ticksPerSecond() i64 {
    return platform.ticksPerSecond();
}

pub fn ticksToUs(delta_ticks: i64) u64 {
    if (delta_ticks <= 0) return 0;
    const freq = ticksPerSecond();
    return @intCast(@divTrunc(@as(i128, delta_ticks) * 1_000_000, freq));
}

pub fn ticksToNs(delta_ticks: i64) u64 {
    if (delta_ticks <= 0) return 0;
    const freq = ticksPerSecond();
    return @intCast(@divTrunc(@as(i128, delta_ticks) * 1_000_000_000, freq));
}

pub const CAT_COMPILE: []const u8 = "compile";
pub const CAT_EXEC: []const u8 = "exec";
pub const CAT_GC: []const u8 = "gc";
pub const CAT_ECS: []const u8 = "ecs";
pub const CAT_GPU: []const u8 = "gpu";

pub const TsfgProfilerZoneBeginFn = *const fn (
    user_ctx: ?*anyopaque,
    name: [*]const u8,
    name_len: u32,
    category: [*:0]const u8,
    tid: u32,
    extra_u64: u64,
) callconv(.c) void;

pub const TsfgProfilerZoneEndFn = *const fn (
    user_ctx: ?*anyopaque,
    name: [*]const u8,
    name_len: u32,
    tid: u32,
    extra_u64: u64,
) callconv(.c) void;

pub const TsfgProfilerCounterFn = *const fn (
    user_ctx: ?*anyopaque,
    name: [*]const u8,
    name_len: u32,
    value_i64: i64,
    tid: u32,
) callconv(.c) void;

pub const TsfgProfilerFrameMarkFn = *const fn (
    user_ctx: ?*anyopaque,
    frame_idx: u32,
    frame_ns: u64,
) callconv(.c) void;

/// Optional host profiler hook table (Perfetto / Tracy). Zero overhead when unset.
pub const TsfgProfilerHooks = extern struct {
    struct_size: u32,
    flags: u32 = 0,
    user_ctx: ?*anyopaque = null,
    on_zone_begin: ?TsfgProfilerZoneBeginFn = null,
    on_zone_end: ?TsfgProfilerZoneEndFn = null,
    on_counter: ?TsfgProfilerCounterFn = null,
    on_frame_mark: ?TsfgProfilerFrameMarkFn = null,
};

comptime {
    if (@sizeOf(usize) == 8) {
        if (@sizeOf(TsfgProfilerHooks) != 48) {
            @compileError("TsfgProfilerHooks must be exactly 48 bytes on 64-bit targets");
        }
        if (@offsetOf(TsfgProfilerHooks, "user_ctx") != 8 or
            @offsetOf(TsfgProfilerHooks, "on_zone_begin") != 16 or
            @offsetOf(TsfgProfilerHooks, "on_zone_end") != 24 or
            @offsetOf(TsfgProfilerHooks, "on_counter") != 32 or
            @offsetOf(TsfgProfilerHooks, "on_frame_mark") != 40)
        {
            @compileError("TsfgProfilerHooks field layout drift");
        }
    }
}

pub const TraceEvent = struct {
    category: []const u8,
    name: []const u8,
    ts_us: u64,
    dur_us: u64,
    pid: u32,
    tid: u32,
    detail_i64: i64 = 0,
    ph: u8 = 'X',
};

fn categoryToCStr(category: []const u8, buf: *[64]u8) [*:0]const u8 {
    if (std.mem.eql(u8, category, "ecs")) return "ecs";
    if (std.mem.eql(u8, category, "gc")) return "gc";
    if (std.mem.eql(u8, category, "gpu")) return "gpu";
    if (std.mem.eql(u8, category, "exec")) return "exec";
    if (std.mem.eql(u8, category, "compile")) return "compile";
    const n = @min(category.len, buf.len - 1);
    if (n > 0) @memcpy(buf[0..n], category[0..n]);
    buf[n] = 0;
    return @ptrCast(buf);
}

fn writeJsonEscaped(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |ch| {
        switch (ch) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (ch < 0x20) {
                    try writer.print("\\u{x:0>4}", .{ch});
                } else {
                    try writer.writeByte(ch);
                }
            },
        }
    }
    try writer.writeByte('"');
}

/// Emit valid Chrome/Perfetto Trace Event Format JSON (`{"displayTimeUnit":"ns","traceEvents":[...]}`).
/// Aligns `ts`/`dur` units with `buildPerfettoTraceJsonAlloc` (`ns` = `*_us *| 1000`).
pub fn writePerfettoJson(writer: anytype, events: []const TraceEvent) !void {
    try writer.writeAll("{\"displayTimeUnit\":\"ns\",\"traceEvents\":[");
    for (events, 0..) |ev, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"cat\":");
        try writeJsonEscaped(writer, ev.category);
        try writer.writeAll(",\"name\":");
        try writeJsonEscaped(writer, ev.name);
        const ts_ns = ev.ts_us *| 1000;
        const dur_ns = ev.dur_us *| 1000;
        switch (ev.ph) {
            'C' => try writer.print(
                ",\"ph\":\"C\",\"ts\":{d},\"pid\":{d},\"tid\":{d},\"args\":{{\"value\":{d}}}}}",
                .{ ts_ns, ev.pid, ev.tid, ev.detail_i64 },
            ),
            'i' => try writer.print(
                ",\"ph\":\"i\",\"s\":\"g\",\"ts\":{d},\"pid\":{d},\"tid\":{d},\"args\":{{\"frame\":{d}}}}}",
                .{ ts_ns, ev.pid, ev.tid, ev.detail_i64 },
            ),
            else => try writer.print(
                ",\"ph\":\"X\",\"ts\":{d},\"dur\":{d},\"pid\":{d},\"tid\":{d},\"args\":{{\"detail\":{d}}}}}",
                .{ ts_ns, dur_ns, ev.pid, ev.tid, ev.detail_i64 },
            ),
        }
    }
    try writer.writeAll("]}");
}

const SpinLock = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fn lock(self: *SpinLock) void {
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }
    fn unlock(self: *SpinLock) void {
        self.state.store(0, .release);
    }
};

const HOOK_WORDS: usize = (@sizeOf(TsfgProfilerHooks) + @sizeOf(usize) - 1) / @sizeOf(usize);

pub const TraceRecorder = struct {
    allocator: std.mem.Allocator,
    enabled: bool = false,
    origin_ticks: i64 = 0,
    max_events: usize = 4096,
    lock: SpinLock = .{},
    events: std.ArrayList(TraceEvent) = .empty,
    // Word-atomic seqlock storage so readers always observe a consistent (cb, user_ctx) snapshot.
    hook_words: [HOOK_WORDS]std.atomic.Value(usize) = initZeroHookWords(),
    hooks_seq: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    hooks_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn initZeroHookWords() [HOOK_WORDS]std.atomic.Value(usize) {
        var arr: [HOOK_WORDS]std.atomic.Value(usize) = undefined;
        for (&arr) |*w| w.* = std.atomic.Value(usize).init(0);
        return arr;
    }

    pub fn init(allocator: std.mem.Allocator, enabled: bool) TraceRecorder {
        return .{
            .allocator = allocator,
            .enabled = enabled,
            .origin_ticks = nowTicks(),
        };
    }

    pub fn deinit(self: *TraceRecorder) void {
        self.setHooks(null);
        self.events.deinit(self.allocator);
    }

    pub inline fn hasHooks(self: *const TraceRecorder) bool {
        return self.hooks_active.load(.acquire);
    }

    pub inline fn isActive(self: *const TraceRecorder) bool {
        return self.enabled or self.hooks_active.load(.acquire);
    }

    fn loadHooksSnapshot(self: *const TraceRecorder) ?TsfgProfilerHooks {
        if (!self.hooks_active.load(.acquire)) return null;
        var raw_words: [HOOK_WORDS]usize = undefined;
        while (true) {
            const s1 = self.hooks_seq.load(.seq_cst);
            if ((s1 & 1) != 0) {
                std.atomic.spinLoopHint();
                continue;
            }
            for (&raw_words, 0..) |*dst, i| {
                dst.* = self.hook_words[i].load(.seq_cst);
            }
            const s2 = self.hooks_seq.load(.seq_cst);
            if (s1 == s2) break;
        }
        var out: TsfgProfilerHooks = .{ .struct_size = 0 };
        const raw_bytes = std.mem.sliceAsBytes(&raw_words);
        @memcpy(std.mem.asBytes(&out), raw_bytes[0..@sizeOf(TsfgProfilerHooks)]);
        if (out.struct_size < @sizeOf(TsfgProfilerHooks)) return null;
        return out;
    }

    pub fn setHooks(self: *TraceRecorder, hooks_opt: ?*const TsfgProfilerHooks) void {
        self.lock.lock();
        defer self.lock.unlock();
        var raw_words: [HOOK_WORDS]usize = @splat(0);
        if (hooks_opt) |h| {
            @memcpy(std.mem.sliceAsBytes(&raw_words)[0..@sizeOf(TsfgProfilerHooks)], std.mem.asBytes(h));
        }
        const s = self.hooks_seq.load(.monotonic);
        self.hooks_seq.store(s +% 1, .seq_cst);
        for (raw_words, 0..) |w, i| {
            self.hook_words[i].store(w, .seq_cst);
        }
        self.hooks_seq.store(s +% 2, .seq_cst);
        self.hooks_active.store(hooks_opt != null, .release);
    }

    pub fn setEnabled(self: *TraceRecorder, enabled: bool) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (enabled and !self.enabled) {
            self.origin_ticks = nowTicks();
        }
        self.enabled = enabled;
    }

    pub fn beginScope(self: *const TraceRecorder, category: []const u8, name: []const u8) i64 {
        const hp = self.loadHooksSnapshot();
        if (!self.enabled and hp == null) return 0;
        if (hp) |hooks| {
            if (hooks.on_zone_begin) |cb| {
                var cat_buf: [64]u8 = undefined;
                cb(hooks.user_ctx, name.ptr, @intCast(name.len), categoryToCStr(category, &cat_buf), platform.currentThreadId(), 0);
            }
        }
        const t = nowTicks();
        return if (t == 0) 1 else t;
    }

    pub fn endScope(self: *TraceRecorder, start_ticks: i64, category: []const u8, name: []const u8, detail_i64: i64) void {
        if (start_ticks == 0) return;
        const hp = self.loadHooksSnapshot();
        if (!self.enabled and hp == null) return;
        const end_ticks = nowTicks();
        if (hp) |hooks| {
            if (hooks.on_zone_end) |cb| {
                const extra: u64 = if (detail_i64 > 0) @intCast(detail_i64) else 0;
                cb(hooks.user_ctx, name.ptr, @intCast(name.len), platform.currentThreadId(), extra);
            }
        }
        if (!self.enabled) return;
        self.recordTicks(start_ticks, end_ticks, category, name, detail_i64);
    }

    pub fn beginZone(self: *TraceRecorder, category: [*:0]const u8, name: []const u8, extra_u64: u64) i64 {
        const hp = self.loadHooksSnapshot();
        if (!self.enabled and hp == null) return 0;
        if (hp) |hooks| {
            if (hooks.on_zone_begin) |cb| {
                cb(hooks.user_ctx, name.ptr, @intCast(name.len), category, platform.currentThreadId(), extra_u64);
            }
        }
        const t = nowTicks();
        return if (t == 0) 1 else t;
    }

    pub fn endZone(self: *TraceRecorder, start_ticks: i64, category: []const u8, name: []const u8, extra_u64: u64) void {
        const hp = self.loadHooksSnapshot();
        if (!self.enabled and hp == null) return;
        if (hp) |hooks| {
            if (hooks.on_zone_end) |cb| {
                cb(hooks.user_ctx, name.ptr, @intCast(name.len), platform.currentThreadId(), extra_u64);
            }
        }
        if (!self.enabled or start_ticks == 0) return;
        const end_ticks = nowTicks();
        const detail: i64 = @intCast(@min(extra_u64, @as(u64, std.math.maxInt(i64))));
        self.recordTicks(start_ticks, end_ticks, category, name, detail);
    }

    pub fn recordZoneDurationNs(self: *TraceRecorder, category: [*:0]const u8, name: []const u8, duration_ns: u64, extra_u64: u64) void {
        const hp = self.loadHooksSnapshot();
        if (!self.enabled and hp == null) return;
        const tid = platform.currentThreadId();
        if (hp) |hooks| {
            if (hooks.on_zone_begin) |cb| cb(hooks.user_ctx, name.ptr, @intCast(name.len), category, tid, extra_u64);
            if (hooks.on_zone_end) |cb| cb(hooks.user_ctx, name.ptr, @intCast(name.len), tid, extra_u64);
        }
        if (!self.enabled) return;
        const ts_us = ticksToUs(nowTicks() - self.origin_ticks);
        const detail: i64 = @intCast(@min(extra_u64, @as(u64, std.math.maxInt(i64))));
        self.recordDurationUs(std.mem.span(category), name, ts_us, duration_ns / 1000, detail);
    }

    pub fn recordCounter(self: *TraceRecorder, name: []const u8, value_i64: i64) void {
        const hp = self.loadHooksSnapshot();
        if (!self.enabled and hp == null) return;
        const tid = platform.currentThreadId();
        if (hp) |hooks| {
            if (hooks.on_counter) |cb| cb(hooks.user_ctx, name.ptr, @intCast(name.len), value_i64, tid);
        }
        if (!self.enabled) return;
        self.lock.lock();
        defer self.lock.unlock();
        if (self.events.items.len >= self.max_events) return;
        self.events.append(self.allocator, .{
            .category = "counter",
            .name = name,
            .ts_us = ticksToUs(nowTicks() - self.origin_ticks),
            .dur_us = 0,
            .pid = platform.currentProcessId(),
            .tid = tid,
            .detail_i64 = value_i64,
            .ph = 'C',
        }) catch {};
    }

    pub fn recordFrameMark(self: *TraceRecorder, frame_idx: u32, frame_ns: u64) void {
        const hp = self.loadHooksSnapshot();
        if (!self.enabled and hp == null) return;
        if (hp) |hooks| {
            if (hooks.on_frame_mark) |cb| cb(hooks.user_ctx, frame_idx, frame_ns);
        }
        if (!self.enabled) return;
        self.lock.lock();
        defer self.lock.unlock();
        if (self.events.items.len >= self.max_events) return;
        self.events.append(self.allocator, .{
            .category = "frame",
            .name = "frame_mark",
            .ts_us = frame_ns / 1000,
            .dur_us = 0,
            .pid = platform.currentProcessId(),
            .tid = platform.currentThreadId(),
            .detail_i64 = @intCast(frame_idx),
            .ph = 'i',
        }) catch {};
    }

    pub fn recordTicks(self: *TraceRecorder, start_ticks: i64, end_ticks: i64, category: []const u8, name: []const u8, detail_i64: i64) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (!self.enabled) return;
        if (self.events.items.len >= self.max_events) return;
        const ev = TraceEvent{
            .category = category,
            .name = name,
            .ts_us = ticksToUs(start_ticks - self.origin_ticks),
            .dur_us = ticksToUs(end_ticks - start_ticks),
            .pid = platform.currentProcessId(),
            .tid = platform.currentThreadId(),
            .detail_i64 = detail_i64,
        };
        self.events.append(self.allocator, ev) catch {};
    }

    pub fn recordDurationUs(
        self: *TraceRecorder,
        category: []const u8,
        name: []const u8,
        ts_us: u64,
        dur_us: u64,
        detail_i64: i64,
    ) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (!self.enabled) return;
        if (self.events.items.len >= self.max_events) return;
        const ev = TraceEvent{
            .category = category,
            .name = name,
            .ts_us = ts_us,
            .dur_us = dur_us,
            .pid = platform.currentProcessId(),
            .tid = platform.currentThreadId(),
            .detail_i64 = detail_i64,
        };
        self.events.append(self.allocator, ev) catch {};
    }

    pub fn toChromeTraceJsonAlloc(self: *TraceRecorder, allocator: std.mem.Allocator) ![]u8 {
        self.lock.lock();
        defer self.lock.unlock();
        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        try writePerfettoJson(&aw.writer, self.events.items);
        return aw.toOwnedSlice();
    }
};

test "TraceRecorder emits valid Chrome Trace Event JSON across compile/exec/gc/ecs/gpu with JSON escaping" {
    const alloc = std.testing.allocator;
    var rec = TraceRecorder.init(alloc, true);
    defer rec.deinit();

    rec.recordDurationUs(CAT_COMPILE, "compile.frontend_snapshot", 0, 120, 1);
    rec.recordDurationUs(CAT_EXEC, "vm_call:\"main\"", 120, 45, 0);
    rec.recordDurationUs(CAT_GC, "gc_minor", 165, 18, 4);
    rec.recordDurationUs(CAT_ECS, "ecs.wave_0\\worker", 183, 64, 256);
    rec.recordDurationUs(CAT_GPU, "gpu.dispatch", 247, 90, 1024);

    const json_bytes = try rec.toChromeTraceJsonAlloc(alloc);
    defer alloc.free(json_bytes);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{});
    defer parsed.deinit();

    const events = parsed.value.object.get("traceEvents").?.array.items;
    try std.testing.expectEqual(@as(usize, 5), events.len);
    try std.testing.expectEqualStrings("compile", events[0].object.get("cat").?.string);
    try std.testing.expectEqualStrings("X", events[0].object.get("ph").?.string);
    try std.testing.expectEqualStrings("vm_call:\"main\"", events[1].object.get("name").?.string);
    try std.testing.expectEqualStrings("gc", events[2].object.get("cat").?.string);
    try std.testing.expectEqualStrings("ecs.wave_0\\worker", events[3].object.get("name").?.string);
    try std.testing.expectEqualStrings("gpu", events[4].object.get("cat").?.string);
}

test "TraceRecorder beginScope/endScope fires hooks at real entry/exit with non-zero span and writePerfettoJson uses ns" {
    const alloc = std.testing.allocator;
    const HookCapture = struct {
        begin_tick: i64 = 0,
        end_tick: i64 = 0,
        begin_count: u32 = 0,
        end_count: u32 = 0,
        saw_cat: bool = false,

        fn onBegin(ctx: ?*anyopaque, name: [*]const u8, name_len: u32, cat: [*:0]const u8, _: u32, _: u64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.begin_tick = nowTicks();
            self.begin_count += 1;
            if (std.mem.eql(u8, name[0..name_len], "real_span") and std.mem.eql(u8, std.mem.span(cat), "gc")) {
                self.saw_cat = true;
            }
        }
        fn onEnd(ctx: ?*anyopaque, _: [*]const u8, _: u32, _: u32, _: u64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.end_tick = nowTicks();
            self.end_count += 1;
        }
    };

    var cap = HookCapture{};
    var rec = TraceRecorder.init(alloc, true);
    defer rec.deinit();
    const hooks = TsfgProfilerHooks{
        .struct_size = @sizeOf(TsfgProfilerHooks),
        .user_ctx = &cap,
        .on_zone_begin = &HookCapture.onBegin,
        .on_zone_end = &HookCapture.onEnd,
    };
    rec.setHooks(&hooks);

    const t0 = rec.beginScope("gc", "real_span");
    try std.testing.expectEqual(@as(u32, 1), cap.begin_count);
    try std.testing.expectEqual(@as(u32, 0), cap.end_count);
    const spin_start = nowTicks();
    while (nowTicks() == spin_start) {
        std.atomic.spinLoopHint();
    }
    rec.endScope(t0, "gc", "real_span", 42);
    try std.testing.expectEqual(@as(u32, 1), cap.end_count);
    try std.testing.expect(cap.saw_cat);
    try std.testing.expect(cap.end_tick > cap.begin_tick);

    var jbuf: std.Io.Writer.Allocating = .init(alloc);
    defer jbuf.deinit();
    const evs = [_]TraceEvent{
        .{ .category = CAT_GPU, .name = "gpu.pass", .ts_us = 12, .dur_us = 34, .pid = 1, .tid = 2, .detail_i64 = 8 },
        .{ .category = "counter", .name = "fuel", .ts_us = 50, .dur_us = 0, .pid = 1, .tid = 2, .detail_i64 = 99, .ph = 'C' },
        .{ .category = "frame", .name = "frame_mark", .ts_us = 100, .dur_us = 0, .pid = 1, .tid = 2, .detail_i64 = 3, .ph = 'i' },
    };
    try writePerfettoJson(&jbuf.writer, &evs);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, jbuf.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("ns", parsed.value.object.get("displayTimeUnit").?.string);
    const items = parsed.value.object.get("traceEvents").?.array.items;
    try std.testing.expectEqual(@as(i64, 12_000), items[0].object.get("ts").?.integer);
    try std.testing.expectEqual(@as(i64, 34_000), items[0].object.get("dur").?.integer);
    try std.testing.expectEqual(@as(i64, 50_000), items[1].object.get("ts").?.integer);
    try std.testing.expectEqual(@as(i64, 100_000), items[2].object.get("ts").?.integer);
}

test "RF-P4 TraceRecorder: toChromeTraceJsonAlloc matches Perfetto ns+ph, beginZone non-zero, setHooks race-free" {
    const alloc = std.testing.allocator;
    var rec = TraceRecorder.init(alloc, true);
    defer rec.deinit();

    rec.recordDurationUs(CAT_GPU, "gpu.pass", 12, 34, 8);
    rec.recordCounter("fuel", 99);
    rec.recordFrameMark(3, 100_000);
    const t_zone = rec.beginZone("exec", "zone_a", 0);
    try std.testing.expect(t_zone != 0);
    rec.endZone(t_zone, "exec", "zone_a", 0);

    const json_bytes = try rec.toChromeTraceJsonAlloc(alloc);
    defer alloc.free(json_bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("ns", parsed.value.object.get("displayTimeUnit").?.string);
    const items = parsed.value.object.get("traceEvents").?.array.items;
    try std.testing.expectEqualStrings("X", items[0].object.get("ph").?.string);
    try std.testing.expectEqual(@as(i64, 12_000), items[0].object.get("ts").?.integer);
    try std.testing.expectEqual(@as(i64, 34_000), items[0].object.get("dur").?.integer);
    try std.testing.expectEqualStrings("C", items[1].object.get("ph").?.string);
    try std.testing.expectEqual(@as(i64, 99), items[1].object.get("args").?.object.get("value").?.integer);
    try std.testing.expectEqualStrings("i", items[2].object.get("ph").?.string);
    try std.testing.expectEqual(@as(i64, 100_000), items[2].object.get("ts").?.integer);
    try std.testing.expectEqual(@as(i64, 3), items[2].object.get("args").?.object.get("frame").?.integer);
    var perf_buf: std.Io.Writer.Allocating = .init(alloc);
    defer perf_buf.deinit();
    try writePerfettoJson(&perf_buf.writer, rec.events.items);
    try std.testing.expectEqualStrings(perf_buf.written(), json_bytes);

    // Concurrent setHooks() toggling between two distinct (cb, user_ctx) pairs must NEVER tear!
    const RaceState = struct {
        torn: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        tag_a: usize = 0xAAAA_1111,
        tag_b: usize = 0xBBBB_2222,
        rec_ptr: *TraceRecorder,

        fn cbA(ctx: ?*anyopaque, _: [*]const u8, _: u32, _: [*:0]const u8, _: u32, _: u64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (ctx != @as(?*anyopaque, &self.tag_a)) self.torn.store(true, .release);
        }
        fn cbB(ctx: ?*anyopaque, _: [*]const u8, _: u32, _: [*:0]const u8, _: u32, _: u64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (ctx != @as(?*anyopaque, &self.tag_b)) self.torn.store(true, .release);
        }
        fn reader(rs: *@This()) void {
            while (!rs.stop.load(.acquire)) {
                _ = rs.rec_ptr.beginScope("exec", "race");
            }
        }
    };
    // Keep tag_a/tag_b distinct from RaceState address by passing pointers to separate sentinel structs.
    const Sentinel = struct {
        expected: u64,
        torn: *std.atomic.Value(bool),
        fn onA(ctx: ?*anyopaque, _: [*]const u8, _: u32, _: [*:0]const u8, _: u32, _: u64) callconv(.c) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            if (s.expected != 0xA1A1) s.torn.store(true, .release);
        }
        fn onB(ctx: ?*anyopaque, _: [*]const u8, _: u32, _: [*:0]const u8, _: u32, _: u64) callconv(.c) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            if (s.expected != 0xB2B2) s.torn.store(true, .release);
        }
    };
    _ = RaceState;
    var torn = std.atomic.Value(bool).init(false);
    var stop = std.atomic.Value(bool).init(false);
    var sa = Sentinel{ .expected = 0xA1A1, .torn = &torn };
    var sb = Sentinel{ .expected = 0xB2B2, .torn = &torn };
    var race_rec = TraceRecorder.init(alloc, false);
    defer race_rec.deinit();
    const ha = TsfgProfilerHooks{ .struct_size = @sizeOf(TsfgProfilerHooks), .user_ctx = &sa, .on_zone_begin = &Sentinel.onA };
    const hb = TsfgProfilerHooks{ .struct_size = @sizeOf(TsfgProfilerHooks), .user_ctx = &sb, .on_zone_begin = &Sentinel.onB };
    const th = try std.Thread.spawn(.{}, struct {
        fn run(r: *TraceRecorder, st_flag: *std.atomic.Value(bool)) void {
            while (!st_flag.load(.acquire)) {
                _ = r.beginScope("exec", "race");
            }
        }
    }.run, .{ &race_rec, &stop });
    for (0..4000) |i| {
        if (i % 2 == 0) race_rec.setHooks(&ha) else race_rec.setHooks(&hb);
    }
    stop.store(true, .release);
    th.join();
    try std.testing.expect(!torn.load(.acquire));
}
