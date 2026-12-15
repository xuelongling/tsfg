// SPDX-License-Identifier: MIT
//! Phase 4 S8: External Vulkan 1.3 Borrowed Mode, Zero-Copy `VkBuffer` Import,
//! Host `VkCommandBuffer` Recording, and W5 Multi-Vendor Hardware Conformance Reporting.
//!
//! Host-Hygiene Guarantees (enforced structurally in borrowed mode):
//!   - NEVER mutates process environment (`VK_ICD_FILENAMES`, `LD_LIBRARY_PATH`, etc.).
//!   - NEVER calls `dlopen`/`LoadLibraryW`, `vkCreateInstance`, `vkCreateDevice`,
//!     `vkEnumeratePhysicalDevices`, or `vkGetDeviceQueue`.
//!   - NEVER calls `vkDestroyDevice`, `vkDestroyInstance`, `vkDestroyBuffer`,
//!     `vkFreeMemory`, or `dlclose`/`FreeLibrary` on host-owned handles during detach/deinit.

const std = @import("std");
const host_types = @import("../core/host-types.zig");
const vk = @import("vk-loader.zig");
const types = @import("types.zig");
const pipeline_mod = @import("pipeline.zig");
const dispatch = @import("compute-dispatch.zig");

const GpuError = types.GpuError;
const DescriptorKind = types.DescriptorKind;
const BindingDesc = types.BindingDesc;
const KernelLayoutSpec = types.KernelLayoutSpec;
const GpuBuffer = types.GpuBuffer;
const BoundBuffer = types.BoundBuffer;
const KernelVersion = types.KernelVersion;
const MAX_KERNEL_BINDINGS = types.MAX_KERNEL_BINDINGS;
const MAX_PUSH_CONSTANT_BYTES = types.MAX_PUSH_CONSTANT_BYTES;
const VulkanGpuDevice = dispatch.VulkanGpuDevice;

pub const BUFFER_FLAG_READ: u32 = host_types.TSFG_GPU_BUFFER_READ;
pub const BUFFER_FLAG_WRITE: u32 = host_types.TSFG_GPU_BUFFER_WRITE;
pub const BUFFER_FLAG_UNIFORM: u32 = host_types.TSFG_GPU_BUFFER_UNIFORM;
const ALL_BUFFER_FLAGS: u32 = BUFFER_FLAG_READ | BUFFER_FLAG_WRITE | BUFFER_FLAG_UNIFORM;

pub const QueueLockFn = host_types.TsfgVulkanQueueLockFn;

pub const ExternalVulkanOptions = struct {
    vk_instance: vk.VkInstance,
    vk_physical_device: vk.VkPhysicalDevice,
    vk_device: vk.VkDevice,
    vk_queue: vk.VkQueue,
    queue_family_index: u32,
    get_instance_proc_addr: vk.GetInstanceProcAddrFn,
    host_queue_lock_ctx: ?*anyopaque = null,
    lock_queue: ?QueueLockFn = null,
    unlock_queue: ?QueueLockFn = null,
    max_bindings: u32 = 8,
    memory_budget_bytes: usize = 64 * 1024 * 1024,

    pub fn fromCDesc(desc: *const host_types.TsfgExternalVulkanDesc) GpuError!ExternalVulkanOptions {
        if (desc.struct_size != @sizeOf(host_types.TsfgExternalVulkanDesc)) {
            return error.InvalidExternalDesc;
        }
        if (desc.vk_instance == null or
            desc.vk_physical_device == null or
            desc.vk_device == null or
            desc.vk_queue == null or
            desc.get_instance_proc_addr == null)
        {
            return error.InvalidExternalDesc;
        }
        if ((desc.lock_queue != null) != (desc.unlock_queue != null)) {
            return error.InvalidExternalDesc;
        }
        const gipa: vk.GetInstanceProcAddrFn = @ptrCast(@alignCast(desc.get_instance_proc_addr.?));
        return .{
            .vk_instance = desc.vk_instance,
            .vk_physical_device = desc.vk_physical_device,
            .vk_device = desc.vk_device,
            .vk_queue = desc.vk_queue,
            .queue_family_index = desc.queue_family_index,
            .get_instance_proc_addr = gipa,
            .host_queue_lock_ctx = desc.host_queue_lock_ctx,
            .lock_queue = desc.lock_queue,
            .unlock_queue = desc.unlock_queue,
        };
    }
};

pub const ExternalBufferEntry = struct {
    handle: u32,
    buffer: GpuBuffer,
    flags: u32,
    active: bool = true,
};

pub const CachedExternalKernel = struct {
    key_hash: [32]u8,
    kv: *KernelVersion,
};

/// Initialize a `VulkanGpuDevice` in borrowed/external mode over host-owned Vulkan 1.3 handles.
/// Creates ONLY tsfg-owned auxiliary Vulkan objects (`VkDescriptorSetLayout`, `VkDescriptorPool`,
/// `VkPipelineLayout`, `VkPipelineCache`, `VkCommandPool`) and NEVER touches process env vars,
/// `dlopen`, `vkCreateInstance`, `vkCreateDevice`, `vkDestroyDevice`, or `vkDestroyInstance`.
pub fn initExternal(
    allocator: std.mem.Allocator,
    opts: ExternalVulkanOptions,
) GpuError!VulkanGpuDevice {
    if (opts.vk_instance == null or
        opts.vk_physical_device == null or
        opts.vk_device == null or
        opts.vk_queue == null)
    {
        return error.InvalidExternalDesc;
    }
    if ((opts.lock_queue != null) != (opts.unlock_queue != null)) {
        return error.InvalidExternalDesc;
    }

    const vk_fns = try vk.loadExternalDeviceFns(
        opts.get_instance_proc_addr,
        opts.vk_instance,
        opts.vk_device,
    );

    var props: vk.VkPhysicalDeviceProperties = undefined;
    @memset(std.mem.asBytes(&props), 0);
    vk_fns.GetPhysicalDeviceProperties(opts.vk_physical_device, &props);
    if (!vk.isVulkan13OrNewer(props.apiVersion)) {
        return error.UnsupportedApiVersion;
    }

    var feats: vk.VkPhysicalDeviceFeatures = undefined;
    @memset(std.mem.asBytes(&feats), 0);
    vk_fns.GetPhysicalDeviceFeatures(opts.vk_physical_device, &feats);

    var mem_props: vk.VkPhysicalDeviceMemoryProperties = undefined;
    @memset(std.mem.asBytes(&mem_props), 0);
    vk_fns.GetPhysicalDeviceMemoryProperties(opts.vk_physical_device, &mem_props);

    var qf_count: u32 = 0;
    vk_fns.GetPhysicalDeviceQueueFamilyProperties(opts.vk_physical_device, &qf_count, null);
    if (qf_count == 0 or opts.queue_family_index >= qf_count) {
        return error.NoComputeQueue;
    }
    const clamped_count = @min(qf_count, 32);
    if (opts.queue_family_index >= clamped_count) {
        return error.NoComputeQueue;
    }
    var qfs: [32]vk.VkQueueFamilyProperties = undefined;
    var query_count: u32 = clamped_count;
    vk_fns.GetPhysicalDeviceQueueFamilyProperties(opts.vk_physical_device, &query_count, &qfs);
    if (opts.queue_family_index >= query_count) {
        return error.NoComputeQueue;
    }
    if ((qfs[opts.queue_family_index].queueFlags & vk.VK_QUEUE_COMPUTE_BIT) == 0) {
        return error.NoComputeQueue;
    }

    const n_bindings = @min(@max(opts.max_bindings, 3), MAX_KERNEL_BINDINGS);
    var self = VulkanGpuDevice{
        .allocator = allocator,
        .loader = null,
        .vk = vk_fns,
        .instance = opts.vk_instance,
        .physical = opts.vk_physical_device,
        .device = opts.vk_device,
        .queue = opts.vk_queue,
        .queue_family = opts.queue_family_index,
        .mem_props = mem_props,
        .device_name = props.deviceName,
        .device_type = props.deviceType,
        .vendor_id = props.vendorID,
        .device_id = props.deviceID,
        .driver_version = props.driverVersion,
        .used_fallback_icd = false,
        .api_version = props.apiVersion,
        .supports_f64 = feats.features[36] != 0,
        .max_bindings = n_bindings,
        .owns_loader = false,
        .owns_instance = false,
        .owns_device = false,
        .owns_queue = false,
        .owns_command_pool = true,
        .host_queue_lock_ctx = opts.host_queue_lock_ctx,
        .host_lock_queue = opts.lock_queue,
        .host_unlock_queue = opts.unlock_queue,
        .memory_budget_bytes = opts.memory_budget_bytes,
    };

    // On failure, destroy ONLY tsfg-created auxiliary objects — NEVER host VkDevice / VkInstance!
    errdefer {
        if (self.cmd_pool != 0) vk_fns.DestroyCommandPool(opts.vk_device, self.cmd_pool, null);
        if (self.pipe_cache != 0) vk_fns.DestroyPipelineCache(opts.vk_device, self.pipe_cache, null);
        if (self.pipe_layout != 0) vk_fns.DestroyPipelineLayout(opts.vk_device, self.pipe_layout, null);
        if (self.desc_pool != 0) vk_fns.DestroyDescriptorPool(opts.vk_device, self.desc_pool, null);
        if (self.desc_layout != 0) vk_fns.DestroyDescriptorSetLayout(opts.vk_device, self.desc_layout, null);
    }

    var bindings: [MAX_KERNEL_BINDINGS]vk.VkDescriptorSetLayoutBinding = undefined;
    for (0..n_bindings) |bi| {
        bindings[bi] = .{
            .binding = @intCast(bi),
            .descriptorType = vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
            .descriptorCount = 1,
            .stageFlags = vk.VK_SHADER_STAGE_COMPUTE_BIT,
        };
    }
    const dsl_ci = vk.VkDescriptorSetLayoutCreateInfo{
        .bindingCount = n_bindings,
        .pBindings = &bindings,
    };
    if (vk_fns.CreateDescriptorSetLayout(opts.vk_device, &dsl_ci, null, &self.desc_layout) != vk.VK_SUCCESS) {
        return error.VulkanCallFailed;
    }

    const pool_sizes = [_]vk.VkDescriptorPoolSize{
        .{ .type = vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = 1024 },
        .{ .type = vk.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .descriptorCount = 512 },
    };
    const dp_ci = vk.VkDescriptorPoolCreateInfo{
        .flags = vk.VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT,
        .maxSets = 256,
        .poolSizeCount = pool_sizes.len,
        .pPoolSizes = &pool_sizes,
    };
    if (vk_fns.CreateDescriptorPool(opts.vk_device, &dp_ci, null, &self.desc_pool) != vk.VK_SUCCESS) {
        return error.VulkanCallFailed;
    }

    const pc_range = [_]vk.VkPushConstantRange{.{
        .stageFlags = vk.VK_SHADER_STAGE_COMPUTE_BIT,
        .offset = 0,
        .size = MAX_PUSH_CONSTANT_BYTES,
    }};
    const pl_ci = vk.VkPipelineLayoutCreateInfo{
        .pSetLayouts = &self.desc_layout,
        .pushConstantRangeCount = 1,
        .pPushConstantRanges = &pc_range,
    };
    if (vk_fns.CreatePipelineLayout(opts.vk_device, &pl_ci, null, &self.pipe_layout) != vk.VK_SUCCESS) {
        return error.VulkanCallFailed;
    }

    const pc_ci = vk.VkPipelineCacheCreateInfo{};
    if (vk_fns.CreatePipelineCache(opts.vk_device, &pc_ci, null, &self.pipe_cache) != vk.VK_SUCCESS) {
        return error.VulkanCallFailed;
    }

    const cp_ci = vk.VkCommandPoolCreateInfo{ .queueFamilyIndex = opts.queue_family_index };
    if (vk_fns.CreateCommandPool(opts.vk_device, &cp_ci, null, &self.cmd_pool) != vk.VK_SUCCESS) {
        return error.VulkanCallFailed;
    }

    return self;
}

/// Wrap a host-owned `VkBuffer` handle (offset + byte length + access flags) into a zero-copy
/// `GpuBuffer` with `owns_buffer = false` and `memory = 0`.
pub fn wrapExternalBuffer(
    vk_buffer: vk.VkBuffer,
    offset_bytes: u64,
    size_bytes: u64,
    flags: u32,
) GpuError!GpuBuffer {
    if (vk_buffer == 0 or size_bytes == 0) return error.InvalidBufferRange;
    if ((flags & ~ALL_BUFFER_FLAGS) != 0) return error.InvalidExternalDesc;
    const is_uniform = (flags & BUFFER_FLAG_UNIFORM) != 0;
    if (is_uniform and (flags & BUFFER_FLAG_WRITE) != 0) return error.InvalidExternalDesc;
    _ = std.math.add(u64, offset_bytes, size_bytes) catch return error.InvalidBufferRange;
    if (size_bytes > std.math.maxInt(usize)) return error.InvalidBufferRange;

    const eff_flags = if (flags == 0) (BUFFER_FLAG_READ | BUFFER_FLAG_WRITE) else flags;
    const is_readonly = is_uniform or ((eff_flags & BUFFER_FLAG_WRITE) == 0);
    return .{
        .buffer = vk_buffer,
        .memory = 0,
        .byte_size = @intCast(size_bytes),
        .alloc_size = 0,
        .base_offset = offset_bytes,
        .is_device_local = false,
        .is_uniform = is_uniform,
        .is_readonly = is_readonly,
        .owns_buffer = false,
        .usage = if (is_uniform) vk.VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT else vk.VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
    };
}

pub fn importExternalBuffer(
    dev: *VulkanGpuDevice,
    vk_buffer: vk.VkBuffer,
    offset_bytes: u64,
    size_bytes: u64,
    flags: u32,
) GpuError!u32 {
    if (dev.device_lost) return error.DeviceLost;
    const wrapped = try wrapExternalBuffer(vk_buffer, offset_bytes, size_bytes, flags);
    const handle = dev.next_external_buffer_handle;
    if (handle == 0) return error.OutOfMemory;
    dev.next_external_buffer_handle = handle +% 1;
    if (dev.next_external_buffer_handle == 0) dev.next_external_buffer_handle = 1;

    dev.external_buffers.append(dev.allocator, .{
        .handle = handle,
        .buffer = wrapped,
        .flags = if (flags == 0) (BUFFER_FLAG_READ | BUFFER_FLAG_WRITE) else flags,
        .active = true,
    }) catch return error.OutOfMemory;
    return handle;
}

pub fn getExternalBuffer(dev: *const VulkanGpuDevice, handle: u32) GpuError!GpuBuffer {
    if (handle == 0) return error.InvalidBufferHandle;
    for (dev.external_buffers.items) |entry| {
        if (entry.active and entry.handle == handle) return entry.buffer;
    }
    return error.InvalidBufferHandle;
}

/// Release tsfg's borrowed tracking slot for `handle` WITHOUT destroying host `VkBuffer` or `VkDeviceMemory`.
pub fn releaseExternalBuffer(dev: *VulkanGpuDevice, handle: u32) GpuError!void {
    if (handle == 0) return error.InvalidBufferHandle;
    for (dev.external_buffers.items, 0..) |entry, idx| {
        if (entry.active and entry.handle == handle) {
            _ = dev.external_buffers.swapRemove(idx);
            return;
        }
    }
    return error.InvalidBufferHandle;
}

pub fn makeBoundExternalBuffer(
    dev: *const VulkanGpuDevice,
    binding: u32,
    handle: u32,
    rel_offset: u64,
    range: u64,
) GpuError!BoundBuffer {
    const gb = try getExternalBuffer(dev, handle);
    if (rel_offset >= gb.byte_size) return error.InvalidBufferRange;
    const eff_range = if (range == 0) @as(u64, gb.byte_size) - rel_offset else range;
    if (eff_range == 0) return error.InvalidBufferRange;
    const end = std.math.add(u64, rel_offset, eff_range) catch return error.InvalidBufferRange;
    if (end > gb.byte_size) return error.InvalidBufferRange;
    return BoundBuffer.fromExternal(binding, gb, rel_offset, eff_range);
}

fn computeKernelCacheKey(spv_bytes: []const u8, spec: KernelLayoutSpec) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(spv_bytes);
    var hdr_buf: [20]u8 = undefined;
    std.mem.writeInt(u32, hdr_buf[0..4], @intCast(spec.bindings.len), .little);
    std.mem.writeInt(u32, hdr_buf[4..8], spec.push_constant_bytes, .little);
    std.mem.writeInt(u32, hdr_buf[8..12], spec.workgroup_size[0], .little);
    std.mem.writeInt(u32, hdr_buf[12..16], spec.workgroup_size[1], .little);
    std.mem.writeInt(u32, hdr_buf[16..20], spec.workgroup_size[2], .little);
    hasher.update(&hdr_buf);
    for (spec.bindings) |b| {
        var bbuf: [5]u8 = undefined;
        std.mem.writeInt(u32, bbuf[0..4], b.binding, .little);
        bbuf[4] = @intFromEnum(b.kind);
        hasher.update(&bbuf);
    }
    if (spec.entry_point) |ep| {
        hasher.update(ep);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

/// Compile or retrieve a cached external compute kernel so pipelines recorded into host
/// `VkCommandBuffer`s stay valid across host queue submission until `deinit()`.
pub fn getOrCompileExternalKernel(
    dev: *VulkanGpuDevice,
    spv_bytes: []const u8,
    spec: KernelLayoutSpec,
) GpuError!*KernelVersion {
    const key = computeKernelCacheKey(spv_bytes, spec);
    for (dev.recorded_kernels.items) |entry| {
        if (std.mem.eql(u8, &entry.key_hash, &key)) return entry.kv;
    }
    const kv = try dev.compileKernelVersion(dev.recorded_kernels.items.len + 1, spv_bytes, spec);
    errdefer pipeline_mod.destroyKernelVersion(dev, kv);
    dev.recorded_kernels.append(dev.allocator, .{ .key_hash = key, .kv = kv }) catch return error.OutOfMemory;
    return kv;
}

/// Inspect SPIR-V `OpDecorate` + `OpMemberDecorate` + `OpTypePointer` + `OpTypeStruct` metadata
/// (with dynamic table growth, zero 64-variable truncation) to reject binding a readonly external
/// buffer to any writable StorageBuffer shader variable.
fn validateSpirvBindingAccess(
    allocator: std.mem.Allocator,
    spv_bytes: []const u8,
    bound_buffers: []const BoundBuffer,
) GpuError!void {
    const total_words = spv_bytes.len / 4;
    if (total_words < 5) return error.InvalidSpirv;

    const VarInfo = struct {
        ptr_type_id: u32 = 0,
        binding: ?u32 = null,
        non_writable: bool = false,
        is_storage: bool = false,
    };
    const StructInfo = struct {
        member_count: u32 = 0,
        struct_non_writable: bool = false,
        non_writable_members: std.AutoHashMapUnmanaged(u32, void) = .empty,
    };

    var vars: std.AutoHashMapUnmanaged(u32, VarInfo) = .empty;
    defer vars.deinit(allocator);
    var ptr_pointee: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer ptr_pointee.deinit(allocator);
    var structs: std.AutoHashMapUnmanaged(u32, StructInfo) = .empty;
    defer {
        var sit = structs.valueIterator();
        while (sit.next()) |si| si.non_writable_members.deinit(allocator);
        structs.deinit(allocator);
    }

    var pos: usize = 5;
    while (pos < total_words) {
        const first = std.mem.readInt(u32, spv_bytes[pos * 4 ..][0..4], .little);
        const wc: usize = first >> 16;
        const op: u16 = @truncate(first & 0xffff);
        if (wc == 0 or pos + wc > total_words) return error.InvalidSpirv;

        if (op == 30 and wc >= 2) {
            // OpTypeStruct %struct_id %member0 ...
            const struct_id = std.mem.readInt(u32, spv_bytes[(pos + 1) * 4 ..][0..4], .little);
            const gop = structs.getOrPut(allocator, struct_id) catch return error.OutOfMemory;
            if (!gop.found_existing) gop.value_ptr.* = .{};
            gop.value_ptr.member_count = @intCast(wc - 2);
        } else if (op == 32 and wc >= 4) {
            // OpTypePointer %ptr_ty StorageClass %pointee_ty
            const ptr_id = std.mem.readInt(u32, spv_bytes[(pos + 1) * 4 ..][0..4], .little);
            const pointee_id = std.mem.readInt(u32, spv_bytes[(pos + 3) * 4 ..][0..4], .little);
            ptr_pointee.put(allocator, ptr_id, pointee_id) catch return error.OutOfMemory;
        } else if (op == 59 and wc >= 4) {
            // OpVariable %ptr_ty %var_id StorageClass
            const res_ty = std.mem.readInt(u32, spv_bytes[(pos + 1) * 4 ..][0..4], .little);
            const var_id = std.mem.readInt(u32, spv_bytes[(pos + 2) * 4 ..][0..4], .little);
            const sc = std.mem.readInt(u32, spv_bytes[(pos + 3) * 4 ..][0..4], .little);
            if (sc == 12) { // StorageClass::StorageBuffer
                const gop = vars.getOrPut(allocator, var_id) catch return error.OutOfMemory;
                if (!gop.found_existing) gop.value_ptr.* = .{};
                gop.value_ptr.is_storage = true;
                gop.value_ptr.ptr_type_id = res_ty;
            }
        } else if (op == 71 and wc >= 3) {
            // OpDecorate %target Decoration [literal...]
            const target = std.mem.readInt(u32, spv_bytes[(pos + 1) * 4 ..][0..4], .little);
            const deco = std.mem.readInt(u32, spv_bytes[(pos + 2) * 4 ..][0..4], .little);
            if (deco == 33 and wc >= 4) { // Binding
                const b_idx = std.mem.readInt(u32, spv_bytes[(pos + 3) * 4 ..][0..4], .little);
                const gop = vars.getOrPut(allocator, target) catch return error.OutOfMemory;
                if (!gop.found_existing) gop.value_ptr.* = .{};
                gop.value_ptr.binding = b_idx;
            } else if (deco == 24) { // NonWritable
                const gop = vars.getOrPut(allocator, target) catch return error.OutOfMemory;
                if (!gop.found_existing) gop.value_ptr.* = .{};
                gop.value_ptr.non_writable = true;
                const sgop = structs.getOrPut(allocator, target) catch return error.OutOfMemory;
                if (!sgop.found_existing) sgop.value_ptr.* = .{};
                sgop.value_ptr.struct_non_writable = true;
            }
        } else if (op == 72 and wc >= 4) {
            // OpMemberDecorate %struct_id member_idx Decoration
            const struct_id = std.mem.readInt(u32, spv_bytes[(pos + 1) * 4 ..][0..4], .little);
            const member_idx = std.mem.readInt(u32, spv_bytes[(pos + 2) * 4 ..][0..4], .little);
            const deco = std.mem.readInt(u32, spv_bytes[(pos + 3) * 4 ..][0..4], .little);
            if (deco == 24) { // NonWritable
                const sgop = structs.getOrPut(allocator, struct_id) catch return error.OutOfMemory;
                if (!sgop.found_existing) sgop.value_ptr.* = .{};
                sgop.value_ptr.non_writable_members.put(allocator, member_idx, {}) catch return error.OutOfMemory;
            }
        }
        pos += wc;
    }

    var vit = vars.valueIterator();
    while (vit.next()) |v| {
        if (!v.is_storage) continue;
        var is_non_writable = v.non_writable;
        if (!is_non_writable and v.ptr_type_id != 0) {
            if (ptr_pointee.get(v.ptr_type_id)) |pointee_id| {
                if (structs.get(pointee_id)) |st| {
                    if (st.struct_non_writable) {
                        is_non_writable = true;
                    } else if (st.member_count > 0) {
                        var all_ro = true;
                        var m: u32 = 0;
                        while (m < st.member_count) : (m += 1) {
                            if (!st.non_writable_members.contains(m)) {
                                all_ro = false;
                                break;
                            }
                        }
                        if (all_ro) is_non_writable = true;
                    }
                }
            }
        }
        if (is_non_writable) continue;
        const b_idx = v.binding orelse continue;
        for (bound_buffers) |bb| {
            if (bb.binding == b_idx and bb.buffer.is_readonly) {
                return error.ExternalBufferReadOnly;
            }
        }
    }
}

/// Record compute dispatch commands directly into a host-owned, already-begun `VkCommandBuffer`.
/// Does NOT call `vkBeginCommandBuffer`, `vkEndCommandBuffer`, `vkQueueSubmit`, or `vkWaitForFences`.
/// The allocated `VkDescriptorSet` is tracked on `dev.recorded_dsets` until `reclaimRecordedResources` or `deinit`.
pub fn recordComputeIntoCommandBuffer(
    dev: *VulkanGpuDevice,
    host_cmd: vk.VkCommandBuffer,
    kv: *KernelVersion,
    bound_buffers: []const BoundBuffer,
    groups: [3]u32,
    push_constants: []const u8,
) GpuError!void {
    if (dev.device_lost) return error.DeviceLost;
    if (host_cmd == null) return error.InvalidExternalDesc;
    if (bound_buffers.len == 0 or bound_buffers.len > MAX_KERNEL_BINDINGS) return error.InvalidBufferRange;
    if (groups[0] == 0 or groups[1] == 0 or groups[2] == 0) return error.InvalidLayout;
    if (push_constants.len > kv.push_constant_bytes or (push_constants.len % 4) != 0) return error.InvalidBufferRange;

    const target_dsl = if (kv.owned_desc_layout != 0) kv.owned_desc_layout else dev.desc_layout;
    const target_pl = if (kv.owned_pipe_layout != 0) kv.owned_pipe_layout else dev.pipe_layout;

    var buf_infos: [MAX_KERNEL_BINDINGS]vk.VkDescriptorBufferInfo = undefined;
    var desc_types: [MAX_KERNEL_BINDINGS]u32 = undefined;
    for (bound_buffers, 0..) |bb, i| {
        if (bb.buffer.buffer == 0 or bb.offset >= bb.buffer.byte_size) return error.InvalidBufferRange;
        const effective_range = if (bb.range == 0) @as(u64, bb.buffer.byte_size) - bb.offset else bb.range;
        const end_off = std.math.add(u64, bb.offset, effective_range) catch return error.InvalidBufferRange;
        if (effective_range == 0 or end_off > bb.buffer.byte_size) return error.InvalidBufferRange;

        var desc_type: u32 = if (bb.buffer.is_uniform) vk.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER else vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
        if (kv.bindings.len > 0) {
            var matched: ?DescriptorKind = null;
            for (kv.bindings) |kb| {
                if (kb.binding == bb.binding) {
                    matched = kb.kind;
                    break;
                }
            }
            const kind = matched orelse return error.InvalidLayout;
            if (kind == .uniform and !bb.buffer.is_uniform) return error.InvalidLayout;
            if (kind != .uniform and bb.buffer.is_uniform) return error.InvalidLayout;
            if (kind == .storage_readwrite and bb.buffer.is_readonly) return error.ExternalBufferReadOnly;
            desc_type = kind.vkDescriptorType();
        } else {
            if (bb.binding >= dev.max_bindings or bb.buffer.is_uniform) return error.InvalidLayout;
        }
        buf_infos[i] = .{
            .buffer = bb.buffer.buffer,
            .offset = bb.effectiveVkOffset(),
            .range = effective_range,
        };
        desc_types[i] = desc_type;
    }

    var dset: vk.VkDescriptorSet = 0;
    const ds_ai = vk.VkDescriptorSetAllocateInfo{
        .descriptorPool = dev.desc_pool,
        .pSetLayouts = &target_dsl,
    };
    if (dev.vk.AllocateDescriptorSets(dev.device, &ds_ai, &dset) != vk.VK_SUCCESS) {
        return error.VulkanCallFailed;
    }
    errdefer _ = dev.vk.FreeDescriptorSets(dev.device, dev.desc_pool, 1, &dset);

    dev.recorded_dsets.append(dev.allocator, dset) catch return error.OutOfMemory;

    var writes: [MAX_KERNEL_BINDINGS]vk.VkWriteDescriptorSet = undefined;
    for (bound_buffers, 0..) |bb, i| {
        writes[i] = .{
            .dstSet = dset,
            .dstBinding = bb.binding,
            .descriptorType = desc_types[i],
            .pBufferInfo = &buf_infos[i],
        };
    }
    dev.vk.UpdateDescriptorSets(dev.device, @intCast(bound_buffers.len), &writes, 0, null);

    dev.vk.CmdBindPipeline(host_cmd, vk.VK_PIPELINE_BIND_POINT_COMPUTE, kv.pipeline);
    dev.vk.CmdBindDescriptorSets(host_cmd, vk.VK_PIPELINE_BIND_POINT_COMPUTE, target_pl, 0, 1, &dset, 0, null);
    if (push_constants.len > 0) {
        dev.vk.CmdPushConstants(
            host_cmd,
            target_pl,
            vk.VK_SHADER_STAGE_COMPUTE_BIT,
            0,
            @intCast(push_constants.len),
            push_constants.ptr,
        );
    }
    dev.vk.CmdDispatch(host_cmd, groups[0], groups[1], groups[2]);
}

/// C-ABI compute execution entrypoint over imported external `VkBuffer` handles.
/// Submits on the borrowed `VkQueue` (honoring `lock_queue`/`unlock_queue`) when
/// `desc.host_command_buffer == null`, or records directly into `desc.host_command_buffer` otherwise.
pub fn dispatchExternalCompute(
    dev: *VulkanGpuDevice,
    desc: *const host_types.TsfgGpuComputeDispatchDesc,
) GpuError!void {
    if (dev.device_lost) return error.DeviceLost;
    if (desc.struct_size != @sizeOf(host_types.TsfgGpuComputeDispatchDesc)) {
        return error.InvalidExternalDesc;
    }
    const spv_ptr = desc.spirv_bytes orelse return error.InvalidSpirv;
    if (desc.spirv_len < 20) return error.InvalidSpirv;
    const spv_bytes = spv_ptr[0..desc.spirv_len];

    if (desc.binding_count == 0 or desc.binding_count > MAX_KERNEL_BINDINGS) return error.InvalidBufferRange;
    const c_bindings = desc.bindings orelse return error.InvalidBufferRange;
    if (desc.group_count_x == 0 or desc.group_count_y == 0 or desc.group_count_z == 0) return error.InvalidLayout;
    if (desc.push_constant_bytes > MAX_PUSH_CONSTANT_BYTES or (desc.push_constant_bytes % 4) != 0) {
        return error.InvalidBufferRange;
    }
    const push_slice: []const u8 = if (desc.push_constant_bytes > 0) blk: {
        const p = desc.push_constants orelse return error.InvalidBufferRange;
        break :blk @as([*]const u8, @ptrCast(p))[0..desc.push_constant_bytes];
    } else &.{};

    var bound_bufs: [MAX_KERNEL_BINDINGS]BoundBuffer = undefined;
    var layout_bindings: [MAX_KERNEL_BINDINGS]BindingDesc = undefined;
    for (0..desc.binding_count) |i| {
        const cb = c_bindings[i];
        const bb = try makeBoundExternalBuffer(dev, cb.binding, cb.buffer_handle, cb.offset_bytes, cb.range_bytes);
        bound_bufs[i] = bb;
        layout_bindings[i] = .{
            .binding = cb.binding,
            .kind = if (bb.buffer.is_uniform)
                .uniform
            else if (bb.buffer.is_readonly)
                .storage_readonly
            else
                .storage_readwrite,
        };
    }

    const spv_info = try types.validateAndInspectSpirv(spv_bytes);
    try validateSpirvBindingAccess(dev.allocator, spv_bytes, bound_bufs[0..desc.binding_count]);

    const entry_slice: ?[]const u8 = if (desc.entry_point) |ep_z| std.mem.span(ep_z) else null;
    const layout = KernelLayoutSpec{
        .bindings = layout_bindings[0..desc.binding_count],
        .push_constant_bytes = desc.push_constant_bytes,
        .entry_point = entry_slice,
        .workgroup_size = spv_info.workgroup_size,
    };

    const kv = try getOrCompileExternalKernel(dev, spv_bytes, layout);
    const groups = [3]u32{ desc.group_count_x, desc.group_count_y, desc.group_count_z };

    if (desc.host_command_buffer) |host_cmd| {
        try recordComputeIntoCommandBuffer(dev, host_cmd, kv, bound_bufs[0..desc.binding_count], groups, push_slice);
    } else {
        var in_flight = try dev.dispatchKernelVersion(kv, bound_bufs[0..desc.binding_count], groups, push_slice);
        try dev.waitAndComplete(&in_flight);
    }
}

/// Reclaim descriptor sets previously allocated for host-command-buffer recordings after the host
/// has waited on its own GPU fences. Keeps compiled pipelines warm in `dev.recorded_kernels`.
pub fn reclaimRecordedResources(dev: *VulkanGpuDevice) void {
    if (dev.device != null and dev.desc_pool != 0 and !(dev.device_lost and dev.in_flight_internal_submits > 0)) {
        for (dev.recorded_dsets.items) |*dset| {
            if (dset.* != 0) {
                _ = dev.vk.FreeDescriptorSets(dev.device, dev.desc_pool, 1, dset);
            }
        }
    }
    dev.recorded_dsets.clearRetainingCapacity();
}

/// Clean up all tsfg-side external tracking tables, recorded descriptor sets, and cached pipelines
/// during detach/deinit WITHOUT ever calling `vkDestroyBuffer` or `vkFreeMemory` on host buffers.
pub fn releaseAllExternalResources(dev: *VulkanGpuDevice) void {
    reclaimRecordedResources(dev);
    dev.recorded_dsets.deinit(dev.allocator);
    dev.recorded_dsets = .empty;

    for (dev.recorded_kernels.items) |entry| {
        pipeline_mod.destroyKernelVersion(dev, entry.kv);
    }
    dev.recorded_kernels.deinit(dev.allocator);
    dev.recorded_kernels = .empty;

    // Host owns all imported VkBuffer handles: drop tracking entries ONLY.
    dev.external_buffers.deinit(dev.allocator);
    dev.external_buffers = .empty;
}

// ============================================================================
// W5 Multi-Vendor Physical GPU & Lavapipe Conformance Certification Report
// ============================================================================

pub fn vendorNameFromId(vendor_id: u32, device_name: []const u8) []const u8 {
    if (std.mem.indexOf(u8, device_name, "llvmpipe") != null or
        std.mem.indexOf(u8, device_name, "Lavapipe") != null)
    {
        return "Mesa/Lavapipe";
    }
    return switch (vendor_id) {
        0x10DE => "NVIDIA",
        0x1002 => "AMD",
        0x8086 => "Intel",
        0x106B => "Apple",
        0x13B5 => "ARM",
        0x5143 => "Qualcomm",
        0x10005 => "Mesa/Lavapipe",
        else => "Unknown",
    };
}

pub fn deviceTypeName(device_type: u32) []const u8 {
    return switch (device_type) {
        vk.VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU => "discrete_gpu",
        vk.VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU => "integrated_gpu",
        vk.VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU => "virtual_gpu",
        vk.VK_PHYSICAL_DEVICE_TYPE_CPU => "cpu_software",
        else => "other",
    };
}

pub const GpuConformanceReport = struct {
    device_name: []const u8,
    vendor_name: []const u8,
    device_type: []const u8,
    vendor_id: u32,
    device_id: u32,
    api_major: u32,
    api_minor: u32,
    api_patch: u32,
    driver_version: u32,
    borrowed_mode: bool,
    supports_f64: bool,
    workgroup_shared_alignment_ok: bool,
    workgroup_barrier_visibility_ok: bool,
    atomic_add_reduction_ok: bool,
    external_buffer_zero_copy_ok: bool,

    pub fn fromDevice(dev: *const VulkanGpuDevice) GpuConformanceReport {
        const dname = std.mem.sliceTo(&dev.device_name, 0);
        return .{
            .device_name = dname,
            .vendor_name = vendorNameFromId(dev.vendor_id, dname),
            .device_type = deviceTypeName(dev.device_type),
            .vendor_id = dev.vendor_id,
            .device_id = dev.device_id,
            .api_major = vk.vkApiVersionMajor(dev.api_version),
            .api_minor = vk.vkApiVersionMinor(dev.api_version),
            .api_patch = vk.vkApiVersionPatch(dev.api_version),
            .driver_version = dev.driver_version,
            .borrowed_mode = !dev.owns_device,
            .supports_f64 = dev.supports_f64,
            .workgroup_shared_alignment_ok = false,
            .workgroup_barrier_visibility_ok = false,
            .atomic_add_reduction_ok = false,
            .external_buffer_zero_copy_ok = false,
        };
    }

    pub fn allPassed(self: GpuConformanceReport) bool {
        return self.workgroup_shared_alignment_ok and
            self.workgroup_barrier_visibility_ok and
            self.atomic_add_reduction_ok and
            self.external_buffer_zero_copy_ok;
    }

    pub fn toJsonAlloc(self: GpuConformanceReport, allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(
            allocator,
            "{{\"suite\":\"w5-vulkan-1.3-conformance\",\"vendor\":\"{s}\",\"deviceName\":\"{s}\"," ++
                "\"deviceType\":\"{s}\",\"vendorId\":{d},\"deviceId\":{d},\"apiVersion\":\"{d}.{d}.{d}\"," ++
                "\"driverVersion\":{d},\"borrowedMode\":{},\"supportsF64\":{},\"gates\":{{" ++
                "\"workgroupSharedAlignment\":{},\"workgroupBarrierVisibility\":{}," ++
                "\"atomicAddReduction\":{},\"externalBufferZeroCopy\":{}}},\"passed\":{}}}",
            .{
                self.vendor_name,
                self.device_name,
                self.device_type,
                self.vendor_id,
                self.device_id,
                self.api_major,
                self.api_minor,
                self.api_patch,
                self.driver_version,
                self.borrowed_mode,
                self.supports_f64,
                self.workgroup_shared_alignment_ok,
                self.workgroup_barrier_visibility_ok,
                self.atomic_add_reduction_ok,
                self.external_buffer_zero_copy_ok,
                self.allPassed(),
            },
        );
    }
};
