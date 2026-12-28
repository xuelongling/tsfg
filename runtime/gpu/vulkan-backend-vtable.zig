// SPDX-License-Identifier: MIT
//! Wave P4-4A: Dynamic Vulkan 1.3 / Lavapipe Self-Test Implementation of the
//! Pure-C 7-Function `TsfgComputeBackendDesc` Host Delegate.
//! Compiled out cleanly on `ios-arm64`, `ios-arm64-sim`, and `wasm32-web`
//! (zero static graphics DLL imports in `libtsfg_runtime`).
const std = @import("std");
const builtin = @import("builtin");
const platform = @import("../tsfg-platform.zig");
const host_types = @import("../core/host-types.zig");
const vk = @import("vk-loader.zig");
const types = @import("types.zig");
const pipeline_mod = @import("pipeline.zig");
const dispatch = @import("compute-dispatch.zig");

pub const IS_VULKAN_AVAILABLE: bool = !platform.IS_WASM and
    builtin.target.os.tag != .ios and
    builtin.target.os.tag != .tvos and
    builtin.target.os.tag != .watchos;

pub const VulkanBackendVtableCtx = struct {
    allocator: std.mem.Allocator,
    dev: *dispatch.VulkanGpuDevice,
    pipelines: std.ArrayList(*types.KernelVersion) = .empty,
    buffers: std.ArrayList(types.GpuBuffer) = .empty,
    buffer_keys: std.ArrayList(u64) = .empty,
    cmd_pool_used: bool = false,
    barrier_count: u64 = 0,
    dispatch_3d_count: u64 = 0,
    dispatch_indirect_count: u64 = 0,
    upload_bytes_total: u64 = 0,
    readback_bytes_total: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, dev: *dispatch.VulkanGpuDevice) VulkanBackendVtableCtx {
        return .{ .allocator = allocator, .dev = dev };
    }

    pub fn deinit(self: *VulkanBackendVtableCtx) void {
        if (comptime IS_VULKAN_AVAILABLE) {
            for (self.pipelines.items) |kv| {
                pipeline_mod.destroyKernelVersion(self.dev, kv);
            }
            for (self.buffers.items) |*b| {
                self.dev.destroyBuffer(b);
            }
        }
        self.pipelines.deinit(self.allocator);
        self.buffers.deinit(self.allocator);
        self.buffer_keys.deinit(self.allocator);
    }

    pub fn fillDesc(self: *VulkanBackendVtableCtx) host_types.TsfgComputeBackendDesc {
        var flags: u32 = host_types.TSFG_GPU_CAP_BINDLESS_BUFFERS |
            host_types.TSFG_GPU_CAP_SUBGROUPS |
            host_types.TSFG_GPU_CAP_FLOAT16;
        if (comptime IS_VULKAN_AVAILABLE) {
            if (self.dev.vk.CmdDispatchIndirect != null) {
                flags |= host_types.TSFG_GPU_CAP_DISPATCH_INDIRECT;
            }
        }
        return .{
            .struct_size = @sizeOf(host_types.TsfgComputeBackendDesc),
            .backend_kind = host_types.TSFG_GPU_BACKEND_VULKAN,
            .flags = flags,
            .user_ctx = self,
            .create_pipeline = &vkCreatePipeline,
            .ensure_buffer = &vkEnsureBuffer,
            .upload_slice = &vkUploadSlice,
            .dispatch_3d = &vkDispatch3D,
            .dispatch_indirect = &vkDispatchIndirect,
            .memory_barrier = &vkMemoryBarrier,
            .readback_slice = &vkReadbackSlice,
        };
    }

    fn fromCtx(raw: ?*anyopaque) ?*VulkanBackendVtableCtx {
        const p = raw orelse return null;
        return @ptrCast(@alignCast(p));
    }

    fn recordAndSubmit(self: *VulkanBackendVtableCtx, comptime mode: enum { direct, indirect, barrier }, pipe_opt: ?*types.KernelVersion, bg_opt: ?*const host_types.TsfgGpuBindGroupDesc, gx: u32, gy: u32, gz: u32, args_buf: vk.VkBuffer, args_off: usize, barrier_flags: u32) i32 {
        if (comptime !IS_VULKAN_AVAILABLE) return -10;
        const dev = self.dev;
        if (dev.device_lost) return -4;

        var cmd: vk.VkCommandBuffer = null;
        const cb_ai = vk.VkCommandBufferAllocateInfo{ .commandPool = dev.cmd_pool };
        if (dev.vk.AllocateCommandBuffers(dev.device, &cb_ai, &cmd) != vk.VK_SUCCESS or cmd == null) return -5;
        defer dev.vk.FreeCommandBuffers(dev.device, dev.cmd_pool, 1, &cmd);

        const bi = vk.VkCommandBufferBeginInfo{};
        if (dev.vk.BeginCommandBuffer(cmd, &bi) != vk.VK_SUCCESS) return -5;

        switch (mode) {
            .barrier => {
                var src_stage: u32 = vk.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT;
                var dst_stage: u32 = vk.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT;
                var src_acc: u32 = vk.VK_ACCESS_SHADER_WRITE_BIT;
                var dst_acc: u32 = vk.VK_ACCESS_SHADER_READ_BIT | vk.VK_ACCESS_SHADER_WRITE_BIT;
                if ((barrier_flags & host_types.TSFG_GPU_BARRIER_COMPUTE_TO_INDIRECT) != 0) {
                    dst_stage |= vk.VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT;
                    dst_acc |= vk.VK_ACCESS_INDIRECT_COMMAND_READ_BIT;
                }
                if ((barrier_flags & host_types.TSFG_GPU_BARRIER_TRANSFER_TO_COMPUTE) != 0) {
                    src_stage |= vk.VK_PIPELINE_STAGE_TRANSFER_BIT;
                    src_acc |= vk.VK_ACCESS_TRANSFER_WRITE_BIT;
                }
                if ((barrier_flags & host_types.TSFG_GPU_BARRIER_COMPUTE_TO_TRANSFER) != 0) {
                    dst_stage |= vk.VK_PIPELINE_STAGE_TRANSFER_BIT;
                    dst_acc |= vk.VK_ACCESS_TRANSFER_READ_BIT;
                }
                const mem_bar = extern struct {
                    sType: u32 = 46, // VK_STRUCTURE_TYPE_MEMORY_BARRIER
                    pNext: ?*const anyopaque = null,
                    srcAccessMask: u32,
                    dstAccessMask: u32,
                }{ .srcAccessMask = src_acc, .dstAccessMask = dst_acc };
                dev.vk.CmdPipelineBarrier(cmd, src_stage, dst_stage, 0, 1, &mem_bar, 0, null, 0, null);
            },
            .direct, .indirect => {
                const kv = pipe_opt orelse return -2;
                dev.vk.CmdBindPipeline(cmd, vk.VK_PIPELINE_BIND_POINT_COMPUTE, kv.pipeline);
                var dset: vk.VkDescriptorSet = 0;
                if (bg_opt) |bg| {
                    if (bg.binding_count > 0 and bg.entries != null) {
                        const ds_ai = vk.VkDescriptorSetAllocateInfo{
                            .descriptorPool = dev.desc_pool,
                            .pSetLayouts = &dev.desc_layout,
                        };
                        if (dev.vk.AllocateDescriptorSets(dev.device, &ds_ai, &dset) != vk.VK_SUCCESS) return -5;
                        var buf_infos: [types.MAX_KERNEL_BINDINGS]vk.VkDescriptorBufferInfo = undefined;
                        var writes: [types.MAX_KERNEL_BINDINGS]vk.VkWriteDescriptorSet = undefined;
                        const n = @min(@as(usize, bg.binding_count), types.MAX_KERNEL_BINDINGS);
                        const entries = bg.entries.?[0..n];
                        for (entries, 0..) |en, i| {
                            if (en.buffer_handle == 0 or en.buffer_handle > self.buffers.items.len) return -2;
                            const gb = self.buffers.items[@intCast(en.buffer_handle - 1)];
                            buf_infos[i] = .{
                                .buffer = gb.buffer,
                                .offset = en.offset,
                                .range = if (en.size > 0) en.size else gb.byte_size,
                            };
                            writes[i] = .{
                                .dstSet = dset,
                                .dstBinding = en.binding,
                                .descriptorType = if (en.kind == 1) vk.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER else vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
                                .pBufferInfo = &buf_infos[i],
                            };
                        }
                        dev.vk.UpdateDescriptorSets(dev.device, @intCast(n), &writes, 0, null);
                        dev.vk.CmdBindDescriptorSets(cmd, vk.VK_PIPELINE_BIND_POINT_COMPUTE, dev.pipe_layout, 0, 1, &dset, 0, null);
                    }
                    if (bg.push_constants_ptr != null and bg.push_constants_len > 0) {
                        dev.vk.CmdPushConstants(cmd, dev.pipe_layout, vk.VK_SHADER_STAGE_COMPUTE_BIT, 0, bg.push_constants_len, bg.push_constants_ptr.?);
                    }
                }
                defer if (dset != 0) {
                    _ = dev.vk.FreeDescriptorSets(dev.device, dev.desc_pool, 1, &dset);
                };
                if (mode == .direct) {
                    dev.vk.CmdDispatch(cmd, gx, gy, gz);
                } else {
                    const ind_fn = dev.vk.CmdDispatchIndirect orelse return -6;
                    ind_fn(cmd, args_buf, args_off);
                }
                if (dev.vk.EndCommandBuffer(cmd) != vk.VK_SUCCESS) return -5;
                var fence: vk.VkFence = 0;
                const fci = vk.VkFenceCreateInfo{};
                if (dev.vk.CreateFence(dev.device, &fci, null, &fence) != vk.VK_SUCCESS) return -5;
                defer dev.vk.DestroyFence(dev.device, fence, null);
                const sub = vk.VkSubmitInfo{ .pCommandBuffers = &cmd };
                if (dev.submitToQueue(&sub, fence) != vk.VK_SUCCESS) return -5;
                if (dev.vk.WaitForFences(dev.device, 1, &fence, 1, 10_000_000_000) != vk.VK_SUCCESS) return -5;
                return 0;
            },
        }
        if (dev.vk.EndCommandBuffer(cmd) != vk.VK_SUCCESS) return -5;
        var fence: vk.VkFence = 0;
        const fci = vk.VkFenceCreateInfo{};
        if (dev.vk.CreateFence(dev.device, &fci, null, &fence) != vk.VK_SUCCESS) return -5;
        defer dev.vk.DestroyFence(dev.device, fence, null);
        const sub = vk.VkSubmitInfo{ .pCommandBuffers = &cmd };
        if (dev.submitToQueue(&sub, fence) != vk.VK_SUCCESS) return -5;
        if (dev.vk.WaitForFences(dev.device, 1, &fence, 1, 10_000_000_000) != vk.VK_SUCCESS) return -5;
        return 0;
    }

    fn vkCreatePipeline(raw: ?*anyopaque, desc: *const host_types.TsfgGpuPipelineDesc, out_pipe: *u64) callconv(.c) i32 {
        if (comptime !IS_VULKAN_AVAILABLE) return -10;
        const self = fromCtx(raw) orelse return -1;
        if (desc.struct_size < @sizeOf(host_types.TsfgGpuPipelineDesc)) return -2;
        if (desc.target_format != host_types.TSFG_GPU_TARGET_SPIRV) return -3;
        const code_ptr = desc.code_ptr orelse return -2;
        const spv = @as([*]const u8, @ptrCast(code_ptr))[0..desc.code_len];
        const entry: []const u8 = if (desc.entry_name) |en| std.mem.span(en) else "main";
        const layout = types.KernelLayoutSpec{
            .name = entry,
            .entry = entry,
            .workgroup_size = desc.workgroup_size,
            .push_constant_bytes = desc.push_constant_bytes,
            .bindings = &.{},
        };
        const kv = pipeline_mod.createKernelVersion(self.dev, 1, spv, layout) catch return -5;
        self.pipelines.append(self.allocator, kv) catch {
            pipeline_mod.destroyKernelVersion(self.dev, kv);
            return -4;
        };
        out_pipe.* = @intCast(self.pipelines.items.len);
        return 0;
    }

    fn vkEnsureBuffer(raw: ?*anyopaque, key: u64, byte_size: usize, usage: u32, out_buf: *u64) callconv(.c) i32 {
        if (comptime !IS_VULKAN_AVAILABLE) return -10;
        const self = fromCtx(raw) orelse return -1;
        if (byte_size == 0) return -2;
        for (self.buffer_keys.items, 0..) |bk, i| {
            if (bk == key and self.buffers.items[i].byte_size >= byte_size) {
                out_buf.* = @intCast(i + 1);
                return 0;
            }
        }
        var vk_usage: u32 = vk.VK_BUFFER_USAGE_TRANSFER_SRC_BIT | vk.VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        if ((usage & host_types.TSFG_GPU_BUF_STORAGE) != 0 or usage == 0) vk_usage |= vk.VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
        if ((usage & host_types.TSFG_GPU_BUF_UNIFORM) != 0) vk_usage |= vk.VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT;
        if ((usage & host_types.TSFG_GPU_BUF_INDIRECT) != 0) vk_usage |= vk.VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT | vk.VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
        const is_ubo = (usage & host_types.TSFG_GPU_BUF_UNIFORM) != 0 and (usage & host_types.TSFG_GPU_BUF_STORAGE) == 0;
        var gb = self.dev.createHostVisibleBufferWithUsage(byte_size, vk_usage, is_ubo) catch return -5;
        self.buffers.append(self.allocator, gb) catch {
            self.dev.destroyBuffer(&gb);
            return -4;
        };
        self.buffer_keys.append(self.allocator, key) catch {
            _ = self.buffers.pop();
            self.dev.destroyBuffer(&gb);
            return -4;
        };
        out_buf.* = @intCast(self.buffers.items.len);
        return 0;
    }

    fn vkUploadSlice(raw: ?*anyopaque, _: ?*anyopaque, handle: u64, dst_off: usize, src_ptr: ?*const anyopaque, len: usize) callconv(.c) i32 {
        if (comptime !IS_VULKAN_AVAILABLE) return -10;
        const self = fromCtx(raw) orelse return -1;
        if (handle == 0 or handle > self.buffers.items.len or src_ptr == null) return -2;
        if (len == 0) return 0;
        const gb = self.buffers.items[@intCast(handle - 1)];
        if (dst_off + len > gb.byte_size) return -2;
        var mapped: ?*anyopaque = null;
        if (self.dev.vk.MapMemory(self.dev.device, gb.memory, dst_off, len, 0, &mapped) != vk.VK_SUCCESS or mapped == null) return -5;
        defer self.dev.vk.UnmapMemory(self.dev.device, gb.memory);
        const dst: [*]u8 = @ptrCast(mapped.?);
        const src: [*]const u8 = @ptrCast(src_ptr.?);
        @memcpy(dst[0..len], src[0..len]);
        self.upload_bytes_total += len;
        return 0;
    }

    fn vkDispatch3D(raw: ?*anyopaque, _: ?*anyopaque, pipe: u64, bg: ?*const host_types.TsfgGpuBindGroupDesc, gx: u32, gy: u32, gz: u32) callconv(.c) i32 {
        if (comptime !IS_VULKAN_AVAILABLE) return -10;
        const self = fromCtx(raw) orelse return -1;
        if (pipe == 0 or pipe > self.pipelines.items.len) return -2;
        const rc = self.recordAndSubmit(.direct, self.pipelines.items[@intCast(pipe - 1)], bg, gx, gy, gz, 0, 0, 0);
        if (rc == 0) self.dispatch_3d_count += 1;
        return rc;
    }

    fn vkDispatchIndirect(raw: ?*anyopaque, _: ?*anyopaque, pipe: u64, bg: ?*const host_types.TsfgGpuBindGroupDesc, args_h: u64, args_off: usize) callconv(.c) i32 {
        if (comptime !IS_VULKAN_AVAILABLE) return -10;
        const self = fromCtx(raw) orelse return -1;
        if (pipe == 0 or pipe > self.pipelines.items.len or args_h == 0 or args_h > self.buffers.items.len) return -2;
        const args_buf = self.buffers.items[@intCast(args_h - 1)].buffer;
        const rc = self.recordAndSubmit(.indirect, self.pipelines.items[@intCast(pipe - 1)], bg, 0, 0, 0, args_buf, args_off, 0);
        if (rc == 0) self.dispatch_indirect_count += 1;
        return rc;
    }

    fn vkMemoryBarrier(raw: ?*anyopaque, _: ?*anyopaque, barrier_flags: u32) callconv(.c) i32 {
        if (comptime !IS_VULKAN_AVAILABLE) return -10;
        const self = fromCtx(raw) orelse return -1;
        const rc = self.recordAndSubmit(.barrier, null, null, 0, 0, 0, 0, 0, barrier_flags);
        if (rc == 0) self.barrier_count += 1;
        return rc;
    }

    fn vkReadbackSlice(raw: ?*anyopaque, _: ?*anyopaque, handle: u64, src_off: usize, dst_ptr: ?*anyopaque, len: usize) callconv(.c) i32 {
        if (comptime !IS_VULKAN_AVAILABLE) return -10;
        const self = fromCtx(raw) orelse return -1;
        if (handle == 0 or handle > self.buffers.items.len or dst_ptr == null) return -2;
        if (len == 0) return 0;
        const gb = self.buffers.items[@intCast(handle - 1)];
        if (src_off + len > gb.byte_size) return -2;
        var mapped: ?*anyopaque = null;
        if (self.dev.vk.MapMemory(self.dev.device, gb.memory, src_off, len, 0, &mapped) != vk.VK_SUCCESS or mapped == null) return -5;
        defer self.dev.vk.UnmapMemory(self.dev.device, gb.memory);
        const src: [*]const u8 = @ptrCast(mapped.?);
        const dst: [*]u8 = @ptrCast(dst_ptr.?);
        @memcpy(dst[0..len], src[0..len]);
        self.readback_bytes_total += len;
        return 0;
    }
};
