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

pub const CAT_COMPILE: []const u8 = "compile";
pub const CAT_EXEC: []const u8 = "exec";
pub const CAT_GC: []const u8 = "gc";
pub const CAT_ECS: []const u8 = "ecs";
pub const CAT_GPU: []const u8 = "gpu";

pub const TraceEvent = struct {
    category: []const u8,
    name: []const u8,
    ts_us: u64,
    dur_us: u64,
    pid: u32,
    tid: u32,
    detail_i64: i64 = 0,
};

fn appendJsonEscaped(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => {
                if (ch < 0x20) {
                    try out.print(allocator, "\\u{x:0>4}", .{ch});
                } else {
                    try out.append(allocator, ch);
                }
            },
        }
    }
    try out.append(allocator, '"');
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

pub const TraceRecorder = struct {
    allocator: std.mem.Allocator,
    enabled: bool = false,
    origin_ticks: i64 = 0,
    max_events: usize = 4096,
    lock: SpinLock = .{},
    events: std.ArrayListUnmanaged(TraceEvent) = .empty,

    pub fn init(allocator: std.mem.Allocator, enabled: bool) TraceRecorder {
        return .{
            .allocator = allocator,
            .enabled = enabled,
            .origin_ticks = nowTicks(),
        };
    }

    pub fn deinit(self: *TraceRecorder) void {
        self.events.deinit(self.allocator);
    }

    pub fn setEnabled(self: *TraceRecorder, enabled: bool) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (enabled and !self.enabled) {
            self.origin_ticks = nowTicks();
        }
        self.enabled = enabled;
    }

    pub fn beginScope(self: *const TraceRecorder) i64 {
        if (!self.enabled) return 0;
        return nowTicks();
    }

    pub fn endScope(self: *TraceRecorder, start_ticks: i64, category: []const u8, name: []const u8, detail_i64: i64) void {
        if (!self.enabled or start_ticks == 0) return;
        const end_ticks = nowTicks();
        self.recordTicks(start_ticks, end_ticks, category, name, detail_i64);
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
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, "{\"traceEvents\":[");
        for (self.events.items, 0..) |ev, i| {
            if (i > 0) try out.append(allocator, ',');
            try out.appendSlice(allocator, "{\"cat\":");
            try appendJsonEscaped(&out, allocator, ev.category);
            try out.appendSlice(allocator, ",\"name\":");
            try appendJsonEscaped(&out, allocator, ev.name);
            try out.print(
                allocator,
                ",\"ph\":\"X\",\"ts\":{d},\"dur\":{d},\"pid\":{d},\"tid\":{d},\"args\":{{\"detail\":{d}}}}}",
                .{ ev.ts_us, ev.dur_us, ev.pid, ev.tid, ev.detail_i64 },
            );
        }
        try out.appendSlice(allocator, "]}");
        return out.toOwnedSlice(allocator);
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
