// SPDX-License-Identifier: MIT
//! Time-Travel Debugging Snapshot Ring (delta/CoW frame indexing), deterministic input event
//! stream, and `"TSFGREP1"` `.treplay` Flight Recorder binary codec aligned with `runtime/ecs/replay-recorder.zig`.
const std = @import("std");
const rt = @import("tsfg_runtime");

pub const TREPLAY_MAGIC = "TSFGREP1";
pub const TREPLAY_VERSION: u32 = 1;
pub const TREPLAY_HEADER_LEN: usize = 48;
pub const DAP_SNAPSHOT_MAGIC = "TSFGDAP1";
pub const ECS_SNAPSHOT_MAGIC = "TSFGDECS";
pub const DIGEST_MODE_NONE: u8 = 0;
pub const DIGEST_MODE_FRAME_HASH: u8 = 1;
pub const DIGEST_MODE_FULL_HIERARCHY: u8 = 2;

pub const DEFAULT_RING_CAPACITY: usize = 1200;
pub const MIN_DEFAULT_RING_CAPACITY: usize = 600;
pub const MAX_RING_CAPACITY: usize = 65536;
pub const MAX_LOCALS: usize = 16;
pub const MAX_CALL_STACK: usize = 16;
pub const MAX_TREPLAY_BYTES: usize = 128 * 1024 * 1024;
pub const NO_VEC_IDX: u32 = 0xFFFF_FFFF;

pub const ReplayFlags = struct {
    pub const HAS_BASE_SNAPSHOT: u32 = 1 << 0;
    pub const HAS_EVENTS: u32 = 1 << 1;
    pub const HAS_DIGESTS: u32 = 1 << 2;
    pub const FULL_HIERARCHY: u32 = 1 << 3;
    pub const DAP_VM_REPLAY: u32 = 1 << 4;
};

pub const InputEventKind = enum(u16) {
    custom = 0,
    input = 1,
    host_call = 2,
    rng_seed = 3,
    spawn = 4,
    despawn = 5,
};

pub const TReplayHeader = struct {
    version: u32 = TREPLAY_VERSION,
    flags: u32 = 0,
    start_frame: u32 = 0,
    frame_count: u32 = 0,
    world_seed: u64 = 0,
    base_snapshot_len: u32 = 0,
    events_len: u32 = 0,
    digests_len: u32 = 0,
    reserved: u32 = 0,

    pub fn encode(self: TReplayHeader) [TREPLAY_HEADER_LEN]u8 {
        var hdr: [TREPLAY_HEADER_LEN]u8 = @splat(0);
        @memcpy(hdr[0..8], TREPLAY_MAGIC);
        std.mem.writeInt(u32, hdr[8..12], self.version, .little);
        std.mem.writeInt(u32, hdr[12..16], self.flags, .little);
        std.mem.writeInt(u32, hdr[16..20], self.start_frame, .little);
        std.mem.writeInt(u32, hdr[20..24], self.frame_count, .little);
        std.mem.writeInt(u64, hdr[24..32], self.world_seed, .little);
        std.mem.writeInt(u32, hdr[32..36], self.base_snapshot_len, .little);
        std.mem.writeInt(u32, hdr[36..40], self.events_len, .little);
        std.mem.writeInt(u32, hdr[40..44], self.digests_len, .little);
        std.mem.writeInt(u32, hdr[44..48], self.reserved, .little);
        return hdr;
    }

    pub fn decode(raw: []const u8) !TReplayHeader {
        if (raw.len < TREPLAY_HEADER_LEN) return error.TruncatedReplayHeader;
        if (!std.mem.eql(u8, raw[0..8], TREPLAY_MAGIC)) return error.InvalidReplayMagic;
        const version = std.mem.readInt(u32, raw[8..12], .little);
        if (version != TREPLAY_VERSION) return error.UnsupportedReplayVersion;
        const base_len = std.mem.readInt(u32, raw[32..36], .little);
        const ev_len = std.mem.readInt(u32, raw[36..40], .little);
        const dig_len = std.mem.readInt(u32, raw[40..44], .little);
        if (@as(u64, base_len) + @as(u64, ev_len) + @as(u64, dig_len) > MAX_TREPLAY_BYTES) return error.ReplayTooLarge;
        return .{
            .version = version,
            .flags = std.mem.readInt(u32, raw[12..16], .little),
            .start_frame = std.mem.readInt(u32, raw[16..20], .little),
            .frame_count = std.mem.readInt(u32, raw[20..24], .little),
            .world_seed = std.mem.readInt(u64, raw[24..32], .little),
            .base_snapshot_len = base_len,
            .events_len = ev_len,
            .digests_len = dig_len,
            .reserved = std.mem.readInt(u32, raw[44..48], .little),
        };
    }
};

pub const GlobalSnapshot = struct {
    tag: rt.bytecode.ValTag = .@"undefined",
    payload: u64 = 0,
    pub fn eql(a: GlobalSnapshot, b: GlobalSnapshot) bool {
        return a.tag == b.tag and a.payload == b.payload;
    }
};

pub const InputEvent = struct {
    frame: u32,
    kind: InputEventKind,
    key_or_id: u64 = 0,
    data: []u8 = &.{},

    pub fn clone(self: InputEvent, allocator: std.mem.Allocator) !InputEvent {
        const copy: []u8 = if (self.data.len > 0) try allocator.dupe(u8, self.data) else @constCast(&[_]u8{});
        return .{ .frame = self.frame, .kind = self.kind, .key_or_id = self.key_or_id, .data = copy };
    }

    pub fn deinit(self: *InputEvent, allocator: std.mem.Allocator) void {
        if (self.data.len > 0) allocator.free(self.data);
        self.data = @constCast(&[_]u8{});
    }
};

pub const EcsSnapshotHook = struct {
    ctx: ?*anyopaque = null,
    capture_fn: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror![]u8,
    restore_fn: *const fn (ctx: ?*anyopaque, bytes: []const u8) anyerror!void,
};

pub const CompactLocal = struct {
    reg: u16 = 0,
    tag: rt.bytecode.ValTag = .@"undefined",
    has_vec: bool = false,
    i32_val: i32 = 0,
    payload: u64 = 0,
    vec_blob_idx: u32 = NO_VEC_IDX,
};

fn SharedSlice(comptime T: type) type {
    return struct {
        const Self = @This();
        refcount: u32,
        items: []T,

        fn createCopy(allocator: std.mem.Allocator, src: []const T) !*Self {
            const copy: []T = if (src.len > 0) try allocator.dupe(T, src) else @constCast(&[_]T{});
            errdefer if (copy.len > 0) allocator.free(copy);
            const node = try allocator.create(Self);
            node.* = .{ .refcount = 1, .items = copy };
            return node;
        }

        fn retain(self: *Self) *Self {
            self.refcount += 1;
            return self;
        }

        fn release(self: *Self, allocator: std.mem.Allocator) void {
            if (self.refcount <= 1) {
                if (self.items.len > 0) allocator.free(self.items);
                allocator.destroy(self);
            } else {
                self.refcount -= 1;
            }
        }
    };
}

const SharedBytes = SharedSlice(u8);
const SharedGlobals = SharedSlice(GlobalSnapshot);
const VecBlobEntry = struct { refcount: u32 = 0, data: [4][4]f32 = @splat(@splat(0.0)) };
const EMPTY_LOCAL = rt.vm.DebugLocalSnapshot{ .reg = 0, .tag = .@"undefined", .i32_val = 0, .payload = 0 };

pub const FrameRecordInput = struct {
    event_cursor: u32,
    fn_idx: u32,
    pc: u32,
    source_start: u32,
    source_end: u32,
    line: u32,
    col: u32,
    call_depth: u32,
    call_stack_len: u8,
    call_stack: [MAX_CALL_STACK]u32,
    local_count: u8,
    locals: [MAX_LOCALS]rt.vm.DebugLocalSnapshot,
    fuel_consumed: u64,
    world_seed: u64,
    globals: []const GlobalSnapshot = &.{},
    ecs_bytes: ?[]const u8 = null,
};

pub const RestoredFrame = struct {
    frame: u32,
    event_cursor: u32,
    fn_idx: u32,
    pc: u32,
    source_start: u32,
    source_end: u32,
    line: u32,
    col: u32,
    call_depth: u32,
    call_stack_len: u8,
    call_stack: [MAX_CALL_STACK]u32,
    local_count: u8,
    locals: [MAX_LOCALS]rt.vm.DebugLocalSnapshot,
    fuel_consumed: u64,
    world_seed: u64,
    hash: u64,
    delta_reg_mask: u16,
    globals: []const GlobalSnapshot,
    ecs_bytes: ?[]const u8,
};

pub const FrameDigestEntry = struct {
    frame: u32,
    hash: u64,
};

const RingSlot = struct {
    valid: bool = false,
    frame: u32 = 0,
    event_cursor: u32 = 0,
    fn_idx: u32 = 0,
    pc: u32 = 0,
    source_start: u32 = 0,
    source_end: u32 = 0,
    line: u32 = 0,
    col: u32 = 0,
    call_depth: u32 = 0,
    call_stack_len: u8 = 0,
    call_stack: [MAX_CALL_STACK]u32 = @splat(0),
    local_count: u8 = 0,
    delta_reg_mask: u16 = 0,
    locals: [MAX_LOCALS]CompactLocal = @splat(.{}),
    fuel_consumed: u64 = 0,
    world_seed: u64 = 0,
    hash: u64 = 0,
    globals_blob: ?*SharedGlobals = null,
    ecs_blob: ?*SharedBytes = null,
    ecs_cow_tick: ?u64 = null,
};

pub const BaseReplaySnapshot = struct {
    allocator: std.mem.Allocator,
    is_dap_vm: bool = true,
    source_path: []u8 = &.{},
    source_text: []u8 = &.{},
    entry_name: []u8 = &.{},
    tbc_bytes: []u8 = &.{},
    init_fn_indices: []u32 = &.{},
    raw_args: [][]u8 = &.{},
    fuel_limit: u64 = 100_000,
    ecs_snapshot_bytes: []u8 = &.{},
    base_frame: u32 = 0,
    base_hash: u64 = 0,
    base_pc: u32 = 0,
    base_fn_idx: u32 = 0,
    base_call_depth: u32 = 0,
    base_fuel_consumed: u64 = 0,
    base_world_seed: u64 = 0,
    base_locals: []rt.vm.DebugLocalSnapshot = &.{},
    base_globals: []GlobalSnapshot = &.{},
    call_stack_len: u8 = 0,
    call_stack: [MAX_CALL_STACK]u32 = @splat(0),

    pub fn deinit(self: *BaseReplaySnapshot) void {
        if (self.source_path.len > 0) self.allocator.free(self.source_path);
        if (self.source_text.len > 0) self.allocator.free(self.source_text);
        if (self.entry_name.len > 0) self.allocator.free(self.entry_name);
        if (self.tbc_bytes.len > 0) self.allocator.free(self.tbc_bytes);
        if (self.init_fn_indices.len > 0) self.allocator.free(self.init_fn_indices);
        for (self.raw_args) |a| {
            if (a.len > 0) self.allocator.free(a);
        }
        if (self.raw_args.len > 0) self.allocator.free(self.raw_args);
        if (self.ecs_snapshot_bytes.len > 0) self.allocator.free(self.ecs_snapshot_bytes);
        if (self.base_locals.len > 0) self.allocator.free(self.base_locals);
        if (self.base_globals.len > 0) self.allocator.free(self.base_globals);
        self.* = undefined;
    }
};

pub const ReplayMetadata = struct {
    source_path: []const u8,
    source_text: []const u8,
    entry_name: []const u8,
    tbc_bytes: []const u8,
    init_fn_indices: []const usize,
    raw_args: []const []const u8,
    fuel_limit: u64,
};

pub const DecodedTReplay = struct {
    allocator: std.mem.Allocator,
    header: TReplayHeader,
    base: BaseReplaySnapshot,
    events: []InputEvent = &.{},
    digests: []FrameDigestEntry = &.{},

    pub fn deinit(self: *DecodedTReplay) void {
        self.base.deinit();
        for (self.events) |*ev| ev.deinit(self.allocator);
        if (self.events.len > 0) self.allocator.free(self.events);
        if (self.digests.len > 0) self.allocator.free(self.digests);
        self.* = undefined;
    }
};

pub fn computeFrameHash(input: FrameRecordInput) u64 {
    var h = Fnv1a64{};
    h.updateInt(u32, input.fn_idx);
    h.updateInt(u32, input.pc);
    h.updateInt(u32, input.call_depth);
    h.updateInt(u64, input.fuel_consumed);
    h.updateInt(u64, input.world_seed);
    h.updateByte(input.call_stack_len);
    for (0..@min(@as(usize, input.call_stack_len), MAX_CALL_STACK)) |ci| h.updateInt(u32, input.call_stack[ci]);
    h.updateByte(input.local_count);
    for (0..@min(@as(usize, input.local_count), MAX_LOCALS)) |li| {
        const loc = input.locals[li];
        h.updateInt(u16, loc.reg);
        h.updateByte(@intFromEnum(loc.tag));
        h.updateByte(if (loc.has_vec_data) 1 else 0);
        h.updateInt(u32, @bitCast(loc.i32_val));
        h.updateInt(u64, loc.payload);
        if (loc.has_vec_data) h.update(std.mem.asBytes(&loc.vec_data));
    }
    h.updateInt(u32, @intCast(input.globals.len));
    for (input.globals) |g| {
        h.updateByte(@intFromEnum(g.tag));
        h.updateInt(u64, g.payload);
    }
    const eb = input.ecs_bytes orelse &.{};
    h.updateInt(u32, @intCast(eb.len));
    h.update(eb);
    return h.state;
}

const Fnv1a64 = struct {
    state: u64 = 0xcbf29ce484222325,
    inline fn updateByte(self: *Fnv1a64, b: u8) void {
        self.state ^= b;
        self.state *%= 0x00000100000001B3;
    }
    fn update(self: *Fnv1a64, bytes: []const u8) void {
        for (bytes) |b| self.updateByte(b);
    }
    fn updateInt(self: *Fnv1a64, comptime T: type, v: T) void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, v, .little);
        self.update(&buf);
    }
};

fn vecDataEql(a: [4][4]f32, b: [4][4]f32) bool {
    return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
}

fn globalsSliceEql(a: []const GlobalSnapshot, b: []const GlobalSnapshot) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!x.eql(y)) return false;
    }
    return true;
}

/// Self-contained DAP-session Time-Travel Ring Recorder with O(1) slot wrap, CoW deduplicated
/// globals/ECS/wide-vector blobs, per-frame delta register bitmasks, and `.treplay` codec.
pub const TimeTravelRecorder = struct {
    allocator: std.mem.Allocator,
    slots: []RingSlot,
    capacity: usize,
    total_recorded: u64 = 0,
    write_idx: usize = 0,
    count: usize = 0,
    world_seed: u64 = 0,
    current_frame: u32 = 0,
    has_restored: bool = false,
    last_globals: ?*SharedGlobals = null,
    last_ecs: ?*SharedBytes = null,
    vec_pool: std.ArrayList(VecBlobEntry) = .empty,
    vec_free: std.ArrayList(u32) = .empty,
    input_events: std.ArrayList(InputEvent) = .empty,
    ecs_hook: ?EcsSnapshotHook = null,
    ecs_world: ?*rt.ecs.DynamicEcsWorld = null,
    ecs_cow_ring: ?rt.ecs.SnapshotRing = null,
    ecs_cow_next_tick: u64 = 1,
    ecs_serialize_count: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, capacity: usize, world_seed: u64) !TimeTravelRecorder {
        const eff_cap = std.math.clamp(capacity, 1, MAX_RING_CAPACITY);
        const slots = try allocator.alloc(RingSlot, eff_cap);
        @memset(slots, .{});
        return .{ .allocator = allocator, .slots = slots, .capacity = eff_cap, .world_seed = world_seed };
    }

    pub fn deinit(self: *TimeTravelRecorder) void {
        self.detachEcsWorld();
        for (self.slots) |*sl| self.releaseSlot(sl);
        self.allocator.free(self.slots);
        if (self.last_globals) |g| g.release(self.allocator);
        if (self.last_ecs) |e| e.release(self.allocator);
        self.vec_pool.deinit(self.allocator);
        self.vec_free.deinit(self.allocator);
        for (self.input_events.items) |*ev| ev.deinit(self.allocator);
        self.input_events.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn setEcsHook(self: *TimeTravelRecorder, hook: ?EcsSnapshotHook) void { self.ecs_hook = hook; }
    pub fn attachEcsWorld(self: *TimeTravelRecorder, world: *rt.ecs.DynamicEcsWorld) !void {
        self.detachEcsWorld();
        var ring = try rt.ecs.SnapshotRing.init(self.allocator, self.capacity);
        errdefer ring.deinit();
        ring.attach(world);
        self.ecs_world = world; self.ecs_cow_ring = ring; self.ecs_cow_next_tick = 1; self.ecs_serialize_count = 0;
    }
    pub fn detachEcsWorld(self: *TimeTravelRecorder) void {
        if (self.ecs_cow_ring) |*ring| {
            if (self.ecs_world) |world| ring.deinitWithWorld(world) else ring.deinit();
            self.ecs_cow_ring = null;
        }
        self.ecs_world = null;
    }

    fn releaseVec(self: *TimeTravelRecorder, idx: u32) void {
        if (idx == NO_VEC_IDX or idx >= self.vec_pool.items.len) return;
        const entry = &self.vec_pool.items[idx];
        if (entry.refcount <= 1) {
            entry.refcount = 0;
            self.vec_free.append(self.allocator, idx) catch {};
        } else {
            entry.refcount -= 1;
        }
    }

    fn allocOrReuseVec(self: *TimeTravelRecorder, prev_idx: u32, data: [4][4]f32) !u32 {
        if (prev_idx != NO_VEC_IDX and prev_idx < self.vec_pool.items.len) {
            const pe = &self.vec_pool.items[prev_idx];
            if (pe.refcount > 0 and vecDataEql(pe.data, data)) {
                pe.refcount += 1;
                return prev_idx;
            }
        }
        if (self.vec_free.pop()) |reused| {
            self.vec_pool.items[reused] = .{ .refcount = 1, .data = data };
            return reused;
        }
        const idx: u32 = @intCast(self.vec_pool.items.len);
        try self.vec_pool.append(self.allocator, .{ .refcount = 1, .data = data });
        return idx;
    }

    fn releaseSlot(self: *TimeTravelRecorder, sl: *RingSlot) void {
        if (!sl.valid) return;
        for (0..sl.local_count) |i| {
            if (sl.locals[i].vec_blob_idx != NO_VEC_IDX) {
                self.releaseVec(sl.locals[i].vec_blob_idx);
                sl.locals[i].vec_blob_idx = NO_VEC_IDX;
            }
        }
        if (sl.globals_blob) |gb| {
            gb.release(self.allocator);
            sl.globals_blob = null;
        }
        if (sl.ecs_blob) |eb| {
            eb.release(self.allocator);
            sl.ecs_blob = null;
        }
        sl.ecs_cow_tick = null;
        sl.valid = false;
    }

    fn findSlotConst(self: *const TimeTravelRecorder, target_frame: u32) ?*const RingSlot {
        if (self.count == 0) return null;
        const start = self.startFrame();
        if (target_frame < start or target_frame > self.endFrame()) return null;
        const oldest_idx = if (self.count < self.capacity) 0 else self.write_idx;
        const sl = &self.slots[(oldest_idx + (target_frame - start)) % self.capacity];
        return if (sl.valid and sl.frame == target_frame) sl else null;
    }

    pub fn isEmpty(self: *const TimeTravelRecorder) bool {
        return self.count == 0;
    }

    pub fn startFrame(self: *const TimeTravelRecorder) u32 {
        if (self.count == 0) return 0;
        return self.slots[if (self.count < self.capacity) 0 else self.write_idx].frame;
    }

    pub fn endFrame(self: *const TimeTravelRecorder) u32 {
        if (self.count == 0) return 0;
        return self.slots[if (self.write_idx == 0) self.capacity - 1 else self.write_idx - 1].frame;
    }

    pub fn recordInputEvent(self: *TimeTravelRecorder, frame: u32, kind: InputEventKind, key_or_id: u64, data: []const u8) !void {
        const copy: []u8 = if (data.len > 0) try self.allocator.dupe(u8, data) else @constCast(&[_]u8{});
        errdefer if (copy.len > 0) self.allocator.free(copy);
        try self.input_events.append(self.allocator, .{ .frame = frame, .kind = kind, .key_or_id = key_or_id, .data = copy });
    }

    pub fn recordFrame(self: *TimeTravelRecorder, input: FrameRecordInput) !u32 {
        var hook_ecs: ?[]u8 = null;
        defer if (hook_ecs) |b| self.allocator.free(b);
        var eff_input = input;
        var ecs_cow_tick: ?u64 = null;
        if (eff_input.ecs_bytes == null) {
            if (self.ecs_cow_ring) |*ring| {
                if (self.ecs_world) |world| {
                    const tick = self.ecs_cow_next_tick;
                    self.ecs_cow_next_tick = std.math.add(u64, tick, 1) catch return error.SnapshotOverflow;
                    try ring.snapshot(world, tick);
                    ecs_cow_tick = tick;
                }
            } else if (self.ecs_hook) |hook| {
                hook_ecs = try hook.capture_fn(hook.ctx, self.allocator);
                eff_input.ecs_bytes = hook_ecs;
            }
        }
        const prev_slot: ?*const RingSlot = if (self.count > 0)
            &self.slots[if (self.write_idx == 0) self.capacity - 1 else self.write_idx - 1]
        else
            null;
        const frame_id: u32 = @truncate(self.total_recorded);
        var hash = computeFrameHash(eff_input);
        if (ecs_cow_tick != null) {
            if (self.ecs_world) |world| {
                hash ^= world.stateHash() *% 0x9E37_79B9_7F4A_7C15;
            }
        }

        // CoW globals blob: retain previous slot pointer when unchanged (0 bytes copied).
        var globals_blob: ?*SharedGlobals = null;
        if (eff_input.globals.len > 0) {
            if (self.last_globals) |lg| {
                if (globalsSliceEql(lg.items, eff_input.globals)) globals_blob = lg.retain();
            }
            if (globals_blob == null) {
                const ng = try SharedGlobals.createCopy(self.allocator, eff_input.globals);
                if (self.last_globals) |old| old.release(self.allocator);
                self.last_globals = ng;
                globals_blob = ng.retain();
            }
        }
        errdefer if (globals_blob) |gb| gb.release(self.allocator);

        // CoW ECS snapshot blob: retain previous snapshot pointer when byte-identical.
        var ecs_blob: ?*SharedBytes = null;
        if (eff_input.ecs_bytes) |eb| {
            if (eb.len > 0) {
                if (self.last_ecs) |le| {
                    if (std.mem.eql(u8, le.items, eb)) ecs_blob = le.retain();
                }
                if (ecs_blob == null) {
                    const ne = try SharedBytes.createCopy(self.allocator, eb);
                    if (self.last_ecs) |old| old.release(self.allocator);
                    self.last_ecs = ne;
                    ecs_blob = ne.retain();
                }
            }
        }
        errdefer if (ecs_blob) |eb| eb.release(self.allocator);

        const lcnt: u8 = @intCast(@min(@as(usize, eff_input.local_count), MAX_LOCALS));
        var packed_locals: [MAX_LOCALS]CompactLocal = @splat(.{});
        var packed_count: u8 = 0;
        errdefer {
            for (0..packed_count) |pi| {
                if (packed_locals[pi].vec_blob_idx != NO_VEC_IDX) self.releaseVec(packed_locals[pi].vec_blob_idx);
            }
        }
        var delta_mask: u16 = 0;
        for (0..lcnt) |i| {
            const loc = eff_input.locals[i];
            var vec_idx: u32 = NO_VEC_IDX;
            var changed = true;
            const pl_opt: ?CompactLocal = if (prev_slot) |ps| (if (i < ps.local_count) ps.locals[i] else null) else null;
            if (pl_opt) |pl| {
                if (pl.reg == loc.reg and pl.tag == loc.tag and pl.i32_val == loc.i32_val and pl.payload == loc.payload and pl.has_vec == loc.has_vec_data) {
                    if (!loc.has_vec_data) {
                        changed = false;
                    } else if (pl.vec_blob_idx != NO_VEC_IDX and pl.vec_blob_idx < self.vec_pool.items.len and
                        vecDataEql(self.vec_pool.items[pl.vec_blob_idx].data, loc.vec_data))
                    {
                        changed = false;
                    }
                }
                if (loc.has_vec_data) vec_idx = try self.allocOrReuseVec(pl.vec_blob_idx, loc.vec_data);
            } else if (loc.has_vec_data) {
                vec_idx = try self.allocOrReuseVec(NO_VEC_IDX, loc.vec_data);
            }
            if (changed) delta_mask |= (@as(u16, 1) << @intCast(i));
            packed_locals[i] = .{
                .reg = loc.reg,
                .tag = loc.tag,
                .has_vec = loc.has_vec_data,
                .i32_val = loc.i32_val,
                .payload = loc.payload,
                .vec_blob_idx = vec_idx,
            };
            packed_count += 1;
        }

        const dst = &self.slots[self.write_idx];
        self.releaseSlot(dst);
        dst.* = .{
            .valid = true,
            .frame = frame_id,
            .event_cursor = eff_input.event_cursor,
            .fn_idx = eff_input.fn_idx,
            .pc = eff_input.pc,
            .source_start = eff_input.source_start,
            .source_end = eff_input.source_end,
            .line = eff_input.line,
            .col = eff_input.col,
            .call_depth = eff_input.call_depth,
            .call_stack_len = @intCast(@min(@as(usize, eff_input.call_stack_len), MAX_CALL_STACK)),
            .call_stack = eff_input.call_stack,
            .local_count = lcnt,
            .delta_reg_mask = delta_mask,
            .locals = packed_locals,
            .fuel_consumed = eff_input.fuel_consumed,
            .world_seed = eff_input.world_seed,
            .hash = hash,
            .globals_blob = globals_blob,
            .ecs_blob = ecs_blob,
            .ecs_cow_tick = ecs_cow_tick,
        };
        self.write_idx = (self.write_idx + 1) % self.capacity;
        if (self.count < self.capacity) self.count += 1;
        self.total_recorded += 1;
        self.current_frame = frame_id;
        return frame_id;
    }

    fn materializeSlot(self: *const TimeTravelRecorder, sl: *const RingSlot) RestoredFrame {
        var locals: [MAX_LOCALS]rt.vm.DebugLocalSnapshot = @splat(EMPTY_LOCAL);
        for (0..sl.local_count) |i| {
            const cl = sl.locals[i];
            locals[i] = .{
                .reg = cl.reg,
                .tag = cl.tag,
                .i32_val = cl.i32_val,
                .payload = cl.payload,
                .has_vec_data = cl.has_vec,
                .vec_data = if (cl.has_vec and cl.vec_blob_idx != NO_VEC_IDX and cl.vec_blob_idx < self.vec_pool.items.len)
                    self.vec_pool.items[cl.vec_blob_idx].data
                else
                    @splat(@splat(0.0)),
            };
        }
        return .{
            .frame = sl.frame,
            .event_cursor = sl.event_cursor,
            .fn_idx = sl.fn_idx,
            .pc = sl.pc,
            .source_start = sl.source_start,
            .source_end = sl.source_end,
            .line = sl.line,
            .col = sl.col,
            .call_depth = sl.call_depth,
            .call_stack_len = sl.call_stack_len,
            .call_stack = sl.call_stack,
            .local_count = sl.local_count,
            .locals = locals,
            .fuel_consumed = sl.fuel_consumed,
            .world_seed = sl.world_seed,
            .hash = sl.hash,
            .delta_reg_mask = sl.delta_reg_mask,
            .globals = if (sl.globals_blob) |gb| gb.items else &.{},
            .ecs_bytes = if (sl.ecs_blob) |eb| eb.items else null,
        };
    }

    pub fn peekFrame(self: *const TimeTravelRecorder, target_frame: u32) ?RestoredFrame {
        const sl = self.findSlotConst(target_frame) orelse return null;
        return self.materializeSlot(sl);
    }

    pub fn frameHash(self: *const TimeTravelRecorder, target_frame: u32) ?u64 {
        const sl = self.findSlotConst(target_frame) orelse return null;
        return sl.hash;
    }

    pub fn currentSnapshot(self: *const TimeTravelRecorder) ?RestoredFrame {
        return self.peekFrame(self.current_frame);
    }

    pub fn restoreFrame(self: *TimeTravelRecorder, target_frame: u32) !RestoredFrame {
        const sl = self.findSlotConst(target_frame) orelse return error.FrameNotInRing;
        const rf = self.materializeSlot(sl);
        if (sl.ecs_cow_tick) |tick| {
            if (self.ecs_cow_ring) |*ring| if (self.ecs_world) |world| {
                try ring.restore(world, tick);
                var f = target_frame;
                const end = self.endFrame();
                while (f < end) : (f += 1) {
                    if (self.findSlotConst(f + 1)) |c_sl| @constCast(c_sl).ecs_cow_tick = null;
                }
            };
        } else if (self.ecs_hook) |hook| {
            if (rf.ecs_bytes) |eb| try hook.restore_fn(hook.ctx, eb);
        }
        self.current_frame = target_frame;
        self.has_restored = true;
        return rf;
    }

    pub fn stepBack(self: *TimeTravelRecorder) !?RestoredFrame {
        if (self.count == 0 or self.current_frame <= self.startFrame()) return null;
        return try self.restoreFrame(self.current_frame - 1);
    }

    pub fn reverseContinue(self: *TimeTravelRecorder, breakpoint_lines: []const u32) !?RestoredFrame {
        if (self.count == 0 or breakpoint_lines.len == 0) return null;
        const start = self.startFrame();
        if (self.current_frame <= start) return null;
        const cur_sl = self.findSlotConst(self.current_frame) orelse return null;
        var f = self.current_frame;
        var skipped_same_line = false;
        while (f > start) {
            f -= 1;
            const sl = self.findSlotConst(f) orelse break;
            if (!skipped_same_line and sl.fn_idx == cur_sl.fn_idx and sl.call_depth == cur_sl.call_depth and sl.line == cur_sl.line) continue;
            skipped_same_line = true;
            for (breakpoint_lines) |bp| {
                if (sl.line == bp) return try self.restoreFrame(f);
            }
        }
        return null;
    }

    pub fn encodeTReplayAlloc(self: *const TimeTravelRecorder, allocator: std.mem.Allocator, meta: ReplayMetadata) ![]u8 {
        var base_opt = self.peekFrame(self.startFrame());
        var exported_ecs: ?[]u8 = null;
        defer if (exported_ecs) |b| allocator.free(b);
    if (self.ecs_world) |world| {
        if (base_opt == null or base_opt.?.ecs_bytes == null) {
            exported_ecs = try world.serialize(allocator);
            @constCast(self).ecs_serialize_count += 1;
            if (base_opt) |*bf| bf.ecs_bytes = exported_ecs;
        }
    }
        var base_buf: std.ArrayList(u8) = .empty;
        defer base_buf.deinit(allocator);
        try encodeBaseSection(&base_buf, allocator, meta, base_opt, self.world_seed);

        var ev_buf: std.ArrayList(u8) = .empty;
        defer ev_buf.deinit(allocator);
        try writeInt(u32, &ev_buf, allocator, @intCast(self.input_events.items.len));
        for (self.input_events.items) |ev| {
            try writeInt(u32, &ev_buf, allocator, ev.frame);
            try writeInt(u16, &ev_buf, allocator, @intFromEnum(ev.kind));
            try writeInt(u16, &ev_buf, allocator, 0);
            try writeInt(u64, &ev_buf, allocator, ev.key_or_id);
            try writeLenBytes(&ev_buf, allocator, ev.data);
        }

        // Shared `p4-1a` `digests` layout: `digest_mode = 1` (frame_hash), `stage_count = 0`.
        var dig_buf: std.ArrayList(u8) = .empty;
        defer dig_buf.deinit(allocator);
        try dig_buf.append(allocator, DIGEST_MODE_FRAME_HASH);
        try dig_buf.appendSlice(allocator, &[_]u8{ 0, 0, 0 });
        try writeInt(u32, &dig_buf, allocator, @intCast(self.count));
        if (self.count > 0) {
            const start = self.startFrame();
            for (0..self.count) |i| {
                const sl = self.findSlotConst(start + @as(u32, @intCast(i))).?;
                try writeInt(u32, &dig_buf, allocator, sl.frame);
                try writeInt(u32, &dig_buf, allocator, 0);
                try writeInt(u64, &dig_buf, allocator, sl.hash);
            }
        }

        const total_len = TREPLAY_HEADER_LEN + base_buf.items.len + ev_buf.items.len + dig_buf.items.len;
        if (total_len > MAX_TREPLAY_BYTES) return error.ReplayTooLarge;
        const out = try allocator.alloc(u8, total_len);
        const hdr = (TReplayHeader{
            .flags = ReplayFlags.HAS_BASE_SNAPSHOT | ReplayFlags.HAS_EVENTS | ReplayFlags.HAS_DIGESTS | ReplayFlags.DAP_VM_REPLAY,
            .start_frame = self.startFrame(),
            .frame_count = @intCast(self.count),
            .world_seed = self.world_seed,
            .base_snapshot_len = @intCast(base_buf.items.len),
            .events_len = @intCast(ev_buf.items.len),
            .digests_len = @intCast(dig_buf.items.len),
        }).encode();
        var off: usize = 0;
        @memcpy(out[off .. off + TREPLAY_HEADER_LEN], &hdr);
        off += TREPLAY_HEADER_LEN;
        @memcpy(out[off .. off + base_buf.items.len], base_buf.items);
        off += base_buf.items.len;
        @memcpy(out[off .. off + ev_buf.items.len], ev_buf.items);
        off += ev_buf.items.len;
        @memcpy(out[off .. off + dig_buf.items.len], dig_buf.items);
        return out;
    }

    pub fn exportTReplay(self: *const TimeTravelRecorder, io: std.Io, path: []const u8, meta: ReplayMetadata) !usize {
        const bytes = try self.encodeTReplayAlloc(self.allocator, meta);
        defer self.allocator.free(bytes);
        if (std.fs.path.dirname(path)) |parent| {
            if (parent.len > 0) std.Io.Dir.cwd().createDirPath(io, parent) catch {};
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
        return bytes.len;
    }
};

fn encodeBaseSection(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, meta: ReplayMetadata, base_opt: ?RestoredFrame, seed: u64) !void {
    try buf.appendSlice(alloc, DAP_SNAPSHOT_MAGIC);
    try writeLenBytes(buf, alloc, meta.source_path);
    try writeLenBytes(buf, alloc, meta.source_text);
    try writeLenBytes(buf, alloc, meta.entry_name);
    try writeLenBytes(buf, alloc, meta.tbc_bytes);
    try writeInt(u32, buf, alloc, @intCast(meta.init_fn_indices.len));
    for (meta.init_fn_indices) |ii| try writeInt(u32, buf, alloc, @intCast(ii));
    try writeInt(u32, buf, alloc, @intCast(meta.raw_args.len));
    for (meta.raw_args) |arg| try writeLenBytes(buf, alloc, arg);
    try writeInt(u64, buf, alloc, meta.fuel_limit);
    const bf = base_opt orelse RestoredFrame{
        .frame = 0, .event_cursor = 0, .fn_idx = 0, .pc = 0, .source_start = 0, .source_end = 0,
        .line = 1, .col = 1, .call_depth = 0, .call_stack_len = 0, .call_stack = @splat(0),
        .local_count = 0, .locals = @splat(EMPTY_LOCAL), .fuel_consumed = 0, .world_seed = seed,
        .hash = 0, .delta_reg_mask = 0, .globals = &.{}, .ecs_bytes = null,
    };
    try writeLenBytes(buf, alloc, bf.ecs_bytes orelse &.{});
    try writeInt(u32, buf, alloc, bf.frame);
    try writeInt(u64, buf, alloc, bf.hash);
    try writeInt(u32, buf, alloc, bf.pc);
    try writeInt(u32, buf, alloc, bf.fn_idx);
    try writeInt(u32, buf, alloc, bf.call_depth);
    try writeInt(u64, buf, alloc, bf.fuel_consumed);
    try writeInt(u64, buf, alloc, bf.world_seed);
    try writeInt(u32, buf, alloc, bf.local_count);
    for (0..bf.local_count) |li| {
        const loc = bf.locals[li];
        try writeInt(u16, buf, alloc, loc.reg);
        try buf.append(alloc, @intFromEnum(loc.tag));
        try buf.append(alloc, if (loc.has_vec_data) 1 else 0);
        try writeInt(u32, buf, alloc, @bitCast(loc.i32_val));
        try writeInt(u64, buf, alloc, loc.payload);
        if (loc.has_vec_data) try buf.appendSlice(alloc, std.mem.asBytes(&loc.vec_data));
    }
    try writeInt(u32, buf, alloc, @intCast(bf.globals.len));
    for (bf.globals) |g| {
        try buf.append(alloc, @intFromEnum(g.tag));
        try buf.appendSlice(alloc, &[_]u8{ 0, 0, 0, 0, 0, 0, 0 });
        try writeInt(u64, buf, alloc, g.payload);
    }
    try buf.append(alloc, bf.call_stack_len);
    for (0..MAX_CALL_STACK) |ci| try writeInt(u32, buf, alloc, bf.call_stack[ci]);
}

pub fn decodeTReplayAlloc(allocator: std.mem.Allocator, bytes: []const u8) !DecodedTReplay {
    const hdr = try TReplayHeader.decode(bytes);
    const expected = TREPLAY_HEADER_LEN + @as(usize, hdr.base_snapshot_len) + @as(usize, hdr.events_len) + @as(usize, hdr.digests_len);
    if (bytes.len != expected) return error.ReplayLengthMismatch;
    var off: usize = TREPLAY_HEADER_LEN;
    const base_bytes = bytes[off .. off + hdr.base_snapshot_len];
    off += hdr.base_snapshot_len;
    const ev_bytes = bytes[off .. off + hdr.events_len];
    off += hdr.events_len;
    const dig_bytes = bytes[off .. off + hdr.digests_len];

    var base = try decodeBaseSnapshotAlloc(allocator, base_bytes, hdr.world_seed);
    errdefer base.deinit();
    const events: []InputEvent = if (ev_bytes.len > 0) try decodeInputEventsAlloc(allocator, ev_bytes) else &.{};
    errdefer {
        for (events) |*ev| ev.deinit(allocator);
        if (events.len > 0) allocator.free(events);
    }
    const digests: []FrameDigestEntry = if (dig_bytes.len >= 8) try decodeDigestsAlloc(allocator, dig_bytes) else &.{};
    errdefer if (digests.len > 0) allocator.free(digests);
    return .{ .allocator = allocator, .header = hdr, .base = base, .events = events, .digests = digests };
}

pub fn loadTReplayAlloc(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !DecodedTReplay {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(MAX_TREPLAY_BYTES));
    defer allocator.free(bytes);
    return decodeTReplayAlloc(allocator, bytes);
}

fn decodeBaseSnapshotAlloc(allocator: std.mem.Allocator, bytes: []const u8, fallback_seed: u64) !BaseReplaySnapshot {
    var base = BaseReplaySnapshot{ .allocator = allocator, .is_dap_vm = false, .base_world_seed = fallback_seed };
    errdefer base.deinit();
    if (bytes.len == 0) return base;
    if (bytes.len < DAP_SNAPSHOT_MAGIC.len or !std.mem.eql(u8, bytes[0..8], DAP_SNAPSHOT_MAGIC)) {
        base.ecs_snapshot_bytes = try allocator.dupe(u8, bytes);
        return base;
    }
    base.is_dap_vm = true;
    var r = SliceReader{ .data = bytes, .pos = 8 };
    base.source_path = try r.readLenBytesAlloc(allocator);
    base.source_text = try r.readLenBytesAlloc(allocator);
    base.entry_name = try r.readLenBytesAlloc(allocator);
    base.tbc_bytes = try r.readLenBytesAlloc(allocator);
    const init_count = try r.readInt(u32);
    if (init_count > 65536) return error.InvalidReplayPayload;
    if (init_count > 0) {
        base.init_fn_indices = try allocator.alloc(u32, init_count);
        for (0..init_count) |i| base.init_fn_indices[i] = try r.readInt(u32);
    }
    const arg_count = try r.readInt(u32);
    if (arg_count > 1024) return error.InvalidReplayPayload;
    if (arg_count > 0) {
        base.raw_args = try allocator.alloc([]u8, arg_count);
        @memset(base.raw_args, &.{});
        for (0..arg_count) |i| base.raw_args[i] = try r.readLenBytesAlloc(allocator);
    }
    base.fuel_limit = try r.readInt(u64);
    base.ecs_snapshot_bytes = try r.readLenBytesAlloc(allocator);
    base.base_frame = try r.readInt(u32);
    base.base_hash = try r.readInt(u64);
    base.base_pc = try r.readInt(u32);
    base.base_fn_idx = try r.readInt(u32);
    base.base_call_depth = try r.readInt(u32);
    base.base_fuel_consumed = try r.readInt(u64);
    base.base_world_seed = try r.readInt(u64);
    const loc_count = try r.readInt(u32);
    if (loc_count > MAX_LOCALS) return error.InvalidReplayPayload;
    if (loc_count > 0) {
        base.base_locals = try allocator.alloc(rt.vm.DebugLocalSnapshot, loc_count);
        for (0..loc_count) |li| {
            const reg = try r.readInt(u16);
            const raw_tag = try r.readByte();
            const has_vec = (try r.readByte()) != 0;
            const i32_val: i32 = @bitCast(try r.readInt(u32));
            const payload = try r.readInt(u64);
            var vec_data: [4][4]f32 = @splat(@splat(0.0));
            if (has_vec) @memcpy(std.mem.asBytes(&vec_data), try r.readExact(@sizeOf([4][4]f32)));
            const tag = std.enums.fromInt(rt.bytecode.ValTag, raw_tag) orelse return error.InvalidReplayPayload;
            base.base_locals[li] = .{ .reg = reg, .tag = tag, .i32_val = i32_val, .payload = payload, .has_vec_data = has_vec, .vec_data = vec_data };
        }
    }
    const glob_count = try r.readInt(u32);
    if (glob_count > 65536) return error.InvalidReplayPayload;
    if (glob_count > 0) {
        base.base_globals = try allocator.alloc(GlobalSnapshot, glob_count);
        for (0..glob_count) |gi| {
            const raw_tag = try r.readByte();
            _ = try r.readExact(7);
            const payload = try r.readInt(u64);
            base.base_globals[gi] = .{ .tag = std.enums.fromInt(rt.bytecode.ValTag, raw_tag) orelse return error.InvalidReplayPayload, .payload = payload };
        }
    }
    base.call_stack_len = @intCast(@min(@as(usize, try r.readByte()), MAX_CALL_STACK));
    for (0..MAX_CALL_STACK) |ci| base.call_stack[ci] = try r.readInt(u32);
    if (r.pos != bytes.len) return error.TrailingReplayBytes;
    return base;
}

fn decodeInputEventsAlloc(allocator: std.mem.Allocator, bytes: []const u8) ![]InputEvent {
    var r = SliceReader{ .data = bytes, .pos = 0 };
    const count = try r.readInt(u32);
    if (count > 1_000_000) return error.InvalidReplayPayload;
    if (count == 0) {
        if (r.pos != bytes.len) return error.TrailingReplayBytes;
        return &.{};
    }
    const out = try allocator.alloc(InputEvent, count);
    var filled: usize = 0;
    errdefer {
        for (0..filled) |i| out[i].deinit(allocator);
        allocator.free(out);
    }
    while (filled < count) : (filled += 1) {
        const frame = try r.readInt(u32);
        const raw_kind = try r.readInt(u16);
        _ = try r.readInt(u16);
        const key_or_id = try r.readInt(u64);
        const data = try r.readLenBytesAlloc(allocator);
        const kind = std.enums.fromInt(InputEventKind, raw_kind) orelse {
            if (data.len > 0) allocator.free(data);
            return error.InvalidReplayPayload;
        };
        out[filled] = .{ .frame = frame, .kind = kind, .key_or_id = key_or_id, .data = data };
    }
    if (r.pos != bytes.len) return error.TrailingReplayBytes;
    return out;
}

fn decodeDigestsAlloc(allocator: std.mem.Allocator, bytes: []const u8) ![]FrameDigestEntry {
    var r = SliceReader{ .data = bytes, .pos = 0 };
    const mode = try r.readByte();
    _ = try r.readExact(3);
    if (mode > DIGEST_MODE_FULL_HIERARCHY) return error.UnsupportedReplayVersion;
    const count = try r.readInt(u32);
    if (count > 1_000_000) return error.InvalidReplayPayload;
    if (mode == DIGEST_MODE_NONE or count == 0) return &.{};
    const out = try allocator.alloc(FrameDigestEntry, count);
    errdefer allocator.free(out);
    for (0..count) |i| {
        const frame_idx = try r.readInt(u32);
        const stage_count = try r.readInt(u32);
        out[i] = .{ .frame = frame_idx, .hash = try r.readInt(u64) };
        if (stage_count > 65536) return error.InvalidReplayPayload;
        for (0..stage_count) |_| {
            _ = try r.readExact(try r.readInt(u32));
            const sys_count = try r.readInt(u32);
            _ = try r.readInt(u64);
            if (sys_count > 65536) return error.InvalidReplayPayload;
            for (0..sys_count) |_| {
                _ = try r.readExact(try r.readInt(u32));
                const col_count = try r.readInt(u32);
                _ = try r.readInt(u64);
                if (col_count > 65536) return error.InvalidReplayPayload;
                for (0..col_count) |_| {
                    _ = try r.readExact(8); // arch_id + comp_id
                    _ = try r.readExact(try r.readInt(u32));
                    _ = try r.readInt(u64);
                    const ef_count = try r.readInt(u32);
                    if (ef_count > 1_000_000) return error.InvalidReplayPayload;
                    for (0..ef_count) |_| {
                        _ = try r.readExact(8); // entity_index + entity_gen
                        _ = try r.readExact(try r.readInt(u32));
                        _ = try r.readInt(u32); // field_offset
                        _ = try r.readExact(try r.readInt(u32));
                    }
                }
            }
        }
    }
    if (r.pos != bytes.len) return error.TrailingReplayBytes;
    return out;
}

fn writeInt(comptime T: type, out: *std.ArrayList(u8), allocator: std.mem.Allocator, v: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    try out.appendSlice(allocator, &buf);
}

fn writeLenBytes(out: *std.ArrayList(u8), allocator: std.mem.Allocator, bytes: []const u8) !void {
    try writeInt(u32, out, allocator, @intCast(bytes.len));
    if (bytes.len > 0) try out.appendSlice(allocator, bytes);
}

const SliceReader = struct {
    data: []const u8,
    pos: usize,

    fn readExact(self: *SliceReader, n: usize) ![]const u8 {
        if (self.pos + n > self.data.len) return error.UnexpectedEndOfReplay;
        const s = self.data[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }
    fn readByte(self: *SliceReader) !u8 {
        return (try self.readExact(1))[0];
    }
    fn readInt(self: *SliceReader, comptime T: type) !T {
        const s = try self.readExact(@sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }
    fn readLenBytesAlloc(self: *SliceReader, allocator: std.mem.Allocator) ![]u8 {
        const len = try self.readInt(u32);
        if (len > MAX_TREPLAY_BYTES) return error.ReplayTooLarge;
        const s = try self.readExact(len);
        return if (len == 0) @constCast(&[_]u8{}) else allocator.dupe(u8, s);
    }
};

// ============================================================================
// Unit Tests
// ============================================================================
test "TimeTravelRecorder 600-frame ring wrap, CoW ECS/globals reuse, stepBack, reverseContinue, and scrub" {
    const alloc = std.testing.allocator;
    var rec = try TimeTravelRecorder.init(alloc, 600, 0xCAFE_BABE_1234_5678);
    defer rec.deinit();
    const ecs_even = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD };
    const ecs_odd = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    var globals = [_]GlobalSnapshot{.{ .tag = .i32, .payload = 100 }};

    const t0 = std.Io.Timestamp.now(std.testing.io, .awake);
    var i: u32 = 0;
    while (i < 720) : (i += 1) {
        if (i == 500) globals[0].payload = 999;
        var locals: [MAX_LOCALS]rt.vm.DebugLocalSnapshot = @splat(EMPTY_LOCAL);
        locals[0] = .{ .reg = 0, .tag = .i32, .i32_val = @intCast(i), .payload = i };
        locals[1] = .{ .reg = 1, .tag = .vec3f, .i32_val = 0, .payload = 0, .has_vec_data = true, .vec_data = .{ .{ @floatFromInt(i), 2.0, 3.0, 0.0 }, @splat(0.0), @splat(0.0), @splat(0.0) } };
        _ = try rec.recordFrame(.{
            .event_cursor = i, .fn_idx = 0, .pc = i % 16, .source_start = i, .source_end = i + 1,
            .line = if (i == 610 or i == 680) 42 else 10 + (i % 5), .col = 3, .call_depth = 1,
            .call_stack_len = 1, .call_stack = @splat(0), .local_count = 2, .locals = locals,
            .fuel_consumed = i * 2, .world_seed = 0xCAFE_BABE_1234_5678, .globals = &globals,
            .ecs_bytes = if (i < 400) &ecs_even else &ecs_odd,
        });
    }
    const elapsed_ns: u64 = @intCast(@max(@as(i96, 0), t0.untilNow(std.testing.io, .awake).toNanoseconds()));
    try std.testing.expect(elapsed_ns / 720 < 50_000); // < 50 us/frame

    try std.testing.expectEqual(@as(usize, 600), rec.count);
    try std.testing.expectEqual(@as(u32, 120), rec.startFrame());
    try std.testing.expectEqual(@as(u32, 719), rec.endFrame());
    try std.testing.expectError(error.FrameNotInRing, rec.restoreFrame(119));

    const back1 = (try rec.stepBack()).?;
    try std.testing.expectEqual(@as(u32, 718), back1.frame);
    try std.testing.expectEqual(@as(i32, 718), back1.locals[0].i32_val);
    try std.testing.expectEqual(@as(f32, 718.0), back1.locals[1].vec_data[0][0]);
    try std.testing.expectEqual(@as(u64, 999), back1.globals[0].payload);
    try std.testing.expectEqualSlices(u8, &ecs_odd, back1.ecs_bytes.?);

    try std.testing.expectEqual(@as(u32, 680), (try rec.reverseContinue(&.{42})).?.frame);
    try std.testing.expectEqual(@as(u32, 610), (try rec.reverseContinue(&.{42})).?.frame);
    try std.testing.expectEqual(@as(u64, 100), (try rec.restoreFrame(499)).globals[0].payload);
    try std.testing.expectEqualSlices(u8, &ecs_even, (try rec.restoreFrame(399)).ecs_bytes.?);
}

test "TimeTravelRecorder TSFGREP1 p4-1a wire round-trip and corrupt header rejection" {
    const alloc = std.testing.allocator;
    var rec = try TimeTravelRecorder.init(alloc, 600, 777);
    defer rec.deinit();
    var locals: [MAX_LOCALS]rt.vm.DebugLocalSnapshot = @splat(EMPTY_LOCAL);
    locals[0] = .{ .reg = 0, .tag = .i32, .i32_val = 42, .payload = 42 };
    const globals = [_]GlobalSnapshot{.{ .tag = .i32, .payload = 9 }};
    _ = try rec.recordFrame(.{
        .event_cursor = 0, .fn_idx = 0, .pc = 0, .source_start = 0, .source_end = 5, .line = 1, .col = 1,
        .call_depth = 1, .call_stack_len = 1, .call_stack = @splat(0), .local_count = 1, .locals = locals,
        .fuel_consumed = 1, .world_seed = 777, .globals = &globals, .ecs_bytes = "ECS0",
    });
    try rec.recordInputEvent(0, .input, 99, "key:A");
    const encoded = try rec.encodeTReplayAlloc(alloc, .{
        .source_path = "/src/game.ts", .source_text = "export function main(): i32 { return 42; }\n",
        .entry_name = "main", .tbc_bytes = "DUMMYTBC", .init_fn_indices = &.{}, .raw_args = &.{"42"}, .fuel_limit = 5000,
    });
    defer alloc.free(encoded);
    try std.testing.expectEqualStrings(TREPLAY_MAGIC, encoded[0..8]);
    var decoded = try decodeTReplayAlloc(alloc, encoded);
    defer decoded.deinit();
    try std.testing.expectEqual(TREPLAY_VERSION, decoded.header.version);
    try std.testing.expectEqual(@as(u64, 777), decoded.header.world_seed);
    try std.testing.expectEqual(@as(u32, 1), decoded.header.frame_count);
    try std.testing.expectEqualStrings("/src/game.ts", decoded.base.source_path);
    try std.testing.expectEqualStrings("DUMMYTBC", decoded.base.tbc_bytes);
    try std.testing.expectEqual(@as(usize, 1), decoded.events.len);
    try std.testing.expectEqual(InputEventKind.input, decoded.events[0].kind);
    try std.testing.expectEqualStrings("key:A", decoded.events[0].data);
    try std.testing.expectEqual(@as(usize, 1), decoded.digests.len);
    try std.testing.expectEqual(rec.frameHash(0).?, decoded.digests[0].hash);
    var bad = try alloc.dupe(u8, encoded);
    defer alloc.free(bad);
    bad[0] = 'X';
    try std.testing.expectError(error.InvalidReplayMagic, decodeTReplayAlloc(alloc, bad));
}

test "TimeTravelRecorder ECS hook capture/restore invoked cleanly" {
    const alloc = std.testing.allocator;
    const HookState = struct {
        value: u32 = 10,
        fn capture(ctx: ?*anyopaque, a: std.mem.Allocator) ![]u8 {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            const buf = try a.alloc(u8, 4);
            std.mem.writeInt(u32, buf[0..4], st.value, .little);
            return buf;
        }
        fn restore(ctx: ?*anyopaque, bytes: []const u8) !void {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            if (bytes.len != 4) return error.InvalidEcsBytes;
            st.value = std.mem.readInt(u32, bytes[0..4], .little);
        }
    };
    var state = HookState{};
    var rec = try TimeTravelRecorder.init(alloc, 600, 1);
    defer rec.deinit();
    rec.setEcsHook(.{ .ctx = &state, .capture_fn = HookState.capture, .restore_fn = HookState.restore });
    var f: u32 = 0;
    while (f < 5) : (f += 1) {
        state.value = 10 + f * 5;
        _ = try rec.recordFrame(.{
            .event_cursor = f, .fn_idx = 0, .pc = f, .source_start = 0, .source_end = 1,
            .line = 1 + f, .col = 1, .call_depth = 1, .call_stack_len = 1, .call_stack = @splat(0),
            .local_count = 0, .locals = @splat(EMPTY_LOCAL), .fuel_consumed = f, .world_seed = 1,
        });
    }
    try std.testing.expectEqual(@as(u32, 30), state.value);
    _ = try rec.restoreFrame(1);
    try std.testing.expectEqual(@as(u32, 15), state.value);
}

test "TimeTravelRecorder SnapshotRing CoW world attachment skips per-frame serialization until export" {
    const alloc = std.testing.allocator;
    var world = rt.ecs.DynamicEcsWorld.init(alloc);
    defer world.deinit();
    const pos_cid = try world.registerComponentSchema("Pos", &.{.{ .name = "x", .kind = .f32 }});
    const e0 = try world.spawn(rt.ecs.DynamicEcsWorld.maskFor(pos_cid));
    var rec = try TimeTravelRecorder.init(alloc, 64, 42);
    defer rec.deinit();
    try rec.attachEcsWorld(&world);
    for (0..10) |fi| {
        const f: u32 = @intCast(fi);
        try world.setFieldF32(e0, pos_cid, 0, @floatFromInt(f + 1));
        _ = try rec.recordFrame(.{ .event_cursor = f, .fn_idx = 0, .pc = f, .source_start = 0, .source_end = 1, .line = 1 + f, .col = 1, .call_depth = 1, .call_stack_len = 1, .call_stack = @splat(0), .local_count = 0, .locals = @splat(EMPTY_LOCAL), .fuel_consumed = f, .world_seed = 42 });
    }
    try std.testing.expectEqual(@as(u64, 0), rec.ecs_serialize_count);
    try std.testing.expectEqual(@as(f32, 10.0), try world.getFieldF32(e0, pos_cid, 0));
    _ = try rec.restoreFrame(4);
    try std.testing.expectEqual(@as(f32, 5.0), try world.getFieldF32(e0, pos_cid, 0));
    try std.testing.expectEqual(@as(u64, 0), rec.ecs_serialize_count);
    const encoded = try rec.encodeTReplayAlloc(alloc, .{ .source_path = "/src/ecs.ts", .source_text = "export function main(): i32 { return 0; }\n", .entry_name = "main", .tbc_bytes = "DUMMYTBC", .init_fn_indices = &.{}, .raw_args = &.{}, .fuel_limit = 5000 });
    defer alloc.free(encoded);
    try std.testing.expectEqual(@as(u64, 1), rec.ecs_serialize_count);
    var decoded = try decodeTReplayAlloc(alloc, encoded);
    defer decoded.deinit();
    try std.testing.expect(decoded.base.ecs_snapshot_bytes.len > 0);
}
