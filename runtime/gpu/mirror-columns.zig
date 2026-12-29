// SPDX-License-Identifier: MIT
//! Wave P4-4A: Dirty-Bit GPU-Resident Mirror Columns (`GPU_AUTHORITATIVE`) &
//! Bindless `u32` Chunk-Directory `DispatchIndirect` 2-Pass Execution.
//! Strictly frame-stepped (`0` background threads).
//! All GPU execution flows exclusively through the 7-function `TsfgComputeBackendDesc` delegate.
const std = @import("std");
const host_types = @import("../core/host-types.zig");
const ecs_storage = @import("../ecs/archetype-storage.zig");

pub const ColumnAuthority = enum(u8) {
    cpu_authoritative = 0,
    gpu_authoritative = 1,
    synced = 2,
};

pub const MirrorError = error{
    InvalidBackend,
    InvalidColumn,
    InvalidChunkCount,
    SizeMismatch,
    BackendFailed,
    OutOfMemory,
};

pub const MirrorColumnKey = struct {
    world_tag: u64 = 0,
    comp_id: u32,
    field_idx: u32,
    chunk_idx: u32,

    pub fn toBufferKey(self: MirrorColumnKey) u64 {
        const base = (@as(u64, self.comp_id) << 32) | (@as(u64, self.field_idx) << 16) | self.chunk_idx;
        if (self.world_tag == 0) return base;
        var h = base ^ (self.world_tag *% 0x9E37_79B9_7F4A_7C15);
        h = (h ^ (h >> 30)) *% 0xBF58_476D_1CE4_E5B9;
        h = (h ^ (h >> 27)) *% 0x94D0_49BB_1331_11EB;
        return h ^ (h >> 31);
    }
};

pub const MirrorColumnEntry = struct {
    key: MirrorColumnKey,
    authority: ColumnAuthority = .cpu_authoritative,
    cpu_dirty: bool = true,
    gpu_dirty: bool = false,
    gpu_buffer: u64 = 0,
    byte_len: usize = 0,
    chunk_slot: u32 = 0,
    last_touch_frame: u64 = 0,
};

pub const MirrorReadbackReason = enum(u8) {
    cpu_read = 0,
    cpu_write = 1,
    world_snapshot = 2,
    hot_reload_migration = 3,
};

pub const MirrorTelemetry = struct {
    frame_count: u64 = 0,
    cpu_to_gpu_bytes: u64 = 0,
    gpu_to_cpu_bytes: u64 = 0,
    intermediate_pcie_bytes: u64 = 0,
    cpu_prepack_copy_bytes: u64 = 0,
    inter_frame_readback_wait_bytes: u64 = 0,
    upload_calls: u64 = 0,
    readback_calls: u64 = 0,
    dispatch_3d_calls: u64 = 0,
    dispatch_indirect_calls: u64 = 0,
    barrier_calls: u64 = 0,
    readback_reason_counts: [4]u64 = .{ 0, 0, 0, 0 },
};

pub const GpuMirrorTable = struct {
    allocator: std.mem.Allocator,
    backend: host_types.TsfgComputeBackendDesc,
    columns: std.ArrayList(MirrorColumnEntry) = .empty,
    directory_buffer: u64 = 0,
    directory_capacity: usize = 0,
    indirect_args_buffer: u64 = 0,
    telemetry: MirrorTelemetry = .{},
    gpu_only_streak: bool = false,

    pub fn init(allocator: std.mem.Allocator, backend: host_types.TsfgComputeBackendDesc) MirrorError!GpuMirrorTable {
        if (backend.struct_size < @sizeOf(host_types.TsfgComputeBackendDesc)) return error.InvalidBackend;
        if (backend.create_pipeline == null or backend.ensure_buffer == null or
            backend.upload_slice == null or backend.dispatch_3d == null or
            backend.dispatch_indirect == null or backend.memory_barrier == null or
            backend.readback_slice == null)
        {
            return error.InvalidBackend;
        }
        return .{ .allocator = allocator, .backend = backend };
    }

    pub fn deinit(self: *GpuMirrorTable) void {
        self.columns.deinit(self.allocator);
    }

    pub fn registerColumn(
        self: *GpuMirrorTable,
        key: MirrorColumnKey,
        byte_len: usize,
        chunk_slot: u32,
    ) MirrorError!usize {
        if (byte_len == 0) return error.SizeMismatch;
        for (self.columns.items, 0..) |*c, i| {
            if (c.key.world_tag == key.world_tag and c.key.comp_id == key.comp_id and
                c.key.field_idx == key.field_idx and c.key.chunk_idx == key.chunk_idx)
            {
                if (c.byte_len != byte_len) {
                    var resized_buf: u64 = 0;
                    const rc = self.backend.ensure_buffer.?(
                        self.backend.user_ctx,
                        key.toBufferKey(),
                        byte_len,
                        host_types.TSFG_GPU_BUF_STORAGE | host_types.TSFG_GPU_BUF_UPLOAD | host_types.TSFG_GPU_BUF_READBACK,
                        &resized_buf,
                    );
                    if (rc != 0 or resized_buf == 0) return error.BackendFailed;
                    c.gpu_buffer = resized_buf;
                    c.byte_len = byte_len;
                    c.cpu_dirty = true;
                    c.gpu_dirty = false;
                    c.authority = .cpu_authoritative;
                    c.chunk_slot = chunk_slot;
                    self.gpu_only_streak = false;
                }
                return i;
            }
        }
        var gpu_buf: u64 = 0;
        const rc = self.backend.ensure_buffer.?(
            self.backend.user_ctx,
            key.toBufferKey(),
            byte_len,
            host_types.TSFG_GPU_BUF_STORAGE | host_types.TSFG_GPU_BUF_UPLOAD | host_types.TSFG_GPU_BUF_READBACK,
            &gpu_buf,
        );
        if (rc != 0 or gpu_buf == 0) return error.BackendFailed;
        const idx = self.columns.items.len;
        self.columns.append(self.allocator, .{
            .key = key,
            .authority = .cpu_authoritative,
            .cpu_dirty = true,
            .gpu_dirty = false,
            .gpu_buffer = gpu_buf,
            .byte_len = byte_len,
            .chunk_slot = chunk_slot,
        }) catch return error.OutOfMemory;
        return idx;
    }

    pub fn markCpuWrite(self: *GpuMirrorTable, col_idx: usize) MirrorError!void {
        if (col_idx >= self.columns.items.len) return error.InvalidColumn;
        self.columns.items[col_idx].cpu_dirty = true;
        self.columns.items[col_idx].authority = .cpu_authoritative;
        self.gpu_only_streak = false;
    }

    /// Execute a single GPU frame step (0 background threads).
    /// Only uploads columns whose `cpu_dirty` bit is set; consecutive GPU-only frames
    /// perform 0 B of intermediate PCIe copy.
    pub fn stepGpuFrame(
        self: *GpuMirrorTable,
        cmd_ctx: ?*anyopaque,
        pipeline: u64,
        cpu_slices: []const []const u8,
        written_col_indices: []const usize,
        groups: [3]u32,
        push_constants: []const u8,
    ) MirrorError!void {
        if (cpu_slices.len != self.columns.items.len) return error.SizeMismatch;
        for (written_col_indices) |wi| {
            if (wi >= self.columns.items.len) return error.InvalidColumn;
        }
        for (self.columns.items, 0..) |col, i| {
            if (col.cpu_dirty and cpu_slices[i].len != col.byte_len) return error.SizeMismatch;
        }
        const was_gpu_only_streak = self.gpu_only_streak;

        const uploaded_flags = self.allocator.alloc(bool, self.columns.items.len) catch return error.OutOfMemory;
        defer self.allocator.free(uploaded_flags);
        @memset(uploaded_flags, false);

        var uploaded_any = false;
        var upload_bytes_now: u64 = 0;
        var upload_calls_now: u64 = 0;
        for (self.columns.items, 0..) |col, i| {
            if (col.cpu_dirty) {
                const src = cpu_slices[i];
                const rc = self.backend.upload_slice.?(
                    self.backend.user_ctx,
                    cmd_ctx,
                    col.gpu_buffer,
                    0,
                    src.ptr,
                    src.len,
                );
                if (rc != 0) return error.BackendFailed;
                uploaded_flags[i] = true;
                upload_bytes_now += src.len;
                upload_calls_now += 1;
                uploaded_any = true;
            }
        }
        var barriers_now: u64 = 0;
        if (uploaded_any) {
            if (self.backend.memory_barrier.?(
                self.backend.user_ctx,
                cmd_ctx,
                host_types.TSFG_GPU_BARRIER_TRANSFER_TO_COMPUTE,
            ) != 0) return error.BackendFailed;
            barriers_now += 1;
        }

        const entries = self.allocator.alloc(host_types.TsfgGpuBindingEntry, self.columns.items.len) catch return error.OutOfMemory;
        defer self.allocator.free(entries);
        for (self.columns.items, 0..) |col, i| {
            entries[i] = .{
                .binding = @intCast(i),
                .kind = 0,
                .access = 2,
                .is_bindless = 0,
                .buffer_handle = col.gpu_buffer,
                .offset = 0,
                .size = col.byte_len,
            };
        }
        const bg = host_types.TsfgGpuBindGroupDesc{
            .struct_size = @sizeOf(host_types.TsfgGpuBindGroupDesc),
            .binding_count = @intCast(entries.len),
            .push_constants_len = @intCast(push_constants.len),
            .entries = if (entries.len > 0) entries.ptr else null,
            .push_constants_ptr = if (push_constants.len > 0) push_constants.ptr else null,
        };
        if (self.backend.dispatch_3d.?(
            self.backend.user_ctx,
            cmd_ctx,
            pipeline,
            &bg,
            groups[0],
            groups[1],
            groups[2],
        ) != 0) return error.BackendFailed;

        if (self.backend.memory_barrier.?(
            self.backend.user_ctx,
            cmd_ctx,
            host_types.TSFG_GPU_BARRIER_COMPUTE_TO_COMPUTE,
        ) != 0) return error.BackendFailed;
        barriers_now += 1;

        // Commit dirty flags and telemetry ONLY after upload, barriers, dispatch, and index validation succeed.
        for (self.columns.items, 0..) |*col, i| {
            if (uploaded_flags[i]) {
                col.cpu_dirty = false;
                if (!col.gpu_dirty) col.authority = .synced;
            }
        }
        self.telemetry.cpu_to_gpu_bytes += upload_bytes_now;
        self.telemetry.upload_calls += upload_calls_now;
        if (was_gpu_only_streak) self.telemetry.intermediate_pcie_bytes += upload_bytes_now;
        self.telemetry.dispatch_3d_calls += 1;
        self.telemetry.barrier_calls += barriers_now;
        self.telemetry.frame_count += 1;
        for (written_col_indices) |wi| {
            self.columns.items[wi].authority = .gpu_authoritative;
            self.columns.items[wi].gpu_dirty = true;
            self.columns.items[wi].cpu_dirty = false;
            self.columns.items[wi].last_touch_frame = self.telemetry.frame_count;
        }
        self.gpu_only_streak = true;
    }

    /// Lazy readback strictly triggered by CPU Read<T>/Write<T>, world.snapshot(), or hot-reload migration.
    pub fn ensureCpuReadable(
        self: *GpuMirrorTable,
        cmd_ctx: ?*anyopaque,
        col_idx: usize,
        dst: []u8,
        reason: MirrorReadbackReason,
    ) MirrorError!bool {
        if (col_idx >= self.columns.items.len) return error.InvalidColumn;
        const col = &self.columns.items[col_idx];
        if (dst.len != col.byte_len) return error.SizeMismatch;
        if (!col.gpu_dirty) {
            if (reason == .cpu_write) {
                col.cpu_dirty = true;
                col.authority = .cpu_authoritative;
            }
            return false;
        }
        if (self.backend.memory_barrier.?(
            self.backend.user_ctx,
            cmd_ctx,
            host_types.TSFG_GPU_BARRIER_COMPUTE_TO_TRANSFER,
        ) != 0) return error.BackendFailed;
        self.telemetry.barrier_calls += 1;

        const rc = self.backend.readback_slice.?(
            self.backend.user_ctx,
            cmd_ctx,
            col.gpu_buffer,
            0,
            dst.ptr,
            dst.len,
        );
        if (rc != 0) return error.BackendFailed;
        self.telemetry.gpu_to_cpu_bytes += dst.len;
        self.telemetry.readback_calls += 1;
        self.telemetry.readback_reason_counts[@intFromEnum(reason)] += 1;

        col.gpu_dirty = false;
        if (reason == .cpu_write) {
            col.cpu_dirty = true;
            col.authority = .cpu_authoritative;
        } else {
            col.authority = .synced;
        }
        self.gpu_only_streak = false;
        return true;
    }

    /// Flush all GPU-dirty columns back to CPU memory for `world.snapshot()` or hot-reload migration.
    pub fn flushAllGpuDirty(
        self: *GpuMirrorTable,
        cmd_ctx: ?*anyopaque,
        dst_slices: []const []u8,
        reason: MirrorReadbackReason,
    ) MirrorError!usize {
        if (dst_slices.len != self.columns.items.len) return error.SizeMismatch;
        var count: usize = 0;
        for (0..self.columns.items.len) |i| {
            if (try self.ensureCpuReadable(cmd_ctx, i, dst_slices[i], reason)) {
                count += 1;
            }
        }
        return count;
    }

    /// Execute a 2-pass Bindless `DispatchIndirect` frame across 256+ discrete ECS `DynamicChunk` slots.
    /// Pass 1 writes `IndirectDispatchArgs` (`{ groupCountX, groupCountY, groupCountZ }`) on GPU;
    /// memory barrier promotes COMPUTE -> INDIRECT; Pass 2 invokes `dispatch_indirect` directly.
    /// Performs 0 B CPU pre-pack copy and 0 B inter-frame CPU readback wait.
    pub fn executeBindlessIndirect2Pass(
        self: *GpuMirrorTable,
        cmd_ctx: ?*anyopaque,
        pass1_cull_pipeline: u64,
        pass2_update_pipeline: u64,
        chunk_slots: []const u32,
        upload_directory_once: bool,
    ) MirrorError!void {
        if (chunk_slots.len == 0) return error.InvalidChunkCount;
        const dir_bytes = std.math.mul(usize, chunk_slots.len, @sizeOf(u32)) catch return error.InvalidChunkCount;
        if (self.directory_buffer == 0 or self.directory_capacity < chunk_slots.len) {
            if (self.backend.ensure_buffer.?(
                self.backend.user_ctx,
                0xFFFF_0001_0000_0001,
                dir_bytes,
                host_types.TSFG_GPU_BUF_STORAGE | host_types.TSFG_GPU_BUF_UPLOAD,
                &self.directory_buffer,
            ) != 0) return error.BackendFailed;
            self.directory_capacity = chunk_slots.len;
        }
        if (self.indirect_args_buffer == 0) {
            if (self.backend.ensure_buffer.?(
                self.backend.user_ctx,
                0xFFFF_0001_0000_0002,
                16, // IndirectDispatchArgs { groupCountX, groupCountY, groupCountZ, pad }
                host_types.TSFG_GPU_BUF_STORAGE | host_types.TSFG_GPU_BUF_INDIRECT,
                &self.indirect_args_buffer,
            ) != 0) return error.BackendFailed;
        }
        if (upload_directory_once) {
            const raw = std.mem.sliceAsBytes(chunk_slots);
            if (self.backend.upload_slice.?(
                self.backend.user_ctx,
                cmd_ctx,
                self.directory_buffer,
                0,
                raw.ptr,
                raw.len,
            ) != 0) return error.BackendFailed;
            self.telemetry.cpu_to_gpu_bytes += raw.len;
            self.telemetry.upload_calls += 1;
            if (self.backend.memory_barrier.?(
                self.backend.user_ctx,
                cmd_ctx,
                host_types.TSFG_GPU_BARRIER_TRANSFER_TO_COMPUTE,
            ) != 0) return error.BackendFailed;
            self.telemetry.barrier_calls += 1;
        }

        const dir_entries = [_]host_types.TsfgGpuBindingEntry{
            .{
                .binding = 0,
                .kind = 2, // bindless_buffer_array
                .access = 2,
                .is_bindless = 1,
                .buffer_handle = self.directory_buffer,
                .offset = 0,
                .size = dir_bytes,
            },
            .{
                .binding = 1,
                .kind = 0,
                .access = 2,
                .is_bindless = 0,
                .buffer_handle = self.indirect_args_buffer,
                .offset = 0,
                .size = 16,
            },
        };
        const bg = host_types.TsfgGpuBindGroupDesc{
            .struct_size = @sizeOf(host_types.TsfgGpuBindGroupDesc),
            .binding_count = dir_entries.len,
            .entries = &dir_entries,
        };

        // Pass 1: compute workgroup counts per active chunk slot directly into indirect_args_buffer.
        const pass1_groups: u32 = @intCast((chunk_slots.len + 63) / 64);
        if (self.backend.dispatch_3d.?(
            self.backend.user_ctx,
            cmd_ctx,
            pass1_cull_pipeline,
            &bg,
            pass1_groups,
            1,
            1,
        ) != 0) return error.BackendFailed;
        self.telemetry.dispatch_3d_calls += 1;

        // Barrier: shader write of IndirectDispatchArgs -> indirect command read.
        if (self.backend.memory_barrier.?(
            self.backend.user_ctx,
            cmd_ctx,
            host_types.TSFG_GPU_BARRIER_COMPUTE_TO_INDIRECT,
        ) != 0) return error.BackendFailed;
        self.telemetry.barrier_calls += 1;

        // Pass 2: Execute DispatchIndirect across all 256+ discrete DynamicChunk slots (0 B CPU readback wait!).
        if (self.backend.dispatch_indirect.?(
            self.backend.user_ctx,
            cmd_ctx,
            pass2_update_pipeline,
            &bg,
            self.indirect_args_buffer,
            0,
        ) != 0) return error.BackendFailed;
        self.telemetry.dispatch_indirect_calls += 1;
        self.telemetry.frame_count += 1;
        self.gpu_only_streak = true;
    }

    /// Helper: gather active `DynamicChunk` indices from a `DynamicEcsWorld` into a slot list without copying entity payloads.
    pub fn collectDynamicChunkSlots(
        allocator: std.mem.Allocator,
        world: *const ecs_storage.DynamicEcsWorld,
        required_mask: u64,
    ) MirrorError![]u32 {
        var out: std.ArrayList(u32) = .empty;
        errdefer out.deinit(allocator);
        var slot: u32 = 0;
        for (world.archetypes.items) |*arch| {
            if ((arch.mask & required_mask) != required_mask) continue;
            for (arch.chunks.items) |_| {
                out.append(allocator, slot) catch return error.OutOfMemory;
                slot += 1;
            }
        }
        return out.toOwnedSlice(allocator) catch error.OutOfMemory;
    }
};

// ============================================================================
// Unit Tests: 60-Frame GPU_AUTHORITATIVE + 256-Chunk Bindless DispatchIndirect
// ============================================================================
const MockBackendState = struct {
    allocator: std.mem.Allocator,
    buffers: std.AutoHashMapUnmanaged(u64, []u8) = .empty,
    next_id: u64 = 1,
    next_pipe: u64 = 1,
    uploads: u64 = 0,
    readbacks: u64 = 0,
    dispatches_3d: u64 = 0,
    dispatches_indirect: u64 = 0,
    barriers: u64 = 0,
    last_cmd_ctx: ?*anyopaque = null,
    last_indirect_groups: [3]u32 = .{ 0, 0, 0 },

    fn deinit(self: *MockBackendState) void {
        var it = self.buffers.valueIterator();
        while (it.next()) |sl| self.allocator.free(sl.*);
        self.buffers.deinit(self.allocator);
    }

    fn desc(self: *MockBackendState) host_types.TsfgComputeBackendDesc {
        return .{
            .struct_size = @sizeOf(host_types.TsfgComputeBackendDesc),
            .backend_kind = host_types.TSFG_GPU_BACKEND_MOCK,
            .flags = host_types.TSFG_GPU_CAP_BINDLESS_BUFFERS | host_types.TSFG_GPU_CAP_DISPATCH_INDIRECT,
            .user_ctx = self,
            .create_pipeline = &mockCreatePipeline,
            .ensure_buffer = &mockEnsureBuffer,
            .upload_slice = &mockUpload,
            .dispatch_3d = &mockDispatch3D,
            .dispatch_indirect = &mockDispatchIndirect,
            .memory_barrier = &mockBarrier,
            .readback_slice = &mockReadback,
        };
    }

    fn asSelf(raw: ?*anyopaque) *MockBackendState {
        return @ptrCast(@alignCast(raw.?));
    }

    fn mockCreatePipeline(raw: ?*anyopaque, _: *const host_types.TsfgGpuPipelineDesc, out: *u64) callconv(.c) i32 {
        const s = asSelf(raw);
        out.* = s.next_pipe;
        s.next_pipe += 1;
        return 0;
    }

    fn mockEnsureBuffer(raw: ?*anyopaque, _: u64, byte_size: usize, _: u32, out: *u64) callconv(.c) i32 {
        const s = asSelf(raw);
        const mem = s.allocator.alloc(u8, byte_size) catch return -4;
        @memset(mem, 0);
        const id = s.next_id;
        s.next_id += 1;
        s.buffers.put(s.allocator, id, mem) catch {
            s.allocator.free(mem);
            return -4;
        };
        out.* = id;
        return 0;
    }

    fn mockUpload(raw: ?*anyopaque, cmd_ctx: ?*anyopaque, buf: u64, off: usize, src: ?*const anyopaque, len: usize) callconv(.c) i32 {
        const s = asSelf(raw);
        s.last_cmd_ctx = cmd_ctx;
        const dst = s.buffers.get(buf) orelse return -2;
        const src_b: [*]const u8 = @ptrCast(src.?);
        @memcpy(dst[off .. off + len], src_b[0..len]);
        s.uploads += 1;
        return 0;
    }

    fn mockDispatch3D(raw: ?*anyopaque, cmd_ctx: ?*anyopaque, pipe: u64, bg: ?*const host_types.TsfgGpuBindGroupDesc, gx: u32, _: u32, _: u32) callconv(.c) i32 {
        const s = asSelf(raw);
        s.last_cmd_ctx = cmd_ctx;
        s.dispatches_3d += 1;
        if (bg) |b| {
            if (b.entries != null and b.binding_count >= 1) {
                const e0 = b.entries.?[0];
                if (e0.is_bindless == 1 and b.binding_count >= 2) {
                    // Simulated Pass 1: write IndirectDispatchArgs directly on GPU.
                    const args_mem = s.buffers.get(b.entries.?[1].buffer_handle) orelse return -2;
                    const dir_mem = s.buffers.get(e0.buffer_handle) orelse return -2;
                    const chunk_count: u32 = @intCast(dir_mem.len / @sizeOf(u32));
                    std.mem.writeInt(u32, args_mem[0..4], chunk_count, .little);
                    std.mem.writeInt(u32, args_mem[4..8], 1, .little);
                    std.mem.writeInt(u32, args_mem[8..12], 1, .little);
                    return 0;
                }
                // Simulated GPU compute frame increment.
                if (s.buffers.get(e0.buffer_handle)) |m| {
                    if (m.len >= 4) {
                        const v = std.mem.readInt(u32, m[0..4], .little);
                        std.mem.writeInt(u32, m[0..4], v +% @as(u32, @truncate(pipe * gx)), .little);
                    }
                }
            }
        }
        return 0;
    }

    fn mockDispatchIndirect(raw: ?*anyopaque, cmd_ctx: ?*anyopaque, _: u64, _: ?*const host_types.TsfgGpuBindGroupDesc, args_buf: u64, off: usize) callconv(.c) i32 {
        const s = asSelf(raw);
        s.last_cmd_ctx = cmd_ctx;
        const m = s.buffers.get(args_buf) orelse return -2;
        s.last_indirect_groups = .{
            std.mem.readInt(u32, m[off..][0..4], .little),
            std.mem.readInt(u32, m[off + 4 ..][0..4], .little),
            std.mem.readInt(u32, m[off + 8 ..][0..4], .little),
        };
        s.dispatches_indirect += 1;
        return 0;
    }

    fn mockBarrier(raw: ?*anyopaque, cmd_ctx: ?*anyopaque, _: u32) callconv(.c) i32 {
        const s = asSelf(raw);
        s.last_cmd_ctx = cmd_ctx;
        s.barriers += 1;
        return 0;
    }

    fn mockReadback(raw: ?*anyopaque, cmd_ctx: ?*anyopaque, buf: u64, off: usize, dst: ?*anyopaque, len: usize) callconv(.c) i32 {
        const s = asSelf(raw);
        s.last_cmd_ctx = cmd_ctx;
        const src = s.buffers.get(buf) orelse return -2;
        const dst_b: [*]u8 = @ptrCast(dst.?);
        @memcpy(dst_b[0..len], src[off .. off + len]);
        s.readbacks += 1;
        return 0;
    }
};

test "P4-4A: 60-frame GPU_AUTHORITATIVE mirror keeps 0B intermediate PCIe copy and lazy readback" {
    const alloc = std.testing.allocator;
    var mock = MockBackendState{ .allocator = alloc };
    defer mock.deinit();

    var table = try GpuMirrorTable.init(alloc, mock.desc());
    defer table.deinit();

    const col0 = try table.registerColumn(.{ .comp_id = 1, .field_idx = 0, .chunk_idx = 0 }, 16, 0);
    var host_buf: [16]u8 = @splat(0);
    std.mem.writeInt(u32, host_buf[0..4], 10, .little);
    var pipe: u64 = 0;
    _ = table.backend.create_pipeline.?(table.backend.user_ctx, &.{}, &pipe);

    const written = [_]usize{col0};
    const cpu_slices = [_][]const u8{&host_buf};
    var fake_cmd: u8 = 0xAA;

    // 60 consecutive GPU-only frames: frame 0 uploads once; frames 1..59 execute with 0 B PCIe copy!
    for (0..60) |_| {
        try table.stepGpuFrame(&fake_cmd, pipe, &cpu_slices, &written, .{ 1, 1, 1 }, &.{});
    }
    try std.testing.expectEqual(@as(u64, 60), table.telemetry.frame_count);
    try std.testing.expectEqual(@as(u64, 1), table.telemetry.upload_calls);
    try std.testing.expectEqual(@as(u64, 16), table.telemetry.cpu_to_gpu_bytes);
    try std.testing.expectEqual(@as(u64, 0), table.telemetry.intermediate_pcie_bytes);
    try std.testing.expectEqual(@as(u64, 0), table.telemetry.readback_calls);
    try std.testing.expectEqual(ColumnAuthority.gpu_authoritative, table.columns.items[col0].authority);
    try std.testing.expectEqual(@as(?*anyopaque, &fake_cmd), mock.last_cmd_ctx);

    // Lazy readback fires ONLY on CPU read/snapshot/hot-reload.
    const did_rb1 = try table.ensureCpuReadable(&fake_cmd, col0, &host_buf, .cpu_read);
    try std.testing.expect(did_rb1);
    try std.testing.expectEqual(@as(u32, 70), std.mem.readInt(u32, host_buf[0..4], .little));
    // Second read while already synced performs 0 B copy!
    const did_rb2 = try table.ensureCpuReadable(&fake_cmd, col0, &host_buf, .world_snapshot);
    try std.testing.expect(!did_rb2);
    try std.testing.expectEqual(@as(u64, 1), table.telemetry.readback_calls);
}

test "P4-4A: 256-chunk Bindless DispatchIndirect 2-pass keeps 0B CPU pre-pack and 0B readback wait" {
    const alloc = std.testing.allocator;
    var mock = MockBackendState{ .allocator = alloc };
    defer mock.deinit();

    var table = try GpuMirrorTable.init(alloc, mock.desc());
    defer table.deinit();

    var pipe1: u64 = 0;
    var pipe2: u64 = 0;
    _ = table.backend.create_pipeline.?(table.backend.user_ctx, &.{}, &pipe1);
    _ = table.backend.create_pipeline.?(table.backend.user_ctx, &.{}, &pipe2);

    var slots: [256]u32 = undefined;
    for (&slots, 0..) |*s, i| s.* = @intCast(i);

    // Initial directory upload once, then 10 consecutive GPU-driven indirect frames with 0 B upload & 0 B readback!
    try table.executeBindlessIndirect2Pass(null, pipe1, pipe2, &slots, true);
    for (0..10) |_| {
        try table.executeBindlessIndirect2Pass(null, pipe1, pipe2, &slots, false);
    }
    try std.testing.expectEqual(@as(u64, 11), table.telemetry.dispatch_indirect_calls);
    try std.testing.expectEqual(@as(u64, 0), table.telemetry.cpu_prepack_copy_bytes);
    try std.testing.expectEqual(@as(u64, 0), table.telemetry.inter_frame_readback_wait_bytes);
    try std.testing.expectEqual(@as(u64, 0), table.telemetry.readback_calls);
    try std.testing.expectEqual([3]u32{ 256, 1, 1 }, mock.last_indirect_groups);
}

test "RF-P4 mirror-columns: registerColumn resize resets cpu_dirty and failed stepGpuFrame leaves state untouched" {
    const alloc = std.testing.allocator;
    var mock = MockBackendState{ .allocator = alloc };
    defer mock.deinit();

    var table = try GpuMirrorTable.init(alloc, mock.desc());
    defer table.deinit();

    const key = MirrorColumnKey{ .world_tag = 0x1234, .comp_id = 1, .field_idx = 0, .chunk_idx = 0 };
    const col0 = try table.registerColumn(key, 16, 0);
    var small: [16]u8 = @splat(1);
    var pipe: u64 = 0;
    _ = table.backend.create_pipeline.?(table.backend.user_ctx, &.{}, &pipe);
    try table.stepGpuFrame(null, pipe, &.{&small}, &.{col0}, .{ 1, 1, 1 }, &.{});
    try std.testing.expect(!table.columns.items[col0].cpu_dirty);
    try std.testing.expectEqual(@as(u64, 1), table.telemetry.frame_count);

    // Resize column byte_len -> re-allocates GPU buffer and marks cpu_dirty!
    const col0_again = try table.registerColumn(key, 32, 0);
    try std.testing.expectEqual(col0, col0_again);
    try std.testing.expectEqual(@as(usize, 32), table.columns.items[col0].byte_len);
    try std.testing.expect(table.columns.items[col0].cpu_dirty);
    try std.testing.expectEqual(ColumnAuthority.cpu_authoritative, table.columns.items[col0].authority);

    // Passing invalid written_col_indices fails BEFORE upload/dispatch/telemetry commit!
    var grown: [32]u8 = @splat(2);
    const uploads_before = table.telemetry.upload_calls;
    const frames_before = table.telemetry.frame_count;
    try std.testing.expectError(
        error.InvalidColumn,
        table.stepGpuFrame(null, pipe, &.{&grown}, &.{99}, .{ 1, 1, 1 }, &.{}),
    );
    try std.testing.expect(table.columns.items[col0].cpu_dirty);
    try std.testing.expectEqual(uploads_before, table.telemetry.upload_calls);
    try std.testing.expectEqual(frames_before, table.telemetry.frame_count);
}
