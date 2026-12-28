// SPDX-License-Identifier: MIT
//! Vulkan 1.3 Compute Device (`VulkanGpuDevice`): lifecycle, memory budget, buffer transfers, and dispatch.
const std = @import("std");
const platform = @import("../tsfg-platform.zig");
const vk = @import("vk-loader.zig");
const types = @import("types.zig");
const pipeline_mod = @import("pipeline.zig");
const shared_atomics = @import("shared-atomics.zig");
const ext_dev = @import("external-device.zig");
const host_types = @import("../core/host-types.zig");
const profiler = @import("../tsfg-profiler.zig");

const GpuError = types.GpuError;
const DescriptorKind = types.DescriptorKind;
const KernelLayoutSpec = types.KernelLayoutSpec;
const GpuBuffer = types.GpuBuffer;
const BoundBuffer = types.BoundBuffer;
const DeviceInitOptions = types.DeviceInitOptions;
const KernelVersion = types.KernelVersion;
const InFlightDispatch = types.InFlightDispatch;
const MAX_KERNEL_BINDINGS = types.MAX_KERNEL_BINDINGS;
const MAX_PUSH_CONSTANT_BYTES = types.MAX_PUSH_CONSTANT_BYTES;

pub const VulkanGpuDevice = struct {
    allocator: std.mem.Allocator,
    loader: ?vk.HMODULE = null,
    vk: vk.VkFns,
    instance: vk.VkInstance = null,
    physical: vk.VkPhysicalDevice = null,
    device: vk.VkDevice = null,
    queue: vk.VkQueue = null,
    queue_family: u32 = 0,
    mem_props: vk.VkPhysicalDeviceMemoryProperties = undefined,
    device_name: [256]u8 = @splat(0),
    device_type: u32 = 0,
    vendor_id: u32 = 0,
    device_id: u32 = 0,
    driver_version: u32 = 0,
    used_fallback_icd: bool = false,
    api_version: u32 = 0,
    supports_f64: bool = false,
    device_lost: bool = false,
    max_bindings: u32 = 8,

    // Explicit ownership flags (all false except owns_command_pool in external/borrowed mode)
    owns_loader: bool = true,
    owns_instance: bool = true,
    owns_device: bool = true,
    owns_queue: bool = true,
    owns_command_pool: bool = true,

    // Optional host VkQueue serialization hooks (borrowed mode)
    host_queue_lock_ctx: ?*anyopaque = null,
    host_lock_queue: ?ext_dev.QueueLockFn = null,
    host_unlock_queue: ?ext_dev.QueueLockFn = null,
    in_flight_internal_submits: u32 = 0,

    desc_layout: vk.VkDescriptorSetLayout = 0,
    desc_pool: vk.VkDescriptorPool = 0,
    pipe_layout: vk.VkPipelineLayout = 0,
    pipe_cache: vk.VkPipelineCache = 0,
    cmd_pool: vk.VkCommandPool = 0,

    // Strict OOM memory budget
    memory_budget_bytes: usize,
    memory_used_bytes: usize = 0,

    // Default hot-reloadable kernel cell state (backward-compatible API)
    current_kernel: ?*KernelVersion = null,
    retired_kernels: std.ArrayList(*KernelVersion) = .empty,
    reclaimed_kernels: u64 = 0,
    deferred_reclaims: u64 = 0,
    corrupt_cache_rejected: bool = false,

    // Borrowed-mode external VkBuffer handle table & recorded host-cmd resources
    external_buffers: std.ArrayList(ext_dev.ExternalBufferEntry) = .empty,
    next_external_buffer_handle: u32 = 1,
    recorded_kernels: std.ArrayList(ext_dev.CachedExternalKernel) = .empty,
    recorded_dsets: std.ArrayList(vk.VkDescriptorSet) = .empty,
    trace_recorder: ?*profiler.TraceRecorder = null,

    pub fn init(
        allocator: std.mem.Allocator,
        loader_path: []const u8,
        icd_json_path: []const u8,
        memory_budget_bytes: usize,
    ) GpuError!VulkanGpuDevice {
        return initWithOptions(allocator, .{
            .loader_path = loader_path,
            .fallback_icd_path = icd_json_path,
            .memory_budget_bytes = memory_budget_bytes,
            .prefer_software = icd_json_path.len > 0,
        });
    }

    pub fn initExternal(
        allocator: std.mem.Allocator,
        opts: ext_dev.ExternalVulkanOptions,
    ) GpuError!VulkanGpuDevice {
        return ext_dev.initExternal(allocator, opts);
    }

    pub fn isExternalBorrowed(self: *const VulkanGpuDevice) bool {
        return !self.owns_device;
    }

    pub fn submitToQueue(self: *VulkanGpuDevice, submit_info: *const vk.VkSubmitInfo, fence: vk.VkFence) vk.VkResult {
        if (self.host_lock_queue) |lock_fn| lock_fn(self.host_queue_lock_ctx);
        defer if (self.host_unlock_queue) |unlock_fn| unlock_fn(self.host_queue_lock_ctx);
        return self.vk.QueueSubmit(self.queue, 1, submit_info, fence);
    }

    pub fn initWithOptions(
        allocator: std.mem.Allocator,
        opts: DeviceInitOptions,
    ) GpuError!VulkanGpuDevice {
        var used_fallback = false;
        if (opts.prefer_software and opts.fallback_icd_path.len > 0) {
            platform.setEnv(allocator, "VK_ICD_FILENAMES", opts.fallback_icd_path);
            used_fallback = true;
        }

        const loader = platform.openLibrary(allocator, opts.loader_path) orelse return error.LoaderMissing;
        errdefer platform.closeLibrary(loader);

        const gipa_raw = platform.lookupSymbol(loader, "vkGetInstanceProcAddr") orelse return error.SymbolMissing;
        const gipa: vk.GetInstanceProcAddrFn = @ptrCast(@alignCast(gipa_raw));

        const create_inst = try vk.loadInstFn(vk.CreateInstanceFn, gipa, null, "vkCreateInstance");
        const app_info = vk.VkApplicationInfo{};
        const inst_ci = vk.VkInstanceCreateInfo{ .pApplicationInfo = &app_info };
        var instance: vk.VkInstance = null;
        if (create_inst(&inst_ci, null, &instance) != vk.VK_SUCCESS or instance == null) {
            if (!used_fallback and opts.fallback_icd_path.len > 0) {
                platform.setEnv(allocator, "VK_ICD_FILENAMES", opts.fallback_icd_path);
                used_fallback = true;
                if (create_inst(&inst_ci, null, &instance) != vk.VK_SUCCESS or instance == null) return error.VulkanCallFailed;
            } else {
                return error.VulkanCallFailed;
            }
        }
        var destroy_inst = try vk.loadInstFn(vk.DestroyInstanceFn, gipa, instance, "vkDestroyInstance");
        errdefer destroy_inst(instance, null);

        var enum_phys = try vk.loadInstFn(vk.EnumeratePhysicalDevicesFn, gipa, instance, "vkEnumeratePhysicalDevices");
        var dev_count: u32 = 0;
        var enum_ok = (enum_phys(instance, &dev_count, null) == vk.VK_SUCCESS and dev_count > 0);
        if (!enum_ok and !used_fallback and opts.fallback_icd_path.len > 0) {
            destroy_inst(instance, null);
            instance = null;
            platform.setEnv(allocator, "VK_ICD_FILENAMES", opts.fallback_icd_path);
            used_fallback = true;
            if (create_inst(&inst_ci, null, &instance) != vk.VK_SUCCESS or instance == null) return error.NoVulkanDevice;
            destroy_inst = try vk.loadInstFn(vk.DestroyInstanceFn, gipa, instance, "vkDestroyInstance");
            enum_phys = try vk.loadInstFn(vk.EnumeratePhysicalDevicesFn, gipa, instance, "vkEnumeratePhysicalDevices");
            dev_count = 0;
            enum_ok = (enum_phys(instance, &dev_count, null) == vk.VK_SUCCESS and dev_count > 0);
        }
        if (!enum_ok) return error.NoVulkanDevice;

        const get_props = try vk.loadInstFn(@TypeOf(@as(vk.VkFns, undefined).GetPhysicalDeviceProperties), gipa, instance, "vkGetPhysicalDeviceProperties");
        const get_feats = try vk.loadInstFn(@TypeOf(@as(vk.VkFns, undefined).GetPhysicalDeviceFeatures), gipa, instance, "vkGetPhysicalDeviceFeatures");
        const get_mem = try vk.loadInstFn(@TypeOf(@as(vk.VkFns, undefined).GetPhysicalDeviceMemoryProperties), gipa, instance, "vkGetPhysicalDeviceMemoryProperties");
        const get_qf = try vk.loadInstFn(@TypeOf(@as(vk.VkFns, undefined).GetPhysicalDeviceQueueFamilyProperties), gipa, instance, "vkGetPhysicalDeviceQueueFamilyProperties");
        const create_dev = try vk.loadInstFn(vk.CreateDeviceFn, gipa, instance, "vkCreateDevice");
        const gdpa = try vk.loadInstFn(@TypeOf(@as(vk.VkFns, undefined).GetDeviceProcAddr), gipa, instance, "vkGetDeviceProcAddr");

        var phys_list: [16]vk.VkPhysicalDevice = undefined;
        dev_count = @min(dev_count, 16);
        if (enum_phys(instance, &dev_count, &phys_list) != vk.VK_SUCCESS or dev_count == 0) return error.NoVulkanDevice;

        var physical = phys_list[0];
        var best_score: u32 = 0;
        var props: vk.VkPhysicalDeviceProperties = undefined;
        for (phys_list[0..dev_count]) |p| {
            get_props(p, &props);
            const name_slice = std.mem.sliceTo(&props.deviceName, 0);
            var score = vk.rankPhysicalDeviceType(props.deviceType);
            if (opts.prefer_software and std.mem.indexOf(u8, name_slice, "llvmpipe") != null) {
                score = 1000;
            }
            if (score > best_score) {
                best_score = score;
                physical = p;
            }
        }
        get_props(physical, &props);
        var feats: vk.VkPhysicalDeviceFeatures = undefined;
        get_feats(physical, &feats);
        var mem_props: vk.VkPhysicalDeviceMemoryProperties = undefined;
        get_mem(physical, &mem_props);

        var qf_count: u32 = 0;
        get_qf(physical, &qf_count, null);
        var qfs: [16]vk.VkQueueFamilyProperties = undefined;
        qf_count = @min(qf_count, 16);
        get_qf(physical, &qf_count, &qfs);
        var qf_idx: ?u32 = null;
        for (qfs[0..qf_count], 0..) |qf, idx| {
            if ((qf.queueFlags & vk.VK_QUEUE_COMPUTE_BIT) != 0) {
                qf_idx = @intCast(idx);
                break;
            }
        }
        const compute_qf = qf_idx orelse return error.NoComputeQueue;

        var enabled_feats = vk.VkPhysicalDeviceFeatures{ .features = @as([55]vk.VkBool32, @splat(0)) };
        if (feats.features[36] != 0) {
            enabled_feats.features[36] = 1; // shaderFloat64
        }

        const prio: f32 = 1.0;
        const qci = vk.VkDeviceQueueCreateInfo{ .queueFamilyIndex = compute_qf, .pQueuePriorities = &prio };
        const dci = vk.VkDeviceCreateInfo{
            .pQueueCreateInfos = &qci,
            .pEnabledFeatures = &enabled_feats,
        };
        var device: vk.VkDevice = null;
        if (create_dev(physical, &dci, null, &device) != vk.VK_SUCCESS or device == null) {
            return error.VulkanCallFailed;
        }
        errdefer {
            if (gdpa(device, "vkDestroyDevice")) |raw_destroy| {
                const destroy_dev: vk.DestroyDeviceFn = @ptrCast(@alignCast(raw_destroy));
                destroy_dev(device, null);
            }
        }

        const vk_fns = try vk.loadDeviceFns(
            gipa,
            gdpa,
            create_inst,
            destroy_inst,
            enum_phys,
            get_props,
            get_feats,
            get_mem,
            get_qf,
            create_dev,
            device,
        );

        const n_bindings = @min(@max(opts.max_bindings, 3), MAX_KERNEL_BINDINGS);
        var self = VulkanGpuDevice{
            .allocator = allocator,
            .loader = loader,
            .vk = vk_fns,
            .instance = instance,
            .physical = physical,
            .device = device,
            .queue_family = compute_qf,
            .mem_props = mem_props,
            .device_name = props.deviceName,
            .device_type = props.deviceType,
            .vendor_id = props.vendorID,
            .device_id = props.deviceID,
            .driver_version = props.driverVersion,
            .used_fallback_icd = used_fallback,
            .api_version = props.apiVersion,
            .supports_f64 = feats.features[36] != 0,
            .max_bindings = n_bindings,
            .memory_budget_bytes = opts.memory_budget_bytes,
        };
        errdefer {
            if (self.cmd_pool != 0) vk_fns.DestroyCommandPool(device, self.cmd_pool, null);
            if (self.pipe_cache != 0) vk_fns.DestroyPipelineCache(device, self.pipe_cache, null);
            if (self.pipe_layout != 0) vk_fns.DestroyPipelineLayout(device, self.pipe_layout, null);
            if (self.desc_pool != 0) vk_fns.DestroyDescriptorPool(device, self.desc_pool, null);
            if (self.desc_layout != 0) vk_fns.DestroyDescriptorSetLayout(device, self.desc_layout, null);
        }
        vk_fns.GetDeviceQueue.?(device, compute_qf, 0, &self.queue);

        var bindings: [MAX_KERNEL_BINDINGS]vk.VkDescriptorSetLayoutBinding = undefined;
        for (0..n_bindings) |bi| {
            bindings[bi] = .{
                .binding = @intCast(bi),
                .descriptorType = vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
                .descriptorCount = 1,
                .stageFlags = vk.VK_SHADER_STAGE_COMPUTE_BIT,
            };
        }
        const dsl_ci = vk.VkDescriptorSetLayoutCreateInfo{ .bindingCount = n_bindings, .pBindings = &bindings };
        if (vk_fns.CreateDescriptorSetLayout(device, &dsl_ci, null, &self.desc_layout) != vk.VK_SUCCESS) return error.VulkanCallFailed;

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
        if (vk_fns.CreateDescriptorPool(device, &dp_ci, null, &self.desc_pool) != vk.VK_SUCCESS) return error.VulkanCallFailed;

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
        if (vk_fns.CreatePipelineLayout(device, &pl_ci, null, &self.pipe_layout) != vk.VK_SUCCESS) return error.VulkanCallFailed;

        const pc_ci = vk.VkPipelineCacheCreateInfo{};
        if (vk_fns.CreatePipelineCache(device, &pc_ci, null, &self.pipe_cache) != vk.VK_SUCCESS) return error.VulkanCallFailed;

        const cp_ci = vk.VkCommandPoolCreateInfo{ .queueFamilyIndex = compute_qf };
        if (vk_fns.CreateCommandPool(device, &cp_ci, null, &self.cmd_pool) != vk.VK_SUCCESS) return error.VulkanCallFailed;

        return self;
    }

    pub fn deinit(self: *VulkanGpuDevice) void {
        if (self.device != null and !self.device_lost and (self.owns_device or self.in_flight_internal_submits > 0)) {
            if (!self.owns_device) {
                if (self.host_lock_queue) |lock_fn| lock_fn(self.host_queue_lock_ctx);
                defer if (self.host_unlock_queue) |unlock_fn| unlock_fn(self.host_queue_lock_ctx);
                _ = self.vk.DeviceWaitIdle(self.device);
            } else {
                _ = self.vk.DeviceWaitIdle(self.device);
            }
        }
        const pending_timeout = self.device_lost and self.in_flight_internal_submits > 0;
        ext_dev.releaseAllExternalResources(self);

        if (self.current_kernel) |k| {
            pipeline_mod.destroyKernelVersion(self, k);
            self.current_kernel = null;
        }
        for (self.retired_kernels.items) |k| pipeline_mod.destroyKernelVersion(self, k);
        self.retired_kernels.deinit(self.allocator);

        if (!pending_timeout) {
            if (self.owns_command_pool and self.cmd_pool != 0) self.vk.DestroyCommandPool(self.device, self.cmd_pool, null);
            if (self.pipe_cache != 0) self.vk.DestroyPipelineCache(self.device, self.pipe_cache, null);
            if (self.pipe_layout != 0) self.vk.DestroyPipelineLayout(self.device, self.pipe_layout, null);
            if (self.desc_pool != 0) self.vk.DestroyDescriptorPool(self.device, self.desc_pool, null);
            if (self.desc_layout != 0) self.vk.DestroyDescriptorSetLayout(self.device, self.desc_layout, null);
        }
        if (self.owns_device and self.device != null) {
            if (self.vk.DestroyDevice) |destroy_dev| destroy_dev(self.device, null);
        }
        if (self.owns_instance and self.instance != null) {
            if (self.vk.DestroyInstance) |destroy_inst| destroy_inst(self.instance, null);
        }
        if (self.owns_loader) {
            if (self.loader) |ldr| platform.closeLibrary(ldr);
        }
        self.cmd_pool = 0;
        self.pipe_cache = 0;
        self.pipe_layout = 0;
        self.desc_pool = 0;
        self.desc_layout = 0;
        self.queue = null;
        self.device = null;
        self.physical = null;
        self.instance = null;
        self.loader = null;
    }

    pub fn negotiateFeature(self: *const VulkanGpuDevice, feature: []const u8) GpuError!void {
        if (std.mem.eql(u8, feature, "compute_shader")) return;
        if (std.mem.eql(u8, feature, "uniform_buffer")) return;
        if (std.mem.eql(u8, feature, "push_constants")) return;
        if (std.mem.eql(u8, feature, "workgroup_shared")) return;
        if (std.mem.eql(u8, feature, "integer_atomics")) return;
        if (std.mem.eql(u8, feature, "dispatch_3d")) return;
        if (std.mem.eql(u8, feature, "shader_float64")) {
            if (!self.supports_f64) return error.FeatureUnsupported;
            return;
        }
        return error.FeatureUnsupported;
    }

    pub fn loadSealedPipelineCache(self: *VulkanGpuDevice, sealed: []const u8) GpuError!void {
        return pipeline_mod.loadSealedPipelineCache(self, sealed);
    }

    pub fn rebuildPipelineCache(self: *VulkanGpuDevice) GpuError!void {
        return pipeline_mod.rebuildPipelineCache(self);
    }

    pub fn exportSealedPipelineCache(self: *VulkanGpuDevice, allocator: std.mem.Allocator) GpuError![]u8 {
        return pipeline_mod.exportSealedPipelineCache(self, allocator);
    }

    fn findHostVisibleMemType(self: *const VulkanGpuDevice, type_bits: u32) GpuError!u32 {
        const wanted = vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        for (0..self.mem_props.memoryTypeCount) |i| {
            const bit = @as(u32, 1) << @intCast(i);
            if ((type_bits & bit) != 0 and (self.mem_props.memoryTypes[i].propertyFlags & wanted) == wanted) {
                return @intCast(i);
            }
        }
        return error.NoMemoryType;
    }

    fn findDeviceLocalMemType(self: *const VulkanGpuDevice, type_bits: u32) ?struct { idx: u32, host_visible: bool } {
        for (0..self.mem_props.memoryTypeCount) |i| {
            const bit = @as(u32, 1) << @intCast(i);
            const flags = self.mem_props.memoryTypes[i].propertyFlags;
            if ((type_bits & bit) != 0 and (flags & vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) != 0 and (flags & vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) == 0) {
                return .{ .idx = @intCast(i), .host_visible = false };
            }
        }
        const both = vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        for (0..self.mem_props.memoryTypeCount) |i| {
            const bit = @as(u32, 1) << @intCast(i);
            if ((type_bits & bit) != 0 and (self.mem_props.memoryTypes[i].propertyFlags & both) == both) {
                return .{ .idx = @intCast(i), .host_visible = true };
            }
        }
        return null;
    }

    pub fn createHostVisibleBufferWithUsage(self: *VulkanGpuDevice, byte_size: usize, usage: u32, is_uniform: bool) GpuError!GpuBuffer {
        if (self.device_lost) return error.DeviceLost;
        if (byte_size == 0) return error.InvalidBufferRange;
        const est_used = std.math.add(usize, self.memory_used_bytes, byte_size) catch return error.GpuOutOfMemory;
        if (est_used > self.memory_budget_bytes) {
            return error.GpuOutOfMemory;
        }
        const bci = vk.VkBufferCreateInfo{
            .size = byte_size,
            .usage = usage,
        };
        var buf: vk.VkBuffer = 0;
        if (self.vk.CreateBuffer(self.device, &bci, null, &buf) != vk.VK_SUCCESS) return error.VulkanCallFailed;
        errdefer self.vk.DestroyBuffer(self.device, buf, null);

        var req: vk.VkMemoryRequirements = undefined;
        self.vk.GetBufferMemoryRequirements(self.device, buf, &req);
        const alloc_sz: usize = std.math.cast(usize, req.size) orelse return error.GpuOutOfMemory;
        const next_used = std.math.add(usize, self.memory_used_bytes, alloc_sz) catch return error.GpuOutOfMemory;
        if (next_used > self.memory_budget_bytes) {
            return error.GpuOutOfMemory;
        }
        const mtype = try self.findHostVisibleMemType(req.memoryTypeBits);
        const mai = vk.VkMemoryAllocateInfo{ .allocationSize = req.size, .memoryTypeIndex = mtype };
        var mem: vk.VkDeviceMemory = 0;
        if (self.vk.AllocateMemory(self.device, &mai, null, &mem) != vk.VK_SUCCESS) return error.GpuOutOfMemory;
        errdefer self.vk.FreeMemory(self.device, mem, null);

        if (self.vk.BindBufferMemory(self.device, buf, mem, 0) != vk.VK_SUCCESS) return error.VulkanCallFailed;
        self.memory_used_bytes = next_used;
        return .{
            .buffer = buf,
            .memory = mem,
            .byte_size = byte_size,
            .alloc_size = alloc_sz,
            .is_device_local = false,
            .is_uniform = is_uniform,
            .usage = usage,
        };
    }

    /// Create a host-visible StorageBuffer (`StorageBuffer<T>` readonly or readwrite).
    pub fn createBuffer(self: *VulkanGpuDevice, byte_size: usize) GpuError!GpuBuffer {
        return self.createHostVisibleBufferWithUsage(
            byte_size,
            vk.VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | vk.VK_BUFFER_USAGE_TRANSFER_SRC_BIT | vk.VK_BUFFER_USAGE_TRANSFER_DST_BIT,
            false,
        );
    }

    /// Create a host-visible UniformBuffer (`UniformBuffer<T>` binding).
    pub fn createUniformBuffer(self: *VulkanGpuDevice, byte_size: usize) GpuError!GpuBuffer {
        return self.createHostVisibleBufferWithUsage(
            byte_size,
            vk.VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT | vk.VK_BUFFER_USAGE_TRANSFER_SRC_BIT | vk.VK_BUFFER_USAGE_TRANSFER_DST_BIT,
            true,
        );
    }

    pub fn createDeviceLocalBuffer(self: *VulkanGpuDevice, byte_size: usize) GpuError!GpuBuffer {
        if (self.device_lost) return error.DeviceLost;
        if (byte_size == 0) return error.InvalidBufferRange;
        const est_used = std.math.add(usize, self.memory_used_bytes, byte_size) catch return error.GpuOutOfMemory;
        if (est_used > self.memory_budget_bytes) return error.GpuOutOfMemory;
        const usage = vk.VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | vk.VK_BUFFER_USAGE_TRANSFER_SRC_BIT | vk.VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        const bci = vk.VkBufferCreateInfo{
            .size = byte_size,
            .usage = usage,
        };
        var buf: vk.VkBuffer = 0;
        if (self.vk.CreateBuffer(self.device, &bci, null, &buf) != vk.VK_SUCCESS) return error.VulkanCallFailed;
        errdefer self.vk.DestroyBuffer(self.device, buf, null);

        var req: vk.VkMemoryRequirements = undefined;
        self.vk.GetBufferMemoryRequirements(self.device, buf, &req);
        const alloc_sz: usize = std.math.cast(usize, req.size) orelse return error.GpuOutOfMemory;
        const next_used = std.math.add(usize, self.memory_used_bytes, alloc_sz) catch return error.GpuOutOfMemory;
        if (next_used > self.memory_budget_bytes) return error.GpuOutOfMemory;

        const chosen = self.findDeviceLocalMemType(req.memoryTypeBits) orelse .{
            .idx = try self.findHostVisibleMemType(req.memoryTypeBits),
            .host_visible = true,
        };
        const mai = vk.VkMemoryAllocateInfo{ .allocationSize = req.size, .memoryTypeIndex = chosen.idx };
        var mem: vk.VkDeviceMemory = 0;
        if (self.vk.AllocateMemory(self.device, &mai, null, &mem) != vk.VK_SUCCESS) return error.GpuOutOfMemory;
        errdefer self.vk.FreeMemory(self.device, mem, null);

        if (self.vk.BindBufferMemory(self.device, buf, mem, 0) != vk.VK_SUCCESS) return error.VulkanCallFailed;
        self.memory_used_bytes = next_used;
        return .{
            .buffer = buf,
            .memory = mem,
            .byte_size = byte_size,
            .alloc_size = alloc_sz,
            .is_device_local = !chosen.host_visible,
            .is_uniform = false,
            .usage = usage,
        };
    }

    fn copyBufferWithBarrier(
        self: *VulkanGpuDevice,
        src_buf: vk.VkBuffer,
        dst_buf: vk.VkBuffer,
        byte_len: usize,
        upload: bool,
    ) GpuError!void {
        var keep_in_flight = false;
        var cmd: vk.VkCommandBuffer = null;
        const cb_ai = vk.VkCommandBufferAllocateInfo{ .commandPool = self.cmd_pool };
        if (self.vk.AllocateCommandBuffers(self.device, &cb_ai, &cmd) != vk.VK_SUCCESS or cmd == null) return error.VulkanCallFailed;
        defer if (!keep_in_flight) self.vk.FreeCommandBuffers(self.device, self.cmd_pool, 1, &cmd);

        const begin_info = vk.VkCommandBufferBeginInfo{};
        if (self.vk.BeginCommandBuffer(cmd, &begin_info) != vk.VK_SUCCESS) return error.VulkanCallFailed;
        if (!upload) {
            const pre_bar = [_]vk.VkBufferMemoryBarrier{.{
                .srcAccessMask = vk.VK_ACCESS_SHADER_WRITE_BIT,
                .dstAccessMask = vk.VK_ACCESS_TRANSFER_READ_BIT,
                .buffer = src_buf,
                .size = byte_len,
            }};
            self.vk.CmdPipelineBarrier(cmd, vk.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, null, 1, &pre_bar, 0, null);
        }
        const region = vk.VkBufferCopy{ .size = byte_len };
        self.vk.CmdCopyBuffer(cmd, src_buf, dst_buf, 1, &region);
        if (upload) {
            const post_bar = [_]vk.VkBufferMemoryBarrier{.{
                .srcAccessMask = vk.VK_ACCESS_TRANSFER_WRITE_BIT,
                .dstAccessMask = vk.VK_ACCESS_SHADER_READ_BIT | vk.VK_ACCESS_SHADER_WRITE_BIT,
                .buffer = dst_buf,
                .size = byte_len,
            }};
            self.vk.CmdPipelineBarrier(cmd, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, vk.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, 0, 0, null, 1, &post_bar, 0, null);
        }
        if (self.vk.EndCommandBuffer(cmd) != vk.VK_SUCCESS) return error.VulkanCallFailed;

        const fci = vk.VkFenceCreateInfo{};
        var fence: vk.VkFence = 0;
        if (self.vk.CreateFence(self.device, &fci, null, &fence) != vk.VK_SUCCESS) return error.VulkanCallFailed;
        defer if (!keep_in_flight) self.vk.DestroyFence(self.device, fence, null);

        const t0 = if (self.trace_recorder) |tr| tr.beginZone("gpu", "gpu.copy_barrier", @intCast(byte_len)) else 0;
        defer if (self.trace_recorder) |tr| tr.endZone(t0, "gpu", "gpu.copy_barrier", @intCast(byte_len));
        const sub = vk.VkSubmitInfo{ .pCommandBuffers = &cmd };
        const qres = self.submitToQueue(&sub, fence);
        if (qres == vk.VK_ERROR_DEVICE_LOST) {
            self.device_lost = true;
            return error.DeviceLost;
        }
        if (qres != vk.VK_SUCCESS) return error.VulkanCallFailed;
        self.in_flight_internal_submits += 1;
        defer if (!keep_in_flight) {
            if (self.in_flight_internal_submits > 0) self.in_flight_internal_submits -= 1;
        };
        const wres = self.vk.WaitForFences(self.device, 1, &fence, 1, 10_000_000_000);
        if (wres == vk.VK_ERROR_DEVICE_LOST) {
            self.device_lost = true;
            return error.DeviceLost;
        }
        if (wres != vk.VK_SUCCESS) {
            keep_in_flight = true;
            self.device_lost = true;
            return error.FenceTimeout;
        }
    }

    pub fn destroyBuffer(self: *VulkanGpuDevice, b: *GpuBuffer) void {
        if (b.owns_buffer) {
            if (b.buffer != 0) self.vk.DestroyBuffer(self.device, b.buffer, null);
            if (b.memory != 0) self.vk.FreeMemory(self.device, b.memory, null);
            if (self.memory_used_bytes >= b.alloc_size) {
                self.memory_used_bytes -= b.alloc_size;
            } else {
                self.memory_used_bytes = 0;
            }
        }
        b.* = .{};
    }

    pub fn uploadBytes(self: *VulkanGpuDevice, b: GpuBuffer, src: []const u8) GpuError!void {
        if (self.device_lost) return error.DeviceLost;
        if (!b.owns_buffer and b.memory == 0) return error.InvalidBufferRange;
        if (src.len > b.byte_size) return error.InvalidBufferRange;
        if (src.len == 0) return;
        if (b.is_device_local) {
            var staging = try self.createBuffer(src.len);
            defer self.destroyBuffer(&staging);
            try self.uploadBytes(staging, src);
            try self.copyBufferWithBarrier(staging.buffer, b.buffer, src.len, true);
            return;
        }
        var mapped: ?*anyopaque = null;
        if (self.vk.MapMemory(self.device, b.memory, 0, src.len, 0, &mapped) != vk.VK_SUCCESS or mapped == null) {
            return error.VulkanCallFailed;
        }
        defer self.vk.UnmapMemory(self.device, b.memory);
        const dst: [*]u8 = @ptrCast(mapped.?);
        @memcpy(dst[0..src.len], src);
    }

    pub fn downloadBytes(self: *VulkanGpuDevice, b: GpuBuffer, dst: []u8) GpuError!void {
        if (self.device_lost) return error.DeviceLost;
        if (!b.owns_buffer and b.memory == 0) return error.InvalidBufferRange;
        if (dst.len > b.byte_size) return error.InvalidBufferRange;
        if (dst.len == 0) return;
        if (b.is_device_local) {
            var staging = try self.createBuffer(dst.len);
            defer self.destroyBuffer(&staging);
            try self.copyBufferWithBarrier(b.buffer, staging.buffer, dst.len, false);
            try self.downloadBytes(staging, dst);
            return;
        }
        var mapped: ?*anyopaque = null;
        if (self.vk.MapMemory(self.device, b.memory, 0, dst.len, 0, &mapped) != vk.VK_SUCCESS or mapped == null) {
            return error.VulkanCallFailed;
        }
        defer self.vk.UnmapMemory(self.device, b.memory);
        const src: [*]const u8 = @ptrCast(mapped.?);
        @memcpy(dst, src[0..dst.len]);
    }

    pub fn compileKernelVersion(
        self: *VulkanGpuDevice,
        version: u64,
        spv_bytes: []const u8,
        layout_spec: ?KernelLayoutSpec,
    ) GpuError!*KernelVersion {
        return pipeline_mod.compileKernelVersion(self, version, spv_bytes, layout_spec);
    }

    pub fn publishSpirvKernel(self: *VulkanGpuDevice, version: u64, spv_bytes: []const u8) GpuError!void {
        return self.publishSpirvKernelWithLayout(version, spv_bytes, null);
    }

    pub fn publishSpirvKernelWithLayout(
        self: *VulkanGpuDevice,
        version: u64,
        spv_bytes: []const u8,
        layout_spec: ?KernelLayoutSpec,
    ) GpuError!void {
        const kv = try self.compileKernelVersion(version, spv_bytes, layout_spec);
        if (self.current_kernel) |old| {
            old.retired = true;
            self.retired_kernels.append(self.allocator, old) catch {
                pipeline_mod.destroyKernelVersion(self, kv);
                return error.OutOfMemory;
            };
        }
        self.current_kernel = kv;
    }

    pub fn dispatchKernelVersion(
        self: *VulkanGpuDevice,
        kv: *KernelVersion,
        bound_buffers: []const BoundBuffer,
        groups: [3]u32,
        push_constants: []const u8,
    ) GpuError!InFlightDispatch {
        if (self.device_lost) return error.DeviceLost;
        if (bound_buffers.len == 0 or bound_buffers.len > MAX_KERNEL_BINDINGS) return error.InvalidBufferRange;
        if (push_constants.len > kv.push_constant_bytes or (push_constants.len % 4) != 0) return error.InvalidBufferRange;

        const target_dsl = if (kv.owned_desc_layout != 0) kv.owned_desc_layout else self.desc_layout;
        const target_pl = if (kv.owned_pipe_layout != 0) kv.owned_pipe_layout else self.pipe_layout;

        var dset: vk.VkDescriptorSet = 0;
        const ds_ai = vk.VkDescriptorSetAllocateInfo{ .descriptorPool = self.desc_pool, .pSetLayouts = &target_dsl };
        if (self.vk.AllocateDescriptorSets(self.device, &ds_ai, &dset) != vk.VK_SUCCESS) return error.VulkanCallFailed;
        errdefer _ = self.vk.FreeDescriptorSets(self.device, self.desc_pool, 1, &dset);

        var buf_infos: [MAX_KERNEL_BINDINGS]vk.VkDescriptorBufferInfo = undefined;
        var writes: [MAX_KERNEL_BINDINGS]vk.VkWriteDescriptorSet = undefined;
        for (bound_buffers, 0..) |bb, i| {
            if (bb.buffer.buffer == 0 or bb.offset >= bb.buffer.byte_size) return error.InvalidBufferRange;
            const effective_range = if (bb.range == 0) bb.buffer.byte_size - bb.offset else bb.range;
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
                if (bb.binding >= self.max_bindings or bb.buffer.is_uniform) return error.InvalidLayout;
            }

            buf_infos[i] = .{ .buffer = bb.buffer.buffer, .offset = bb.effectiveVkOffset(), .range = effective_range };
            writes[i] = .{
                .dstSet = dset,
                .dstBinding = bb.binding,
                .descriptorType = desc_type,
                .pBufferInfo = &buf_infos[i],
            };
        }
        self.vk.UpdateDescriptorSets(self.device, @intCast(bound_buffers.len), &writes, 0, null);

        var cmd: vk.VkCommandBuffer = null;
        const cb_ai = vk.VkCommandBufferAllocateInfo{ .commandPool = self.cmd_pool };
        if (self.vk.AllocateCommandBuffers(self.device, &cb_ai, &cmd) != vk.VK_SUCCESS or cmd == null) return error.VulkanCallFailed;
        errdefer self.vk.FreeCommandBuffers(self.device, self.cmd_pool, 1, &cmd);

        const begin_info = vk.VkCommandBufferBeginInfo{};
        if (self.vk.BeginCommandBuffer(cmd, &begin_info) != vk.VK_SUCCESS) return error.VulkanCallFailed;
        self.vk.CmdBindPipeline(cmd, vk.VK_PIPELINE_BIND_POINT_COMPUTE, kv.pipeline);
        self.vk.CmdBindDescriptorSets(cmd, vk.VK_PIPELINE_BIND_POINT_COMPUTE, target_pl, 0, 1, &dset, 0, null);
        if (push_constants.len > 0) {
            self.vk.CmdPushConstants(cmd, target_pl, vk.VK_SHADER_STAGE_COMPUTE_BIT, 0, @intCast(push_constants.len), push_constants.ptr);
        }
        self.vk.CmdDispatch(cmd, @max(groups[0], 1), @max(groups[1], 1), @max(groups[2], 1));
        if (self.vk.EndCommandBuffer(cmd) != vk.VK_SUCCESS) return error.VulkanCallFailed;

        const fci = vk.VkFenceCreateInfo{};
        var fence: vk.VkFence = 0;
        if (self.vk.CreateFence(self.device, &fci, null, &fence) != vk.VK_SUCCESS) return error.VulkanCallFailed;

        const total_groups: u64 = @as(u64, @max(groups[0], 1)) *| @as(u64, @max(groups[1], 1)) *| @as(u64, @max(groups[2], 1));
        const t0 = if (self.trace_recorder) |tr| tr.beginZone("gpu", "gpu.dispatch_kernel", total_groups) else 0;
        const sub = vk.VkSubmitInfo{ .pCommandBuffers = &cmd };
        const qres = self.submitToQueue(&sub, fence);
        if (qres == vk.VK_ERROR_DEVICE_LOST) {
            self.device_lost = true;
            self.vk.DestroyFence(self.device, fence, null);
            return error.DeviceLost;
        }
        if (qres != vk.VK_SUCCESS) {
            self.vk.DestroyFence(self.device, fence, null);
            return error.VulkanCallFailed;
        }
        kv.in_flight_fences += 1;
        self.in_flight_internal_submits += 1;
        return .{ .kernel = kv, .fence = fence, .cmd = cmd, .dset = dset, .trace_t0 = t0 };
    }

    pub fn dispatchAsync(
        self: *VulkanGpuDevice,
        buf_a: GpuBuffer,
        buf_b: GpuBuffer,
        buf_out: GpuBuffer,
        group_count_x: u32,
    ) GpuError!InFlightDispatch {
        const bufs = [_]GpuBuffer{ buf_a, buf_b, buf_out };
        return self.dispatchBuffers(&bufs, group_count_x, 1, 1, &.{});
    }

    pub fn dispatchBuffers(
        self: *VulkanGpuDevice,
        buffers: []const GpuBuffer,
        group_count_x: u32,
        group_count_y: u32,
        group_count_z: u32,
        push_constants: []const u8,
    ) GpuError!InFlightDispatch {
        const kv = self.current_kernel orelse return error.InvalidSpirv;
        if (buffers.len == 0 or buffers.len > MAX_KERNEL_BINDINGS) return error.InvalidBufferRange;
        var bound: [MAX_KERNEL_BINDINGS]BoundBuffer = undefined;
        for (buffers, 0..) |b, i| {
            bound[i] = .{ .binding = @intCast(i), .buffer = b, .owns_buffer = b.owns_buffer };
        }
        return self.dispatchKernelVersion(kv, bound[0..buffers.len], .{ group_count_x, group_count_y, group_count_z }, push_constants);
    }

    pub fn waitAndComplete(self: *VulkanGpuDevice, disp: *InFlightDispatch) GpuError!void {
        if (disp.completed) return;
        const wr = if (self.device_lost) vk.VK_ERROR_DEVICE_LOST else self.vk.WaitForFences(self.device, 1, &disp.fence, 1, 10_000_000_000);
        if (wr != vk.VK_SUCCESS and wr != vk.VK_ERROR_DEVICE_LOST) {
            // Submission is still pending on VkQueue: retain fence/cmdbuf/dset and mark device_lost!
            self.device_lost = true;
            return error.FenceTimeout;
        }
        self.vk.DestroyFence(self.device, disp.fence, null);
        self.vk.FreeCommandBuffers(self.device, self.cmd_pool, 1, &disp.cmd);
        _ = self.vk.FreeDescriptorSets(self.device, self.desc_pool, 1, &disp.dset);
        if (self.trace_recorder) |tr| tr.endZone(disp.trace_t0, "gpu", "gpu.dispatch_kernel", 0);
        disp.completed = true;
        if (disp.kernel.in_flight_fences > 0) disp.kernel.in_flight_fences -= 1;
        if (self.in_flight_internal_submits > 0) self.in_flight_internal_submits -= 1;
        if (wr == vk.VK_ERROR_DEVICE_LOST) {
            self.device_lost = true;
            return error.DeviceLost;
        }
    }

    pub fn reclaimRetiredKernels(self: *VulkanGpuDevice) void {
        var i: usize = 0;
        while (i < self.retired_kernels.items.len) {
            const k = self.retired_kernels.items[i];
            if (k.in_flight_fences == 0) {
                pipeline_mod.destroyKernelVersion(self, k);
                _ = self.retired_kernels.swapRemove(i);
                self.reclaimed_kernels += 1;
            } else {
                self.deferred_reclaims += 1;
                i += 1;
            }
        }
    }

    pub fn dispatchMultiPass(
        self: *VulkanGpuDevice,
        passes: []const shared_atomics.ComputePassDesc,
    ) GpuError!shared_atomics.MultiPassStats {
        return shared_atomics.dispatchMultiPass(self, passes);
    }

    pub fn importExternalBuffer(
        self: *VulkanGpuDevice,
        vk_buffer: vk.VkBuffer,
        offset_bytes: u64,
        size_bytes: u64,
        flags: u32,
    ) GpuError!u32 {
        return ext_dev.importExternalBuffer(self, vk_buffer, offset_bytes, size_bytes, flags);
    }

    pub fn getExternalBuffer(self: *const VulkanGpuDevice, handle: u32) GpuError!GpuBuffer {
        return ext_dev.getExternalBuffer(self, handle);
    }

    pub fn releaseExternalBuffer(self: *VulkanGpuDevice, handle: u32) GpuError!void {
        return ext_dev.releaseExternalBuffer(self, handle);
    }

    pub fn recordComputeIntoCommandBuffer(
        self: *VulkanGpuDevice,
        host_cmd: vk.VkCommandBuffer,
        kv: *KernelVersion,
        bound_buffers: []const BoundBuffer,
        groups: [3]u32,
        push_constants: []const u8,
    ) GpuError!void {
        return ext_dev.recordComputeIntoCommandBuffer(self, host_cmd, kv, bound_buffers, groups, push_constants);
    }

    pub fn dispatchExternalCompute(
        self: *VulkanGpuDevice,
        desc: *const host_types.TsfgGpuComputeDispatchDesc,
    ) GpuError!void {
        return ext_dev.dispatchExternalCompute(self, desc);
    }

    pub fn reclaimRecordedResources(self: *VulkanGpuDevice) void {
        ext_dev.reclaimRecordedResources(self);
    }

    pub fn simulateDeviceLost(self: *VulkanGpuDevice) void {
        self.device_lost = true;
    }
};
