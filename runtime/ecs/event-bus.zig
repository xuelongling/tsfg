// SPDX-License-Identifier: MIT
//! Zero-GC Double-Buffered `@value` Event Bus (`EventWriter<E>` / `EventReader<E>`)
//! and Deferred Deterministic `@on_add` / `@on_remove` Component Observers.
const std = @import("std");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");

const EcsError = legacy.EcsError;
const EntityHandle = legacy.EntityHandle;
const DynamicEcsWorld = storage.DynamicEcsWorld;

/// Compile-time guard enforcing pure-value event payloads (zero pointers/slices).
pub fn isPureValueType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum" => true,
        .array => |a| isPureValueType(a.child),
        .@"struct" => |s| inline for (s.fields) |f| {
            if (!isPureValueType(f.type)) break false;
        } else true,
        .vector => |v| isPureValueType(v.child),
        else => false,
    };
}

/// Per-reader cursor tracking the last drained buffer epoch and read offset.
pub const EventReaderCursor = struct {
    epoch: u64 = 0,
    index: usize = 0,
};

/// Deterministic merge ordering key matching spec Ch. 2.3 `(system_idx, worker_chunk_order, local_seq)`.
pub const EventSortKey = struct {
    system_idx: u32,
    worker_chunk_order: u32,
    local_seq: u32,

    pub inline fn lessThan(a: EventSortKey, b: EventSortKey) bool {
        if (a.system_idx != b.system_idx) return a.system_idx < b.system_idx;
        if (a.worker_chunk_order != b.worker_chunk_order) return a.worker_chunk_order < b.worker_chunk_order;
        return a.local_seq < b.local_seq;
    }
};

/// Zero-GC typed double-buffered value event queue (`EventWriter<E>` / `EventReader<E>`).
/// Writers strictly append to `back`; readers strictly drain `front`.
/// `swapBuffers()` clears old `front`, promotes `back -> front`, and advances `epoch`,
/// giving every reader an order-independent exact-once delivery window across frames.
pub fn EventChannel(comptime E: type) type {
    comptime {
        if (!isPureValueType(E)) {
            @compileError("EventChannel payload type E must be a pure @value type with zero pointers");
        }
    }

    return struct {
        const Self = @This();

        pub const StagedEvent = struct {
            key: EventSortKey,
            payload: E,
        };

        allocator: std.mem.Allocator,
        front: std.ArrayListUnmanaged(E) = .empty,
        back: std.ArrayListUnmanaged(E) = .empty,
        epoch: u64 = 0,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn initCapacity(allocator: std.mem.Allocator, cap: usize) EcsError!Self {
            var self = Self.init(allocator);
            errdefer self.deinit();
            self.front.ensureTotalCapacity(allocator, cap) catch return error.OutOfMemory;
            self.back.ensureTotalCapacity(allocator, cap) catch return error.OutOfMemory;
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.front.deinit(self.allocator);
            self.back.deinit(self.allocator);
        }

        /// Append a value event into the current frame's write slab (`back`).
        pub fn send(self: *Self, event: E) EcsError!void {
            self.back.append(self.allocator, event) catch return error.OutOfMemory;
        }

        /// Deterministically sort and append worker-staged events into `back` at wave barrier.
        pub fn mergeWorkerEvents(self: *Self, staged: []StagedEvent) EcsError!void {
            if (staged.len == 0) return;
            std.mem.sort(StagedEvent, staged, {}, struct {
                fn lessThan(_: void, a: StagedEvent, b: StagedEvent) bool {
                    return EventSortKey.lessThan(a.key, b.key);
                }
            }.lessThan);
            self.back.ensureUnusedCapacity(self.allocator, staged.len) catch return error.OutOfMemory;
            for (staged) |s| self.back.appendAssumeCapacity(s.payload);
        }

        /// Drain unread events from `front` for `cursor` without mutating the buffer.
        /// Calling `read` again with the same `cursor` in the same frame returns an empty slice.
        pub fn read(self: *const Self, cursor: *EventReaderCursor) []const E {
            if (cursor.epoch != self.epoch) {
                cursor.epoch = self.epoch;
                cursor.index = 0;
            }
            if (cursor.index >= self.front.items.len) return &.{};
            const slice = self.front.items[cursor.index..];
            cursor.index = self.front.items.len;
            return slice;
        }

        /// End-of-frame swap: clears expired `front`, promotes `back -> front`, retains capacity.
        pub fn swapBuffers(self: *Self) void {
            self.front.clearRetainingCapacity();
            const tmp = self.front;
            self.front = self.back;
            self.back = tmp;
            self.epoch +%= 1;
        }

        pub fn frontLen(self: *const Self) usize {
            return self.front.items.len;
        }

        pub fn backLen(self: *const Self) usize {
            return self.back.items.len;
        }
    };
}

/// Type-erased double-buffered byte event channel for dynamic runtime-registered event schemas.
pub const RawEventChannel = struct {
    allocator: std.mem.Allocator,
    event_id: u32,
    stride: usize,
    alignment: usize,
    front: std.ArrayListUnmanaged(u8) = .empty,
    back: std.ArrayListUnmanaged(u8) = .empty,
    epoch: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, event_id: u32, stride: usize, alignment: usize) EcsError!RawEventChannel {
        if (stride == 0) return error.InvalidSchema;
        const eff_align = @max(alignment, 1);
        if ((eff_align & (eff_align - 1)) != 0) return error.InvalidSchema;
        return .{
            .allocator = allocator,
            .event_id = event_id,
            .stride = stride,
            .alignment = eff_align,
        };
    }

    pub fn deinit(self: *RawEventChannel) void {
        self.front.deinit(self.allocator);
        self.back.deinit(self.allocator);
    }

    pub fn sendBytes(self: *RawEventChannel, bytes: []const u8) EcsError!void {
        if (bytes.len != self.stride) return error.FieldTypeMismatch;
        self.back.appendSlice(self.allocator, bytes) catch return error.OutOfMemory;
    }

    pub fn readBytes(self: *const RawEventChannel, cursor: *EventReaderCursor) []const u8 {
        if (cursor.epoch != self.epoch) {
            cursor.epoch = self.epoch;
            cursor.index = 0;
        }
        const total = self.front.items.len / self.stride;
        if (cursor.index >= total) return &.{};
        const byte_start = cursor.index * self.stride;
        cursor.index = total;
        return self.front.items[byte_start..];
    }

    pub fn swapBuffers(self: *RawEventChannel) void {
        self.front.clearRetainingCapacity();
        const tmp = self.front;
        self.front = self.back;
        self.back = tmp;
        self.epoch +%= 1;
    }
};

// ============================================================================
// Deferred Deterministic `@on_add` / `@on_remove` Component Observers
// ============================================================================
pub const ObserverKind = enum(u8) {
    on_add = 0,
    on_remove = 1,
};

pub const ObserverFn = *const fn (
    ctx: ?*anyopaque,
    world: *DynamicEcsWorld,
    kind: ObserverKind,
    comp_id: u32,
    entity: EntityHandle,
) EcsError!void;

pub const ObserverEntry = struct {
    observer_id: u32,
    comp_id: u32,
    kind: ObserverKind,
    priority: i32 = 0,
    callback: ObserverFn,
    ctx: ?*anyopaque = null,
};

pub const ObserverEvent = struct {
    seq: u64,
    comp_id: u32,
    kind: ObserverKind,
    entity: EntityHandle,
};

pub const ObserverFlushStats = struct {
    events_processed: usize = 0,
    callbacks_invoked: usize = 0,
    waves: usize = 0,
};

/// Deferred observer registry ensuring `@on_add` / `@on_remove` callbacks execute safely outside
/// in-flight archetype structural mutations in deterministic `(seq, priority, observer_id)` order.
pub const ObserverRegistry = struct {
    allocator: std.mem.Allocator,
    observers: std.ArrayListUnmanaged(ObserverEntry) = .empty,
    pending: std.ArrayListUnmanaged(ObserverEvent) = .empty,
    next_observer_id: u32 = 1,
    next_seq: u64 = 1,

    pub fn init(allocator: std.mem.Allocator) ObserverRegistry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ObserverRegistry) void {
        self.observers.deinit(self.allocator);
        self.pending.deinit(self.allocator);
    }

    pub fn register(
        self: *ObserverRegistry,
        comp_id: u32,
        kind: ObserverKind,
        priority: i32,
        callback: ObserverFn,
        ctx: ?*anyopaque,
    ) EcsError!u32 {
        const id = self.next_observer_id;
        self.observers.append(self.allocator, .{
            .observer_id = id,
            .comp_id = comp_id,
            .kind = kind,
            .priority = priority,
            .callback = callback,
            .ctx = ctx,
        }) catch return error.OutOfMemory;
        self.next_observer_id += 1;

        // Keep observers stably ordered by `(comp_id, kind, priority, observer_id)`.
        std.mem.sort(ObserverEntry, self.observers.items, {}, struct {
            fn lessThan(_: void, a: ObserverEntry, b: ObserverEntry) bool {
                if (a.comp_id != b.comp_id) return a.comp_id < b.comp_id;
                if (@intFromEnum(a.kind) != @intFromEnum(b.kind)) return @intFromEnum(a.kind) < @intFromEnum(b.kind);
                if (a.priority != b.priority) return a.priority < b.priority;
                return a.observer_id < b.observer_id;
            }
        }.lessThan);
        return id;
    }

    /// Enqueue a structural event (`@on_add` or `@on_remove`) for deferred flush at commit point.
    pub fn enqueue(self: *ObserverRegistry, kind: ObserverKind, comp_id: u32, entity: EntityHandle) EcsError!void {
        const seq = self.next_seq;
        self.next_seq += 1;
        self.pending.append(self.allocator, .{
            .seq = seq,
            .comp_id = comp_id,
            .kind = kind,
            .entity = entity,
        }) catch return error.OutOfMemory;
    }

    /// Drain all pending observer events in deterministic wave order (callbacks may safely enqueue
    /// follow-up structural events, which run in the subsequent wave without invalidating buffers).
    pub fn flush(self: *ObserverRegistry, world: *DynamicEcsWorld) EcsError!ObserverFlushStats {
        var stats = ObserverFlushStats{};
        const max_waves: usize = 64;
        while (self.pending.items.len > 0) {
            if (stats.waves >= max_waves) return error.InvalidChunkState;
            stats.waves += 1;

            const wave_events = self.pending.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
            defer self.allocator.free(wave_events);

            std.mem.sort(ObserverEvent, wave_events, {}, struct {
                fn lessThan(_: void, a: ObserverEvent, b: ObserverEvent) bool {
                    return a.seq < b.seq;
                }
            }.lessThan);

            for (wave_events) |ev| {
                stats.events_processed += 1;
                for (self.observers.items) |obs| {
                    if (obs.comp_id == ev.comp_id and obs.kind == ev.kind) {
                        try obs.callback(obs.ctx, world, ev.kind, ev.comp_id, ev.entity);
                        stats.callbacks_invoked += 1;
                    }
                }
            }
        }
        return stats;
    }

    pub fn pendingCount(self: *const ObserverRegistry) usize {
        return self.pending.items.len;
    }
};

// ============================================================================
// Unit Tests
// ============================================================================
test "double-buffered EventChannel exact-once across 2 frames with independent readers" {
    const DamageEvent = extern struct {
        target_idx: u32,
        amount: i32,
    };

    const allocator = std.testing.allocator;
    var ch = try EventChannel(DamageEvent).initCapacity(allocator, 8);
    defer ch.deinit();

    var r1 = EventReaderCursor{};
    var r2 = EventReaderCursor{};

    // Frame 0: write two events -> not visible in current frame front buffer yet
    try ch.send(.{ .target_idx = 1, .amount = 10 });
    try ch.send(.{ .target_idx = 2, .amount = 25 });
    try std.testing.expectEqual(@as(usize, 0), ch.read(&r1).len);

    // End of Frame 0 -> Frame 1: events become readable to BOTH independent readers once each
    ch.swapBuffers();
    const f1_r1 = ch.read(&r1);
    try std.testing.expectEqual(@as(usize, 2), f1_r1.len);
    try std.testing.expectEqual(@as(i32, 10), f1_r1[0].amount);
    try std.testing.expectEqual(@as(i32, 25), f1_r1[1].amount);
    try std.testing.expectEqual(@as(usize, 0), ch.read(&r1).len); // already drained

    // Reader 2 reads independently in the same frame and receives both events
    const f1_r2 = ch.read(&r2);
    try std.testing.expectEqual(@as(usize, 2), f1_r2.len);
    try std.testing.expectEqual(@as(usize, 0), ch.read(&r2).len);

    // Frame 1 emits deterministic worker-merged event
    var staged = [_]EventChannel(DamageEvent).StagedEvent{
        .{ .key = .{ .system_idx = 1, .worker_chunk_order = 2, .local_seq = 0 }, .payload = .{ .target_idx = 9, .amount = 99 } },
        .{ .key = .{ .system_idx = 0, .worker_chunk_order = 5, .local_seq = 0 }, .payload = .{ .target_idx = 3, .amount = 7 } },
    };
    try ch.mergeWorkerEvents(&staged);

    // End of Frame 1 -> Frame 2: old Frame 0 events cleared, merged Frame 1 events in exact sort order
    ch.swapBuffers();
    const f2_r1 = ch.read(&r1);
    try std.testing.expectEqual(@as(usize, 2), f2_r1.len);
    try std.testing.expectEqual(@as(i32, 7), f2_r1[0].amount);
    try std.testing.expectEqual(@as(i32, 99), f2_r1[1].amount);

    // End of Frame 2 -> Frame 3: empty
    ch.swapBuffers();
    try std.testing.expectEqual(@as(usize, 0), ch.read(&r1).len);
    try std.testing.expectEqual(@as(usize, 0), ch.read(&r2).len);
}

test "deferred @on_add/@on_remove observer deterministic order and safe follow-up enqueue" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();
    const cid = try world.registerComponentSchema("Collider", &.{
        .{ .name = "radius", .kind = .f32 },
    });
    const e0 = try world.spawn(DynamicEcsWorld.maskFor(cid));

    var reg = ObserverRegistry.init(allocator);
    defer reg.deinit();

    const Log = struct {
        reg_ptr: *ObserverRegistry,
        items: [8]u32 = undefined,
        len: usize = 0,
        fn push(self: *@This(), code: u32) void {
            self.items[self.len] = code;
            self.len += 1;
        }
        fn onAddLow(ctx: ?*anyopaque, _: *DynamicEcsWorld, _: ObserverKind, comp_id: u32, ent: EntityHandle) EcsError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.push(10);
            try self.reg_ptr.enqueue(.on_remove, comp_id, ent); // safe deferred follow-up!
        }
        fn onAddHigh(ctx: ?*anyopaque, _: *DynamicEcsWorld, _: ObserverKind, _: u32, _: EntityHandle) EcsError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.push(20);
        }
        fn onRem(ctx: ?*anyopaque, _: *DynamicEcsWorld, _: ObserverKind, _: u32, _: EntityHandle) EcsError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.push(30);
        }
    };
    var log = Log{ .reg_ptr = &reg };
    // Intentionally register priority 2 before priority 1 to confirm deterministic sorting.
    _ = try reg.register(cid, .on_add, 2, Log.onAddHigh, &log);
    _ = try reg.register(cid, .on_add, 1, Log.onAddLow, &log);
    _ = try reg.register(cid, .on_remove, 0, Log.onRem, &log);

    try reg.enqueue(.on_add, cid, e0);
    const stats = try reg.flush(&world);
    try std.testing.expectEqual(@as(usize, 2), stats.waves);
    try std.testing.expectEqual(@as(usize, 2), stats.events_processed);
    try std.testing.expectEqual(@as(usize, 3), stats.callbacks_invoked);
    try std.testing.expectEqualSlices(u32, &.{ 10, 20, 30 }, log.items[0..log.len]);
}
