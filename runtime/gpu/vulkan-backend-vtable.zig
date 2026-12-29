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

pub const VK_STRUCTURE_TYPE_MEMORY_BARRIER: u32 = 46;

pub const SubmitAction = union(enum) {
    direct: struct {
        pipe: *types.KernelVersion,
        bg: ?*const host_types.TsfgGpuBindGroupDesc,
        gx: u32,
        gy: u32,
        gz: u32,
    },
    indirect: struct {
        pipe: *types.KernelVersion,
        bg: ?*const host_types.TsfgGpuBindGroupDesc,
        args_buf: vk.VkBuffer,
        args_off: usize,
    },
    barrier: u32,
};

fn buildSpirvBindingLayout(
    allocator: std.mem.Allocator,
    spv_bytes: []const u8,
    binding_count: u32,
) ![]types.BindingDesc {
    const out = try allocator.alloc(types.BindingDesc, binding_count);
    errdefer allocator.free(out);
    for (out, 0..) |*bd, i| {
        bd.* = .{ .binding = @intCast(i), .kind = .storage_readwrite };
    }
    if (spv_bytes.len < 20 or (spv_bytes.len % 4) != 0) return out;
    var ptr_storage: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer ptr_storage.deinit(allocator);
    var var_storage: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer var_storage.deinit(allocator);
    var var_binding: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer var_binding.deinit(allocator);

    const total_words = spv_bytes.len / 4;
    var pos: usize = 5;
    while (pos < total_words) {
        const first = std.mem.readInt(u32, spv_bytes[pos * 4 ..][0..4], .little);
        const wc: usize = first >> 16;
        const op: u16 = @truncate(first & 0xFFFF);
        if (wc == 0 or pos + wc > total_words) break;
        if (op == 32 and wc >= 4) {
            const ptr_id = std.mem.readInt(u32, spv_bytes[(pos + 1) * 4 ..][0..4], .little);
            const sc = std.mem.readInt(u32, spv_bytes[(pos + 2) * 4 ..][0..4], .little);
            ptr_storage.put(allocator, ptr_id, sc) catch {};
        } else if (op == 59 and wc >= 4) {
            const var_id = std.mem.readInt(u32, spv_bytes[(pos + 2) * 4 ..][0..4], .little);
            const sc = std.mem.readInt(u32, spv_bytes[(pos + 3) * 4 ..][0..4], .little);
            var_storage.put(allocator, var_id, sc) catch {};
        } else if (op == 71 and wc >= 4) {
            const target = std.mem.readInt(u32, spv_bytes[(pos + 1) * 4 ..][0..4], .little);
            const deco = std.mem.readInt(u32, spv_bytes[(pos + 2) * 4 ..][0..4], .little);
            if (deco == 33) { // Binding
                const bidx = std.mem.readInt(u32, spv_bytes[(pos + 3) * 4 ..][0..4], .little);
                var_binding.put(allocator, target, bidx) catch {};
            }
        }
        pos += wc;
    }
    var it = var_binding.iterator();
    while (it.next()) |kv| {
        const bidx = kv.value_ptr.*;
        if (bidx >= binding_count) continue;
        const sc = var_storage.get(kv.key_ptr.*) orelse 12;
        if (sc == 2) { // StorageClass::Uniform
            out[bidx].kind = .uniform;
        }
    }
    return out;
}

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
            const pending_timeout = self.dev.device_lost and self.dev.in_flight_internal_submits > 0;
            for (self.pipelines.items) |kv| {
                pipeline_mod.destroyKernelVersion(self.dev, kv);
            }
            if (!pending_timeout) {
                for (self.buffers.items) |*b| {
                    self.dev.destroyBuffer(b);
                }
            }
        }
        self.pipelines.deinit(self.allocator);
        self.buffers.deinit(self.allocator);
        self.buffer_keys.deinit(self.allocator);
    }

    inline fn rangeFits(offset: usize, len: usize, capacity: usize) bool {
        return offset <= capacity and len <= capacity - offset;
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

    fn recordAndSubmit(self: *VulkanBackendVtableCtx, action: SubmitAction) i32 {
        if (comptime !IS_VULKAN_AVAILABLE) return -10;
        const dev = self.dev;
        if (dev.device_lost) return -4;

        const zone_name: []const u8 = switch (action) {
            .direct => "gpu.dispatch_3d",
            .indirect => "gpu.dispatch_indirect",
            .barrier => "gpu.memory_barrier",
        };
        const zone_extra: u64 = switch (action) {
            .direct => |d| @as(u64, d.gx) *| @as(u64, d.gy) *| @as(u64, d.gz),
            .indirect => 1,
            .barrier => |bf| bf,
        };
        const trace_t0 = if (dev.trace_recorder) |tr| tr.beginZone("gpu", zone_name, zone_extra) else 0;
        defer if (dev.trace_recorder) |tr| tr.endZone(trace_t0, "gpu", zone_name, zone_extra);

        var cmd: vk.VkCommandBuffer = null;
        const cb_ai = vk.VkCommandBufferAllocateInfo{ .commandPool = dev.cmd_pool };
        if (dev.vk.AllocateCommandBuffers(dev.device, &cb_ai, &cmd) != vk.VK_SUCCESS or cmd == null) return -5;
        var keep_in_flight = false;
        defer if (!keep_in_flight) dev.vk.FreeCommandBuffers(dev.device, dev.cmd_pool, 1, &cmd);

        var dset: vk.VkDescriptorSet = 0;
        var dset_pool: vk.VkDescriptorPool = dev.desc_pool;
        var temp_pool: vk.VkDescriptorPool = 0;
        defer if (!keep_in_flight) {
            if (dset != 0 and temp_pool == 0) {
                _ = dev.vk.FreeDescriptorSets(dev.device, dset_pool, 1, &dset);
            }
            if (temp_pool != 0) {
                dev.vk.DestroyDescriptorPool(dev.device, temp_pool, null);
            }
        };

        const bi = vk.VkCommandBufferBeginInfo{};
        if (dev.vk.BeginCommandBuffer(cmd, &bi) != vk.VK_SUCCESS) return -5;

        switch (action) {
            .barrier => |barrier_flags| {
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
                    sType: u32 = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
                    pNext: ?*const anyopaque = null,
                    srcAccessMask: u32,
                    dstAccessMask: u32,
                }{ .srcAccessMask = src_acc, .dstAccessMask = dst_acc };
                dev.vk.CmdPipelineBarrier(cmd, src_stage, dst_stage, 0, 1, &mem_bar, 0, null, 0, null);
            },
            .direct, .indirect => {
                const kv = switch (action) {
                    .direct => |d| d.pipe,
                    .indirect => |ind| ind.pipe,
                    .barrier => unreachable,
                };
                const bg_opt = switch (action) {
                    .direct => |d| d.bg,
                    .indirect => |ind| ind.bg,
                    .barrier => unreachable,
                };
                const target_dsl = if (kv.owned_desc_layout != 0) kv.owned_desc_layout else dev.desc_layout;
                const target_pl = if (kv.owned_pipe_layout != 0) kv.owned_pipe_layout else dev.pipe_layout;

                dev.vk.CmdBindPipeline(cmd, vk.VK_PIPELINE_BIND_POINT_COMPUTE, kv.pipeline);
                if (bg_opt) |bg| {
                    if (bg.binding_count > 0 and bg.entries != null) {
                        const n: usize = @intCast(bg.binding_count);
                        const entries = bg.entries.?[0..n];
                        var stack_buf_infos: [types.MAX_KERNEL_BINDINGS]vk.VkDescriptorBufferInfo = undefined;
                        var stack_writes: [types.MAX_KERNEL_BINDINGS]vk.VkWriteDescriptorSet = undefined;
                        const heap_buf_infos: ?[]vk.VkDescriptorBufferInfo = if (n > types.MAX_KERNEL_BINDINGS)
                            (self.allocator.alloc(vk.VkDescriptorBufferInfo, n) catch return -4)
                        else
                            null;
                        defer if (heap_buf_infos) |hb| self.allocator.free(hb);
                        const heap_writes: ?[]vk.VkWriteDescriptorSet = if (n > types.MAX_KERNEL_BINDINGS)
                            (self.allocator.alloc(vk.VkWriteDescriptorSet, n) catch return -4)
                        else
                            null;
                        defer if (heap_writes) |hw| self.allocator.free(hw);

                        const buf_infos = heap_buf_infos orelse stack_buf_infos[0..n];
                        const writes = heap_writes orelse stack_writes[0..n];

                        var storage_cnt: u32 = 0;
                        var uniform_cnt: u32 = 0;
                        for (entries) |en| {
                            if (en.kind == 1) uniform_cnt += 1 else storage_cnt += 1;
                        }
                        if (n > types.MAX_KERNEL_BINDINGS) {
                            var pool_sizes: [2]vk.VkDescriptorPoolSize = undefined;
                            var ps_count: u32 = 0;
                            if (storage_cnt > 0) {
                                pool_sizes[ps_count] = .{ .type = vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = storage_cnt };
                                ps_count += 1;
                            }
                            if (uniform_cnt > 0) {
                                pool_sizes[ps_count] = .{ .type = vk.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .descriptorCount = uniform_cnt };
                                ps_count += 1;
                            }
                            const dp_ci = vk.VkDescriptorPoolCreateInfo{
                                .flags = 0,
                                .maxSets = 1,
                                .poolSizeCount = ps_count,
                                .pPoolSizes = &pool_sizes,
                            };
                            if (dev.vk.CreateDescriptorPool(dev.device, &dp_ci, null, &temp_pool) != vk.VK_SUCCESS) return -5;
                            dset_pool = temp_pool;
                        }

                        const ds_ai = vk.VkDescriptorSetAllocateInfo{
                            .descriptorPool = dset_pool,
                            .pSetLayouts = &target_dsl,
                        };
                        if (dev.vk.AllocateDescriptorSets(dev.device, &ds_ai, &dset) != vk.VK_SUCCESS) return -5;
                        for (entries, 0..) |en, i| {
                            if (en.buffer_handle == 0 or en.buffer_handle > self.buffers.items.len) return -2;
                            const gb = self.buffers.items[@intCast(en.buffer_handle - 1)];
                            if (en.offset > gb.byte_size) return -2;
                            const eff_range: usize = if (en.size > 0) en.size else (gb.byte_size - en.offset);
                            if (eff_range == 0 or !rangeFits(en.offset, eff_range, gb.byte_size)) return -2;
                            buf_infos[i] = .{
                                .buffer = gb.buffer,
                                .offset = en.offset,
                                .range = eff_range,
                            };
                            writes[i] = .{
                                .dstSet = dset,
                                .dstBinding = en.binding,
                                .descriptorType = if (en.kind == 1) vk.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER else vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
                                .pBufferInfo = &buf_infos[i],
                            };
                        }
                        dev.vk.UpdateDescriptorSets(dev.device, @intCast(n), writes.ptr, 0, null);
                        dev.vk.CmdBindDescriptorSets(cmd, vk.VK_PIPELINE_BIND_POINT_COMPUTE, target_pl, 0, 1, &dset, 0, null);
                    }
                    if (bg.push_constants_len > 0) {
                        if (bg.push_constants_ptr == null) return -2;
                        if (bg.push_constants_len > kv.push_constant_bytes or
                            bg.push_constants_len > types.MAX_PUSH_CONSTANT_BYTES or
                            (bg.push_constants_len % 4) != 0)
                        {
                            return -2;
                        }
                        dev.vk.CmdPushConstants(cmd, target_pl, vk.VK_SHADER_STAGE_COMPUTE_BIT, 0, bg.push_constants_len, bg.push_constants_ptr.?);
                    }
                }
                switch (action) {
                    .direct => |d| dev.vk.CmdDispatch(cmd, d.gx, d.gy, d.gz),
                    .indirect => |ind| {
                        const ind_fn = dev.vk.CmdDispatchIndirect orelse return -6;
                        ind_fn(cmd, ind.args_buf, ind.args_off);
                    },
                    .barrier => unreachable,
                }
            },
        }

        if (dev.vk.EndCommandBuffer(cmd) != vk.VK_SUCCESS) return -5;
        var fence: vk.VkFence = 0;
        const fci = vk.VkFenceCreateInfo{};
        if (dev.vk.CreateFence(dev.device, &fci, null, &fence) != vk.VK_SUCCESS) return -5;
        defer if (!keep_in_flight) dev.vk.DestroyFence(dev.device, fence, null);
        const sub = vk.VkSubmitInfo{ .pCommandBuffers = &cmd };
        const qres = dev.submitToQueue(&sub, fence);
        if (qres == vk.VK_ERROR_DEVICE_LOST) {
            dev.device_lost = true;
            return -5;
        }
        if (qres != vk.VK_SUCCESS) return -5;
        dev.in_flight_internal_submits += 1;
        defer if (!keep_in_flight and dev.in_flight_internal_submits > 0) {
            dev.in_flight_internal_submits -= 1;
        };
        const wres = dev.vk.WaitForFences(dev.device, 1, &fence, 1, 10_000_000_000);
        if (wres == vk.VK_ERROR_DEVICE_LOST) {
            dev.device_lost = true;
            return -5;
        }
        if (wres != vk.VK_SUCCESS) {
            // Preserve in-flight command buffer, fence, and descriptor resources to avoid Vulkan UB.
            keep_in_flight = true;
            dev.device_lost = true;
            return -5;
        }
        return 0;
    }

    fn vkCreatePipeline(raw: ?*anyopaque, desc: *const host_types.TsfgGpuPipelineDesc, out_pipe: *u64) callconv(.c) i32 {
        if (comptime !IS_VULKAN_AVAILABLE) return -10;
        const self = fromCtx(raw) orelse return -1;
        if (desc.struct_size < @sizeOf(host_types.TsfgGpuPipelineDesc)) return -2;
        if (desc.target_format != host_types.TSFG_GPU_TARGET_SPIRV) return -3;
        const code_ptr = desc.code_ptr orelse return -2;
        const spv = @as([*]const u8, @ptrCast(code_ptr))[0..desc.code_len];
        const entry: ?[]const u8 = if (desc.entry_name) |en| std.mem.span(en) else null;

        var dynamic_bindings: ?[]types.BindingDesc = null;
        defer if (dynamic_bindings) |db| self.allocator.free(db);
        const layout_opt: ?types.KernelLayoutSpec = if (desc.binding_count > self.dev.max_bindings) blk: {
            dynamic_bindings = buildSpirvBindingLayout(self.allocator, spv, desc.binding_count) catch return -4;
            break :blk .{
                .bindings = dynamic_bindings.?,
                .push_constant_bytes = desc.push_constant_bytes,
                .entry_point = entry,
                .workgroup_size = desc.workgroup_size,
            };
        } else if (entry != null or desc.workgroup_size[0] > 0) blk: {
            const count = @max(@as(usize, self.dev.max_bindings), desc.binding_count);
            dynamic_bindings = buildSpirvBindingLayout(self.allocator, spv, @intCast(count)) catch return -4;
            break :blk .{
                .bindings = dynamic_bindings.?,
                .push_constant_bytes = desc.push_constant_bytes,
                .entry_point = entry,
                .workgroup_size = desc.workgroup_size,
            };
        } else null;

        const kv = pipeline_mod.compileKernelVersion(self.dev, 1, spv, layout_opt) catch return -5;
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
        var existing_slot: ?usize = null;
        for (self.buffer_keys.items, 0..) |bk, i| {
            if (bk == key) {
                if (self.buffers.items[i].byte_size >= byte_size) {
                    out_buf.* = @intCast(i + 1);
                    return 0;
                }
                existing_slot = i;
                break;
            }
        }
        var vk_usage: u32 = vk.VK_BUFFER_USAGE_TRANSFER_SRC_BIT | vk.VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        if ((usage & host_types.TSFG_GPU_BUF_STORAGE) != 0 or usage == 0) vk_usage |= vk.VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
        if ((usage & host_types.TSFG_GPU_BUF_UNIFORM) != 0) vk_usage |= vk.VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT;
        if ((usage & host_types.TSFG_GPU_BUF_INDIRECT) != 0) vk_usage |= vk.VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT | vk.VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
        const is_ubo = (usage & host_types.TSFG_GPU_BUF_UNIFORM) != 0 and (usage & host_types.TSFG_GPU_BUF_STORAGE) == 0;
        var gb = self.dev.createHostVisibleBufferWithUsage(byte_size, vk_usage, is_ubo) catch return -5;
        if (existing_slot) |slot_idx| {
            self.dev.destroyBuffer(&self.buffers.items[slot_idx]);
            self.buffers.items[slot_idx] = gb;
            out_buf.* = @intCast(slot_idx + 1);
            return 0;
        }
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
        if (!rangeFits(dst_off, len, gb.byte_size)) return -2;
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
        const rc = self.recordAndSubmit(.{ .direct = .{
            .pipe = self.pipelines.items[@intCast(pipe - 1)],
            .bg = bg,
            .gx = gx,
            .gy = gy,
            .gz = gz,
        } });
        if (rc == 0) self.dispatch_3d_count += 1;
        return rc;
    }

    fn vkDispatchIndirect(raw: ?*anyopaque, _: ?*anyopaque, pipe: u64, bg: ?*const host_types.TsfgGpuBindGroupDesc, args_h: u64, args_off: usize) callconv(.c) i32 {
        if (comptime !IS_VULKAN_AVAILABLE) return -10;
        const self = fromCtx(raw) orelse return -1;
        if (pipe == 0 or pipe > self.pipelines.items.len or args_h == 0 or args_h > self.buffers.items.len) return -2;
        const gb = self.buffers.items[@intCast(args_h - 1)];
        if ((args_off % 4) != 0 or !rangeFits(args_off, 12, gb.byte_size)) return -2;
        const rc = self.recordAndSubmit(.{ .indirect = .{
            .pipe = self.pipelines.items[@intCast(pipe - 1)],
            .bg = bg,
            .args_buf = gb.buffer,
            .args_off = args_off,
        } });
        if (rc == 0) self.dispatch_indirect_count += 1;
        return rc;
    }

    fn vkMemoryBarrier(raw: ?*anyopaque, _: ?*anyopaque, barrier_flags: u32) callconv(.c) i32 {
        if (comptime !IS_VULKAN_AVAILABLE) return -10;
        const self = fromCtx(raw) orelse return -1;
        const rc = self.recordAndSubmit(.{ .barrier = barrier_flags });
        if (rc == 0) self.barrier_count += 1;
        return rc;
    }

    fn vkReadbackSlice(raw: ?*anyopaque, _: ?*anyopaque, handle: u64, src_off: usize, dst_ptr: ?*anyopaque, len: usize) callconv(.c) i32 {
        if (comptime !IS_VULKAN_AVAILABLE) return -10;
        const self = fromCtx(raw) orelse return -1;
        if (handle == 0 or handle > self.buffers.items.len or dst_ptr == null) return -2;
        if (len == 0) return 0;
        const gb = self.buffers.items[@intCast(handle - 1)];
        if (!rangeFits(src_off, len, gb.byte_size)) return -2;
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

// ============================================================================
// Live Lavapipe Tests: Mirror 60f, 256-chunk DispatchIndirect, >16 Bindings
// ============================================================================
fn spvPush(alloc: std.mem.Allocator, w: *std.ArrayList(u32), op: u16, ops: []const u32) !void {
    try w.append(alloc, (@as(u32, @intCast(1 + ops.len)) << 16) | op);
    try w.appendSlice(alloc, ops);
}

fn spvWordsToBytes(alloc: std.mem.Allocator, words: []const u32) ![]u8 {
    const out = try alloc.alloc(u8, words.len * 4);
    for (words, 0..) |wd, i| std.mem.writeInt(u32, out[i * 4 ..][0..4], wd, .little);
    return out;
}

/// SPIR-V 1.3: `buf0[gl_GlobalInvocationID.x] += 1u;`
fn emitU32IncSpirv(alloc: std.mem.Allocator) ![]u8 {
    var w: std.ArrayList(u32) = .empty;
    defer w.deinit(alloc);
    // IDs: 1=fn, 2=void, 3=fn_ty, 4=u32, 5=i32, 6=v3u32, 7=ptr_in_v3, 8=ptr_in_u32,
    //      9=arr_u32, 10=sb_struct, 11=ptr_sb_struct, 12=ptr_sb_u32, 13=c0_u32, 14=c0_i32,
    //      15=c1_u32, 16=gid_var, 17=buf0_var, 18=entry, 19=p_gid, 20=gid, 21=p_el, 22=old, 23=new
    try w.appendSlice(alloc, &.{ 0x07230203, 0x00010300, 0, 24, 0 });
    try spvPush(alloc, &w, 17, &.{1});
    try spvPush(alloc, &w, 14, &.{ 0, 1 });
    try spvPush(alloc, &w, 15, &.{ 5, 1, 0x6e69616d, 0, 16 });
    try spvPush(alloc, &w, 16, &.{ 1, 17, 1, 1, 1 });
    try spvPush(alloc, &w, 71, &.{ 16, 11, 28 });
    try spvPush(alloc, &w, 71, &.{ 9, 6, 4 });
    try spvPush(alloc, &w, 71, &.{ 10, 2 });
    try spvPush(alloc, &w, 72, &.{ 10, 0, 35, 0 });
    try spvPush(alloc, &w, 71, &.{ 17, 34, 0 });
    try spvPush(alloc, &w, 71, &.{ 17, 33, 0 });
    try spvPush(alloc, &w, 19, &.{2});
    try spvPush(alloc, &w, 33, &.{ 3, 2 });
    try spvPush(alloc, &w, 21, &.{ 4, 32, 0 });
    try spvPush(alloc, &w, 21, &.{ 5, 32, 1 });
    try spvPush(alloc, &w, 23, &.{ 6, 4, 3 });
    try spvPush(alloc, &w, 32, &.{ 7, 1, 6 });
    try spvPush(alloc, &w, 32, &.{ 8, 1, 4 });
    try spvPush(alloc, &w, 29, &.{ 9, 4 });
    try spvPush(alloc, &w, 30, &.{ 10, 9 });
    try spvPush(alloc, &w, 32, &.{ 11, 12, 10 });
    try spvPush(alloc, &w, 32, &.{ 12, 12, 4 });
    try spvPush(alloc, &w, 43, &.{ 4, 13, 0 });
    try spvPush(alloc, &w, 43, &.{ 5, 14, 0 });
    try spvPush(alloc, &w, 43, &.{ 4, 15, 1 });
    try spvPush(alloc, &w, 59, &.{ 7, 16, 1 });
    try spvPush(alloc, &w, 59, &.{ 11, 17, 12 });
    try spvPush(alloc, &w, 54, &.{ 2, 1, 0, 3 });
    try spvPush(alloc, &w, 248, &.{18});
    try spvPush(alloc, &w, 65, &.{ 8, 19, 16, 13 });
    try spvPush(alloc, &w, 61, &.{ 4, 20, 19 });
    try spvPush(alloc, &w, 65, &.{ 12, 21, 17, 14, 20 });
    try spvPush(alloc, &w, 61, &.{ 4, 22, 21 });
    try spvPush(alloc, &w, 128, &.{ 4, 23, 22, 15 });
    try spvPush(alloc, &w, 62, &.{ 21, 23 });
    try spvPush(alloc, &w, 253, &.{});
    try spvPush(alloc, &w, 56, &.{});
    return spvWordsToBytes(alloc, w.items);
}

/// SPIR-V 1.3: Pass 1 writes `{ group_x, 1, 1 }` into binding 1 (`IndirectDispatchArgs`).
fn emitWriteIndirectArgsSpirv(alloc: std.mem.Allocator, group_x: u32) ![]u8 {
    var w: std.ArrayList(u32) = .empty;
    defer w.deinit(alloc);
    try w.appendSlice(alloc, &.{ 0x07230203, 0x00010300, 0, 26, 0 });
    try spvPush(alloc, &w, 17, &.{1});
    try spvPush(alloc, &w, 14, &.{ 0, 1 });
    try spvPush(alloc, &w, 15, &.{ 5, 1, 0x6e69616d, 0, 18 });
    try spvPush(alloc, &w, 16, &.{ 1, 17, 64, 1, 1 });
    try spvPush(alloc, &w, 71, &.{ 18, 11, 28 });
    try spvPush(alloc, &w, 71, &.{ 9, 6, 4 });
    try spvPush(alloc, &w, 71, &.{ 10, 2 });
    try spvPush(alloc, &w, 72, &.{ 10, 0, 35, 0 });
    try spvPush(alloc, &w, 71, &.{ 19, 34, 0 });
    try spvPush(alloc, &w, 71, &.{ 19, 33, 1 });
    try spvPush(alloc, &w, 19, &.{2});
    try spvPush(alloc, &w, 33, &.{ 3, 2 });
    try spvPush(alloc, &w, 21, &.{ 4, 32, 0 });
    try spvPush(alloc, &w, 21, &.{ 5, 32, 1 });
    try spvPush(alloc, &w, 23, &.{ 6, 4, 3 });
    try spvPush(alloc, &w, 32, &.{ 7, 1, 6 });
    try spvPush(alloc, &w, 32, &.{ 8, 1, 4 });
    try spvPush(alloc, &w, 29, &.{ 9, 4 });
    try spvPush(alloc, &w, 30, &.{ 10, 9 });
    try spvPush(alloc, &w, 32, &.{ 11, 12, 10 });
    try spvPush(alloc, &w, 32, &.{ 12, 12, 4 });
    try spvPush(alloc, &w, 43, &.{ 4, 13, 0 });
    try spvPush(alloc, &w, 43, &.{ 5, 14, 0 });
    try spvPush(alloc, &w, 43, &.{ 4, 15, 1 });
    try spvPush(alloc, &w, 43, &.{ 4, 16, 2 });
    try spvPush(alloc, &w, 43, &.{ 4, 17, group_x });
    try spvPush(alloc, &w, 59, &.{ 7, 18, 1 });
    try spvPush(alloc, &w, 59, &.{ 11, 19, 12 });
    try spvPush(alloc, &w, 54, &.{ 2, 1, 0, 3 });
    try spvPush(alloc, &w, 248, &.{20});
    try spvPush(alloc, &w, 65, &.{ 12, 21, 19, 14, 13 });
    try spvPush(alloc, &w, 62, &.{ 21, 17 });
    try spvPush(alloc, &w, 65, &.{ 12, 22, 19, 14, 15 });
    try spvPush(alloc, &w, 62, &.{ 22, 15 });
    try spvPush(alloc, &w, 65, &.{ 12, 23, 19, 14, 16 });
    try spvPush(alloc, &w, 62, &.{ 23, 15 });
    try spvPush(alloc, &w, 253, &.{});
    try spvPush(alloc, &w, 56, &.{});
    return spvWordsToBytes(alloc, w.items);
}

/// SPIR-V 1.3: sums `b1[0] + b2[0] + ... + b(N-1)[0]` into `b0[0]` across `N > 16` bindings!
fn emitMultiBindingSumSpirv(alloc: std.mem.Allocator, count: u32) ![]u8 {
    var w: std.ArrayList(u32) = .empty;
    defer w.deinit(alloc);
    const var_base: u32 = 16;
    const entry_id: u32 = var_base + count;
    const acc_base: u32 = entry_id + 1;
    const bound: u32 = acc_base + count * 3 + 4;
    try w.appendSlice(alloc, &.{ 0x07230203, 0x00010300, 0, bound, 0 });
    try spvPush(alloc, &w, 17, &.{1});
    try spvPush(alloc, &w, 14, &.{ 0, 1 });
    try spvPush(alloc, &w, 15, &.{ 5, 1, 0x6e69616d, 0 });
    try spvPush(alloc, &w, 16, &.{ 1, 17, 1, 1, 1 });
    try spvPush(alloc, &w, 71, &.{ 9, 6, 4 });
    try spvPush(alloc, &w, 71, &.{ 10, 2 });
    try spvPush(alloc, &w, 72, &.{ 10, 0, 35, 0 });
    for (0..count) |bi| {
        const vid = var_base + @as(u32, @intCast(bi));
        try spvPush(alloc, &w, 71, &.{ vid, 34, 0 });
        try spvPush(alloc, &w, 71, &.{ vid, 33, @intCast(bi) });
    }
    try spvPush(alloc, &w, 19, &.{2});
    try spvPush(alloc, &w, 33, &.{ 3, 2 });
    try spvPush(alloc, &w, 21, &.{ 4, 32, 0 });
    try spvPush(alloc, &w, 21, &.{ 5, 32, 1 });
    try spvPush(alloc, &w, 29, &.{ 9, 4 });
    try spvPush(alloc, &w, 30, &.{ 10, 9 });
    try spvPush(alloc, &w, 32, &.{ 11, 12, 10 });
    try spvPush(alloc, &w, 32, &.{ 12, 12, 4 });
    try spvPush(alloc, &w, 43, &.{ 5, 14, 0 });
    try spvPush(alloc, &w, 43, &.{ 4, 15, 0 });
    for (0..count) |bi| {
        try spvPush(alloc, &w, 59, &.{ 11, var_base + @as(u32, @intCast(bi)), 12 });
    }
    try spvPush(alloc, &w, 54, &.{ 2, 1, 0, 3 });
    try spvPush(alloc, &w, 248, &.{entry_id});
    var prev_sum: u32 = 15;
    var nid: u32 = acc_base;
    for (1..count) |bi| {
        const ptr_id = nid;
        const val_id = nid + 1;
        const sum_id = nid + 2;
        nid += 3;
        try spvPush(alloc, &w, 65, &.{ 12, ptr_id, var_base + @as(u32, @intCast(bi)), 14, 14 });
        try spvPush(alloc, &w, 61, &.{ 4, val_id, ptr_id });
        try spvPush(alloc, &w, 128, &.{ 4, sum_id, prev_sum, val_id });
        prev_sum = sum_id;
    }
    const out_ptr = nid;
    try spvPush(alloc, &w, 65, &.{ 12, out_ptr, var_base, 14, 14 });
    try spvPush(alloc, &w, 62, &.{ out_ptr, prev_sum });
    try spvPush(alloc, &w, 253, &.{});
    try spvPush(alloc, &w, 56, &.{});
    return spvWordsToBytes(alloc, w.items);
}

test "P4-5B live Lavapipe: GpuMirrorTable 60f, 256-chunk DispatchIndirect 2-pass, and >16 bindings" {
    if (comptime !IS_VULKAN_AVAILABLE) return;
    const alloc = std.testing.allocator;
    const profiler = @import("../tsfg-profiler.zig");
    const mirror_mod = @import("mirror-columns.zig");

    const is_win = builtin.target.os.tag == .windows;
    var dev = dispatch.VulkanGpuDevice.init(
        alloc,
        if (is_win) "E:\\tsfg-cache\\lavapipe\\vulkan-1.dll" else "libvulkan.so.1",
        if (is_win) "E:\\tsfg-cache\\lavapipe\\lvp_icd.x86_64.json" else "/usr/share/vulkan/icd.d/lvp_icd.x86_64.json:/usr/share/vulkan/icd.d/lvp_icd.json",
        16 * 1024 * 1024,
    ) catch |err| switch (err) {
        error.LoaderMissing, error.NoVulkanDevice => return,
        else => return err,
    };
    defer dev.deinit();

    var trace_rec = profiler.TraceRecorder.init(alloc, true);
    defer trace_rec.deinit();
    dev.trace_recorder = &trace_rec;
    defer dev.trace_recorder = null;

    var vctx = VulkanBackendVtableCtx.init(alloc, &dev);
    defer vctx.deinit();
    const desc = vctx.fillDesc();

    // 1. 60-frame GPU_AUTHORITATIVE GpuMirrorTable on real Lavapipe (0 B intermediate PCIe copy!)
    const inc_spv = try emitU32IncSpirv(alloc);
    defer alloc.free(inc_spv);
    var p_inc: u64 = 0;
    const pd_inc = host_types.TsfgGpuPipelineDesc{
        .struct_size = @sizeOf(host_types.TsfgGpuPipelineDesc),
        .target_format = host_types.TSFG_GPU_TARGET_SPIRV,
        .workgroup_size = .{ 1, 1, 1 },
        .binding_count = 1,
        .code_ptr = inc_spv.ptr,
        .code_len = inc_spv.len,
    };
    try std.testing.expectEqual(@as(i32, 0), desc.create_pipeline.?(desc.user_ctx, &pd_inc, &p_inc));

    var mirror = try mirror_mod.GpuMirrorTable.init(alloc, desc);
    defer mirror.deinit();
    const col0 = try mirror.registerColumn(.{ .comp_id = 1, .field_idx = 0, .chunk_idx = 0 }, 16, 0);
    var host_buf: [16]u8 = @splat(0);
    std.mem.writeInt(u32, host_buf[0..4], 10, .little);
    const written = [_]usize{col0};
    const slices = [_][]const u8{&host_buf};
    for (0..60) |_| {
        try mirror.stepGpuFrame(null, p_inc, &slices, &written, .{ 1, 1, 1 }, &.{});
    }
    try std.testing.expectEqual(@as(u64, 60), mirror.telemetry.frame_count);
    try std.testing.expectEqual(@as(u64, 1), mirror.telemetry.upload_calls);
    try std.testing.expectEqual(@as(u64, 0), mirror.telemetry.intermediate_pcie_bytes);
    try std.testing.expectEqual(@as(u64, 0), mirror.telemetry.readback_calls);
    try std.testing.expect(try mirror.ensureCpuReadable(null, col0, &host_buf, .cpu_read));
    try std.testing.expectEqual(@as(u32, 70), std.mem.readInt(u32, host_buf[0..4], .little));

    // 2. 256-chunk DispatchIndirect 2-pass on real Lavapipe (`vkCmdDispatchIndirect`!)
    const ind_spv = try emitWriteIndirectArgsSpirv(alloc, 256);
    defer alloc.free(ind_spv);
    var p_ind: u64 = 0;
    const pd_ind = host_types.TsfgGpuPipelineDesc{
        .struct_size = @sizeOf(host_types.TsfgGpuPipelineDesc),
        .target_format = host_types.TSFG_GPU_TARGET_SPIRV,
        .workgroup_size = .{ 64, 1, 1 },
        .binding_count = 2,
        .code_ptr = ind_spv.ptr,
        .code_len = ind_spv.len,
    };
    try std.testing.expectEqual(@as(i32, 0), desc.create_pipeline.?(desc.user_ctx, &pd_ind, &p_ind));

    var slots: [256]u32 = undefined;
    for (&slots, 0..) |*s, i| s.* = @intCast(i);
    try mirror.executeBindlessIndirect2Pass(null, p_ind, p_inc, &slots, true);
    try std.testing.expectEqual(@as(u64, 1), vctx.dispatch_indirect_count);
    try std.testing.expectEqual(@as(u64, 0), mirror.telemetry.cpu_prepack_copy_bytes);
    try std.testing.expectEqual(@as(u64, 0), mirror.telemetry.inter_frame_readback_wait_bytes);
    var out_slots: [256]u32 = undefined;
    try std.testing.expectEqual(@as(i32, 0), desc.readback_slice.?(desc.user_ctx, null, mirror.directory_buffer, 0, &out_slots, @sizeOf(@TypeOf(out_slots))));
    for (out_slots, 0..) |val, i| {
        try std.testing.expectEqual(@as(u32, @intCast(i + 1)), val);
    }

    // 3. >16 bindings (20 storage buffers) on real Lavapipe verifying dynamic descriptor pool/layout!
    const N_BIND: usize = 20;
    const sum_spv = try emitMultiBindingSumSpirv(alloc, N_BIND);
    defer alloc.free(sum_spv);
    var p_sum: u64 = 0;
    const pd_sum = host_types.TsfgGpuPipelineDesc{
        .struct_size = @sizeOf(host_types.TsfgGpuPipelineDesc),
        .target_format = host_types.TSFG_GPU_TARGET_SPIRV,
        .workgroup_size = .{ 1, 1, 1 },
        .binding_count = N_BIND,
        .code_ptr = sum_spv.ptr,
        .code_len = sum_spv.len,
    };
    try std.testing.expectEqual(@as(i32, 0), desc.create_pipeline.?(desc.user_ctx, &pd_sum, &p_sum));
    var b_handles: [N_BIND]u64 = undefined;
    var b_entries: [N_BIND]host_types.TsfgGpuBindingEntry = undefined;
    var expected_sum: u32 = 0;
    for (0..N_BIND) |bi| {
        try std.testing.expectEqual(@as(i32, 0), desc.ensure_buffer.?(desc.user_ctx, 0xABC0_0000 + bi, 16, host_types.TSFG_GPU_BUF_STORAGE, &b_handles[bi]));
        var init_v: [4]u32 = .{ if (bi == 0) 0 else @intCast(bi), 0, 0, 0 };
        if (bi > 0) expected_sum += @intCast(bi);
        try std.testing.expectEqual(@as(i32, 0), desc.upload_slice.?(desc.user_ctx, null, b_handles[bi], 0, &init_v, 16));
        b_entries[bi] = .{
            .binding = @intCast(bi),
            .kind = 0,
            .access = 2,
            .is_bindless = 0,
            .buffer_handle = b_handles[bi],
            .offset = 0,
            .size = 16,
        };
    }
    const bg20 = host_types.TsfgGpuBindGroupDesc{
        .struct_size = @sizeOf(host_types.TsfgGpuBindGroupDesc),
        .binding_count = N_BIND,
        .entries = &b_entries,
    };
    try std.testing.expectEqual(@as(i32, 0), desc.dispatch_3d.?(desc.user_ctx, null, p_sum, &bg20, 1, 1, 1));
    var sum_out: [4]u32 = @splat(0);
    try std.testing.expectEqual(@as(i32, 0), desc.readback_slice.?(desc.user_ctx, null, b_handles[0], 0, &sum_out, 16));
    try std.testing.expectEqual(expected_sum, sum_out[0]); // 1+2+...+19 = 190

    // Verify TraceRecorder captured GPU dispatch + barrier zones with category = "gpu".
    var saw_gpu_dispatch = false;
    var saw_gpu_indirect = false;
    var saw_gpu_barrier = false;
    for (trace_rec.events.items) |ev| {
        if (!std.mem.eql(u8, ev.category, profiler.CAT_GPU)) continue;
        if (std.mem.eql(u8, ev.name, "gpu.dispatch_3d")) saw_gpu_dispatch = true;
        if (std.mem.eql(u8, ev.name, "gpu.dispatch_indirect")) saw_gpu_indirect = true;
        if (std.mem.eql(u8, ev.name, "gpu.memory_barrier")) saw_gpu_barrier = true;
    }
    try std.testing.expect(saw_gpu_dispatch);
    try std.testing.expect(saw_gpu_indirect);
    try std.testing.expect(saw_gpu_barrier);

    // 4. vkEnsureBuffer grow replaces in-place (same handle slot, zero leak) + overflow & push_constant guards!
    var h_grow: u64 = 0;
    try std.testing.expectEqual(@as(i32, 0), desc.ensure_buffer.?(desc.user_ctx, 0xDEAD_BEEF_1234, 16, host_types.TSFG_GPU_BUF_STORAGE, &h_grow));
    const slot_count_before = vctx.buffers.items.len;
    var h_grow2: u64 = 0;
    try std.testing.expectEqual(@as(i32, 0), desc.ensure_buffer.?(desc.user_ctx, 0xDEAD_BEEF_1234, 128, host_types.TSFG_GPU_BUF_STORAGE, &h_grow2));
    try std.testing.expectEqual(h_grow, h_grow2);
    try std.testing.expectEqual(slot_count_before, vctx.buffers.items.len);
    try std.testing.expectEqual(@as(usize, 128), vctx.buffers.items[@intCast(h_grow - 1)].byte_size);

    var dummy_byte: [16]u8 = @splat(0);
    // Overflow-safe range rejection (dst_off + len wraps usize!).
    try std.testing.expectEqual(@as(i32, -2), desc.upload_slice.?(desc.user_ctx, null, h_grow, std.math.maxInt(usize) - 4, &dummy_byte, 16));
    try std.testing.expectEqual(@as(i32, -2), desc.readback_slice.?(desc.user_ctx, null, h_grow, std.math.maxInt(usize) - 4, &dummy_byte, 16));
    try std.testing.expectEqual(@as(i32, -2), desc.dispatch_indirect.?(desc.user_ctx, null, p_inc, &bg20, h_grow, 120));
    try std.testing.expectEqual(@as(i32, -2), desc.dispatch_indirect.?(desc.user_ctx, null, p_inc, &bg20, h_grow, std.math.maxInt(usize) - 4));
    // Oversized push_constants rejected before CmdPushConstants.
    var big_pc: [160]u8 = @splat(0);
    const bg_bad_pc = host_types.TsfgGpuBindGroupDesc{
        .struct_size = @sizeOf(host_types.TsfgGpuBindGroupDesc),
        .binding_count = 0,
        .push_constants_len = big_pc.len,
        .push_constants_ptr = &big_pc,
    };
    try std.testing.expectEqual(@as(i32, -2), desc.dispatch_3d.?(desc.user_ctx, null, p_inc, &bg_bad_pc, 1, 1, 1));
    // Descriptor offset > byte_size rejected cleanly.
    const bad_en = [_]host_types.TsfgGpuBindingEntry{.{
        .binding = 0, .kind = 0, .access = 2, .is_bindless = 0, .buffer_handle = h_grow, .offset = 256, .size = 0,
    }};
    const bg_bad_off = host_types.TsfgGpuBindGroupDesc{
        .struct_size = @sizeOf(host_types.TsfgGpuBindGroupDesc),
        .binding_count = 1,
        .entries = &bad_en,
    };
    try std.testing.expectEqual(@as(i32, -2), desc.dispatch_3d.?(desc.user_ctx, null, p_inc, &bg_bad_off, 1, 1, 1));
}
