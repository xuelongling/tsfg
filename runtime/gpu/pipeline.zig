// SPDX-License-Identifier: MIT
//! Vulkan compute pipeline compilation, SHA-256 sealed pipeline cache, and fence-guarded `GpuKernelCell`.
const std = @import("std");
const vk = @import("vk-loader.zig");
const types = @import("types.zig");
const dispatch = @import("compute-dispatch.zig");
const shared_atomics = @import("shared-atomics.zig");

const GpuError = types.GpuError;
const BindingDesc = types.BindingDesc;
const BoundBuffer = types.BoundBuffer;
const KernelLayoutSpec = types.KernelLayoutSpec;
const KernelVersion = types.KernelVersion;
const InFlightDispatch = types.InFlightDispatch;
const MAX_KERNEL_BINDINGS = types.MAX_KERNEL_BINDINGS;
const MAX_PUSH_CONSTANT_BYTES = types.MAX_PUSH_CONSTANT_BYTES;
const validateAndInspectSpirv = types.validateAndInspectSpirv;
const VulkanGpuDevice = dispatch.VulkanGpuDevice;

pub fn destroyKernelVersion(dev: *VulkanGpuDevice, k: *KernelVersion) void {
    const keep_vk_handles = dev.device_lost and k.in_flight_fences > 0;
    if (!keep_vk_handles) {
        if (k.pipeline != 0) dev.vk.DestroyPipeline(dev.device, k.pipeline, null);
        if (k.shader != 0) dev.vk.DestroyShaderModule(dev.device, k.shader, null);
        if (k.owned_pipe_layout != 0) dev.vk.DestroyPipelineLayout(dev.device, k.owned_pipe_layout, null);
        if (k.owned_desc_layout != 0) dev.vk.DestroyDescriptorSetLayout(dev.device, k.owned_desc_layout, null);
    }
    if (k.bindings.len > 0) dev.allocator.free(k.bindings);
    dev.allocator.destroy(k);
}

pub fn loadSealedPipelineCache(dev: *VulkanGpuDevice, sealed: []const u8) GpuError!void {
    if (dev.device_lost) return error.DeviceLost;
    if (sealed.len < 40 or !std.mem.eql(u8, sealed[0..8], "TSFGPC1\x00")) {
        dev.corrupt_cache_rejected = true;
        return error.CorruptPipelineCache;
    }
    var actual_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(sealed[40..], &actual_hash, .{});
    if (!std.mem.eql(u8, &actual_hash, sealed[8..40])) {
        dev.corrupt_cache_rejected = true;
        return error.CorruptPipelineCache;
    }
    var new_cache: vk.VkPipelineCache = 0;
    const pc_ci = vk.VkPipelineCacheCreateInfo{
        .initialDataSize = sealed.len - 40,
        .pInitialData = if (sealed.len > 40) sealed[40..].ptr else null,
    };
    if (dev.vk.CreatePipelineCache(dev.device, &pc_ci, null, &new_cache) != vk.VK_SUCCESS) {
        dev.corrupt_cache_rejected = true;
        return error.CorruptPipelineCache;
    }
    if (dev.pipe_cache != 0) dev.vk.DestroyPipelineCache(dev.device, dev.pipe_cache, null);
    dev.pipe_cache = new_cache;
}

/// Rebuild a clean empty Vulkan pipeline cache after rejecting a corrupted cache blob.
pub fn rebuildPipelineCache(dev: *VulkanGpuDevice) GpuError!void {
    if (dev.device_lost) return error.DeviceLost;
    var new_cache: vk.VkPipelineCache = 0;
    const pc_ci = vk.VkPipelineCacheCreateInfo{};
    if (dev.vk.CreatePipelineCache(dev.device, &pc_ci, null, &new_cache) != vk.VK_SUCCESS) {
        return error.VulkanCallFailed;
    }
    if (dev.pipe_cache != 0) dev.vk.DestroyPipelineCache(dev.device, dev.pipe_cache, null);
    dev.pipe_cache = new_cache;
}

pub fn exportSealedPipelineCache(dev: *VulkanGpuDevice, allocator: std.mem.Allocator) GpuError![]u8 {
    if (dev.device_lost) return error.DeviceLost;
    var sz: usize = 0;
    if (dev.vk.GetPipelineCacheData(dev.device, dev.pipe_cache, &sz, null) != vk.VK_SUCCESS) {
        return error.VulkanCallFailed;
    }
    const out = allocator.alloc(u8, 40 + sz) catch return error.OutOfMemory;
    errdefer allocator.free(out);
    @memcpy(out[0..8], "TSFGPC1\x00");
    if (sz > 0) {
        if (dev.vk.GetPipelineCacheData(dev.device, dev.pipe_cache, &sz, out[40..].ptr) != vk.VK_SUCCESS) {
            return error.VulkanCallFailed;
        }
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(out[40..], &digest, .{});
    @memcpy(out[8..40], &digest);
    return out;
}

/// Compile a validated SPIR-V 1.3 compute shader into a `KernelVersion` with optional custom
/// descriptor binding layout (`StorageBuffer` + `UniformBuffer`), push constants, and entry point.
pub fn compileKernelVersion(
    dev: *VulkanGpuDevice,
    version: u64,
    spv_bytes: []const u8,
    layout_spec: ?KernelLayoutSpec,
) GpuError!*KernelVersion {
    if (dev.device_lost) return error.DeviceLost;
    const spv_info = try validateAndInspectSpirv(spv_bytes);

    const aligned_words = dev.allocator.alloc(u32, spv_bytes.len / 4) catch return error.OutOfMemory;
    defer dev.allocator.free(aligned_words);
    for (0..aligned_words.len) |i| {
        aligned_words[i] = std.mem.readInt(u32, spv_bytes[i * 4 ..][0..4], .little);
    }

    var owned_dsl: vk.VkDescriptorSetLayout = 0;
    var owned_pl: vk.VkPipelineLayout = 0;
    var owned_bindings: []BindingDesc = &.{};
    var pc_bytes: u32 = MAX_PUSH_CONSTANT_BYTES;
    var wg_size: [3]u32 = spv_info.workgroup_size;

    errdefer {
        if (owned_pl != 0) dev.vk.DestroyPipelineLayout(dev.device, owned_pl, null);
        if (owned_dsl != 0) dev.vk.DestroyDescriptorSetLayout(dev.device, owned_dsl, null);
        if (owned_bindings.len > 0) dev.allocator.free(owned_bindings);
    }

    if (layout_spec) |spec| {
        if (spec.bindings.len == 0 or spec.bindings.len > 4096) return error.InvalidLayout;
        if (spec.push_constant_bytes > MAX_PUSH_CONSTANT_BYTES or (spec.push_constant_bytes % 4) != 0) return error.InvalidLayout;
        // Reject duplicate binding indices
        for (spec.bindings, 0..) |b0, i| {
            for (spec.bindings[i + 1 ..]) |b1| {
                if (b0.binding == b1.binding) return error.InvalidLayout;
            }
        }
        var stack_vk_bindings: [MAX_KERNEL_BINDINGS]vk.VkDescriptorSetLayoutBinding = undefined;
        const heap_vk_bindings: ?[]vk.VkDescriptorSetLayoutBinding = if (spec.bindings.len > MAX_KERNEL_BINDINGS)
            (dev.allocator.alloc(vk.VkDescriptorSetLayoutBinding, spec.bindings.len) catch return error.OutOfMemory)
        else
            null;
        defer if (heap_vk_bindings) |hb| dev.allocator.free(hb);
        const vk_bindings: []vk.VkDescriptorSetLayoutBinding = heap_vk_bindings orelse stack_vk_bindings[0..spec.bindings.len];
        for (spec.bindings, 0..) |b, i| {
            vk_bindings[i] = .{
                .binding = b.binding,
                .descriptorType = b.kind.vkDescriptorType(),
                .descriptorCount = 1,
                .stageFlags = vk.VK_SHADER_STAGE_COMPUTE_BIT,
            };
        }
        const dsl_ci = vk.VkDescriptorSetLayoutCreateInfo{
            .bindingCount = @intCast(spec.bindings.len),
            .pBindings = vk_bindings.ptr,
        };
        if (dev.vk.CreateDescriptorSetLayout(dev.device, &dsl_ci, null, &owned_dsl) != vk.VK_SUCCESS) {
            return error.VulkanCallFailed;
        }
        const pc_range = [_]vk.VkPushConstantRange{.{
            .stageFlags = vk.VK_SHADER_STAGE_COMPUTE_BIT,
            .offset = 0,
            .size = spec.push_constant_bytes,
        }};
        const pl_ci = vk.VkPipelineLayoutCreateInfo{
            .pSetLayouts = &owned_dsl,
            .pushConstantRangeCount = if (spec.push_constant_bytes > 0) 1 else 0,
            .pPushConstantRanges = if (spec.push_constant_bytes > 0) &pc_range else null,
        };
        if (dev.vk.CreatePipelineLayout(dev.device, &pl_ci, null, &owned_pl) != vk.VK_SUCCESS) {
            return error.VulkanCallFailed;
        }
        owned_bindings = dev.allocator.dupe(BindingDesc, spec.bindings) catch return error.OutOfMemory;
        pc_bytes = spec.push_constant_bytes;
        if (spec.workgroup_size[0] > 0) wg_size = spec.workgroup_size;
    }
    _ = try shared_atomics.validateWorkgroupDims(wg_size);

    const sm_ci = vk.VkShaderModuleCreateInfo{
        .codeSize = spv_bytes.len,
        .pCode = aligned_words.ptr,
    };
    var shader: vk.VkShaderModule = 0;
    if (dev.vk.CreateShaderModule(dev.device, &sm_ci, null, &shader) != vk.VK_SUCCESS) return error.InvalidSpirv;
    errdefer dev.vk.DestroyShaderModule(dev.device, shader, null);

    var entry_buf: [128]u8 = @splat(0);
    const entry_z: [*:0]const u8 = if (layout_spec != null and layout_spec.?.entry_point != null) blk: {
        const ep = layout_spec.?.entry_point.?;
        if (ep.len == 0 or ep.len >= entry_buf.len) return error.InvalidSpirv;
        @memcpy(entry_buf[0..ep.len], ep);
        entry_buf[ep.len] = 0;
        break :blk @ptrCast(&entry_buf);
    } else spv_info.entryPointZ();

    const target_pl = if (owned_pl != 0) owned_pl else dev.pipe_layout;
    const cp_ci = vk.VkComputePipelineCreateInfo{
        .stage = .{ .module = shader, .pName = entry_z },
        .layout = target_pl,
    };
    var pipeline: vk.VkPipeline = 0;
    if (dev.vk.CreateComputePipelines(dev.device, dev.pipe_cache, 1, &cp_ci, null, &pipeline) != vk.VK_SUCCESS) {
        return error.VulkanCallFailed;
    }
    errdefer dev.vk.DestroyPipeline(dev.device, pipeline, null);

    const kv = dev.allocator.create(KernelVersion) catch return error.OutOfMemory;
    kv.* = .{
        .version = version,
        .shader = shader,
        .pipeline = pipeline,
        .owned_desc_layout = owned_dsl,
        .owned_pipe_layout = owned_pl,
        .bindings = owned_bindings,
        .push_constant_bytes = pc_bytes,
        .workgroup_size = wg_size,
    };
    return kv;
}

/// Fence-guarded hot-reloadable GPU compute kernel cell supporting arbitrary descriptor layouts,
/// push constants, workgroup sizes, and deferred destruction of in-flight pipelines.
pub const GpuKernelCell = struct {
    allocator: std.mem.Allocator,
    name: []u8,
    current: ?*KernelVersion = null,
    retired: std.ArrayList(*KernelVersion) = .empty,
    reclaimed_kernels: u64 = 0,
    deferred_reclaims: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, name: []const u8) GpuError!GpuKernelCell {
        const dup = allocator.dupe(u8, name) catch return error.OutOfMemory;
        return .{ .allocator = allocator, .name = dup };
    }

    pub fn deinit(self: *GpuKernelCell, dev: *VulkanGpuDevice) void {
        if (self.current) |k| {
            destroyKernelVersion(dev, k);
            self.current = null;
        }
        for (self.retired.items) |k| destroyKernelVersion(dev, k);
        self.retired.deinit(self.allocator);
        self.allocator.free(self.name);
    }

    pub fn publishSpirv(
        self: *GpuKernelCell,
        dev: *VulkanGpuDevice,
        version: u64,
        spv_bytes: []const u8,
        layout_spec: ?KernelLayoutSpec,
    ) GpuError!void {
        const kv = try dev.compileKernelVersion(version, spv_bytes, layout_spec);
        if (self.current) |old| {
            old.retired = true;
            self.retired.append(self.allocator, old) catch {
                destroyKernelVersion(dev, kv);
                return error.OutOfMemory;
            };
        }
        self.current = kv;
    }

    pub fn dispatchAsync(
        self: *GpuKernelCell,
        dev: *VulkanGpuDevice,
        bound_buffers: []const BoundBuffer,
        groups: [3]u32,
        push_constants: []const u8,
    ) GpuError!InFlightDispatch {
        const kv = self.current orelse return error.InvalidSpirv;
        return dev.dispatchKernelVersion(kv, bound_buffers, groups, push_constants);
    }

    /// Reclaim retired GPU pipelines ONLY once `in_flight_fences == 0`!
    pub fn reclaim(self: *GpuKernelCell, dev: *VulkanGpuDevice) u64 {
        var reclaimed_now: u64 = 0;
        var i: usize = 0;
        while (i < self.retired.items.len) {
            const k = self.retired.items[i];
            if (k.in_flight_fences == 0) {
                destroyKernelVersion(dev, k);
                _ = self.retired.swapRemove(i);
                self.reclaimed_kernels += 1;
                reclaimed_now += 1;
            } else {
                self.deferred_reclaims += 1;
                i += 1;
            }
        }
        return reclaimed_now;
    }
};
