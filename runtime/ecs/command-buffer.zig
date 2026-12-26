// SPDX-License-Identifier: MIT
//! E5 Lock-Free Per-Worker Segmented `CommandBuffer` & Deterministic Wave-Barrier Replay.
//! Workers record structural commands (`spawn`, `despawn`, `addComponent`, `removeComponent`)
//! into exclusive per-worker segmented buffers (zero locks / zero atomics on the recording path)
//! tagged with deterministic composite key `(system_idx, chunk_id, row_idx, local_seq)`.
//! At the wave barrier, the scheduler collects all commands, sorts by the total order key,
//! and replays mutations sequentially onto `DynamicEcsWorld`, maintaining generational `Handle`
//! invariants, dual-layer SoA/AoS sync, and monotonic `last_changed_tick`.
const std = @import("std");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");
const pool_mod = @import("work-stealing-pool.zig");

const EcsError = legacy.EcsError;
const EntityHandle = legacy.EntityHandle;
const DynamicEcsWorld = storage.DynamicEcsWorld;
const PersistentThreadPool = pool_mod.PersistentThreadPool;

/// Reserved handle generation for provisional handles returned by `spawn()` before wave-barrier replay.
/// Real `DynamicEcsWorld` entities strictly use `generation >= 1`.
pub const PENDING_HANDLE_GENERATION: u32 = 0;

pub const CMD_SEGMENT_CAP: usize = 256;
pub const PAYLOAD_SEGMENT_CAP: usize = 256;
pub const BYTE_SEGMENT_CAP: usize = 16 * 1024;
pub const MAX_PENDING_WORKERS: usize = 256;
pub const MAX_PENDING_PER_WORKER: u32 = (1 << 24) - 1;

pub const CommandKey = struct {
    system_idx: u32,
    chunk_id: u64,
    row_idx: u32,
    local_seq: u32,

    pub fn lessThan(a: CommandKey, b: CommandKey) bool {
        if (a.system_idx != b.system_idx) return a.system_idx < b.system_idx;
        if (a.chunk_id != b.chunk_id) return a.chunk_id < b.chunk_id;
        if (a.row_idx != b.row_idx) return a.row_idx < b.row_idx;
        return a.local_seq < b.local_seq;
    }
};

pub const CommandKind = enum(u8) {
    spawn = 0,
    despawn = 1,
    add_component = 2,
    remove_component = 3,
};

pub const ComponentPayload = struct {
    comp_id: u32,
    bytes: ?[]const u8 = null,
};

const StoredPayload = struct {
    comp_id: u32,
    has_bytes: bool,
    byte_seg: u32,
    byte_off: u32,
    byte_len: u32,
};

const CommandEntry = struct {
    key: CommandKey,
    kind: CommandKind,
    target: EntityHandle,
    comp_id: u32 = 0,
    payload_seg: u32 = 0,
    payload_off: u32 = 0,
    payload_count: u32 = 0,
    worker_idx: u16 = 0,
};

const CmdSegment = struct {
    items: [CMD_SEGMENT_CAP]CommandEntry = undefined,
    len: usize = 0,
};

const PayloadSegment = struct {
    items: [PAYLOAD_SEGMENT_CAP]StoredPayload = undefined,
    len: usize = 0,
};

const ByteSegment = struct {
    buf: []u8,
    len: usize = 0,
};

pub const CommandReplayStats = struct {
    recorded: usize = 0,
    replayed: usize = 0,
    spawned: usize = 0,
    despawned: usize = 0,
    added_components: usize = 0,
    updated_components: usize = 0,
    removed_components: usize = 0,
    rejected_stale: usize = 0,
    rejected_invalid: usize = 0,
    replay_tick: u64 = 0,
};

/// Exclusive per-worker segmented command buffer aligned to 64 bytes to prevent false sharing.
/// Workers write strictly to their own instance without locks or atomics.
pub const WorkerCommandBuffer = struct {
    allocator: std.mem.Allocator,
    worker_idx: u16,
    cmd_segs: std.ArrayListUnmanaged(*CmdSegment) = .empty,
    cur_cmd_seg: usize = 0,
    payload_segs: std.ArrayListUnmanaged(*PayloadSegment) = .empty,
    cur_payload_seg: usize = 0,
    byte_segs: std.ArrayListUnmanaged(ByteSegment) = .empty,
    cur_byte_seg: usize = 0,
    next_spawn_seq: u32 = 0,
    total_commands: usize = 0,

    pub fn init(allocator: std.mem.Allocator, worker_idx: u16) EcsError!WorkerCommandBuffer {
        var self = WorkerCommandBuffer{
            .allocator = allocator,
            .worker_idx = worker_idx,
        };
        errdefer self.deinit();
        // Pre-allocate initial segments so steady-state frames record with zero heap allocation.
        const cseg = allocator.create(CmdSegment) catch return error.OutOfMemory;
        cseg.* = .{};
        self.cmd_segs.append(allocator, cseg) catch {
            allocator.destroy(cseg);
            return error.OutOfMemory;
        };
        const pseg = allocator.create(PayloadSegment) catch return error.OutOfMemory;
        pseg.* = .{};
        self.payload_segs.append(allocator, pseg) catch {
            allocator.destroy(pseg);
            return error.OutOfMemory;
        };
        const bmem = allocator.alloc(u8, BYTE_SEGMENT_CAP) catch return error.OutOfMemory;
        self.byte_segs.append(allocator, .{ .buf = bmem, .len = 0 }) catch {
            allocator.free(bmem);
            return error.OutOfMemory;
        };
        return self;
    }

    pub fn deinit(self: *WorkerCommandBuffer) void {
        for (self.cmd_segs.items) |s| self.allocator.destroy(s);
        self.cmd_segs.deinit(self.allocator);
        for (self.payload_segs.items) |s| self.allocator.destroy(s);
        self.payload_segs.deinit(self.allocator);
        for (self.byte_segs.items) |s| self.allocator.free(s.buf);
        self.byte_segs.deinit(self.allocator);
    }

    /// Reset cursors for the next wave while retaining segment memory for zero-churn reuse.
    pub fn reset(self: *WorkerCommandBuffer) void {
        for (self.cmd_segs.items) |s| s.len = 0;
        for (self.payload_segs.items) |s| s.len = 0;
        for (self.byte_segs.items) |*s| s.len = 0;
        self.cur_cmd_seg = 0;
        self.cur_payload_seg = 0;
        self.cur_byte_seg = 0;
        self.next_spawn_seq = 0;
        self.total_commands = 0;
    }

    fn copyBytes(self: *WorkerCommandBuffer, bytes: []const u8) EcsError!struct { seg: u32, off: u32 } {
        if (bytes.len == 0) return .{ .seg = 0, .off = 0 };
        while (self.cur_byte_seg < self.byte_segs.items.len) {
            const seg = &self.byte_segs.items[self.cur_byte_seg];
            if (seg.buf.len - seg.len >= bytes.len) {
                const off = seg.len;
                @memcpy(seg.buf[off .. off + bytes.len], bytes);
                seg.len += bytes.len;
                return .{ .seg = @intCast(self.cur_byte_seg), .off = @intCast(off) };
            }
            self.cur_byte_seg += 1;
        }
        const cap = @max(BYTE_SEGMENT_CAP, bytes.len);
        const mem = self.allocator.alloc(u8, cap) catch return error.OutOfMemory;
        @memcpy(mem[0..bytes.len], bytes);
        self.byte_segs.append(self.allocator, .{ .buf = mem, .len = bytes.len }) catch {
            self.allocator.free(mem);
            return error.OutOfMemory;
        };
        self.cur_byte_seg = self.byte_segs.items.len - 1;
        return .{ .seg = @intCast(self.cur_byte_seg), .off = 0 };
    }

    fn allocPayloadRange(self: *WorkerCommandBuffer, count: usize) EcsError!struct { seg: u32, off: u32 } {
        if (count == 0) return .{ .seg = 0, .off = 0 };
        if (count > PAYLOAD_SEGMENT_CAP) return error.InvalidSchema;
        while (self.cur_payload_seg < self.payload_segs.items.len) {
            const seg = self.payload_segs.items[self.cur_payload_seg];
            if (PAYLOAD_SEGMENT_CAP - seg.len >= count) {
                const off = seg.len;
                seg.len += count;
                return .{ .seg = @intCast(self.cur_payload_seg), .off = @intCast(off) };
            }
            self.cur_payload_seg += 1;
        }
        const seg = self.allocator.create(PayloadSegment) catch return error.OutOfMemory;
        seg.* = .{ .len = count };
        self.payload_segs.append(self.allocator, seg) catch {
            self.allocator.destroy(seg);
            return error.OutOfMemory;
        };
        self.cur_payload_seg = self.payload_segs.items.len - 1;
        return .{ .seg = @intCast(self.cur_payload_seg), .off = 0 };
    }

    fn pushCommand(self: *WorkerCommandBuffer, entry: CommandEntry) EcsError!void {
        while (self.cur_cmd_seg < self.cmd_segs.items.len) {
            const seg = self.cmd_segs.items[self.cur_cmd_seg];
            if (seg.len < CMD_SEGMENT_CAP) {
                seg.items[seg.len] = entry;
                seg.len += 1;
                self.total_commands += 1;
                return;
            }
            self.cur_cmd_seg += 1;
        }
        const seg = self.allocator.create(CmdSegment) catch return error.OutOfMemory;
        seg.* = .{};
        seg.items[0] = entry;
        seg.len = 1;
        self.cmd_segs.append(self.allocator, seg) catch {
            self.allocator.destroy(seg);
            return error.OutOfMemory;
        };
        self.cur_cmd_seg = self.cmd_segs.items.len - 1;
        self.total_commands += 1;
    }

    pub fn recordSpawn(
        self: *WorkerCommandBuffer,
        key: CommandKey,
        components: []const ComponentPayload,
    ) EcsError!EntityHandle {
        if (self.worker_idx >= MAX_PENDING_WORKERS or self.next_spawn_seq >= MAX_PENDING_PER_WORKER) {
            return error.OutOfMemory;
        }
        const pending_idx: u32 = (@as(u32, self.worker_idx) << 24) | self.next_spawn_seq;
        self.next_spawn_seq += 1;
        const placeholder = EntityHandle{
            .index = pending_idx,
            .generation = PENDING_HANDLE_GENERATION,
        };

        const range = try self.allocPayloadRange(components.len);
        if (components.len > 0) {
            const pseg = self.payload_segs.items[range.seg];
            for (components, 0..) |comp, i| {
                if (comp.bytes) |raw| {
                    const loc = try self.copyBytes(raw);
                    pseg.items[range.off + i] = .{
                        .comp_id = comp.comp_id,
                        .has_bytes = true,
                        .byte_seg = loc.seg,
                        .byte_off = loc.off,
                        .byte_len = @intCast(raw.len),
                    };
                } else {
                    pseg.items[range.off + i] = .{
                        .comp_id = comp.comp_id,
                        .has_bytes = false,
                        .byte_seg = 0,
                        .byte_off = 0,
                        .byte_len = 0,
                    };
                }
            }
        }

        try self.pushCommand(.{
            .key = key,
            .kind = .spawn,
            .target = placeholder,
            .payload_seg = range.seg,
            .payload_off = range.off,
            .payload_count = @intCast(components.len),
            .worker_idx = self.worker_idx,
        });
        return placeholder;
    }

    pub fn recordDespawn(self: *WorkerCommandBuffer, key: CommandKey, entity: EntityHandle) EcsError!void {
        try self.pushCommand(.{
            .key = key,
            .kind = .despawn,
            .target = entity,
            .worker_idx = self.worker_idx,
        });
    }

    pub fn recordAddComponent(
        self: *WorkerCommandBuffer,
        key: CommandKey,
        entity: EntityHandle,
        comp_id: u32,
        init_bytes: ?[]const u8,
    ) EcsError!void {
        var payload_seg: u32 = 0;
        var payload_off: u32 = 0;
        var payload_count: u32 = 0;
        if (init_bytes) |raw| {
            const range = try self.allocPayloadRange(1);
            const loc = try self.copyBytes(raw);
            self.payload_segs.items[range.seg].items[range.off] = .{
                .comp_id = comp_id,
                .has_bytes = true,
                .byte_seg = loc.seg,
                .byte_off = loc.off,
                .byte_len = @intCast(raw.len),
            };
            payload_seg = range.seg;
            payload_off = range.off;
            payload_count = 1;
        }
        try self.pushCommand(.{
            .key = key,
            .kind = .add_component,
            .target = entity,
            .comp_id = comp_id,
            .payload_seg = payload_seg,
            .payload_off = payload_off,
            .payload_count = payload_count,
            .worker_idx = self.worker_idx,
        });
    }

    pub fn recordRemoveComponent(
        self: *WorkerCommandBuffer,
        key: CommandKey,
        entity: EntityHandle,
        comp_id: u32,
    ) EcsError!void {
        try self.pushCommand(.{
            .key = key,
            .kind = .remove_component,
            .target = entity,
            .comp_id = comp_id,
            .worker_idx = self.worker_idx,
        });
    }

    fn payloadSlice(self: *const WorkerCommandBuffer, seg: u32, off: u32, count: u32) []const StoredPayload {
        if (count == 0) return &.{};
        return self.payload_segs.items[seg].items[off .. off + count];
    }

    fn byteSlice(self: *const WorkerCommandBuffer, seg: u32, off: u32, len: u32) []const u8 {
        if (len == 0) return &.{};
        return self.byte_segs.items[seg].buf[off .. off + len];
    }
};

/// Task-local recorder bound to the active worker's `WorkerCommandBuffer` and deterministic
/// `(system_idx, chunk_id)` origin. Automatically increments `local_seq` per recorded command.
pub const ChunkCommandRecorder = struct {
    buf: *WorkerCommandBuffer,
    system_idx: u32,
    chunk_id: u64,
    local_seq: u32 = 0,

    fn nextKey(self: *ChunkCommandRecorder, row_idx: u32) CommandKey {
        const seq = self.local_seq;
        self.local_seq +%= 1;
        return .{
            .system_idx = self.system_idx,
            .chunk_id = self.chunk_id,
            .row_idx = row_idx,
            .local_seq = seq,
        };
    }

    pub fn spawn(
        self: *ChunkCommandRecorder,
        row_idx: u32,
        components: []const ComponentPayload,
    ) EcsError!EntityHandle {
        return self.buf.recordSpawn(self.nextKey(row_idx), components);
    }

    pub fn despawn(self: *ChunkCommandRecorder, row_idx: u32, entity: EntityHandle) EcsError!void {
        return self.buf.recordDespawn(self.nextKey(row_idx), entity);
    }

    pub fn addComponent(
        self: *ChunkCommandRecorder,
        row_idx: u32,
        entity: EntityHandle,
        comp_id: u32,
        init_bytes: ?[]const u8,
    ) EcsError!void {
        return self.buf.recordAddComponent(self.nextKey(row_idx), entity, comp_id, init_bytes);
    }

    pub fn removeComponent(
        self: *ChunkCommandRecorder,
        row_idx: u32,
        entity: EntityHandle,
        comp_id: u32,
    ) EcsError!void {
        return self.buf.recordRemoveComponent(self.nextKey(row_idx), entity, comp_id);
    }
};

const PaddedWorkerBuffer = struct {
    inner: WorkerCommandBuffer align(64),
};

fn lessThanEntryPtr(_: void, a: *const CommandEntry, b: *const CommandEntry) bool {
    return CommandKey.lessThan(a.key, b.key);
}

/// Multi-worker lock-free command queue merged and replayed deterministically at wave barriers.
pub const WaveCommandQueue = struct {
    allocator: std.mem.Allocator,
    workers: []PaddedWorkerBuffer,

    pub fn init(allocator: std.mem.Allocator, worker_count: usize) EcsError!WaveCommandQueue {
        const wc = @max(worker_count, 1);
        if (wc > MAX_PENDING_WORKERS) return error.InvalidSchema;
        const workers = allocator.alloc(PaddedWorkerBuffer, wc) catch return error.OutOfMemory;
        var built: usize = 0;
        errdefer {
            for (0..built) |i| workers[i].inner.deinit();
            allocator.free(workers);
        }
        for (0..wc) |i| {
            workers[i].inner = try WorkerCommandBuffer.init(allocator, @intCast(i));
            built += 1;
        }
        return .{
            .allocator = allocator,
            .workers = workers,
        };
    }

    pub fn deinit(self: *WaveCommandQueue) void {
        for (self.workers) |*w| w.inner.deinit();
        self.allocator.free(self.workers);
    }

    pub fn reset(self: *WaveCommandQueue) void {
        for (self.workers) |*w| w.inner.reset();
    }

    pub fn totalCommandCount(self: *const WaveCommandQueue) usize {
        var total: usize = 0;
        for (self.workers) |*w| total += w.inner.total_commands;
        return total;
    }

    pub fn workerBuffer(self: *WaveCommandQueue, worker_idx: usize) *WorkerCommandBuffer {
        return &self.workers[worker_idx % self.workers.len].inner;
    }

    pub fn recorderForWorker(
        self: *WaveCommandQueue,
        worker_idx: usize,
        system_idx: u32,
        chunk_id: u64,
    ) ChunkCommandRecorder {
        return .{
            .buf = self.workerBuffer(worker_idx),
            .system_idx = system_idx,
            .chunk_id = chunk_id,
        };
    }

    pub fn recorderForCurrentWorker(
        self: *WaveCommandQueue,
        system_idx: u32,
        chunk_id: u64,
    ) ChunkCommandRecorder {
        return self.recorderForWorker(PersistentThreadPool.currentWorkerId(), system_idx, chunk_id);
    }

    /// Merge all per-worker buffers, sort by `(system_idx, chunk_id, row_idx, local_seq)`,
    /// and deterministically replay all structural mutations onto `world`.
    /// Safe and idempotent on stale handles (rejected with zero memory corruption).
    pub fn replayDeterministic(self: *WaveCommandQueue, world: *DynamicEcsWorld) EcsError!CommandReplayStats {
        defer self.reset();
        const total = self.totalCommandCount();
        if (total == 0) return .{ .replay_tick = world.currentTick() };

        const flat = self.allocator.alloc(*const CommandEntry, total) catch return error.OutOfMemory;
        defer self.allocator.free(flat);

        var pos: usize = 0;
        for (self.workers) |*w| {
            for (w.inner.cmd_segs.items) |seg| {
                for (seg.items[0..seg.len]) |*entry| {
                    flat[pos] = entry;
                    pos += 1;
                }
            }
        }
        std.debug.assert(pos == total);
        std.mem.sort(*const CommandEntry, flat, {}, lessThanEntryPtr);

        var pending_map: std.AutoHashMapUnmanaged(u32, EntityHandle) = .empty;
        defer pending_map.deinit(self.allocator);

        var stats = CommandReplayStats{ .recorded = total };
        for (flat) |cmd| {
            const wbuf = &self.workers[cmd.worker_idx].inner;
            switch (cmd.kind) {
                .spawn => {
                    const items = wbuf.payloadSlice(cmd.payload_seg, cmd.payload_off, cmd.payload_count);
                    var mask: u64 = 0;
                    var valid = items.len > 0;
                    for (items) |it| {
                        const sc = world.getSchema(it.comp_id) orelse {
                            valid = false;
                            break;
                        };
                        if (it.has_bytes and it.byte_len != sc.stride) {
                            valid = false;
                            break;
                        }
                        mask |= DynamicEcsWorld.maskFor(it.comp_id);
                    }
                    if (!valid or mask == 0) {
                        stats.rejected_invalid += 1;
                        continue;
                    }
                    const real_handle = world.spawn(mask) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {
                            stats.rejected_invalid += 1;
                            continue;
                        },
                    };
                    for (items) |it| {
                        if (it.has_bytes) {
                            const raw = wbuf.byteSlice(it.byte_seg, it.byte_off, it.byte_len);
                            world.setComponentBytes(real_handle, it.comp_id, raw) catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                else => {},
                            };
                        }
                    }
                    pending_map.put(self.allocator, cmd.target.index, real_handle) catch return error.OutOfMemory;
                    stats.spawned += 1;
                    stats.replayed += 1;
                },
                .despawn => {
                    const resolved = resolveHandle(cmd.target, &pending_map) orelse {
                        stats.rejected_stale += 1;
                        continue;
                    };
                    world.despawn(resolved) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.StaleEntity => {
                            stats.rejected_stale += 1;
                            continue;
                        },
                        else => {
                            stats.rejected_invalid += 1;
                            continue;
                        },
                    };
                    stats.despawned += 1;
                    stats.replayed += 1;
                },
                .add_component => {
                    const resolved = resolveHandle(cmd.target, &pending_map) orelse {
                        stats.rejected_stale += 1;
                        continue;
                    };
                    const sc = world.getSchema(cmd.comp_id) orelse {
                        stats.rejected_invalid += 1;
                        continue;
                    };
                    var opt_bytes: ?[]const u8 = null;
                    if (cmd.payload_count == 1) {
                        const it = wbuf.payloadSlice(cmd.payload_seg, cmd.payload_off, 1)[0];
                        if (it.has_bytes) {
                            if (it.byte_len != sc.stride) {
                                stats.rejected_invalid += 1;
                                continue;
                            }
                            opt_bytes = wbuf.byteSlice(it.byte_seg, it.byte_off, it.byte_len);
                        }
                    }
                    _ = world.validateEntity(resolved) catch {
                        stats.rejected_stale += 1;
                        continue;
                    };
                    world.addComponent(resolved, cmd.comp_id, opt_bytes) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.StaleEntity => {
                            stats.rejected_stale += 1;
                            continue;
                        },
                        error.ComponentAlreadyPresent => {
                            if (opt_bytes) |raw| {
                                world.setComponentBytes(resolved, cmd.comp_id, raw) catch |serr| switch (serr) {
                                    error.OutOfMemory => return error.OutOfMemory,
                                    error.StaleEntity => {
                                        stats.rejected_stale += 1;
                                        continue;
                                    },
                                    else => {
                                        stats.rejected_invalid += 1;
                                        continue;
                                    },
                                };
                            }
                            stats.updated_components += 1;
                            stats.replayed += 1;
                            continue;
                        },
                        else => {
                            stats.rejected_invalid += 1;
                            continue;
                        },
                    };
                    stats.added_components += 1;
                    stats.replayed += 1;
                },
                .remove_component => {
                    const resolved = resolveHandle(cmd.target, &pending_map) orelse {
                        stats.rejected_stale += 1;
                        continue;
                    };
                    world.removeComponent(resolved, cmd.comp_id) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.StaleEntity => {
                            stats.rejected_stale += 1;
                            continue;
                        },
                        else => {
                            stats.rejected_invalid += 1;
                            continue;
                        },
                    };
                    stats.removed_components += 1;
                    stats.replayed += 1;
                },
            }
        }
        stats.replay_tick = world.currentTick();
        return stats;
    }
};

fn resolveHandle(
    handle: EntityHandle,
    pending_map: *const std.AutoHashMapUnmanaged(u32, EntityHandle),
) ?EntityHandle {
    if (handle.generation == PENDING_HANDLE_GENERATION) {
        return pending_map.get(handle.index);
    }
    return handle;
}

/// Deterministic SHA-256 digest of the entire `DynamicEcsWorld` state:
/// covers `live_count`, every `EntityRecord` `(index, generation, alive)`, and every live
/// entity's archetype mask + dual-layer packed AoS and SoA field bytes.
pub fn computeWorldStateDigest(world: *const DynamicEcsWorld) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var int8: [8]u8 = undefined;
    var int4: [4]u8 = undefined;

    std.mem.writeInt(u64, &int8, @intCast(world.live_count), .little);
    hasher.update(&int8);
    std.mem.writeInt(u64, &int8, @intCast(world.records.items.len), .little);
    hasher.update(&int8);

    for (world.records.items, 0..) |rec, idx| {
        std.mem.writeInt(u32, &int4, @intCast(idx), .little);
        hasher.update(&int4);
        std.mem.writeInt(u32, &int4, rec.generation, .little);
        hasher.update(&int4);
        const alive_byte = [1]u8{if (rec.alive) 1 else 0};
        hasher.update(&alive_byte);
        if (!rec.alive) continue;

        const arch = &world.archetypes.items[rec.arch_idx];
        const chunk = arch.chunks.items[rec.chunk_idx];
        std.mem.writeInt(u64, &int8, arch.mask, .little);
        hasher.update(&int8);

        for (0..world.schemas.items.len) |ci| {
            const cid: u32 = @intCast(ci);
            if ((arch.mask & DynamicEcsWorld.maskFor(cid)) == 0) continue;
            const col = chunk.findColumnConst(cid) orelse continue;
            const off = rec.row * col.stride;
            hasher.update(col.data[off .. off + col.stride]);
            for (col.field_specs, 0..) |f, fi| {
                const fsz = f.fieldByteSize();
                const foff = rec.row * f.fieldColStride();
                hasher.update(col.field_buffers[fi][foff .. foff + fsz]);
            }
        }
    }

    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

/// Format a 32-byte SHA-256 digest as lowercase 64-char hex string.
pub fn formatDigestHex(digest: [32]u8) [64]u8 {
    const alphabet = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        out[i * 2] = alphabet[b >> 4];
        out[i * 2 + 1] = alphabet[b & 0x0f];
    }
    return out;
}

/// Verify dual-layer SoA `field_buffers` === packed AoS `col.data` invariant across all live entities.
pub fn countSoaPackedMismatches(world: *const DynamicEcsWorld) usize {
    var mismatches: usize = 0;
    for (world.archetypes.items) |arch| {
        for (arch.chunks.items) |chunk| {
            for (chunk.columns) |col| {
                for (0..chunk.len) |row| {
                    const base = row * col.stride;
                    for (col.field_specs, 0..) |f, fi| {
                        const fsz = f.fieldByteSize();
                        const foff = row * f.fieldColStride();
                        const soa = col.field_buffers[fi][foff .. foff + fsz];
                        const aos = col.data[base + f.offset .. base + f.offset + fsz];
                        if (!std.mem.eql(u8, soa, aos)) mismatches += 1;
                    }
                }
            }
        }
    }
    return mismatches;
}
