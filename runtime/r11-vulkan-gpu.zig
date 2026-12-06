// SPDX-License-Identifier: MIT
//! R11 Production Vulkan 1.3 Compute Device Backend (Zero Compiler Dependency).
//! Targets the locked Windows Lavapipe Vulkan 1.3 stack (`E:\tsfg-cache\lavapipe\vulkan-1.dll` +
//! `lvp_icd.x86_64.json`, NEVER requiring physical GPU hardware) with:
//!   - Dynamic Vulkan loader & device function resolution (`vkGetInstanceProcAddr`/`vkGetDeviceProcAddr`)
//!   - Real device property & feature negotiation (rejects unsupported requested features!)
//!   - Explicit `GpuBuffer` lifecycle (StorageBuffer + UniformBuffer + DeviceLocal staging) with strict OOM budget
//!   - Arbitrary descriptor binding layouts (`StorageBuffer<T>` readonly/readwrite + `UniformBuffer<T>`
//!     from `tsfgHirGpuKernel.bindings`), arbitrary push-constant ranges (up to 128B), 1D/2D/3D workgroups,
//!     and direct SPIR-V 1.3 binary validation & automatic `OpEntryPoint`/`LocalSize` inspection
//!   - Integrity-sealed Pipeline Cache (magic + SHA-256) rejecting corrupted caches + clean `rebuildPipelineCache()`
//!   - Versioned `GpuKernelCell` hot-reload with real in-flight `VkFence` protection & deferred destruction
//!   - `VK_ERROR_DEVICE_LOST` fault state isolation & clean handle teardown
const std = @import("std");
const platform = @import("tsfg-platform.zig");

const HMODULE = platform.DynLibHandle;
const FARPROC = platform.SymbolPtr;
const VK_CC = platform.VK_CALLCONV;

pub const GpuError = error{
    LoaderMissing,
    SymbolMissing,
    NoVulkanDevice,
    NoComputeQueue,
    NoMemoryType,
    VulkanCallFailed,
    FeatureUnsupported,
    GpuOutOfMemory,
    CorruptPipelineCache,
    DeviceLost,
    InvalidSpirv,
    InvalidLayout,
    InvalidBufferRange,
    FenceTimeout,
    OutOfMemory,
};

// Minimal Vulkan 1.3 C ABI constants & structures (Windows x86-64 exact layout)
const VkResult = i32;
const VK_SUCCESS: VkResult = 0;
const VK_ERROR_DEVICE_LOST: VkResult = -4;
const VkBool32 = u32;
const VkFlags = u32;
const VkDeviceSize = u64;

const VkInstance = ?*anyopaque;
const VkPhysicalDevice = ?*anyopaque;
const VkDevice = ?*anyopaque;
const VkQueue = ?*anyopaque;
const VkCommandBuffer = ?*anyopaque;

const VkBuffer = u64;
const VkDeviceMemory = u64;
const VkDescriptorSetLayout = u64;
const VkDescriptorPool = u64;
const VkDescriptorSet = u64;
const VkPipelineLayout = u64;
const VkShaderModule = u64;
const VkPipeline = u64;
const VkPipelineCache = u64;
const VkCommandPool = u64;
const VkFence = u64;

const VK_STRUCTURE_TYPE_APPLICATION_INFO: u32 = 0;
const VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO: u32 = 1;
const VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO: u32 = 2;
const VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO: u32 = 3;
const VK_STRUCTURE_TYPE_SUBMIT_INFO: u32 = 4;
const VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO: u32 = 5;
const VK_STRUCTURE_TYPE_FENCE_CREATE_INFO: u32 = 8;
const VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO: u32 = 12;
const VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO: u32 = 16;
const VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO: u32 = 17;
const VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO: u32 = 18;
const VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO: u32 = 29;
const VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO: u32 = 30;
const VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO: u32 = 32;
const VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO: u32 = 33;
const VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO: u32 = 34;
const VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET: u32 = 35;
const VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO: u32 = 39;
const VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO: u32 = 40;
const VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO: u32 = 42;
const VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER: u32 = 44;

const VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU: u32 = 1;
const VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU: u32 = 2;
const VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU: u32 = 3;
const VK_PHYSICAL_DEVICE_TYPE_CPU: u32 = 4;

const VK_QUEUE_COMPUTE_BIT: u32 = 0x00000002;
const VK_BUFFER_USAGE_TRANSFER_SRC_BIT: u32 = 0x00000001;
const VK_BUFFER_USAGE_TRANSFER_DST_BIT: u32 = 0x00000002;
const VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT: u32 = 0x00000010;
const VK_BUFFER_USAGE_STORAGE_BUFFER_BIT: u32 = 0x00000080;
const VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT: u32 = 0x00000001;
const VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT: u32 = 0x00000002;
const VK_MEMORY_PROPERTY_HOST_COHERENT_BIT: u32 = 0x00000004;
const VK_ACCESS_SHADER_READ_BIT: u32 = 0x00000020;
const VK_ACCESS_SHADER_WRITE_BIT: u32 = 0x00000040;
const VK_ACCESS_TRANSFER_READ_BIT: u32 = 0x00000800;
const VK_ACCESS_TRANSFER_WRITE_BIT: u32 = 0x00001000;
const VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT: u32 = 0x00000800;
const VK_PIPELINE_STAGE_TRANSFER_BIT: u32 = 0x00001000;
const VK_QUEUE_FAMILY_IGNORED: u32 = 0xFFFFFFFF;
const VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER: u32 = 6;
const VK_DESCRIPTOR_TYPE_STORAGE_BUFFER: u32 = 7;
const VK_SHADER_STAGE_COMPUTE_BIT: u32 = 0x00000020;
const VK_PIPELINE_BIND_POINT_COMPUTE: u32 = 1;
const VK_COMMAND_BUFFER_LEVEL_PRIMARY: u32 = 0;
const VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT: u32 = 0x00000001;
const VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT: u32 = 0x00000002;
const VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT: u32 = 0x00000001;

pub const MAX_KERNEL_BINDINGS: usize = 16;
pub const MAX_PUSH_CONSTANT_BYTES: u32 = 128;

const VkApplicationInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_APPLICATION_INFO,
    pNext: ?*const anyopaque = null,
    pApplicationName: [*:0]const u8 = "tsfg-r11",
    applicationVersion: u32 = 1,
    pEngineName: [*:0]const u8 = "tsfg",
    engineVersion: u32 = 1,
    apiVersion: u32 = (1 << 22) | (3 << 12), // Vulkan 1.3
};

const VkInstanceCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    pApplicationInfo: ?*const VkApplicationInfo = null,
    enabledLayerCount: u32 = 0,
    ppEnabledLayerNames: ?[*]const [*:0]const u8 = null,
    enabledExtensionCount: u32 = 0,
    ppEnabledExtensionNames: ?[*]const [*:0]const u8 = null,
};

const VkPhysicalDeviceProperties = extern struct {
    apiVersion: u32,
    driverVersion: u32,
    vendorID: u32,
    deviceID: u32,
    deviceType: u32,
    deviceName: [256]u8,
    pipelineCacheUUID: [16]u8,
    limits_pad: [512]u8,
    sparse_pad: [32]u8,
};

const VkPhysicalDeviceFeatures = extern struct {
    features: [55]VkBool32,
};

const VkQueueFamilyProperties = extern struct {
    queueFlags: VkFlags,
    queueCount: u32,
    timestampValidBits: u32,
    minImageTransferGranularity: [3]u32,
};

const VkMemoryType = extern struct {
    propertyFlags: VkFlags,
    heapIndex: u32,
};

const VkMemoryHeap = extern struct {
    size: VkDeviceSize,
    flags: VkFlags,
};

const VkPhysicalDeviceMemoryProperties = extern struct {
    memoryTypeCount: u32,
    memoryTypes: [32]VkMemoryType,
    memoryHeapCount: u32,
    memoryHeaps: [16]VkMemoryHeap,
};

const VkDeviceQueueCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    queueFamilyIndex: u32,
    queueCount: u32 = 1,
    pQueuePriorities: *const f32,
};

const VkDeviceCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    queueCreateInfoCount: u32 = 1,
    pQueueCreateInfos: *const VkDeviceQueueCreateInfo,
    enabledLayerCount: u32 = 0,
    ppEnabledLayerNames: ?[*]const [*:0]const u8 = null,
    enabledExtensionCount: u32 = 0,
    ppEnabledExtensionNames: ?[*]const [*:0]const u8 = null,
    pEnabledFeatures: ?*const VkPhysicalDeviceFeatures = null,
};

const VkBufferCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    size: VkDeviceSize,
    usage: VkFlags,
    sharingMode: u32 = 0,
    queueFamilyIndexCount: u32 = 0,
    pQueueFamilyIndices: ?[*]const u32 = null,
};

const VkMemoryRequirements = extern struct {
    size: VkDeviceSize,
    alignment: VkDeviceSize,
    memoryTypeBits: u32,
};

const VkMemoryAllocateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
    pNext: ?*const anyopaque = null,
    allocationSize: VkDeviceSize,
    memoryTypeIndex: u32,
};

const VkDescriptorSetLayoutBinding = extern struct {
    binding: u32,
    descriptorType: u32,
    descriptorCount: u32,
    stageFlags: VkFlags,
    pImmutableSamplers: ?*const anyopaque = null,
};

const VkDescriptorSetLayoutCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    bindingCount: u32,
    pBindings: [*]const VkDescriptorSetLayoutBinding,
};

const VkDescriptorPoolSize = extern struct {
    type: u32,
    descriptorCount: u32,
};

const VkDescriptorPoolCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    maxSets: u32,
    poolSizeCount: u32,
    pPoolSizes: [*]const VkDescriptorPoolSize,
};

const VkDescriptorSetAllocateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
    pNext: ?*const anyopaque = null,
    descriptorPool: VkDescriptorPool,
    descriptorSetCount: u32 = 1,
    pSetLayouts: *const VkDescriptorSetLayout,
};

const VkDescriptorBufferInfo = extern struct {
    buffer: VkBuffer,
    offset: VkDeviceSize = 0,
    range: VkDeviceSize,
};

const VkWriteDescriptorSet = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
    pNext: ?*const anyopaque = null,
    dstSet: VkDescriptorSet,
    dstBinding: u32,
    dstArrayElement: u32 = 0,
    descriptorCount: u32 = 1,
    descriptorType: u32 = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
    pImageInfo: ?*const anyopaque = null,
    pBufferInfo: *const VkDescriptorBufferInfo,
    pTexelBufferView: ?*const anyopaque = null,
};

const VkPushConstantRange = extern struct {
    stageFlags: VkFlags,
    offset: u32,
    size: u32,
};

const VkBufferCopy = extern struct {
    srcOffset: VkDeviceSize = 0,
    dstOffset: VkDeviceSize = 0,
    size: VkDeviceSize,
};

const VkBufferMemoryBarrier = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER,
    pNext: ?*const anyopaque = null,
    srcAccessMask: VkFlags,
    dstAccessMask: VkFlags,
    srcQueueFamilyIndex: u32 = VK_QUEUE_FAMILY_IGNORED,
    dstQueueFamilyIndex: u32 = VK_QUEUE_FAMILY_IGNORED,
    buffer: VkBuffer,
    offset: VkDeviceSize = 0,
    size: VkDeviceSize,
};

const VkPipelineLayoutCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    setLayoutCount: u32 = 1,
    pSetLayouts: *const VkDescriptorSetLayout,
    pushConstantRangeCount: u32 = 0,
    pPushConstantRanges: ?[*]const VkPushConstantRange = null,
};

const VkShaderModuleCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    codeSize: usize,
    pCode: [*]const u32,
};

const VkPipelineCacheCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    initialDataSize: usize = 0,
    pInitialData: ?*const anyopaque = null,
};

const VkPipelineShaderStageCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    stage: VkFlags = VK_SHADER_STAGE_COMPUTE_BIT,
    module: VkShaderModule,
    pName: [*:0]const u8 = "main",
    pSpecializationInfo: ?*const anyopaque = null,
};

const VkComputePipelineCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    stage: VkPipelineShaderStageCreateInfo,
    layout: VkPipelineLayout,
    basePipelineHandle: VkPipeline = 0,
    basePipelineIndex: i32 = -1,
};

const VkCommandPoolCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
    queueFamilyIndex: u32,
};

const VkCommandBufferAllocateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
    pNext: ?*const anyopaque = null,
    commandPool: VkCommandPool,
    level: u32 = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
    commandBufferCount: u32 = 1,
};

const VkCommandBufferBeginInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    pInheritanceInfo: ?*const anyopaque = null,
};

const VkFenceCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
};

const VkSubmitInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_SUBMIT_INFO,
    pNext: ?*const anyopaque = null,
    waitSemaphoreCount: u32 = 0,
    pWaitSemaphores: ?*const anyopaque = null,
    pWaitDstStageMask: ?*const u32 = null,
    commandBufferCount: u32 = 1,
    pCommandBuffers: *const VkCommandBuffer,
    signalSemaphoreCount: u32 = 0,
    pSignalSemaphores: ?*const anyopaque = null,
};

// Function pointer table
const VkFns = struct {
    GetInstanceProcAddr: *const fn (VkInstance, [*:0]const u8) callconv(VK_CC) ?FARPROC,
    GetDeviceProcAddr: *const fn (VkDevice, [*:0]const u8) callconv(VK_CC) ?FARPROC,
    CreateInstance: *const fn (*const VkInstanceCreateInfo, ?*const anyopaque, *VkInstance) callconv(VK_CC) VkResult,
    DestroyInstance: *const fn (VkInstance, ?*const anyopaque) callconv(VK_CC) void,
    EnumeratePhysicalDevices: *const fn (VkInstance, *u32, ?[*]VkPhysicalDevice) callconv(VK_CC) VkResult,
    GetPhysicalDeviceProperties: *const fn (VkPhysicalDevice, *VkPhysicalDeviceProperties) callconv(VK_CC) void,
    GetPhysicalDeviceFeatures: *const fn (VkPhysicalDevice, *VkPhysicalDeviceFeatures) callconv(VK_CC) void,
    GetPhysicalDeviceMemoryProperties: *const fn (VkPhysicalDevice, *VkPhysicalDeviceMemoryProperties) callconv(VK_CC) void,
    GetPhysicalDeviceQueueFamilyProperties: *const fn (VkPhysicalDevice, *u32, ?[*]VkQueueFamilyProperties) callconv(VK_CC) void,
    CreateDevice: *const fn (VkPhysicalDevice, *const VkDeviceCreateInfo, ?*const anyopaque, *VkDevice) callconv(VK_CC) VkResult,
    DestroyDevice: *const fn (VkDevice, ?*const anyopaque) callconv(VK_CC) void,
    GetDeviceQueue: *const fn (VkDevice, u32, u32, *VkQueue) callconv(VK_CC) void,
    CreateBuffer: *const fn (VkDevice, *const VkBufferCreateInfo, ?*const anyopaque, *VkBuffer) callconv(VK_CC) VkResult,
    DestroyBuffer: *const fn (VkDevice, VkBuffer, ?*const anyopaque) callconv(VK_CC) void,
    GetBufferMemoryRequirements: *const fn (VkDevice, VkBuffer, *VkMemoryRequirements) callconv(VK_CC) void,
    AllocateMemory: *const fn (VkDevice, *const VkMemoryAllocateInfo, ?*const anyopaque, *VkDeviceMemory) callconv(VK_CC) VkResult,
    FreeMemory: *const fn (VkDevice, VkDeviceMemory, ?*const anyopaque) callconv(VK_CC) void,
    BindBufferMemory: *const fn (VkDevice, VkBuffer, VkDeviceMemory, VkDeviceSize) callconv(VK_CC) VkResult,
    MapMemory: *const fn (VkDevice, VkDeviceMemory, VkDeviceSize, VkDeviceSize, VkFlags, *?*anyopaque) callconv(VK_CC) VkResult,
    UnmapMemory: *const fn (VkDevice, VkDeviceMemory) callconv(VK_CC) void,
    CreateDescriptorSetLayout: *const fn (VkDevice, *const VkDescriptorSetLayoutCreateInfo, ?*const anyopaque, *VkDescriptorSetLayout) callconv(VK_CC) VkResult,
    DestroyDescriptorSetLayout: *const fn (VkDevice, VkDescriptorSetLayout, ?*const anyopaque) callconv(VK_CC) void,
    CreateDescriptorPool: *const fn (VkDevice, *const VkDescriptorPoolCreateInfo, ?*const anyopaque, *VkDescriptorPool) callconv(VK_CC) VkResult,
    DestroyDescriptorPool: *const fn (VkDevice, VkDescriptorPool, ?*const anyopaque) callconv(VK_CC) void,
    AllocateDescriptorSets: *const fn (VkDevice, *const VkDescriptorSetAllocateInfo, *VkDescriptorSet) callconv(VK_CC) VkResult,
    FreeDescriptorSets: *const fn (VkDevice, VkDescriptorPool, u32, *const VkDescriptorSet) callconv(VK_CC) VkResult,
    UpdateDescriptorSets: *const fn (VkDevice, u32, [*]const VkWriteDescriptorSet, u32, ?*const anyopaque) callconv(VK_CC) void,
    CreatePipelineLayout: *const fn (VkDevice, *const VkPipelineLayoutCreateInfo, ?*const anyopaque, *VkPipelineLayout) callconv(VK_CC) VkResult,
    DestroyPipelineLayout: *const fn (VkDevice, VkPipelineLayout, ?*const anyopaque) callconv(VK_CC) void,
    CreateShaderModule: *const fn (VkDevice, *const VkShaderModuleCreateInfo, ?*const anyopaque, *VkShaderModule) callconv(VK_CC) VkResult,
    DestroyShaderModule: *const fn (VkDevice, VkShaderModule, ?*const anyopaque) callconv(VK_CC) void,
    CreatePipelineCache: *const fn (VkDevice, *const VkPipelineCacheCreateInfo, ?*const anyopaque, *VkPipelineCache) callconv(VK_CC) VkResult,
    DestroyPipelineCache: *const fn (VkDevice, VkPipelineCache, ?*const anyopaque) callconv(VK_CC) void,
    GetPipelineCacheData: *const fn (VkDevice, VkPipelineCache, *usize, ?*anyopaque) callconv(VK_CC) VkResult,
    CreateComputePipelines: *const fn (VkDevice, VkPipelineCache, u32, *const VkComputePipelineCreateInfo, ?*const anyopaque, *VkPipeline) callconv(VK_CC) VkResult,
    DestroyPipeline: *const fn (VkDevice, VkPipeline, ?*const anyopaque) callconv(VK_CC) void,
    CreateCommandPool: *const fn (VkDevice, *const VkCommandPoolCreateInfo, ?*const anyopaque, *VkCommandPool) callconv(VK_CC) VkResult,
    DestroyCommandPool: *const fn (VkDevice, VkCommandPool, ?*const anyopaque) callconv(VK_CC) void,
    AllocateCommandBuffers: *const fn (VkDevice, *const VkCommandBufferAllocateInfo, *VkCommandBuffer) callconv(VK_CC) VkResult,
    FreeCommandBuffers: *const fn (VkDevice, VkCommandPool, u32, *const VkCommandBuffer) callconv(VK_CC) void,
    BeginCommandBuffer: *const fn (VkCommandBuffer, *const VkCommandBufferBeginInfo) callconv(VK_CC) VkResult,
    EndCommandBuffer: *const fn (VkCommandBuffer) callconv(VK_CC) VkResult,
    CmdBindPipeline: *const fn (VkCommandBuffer, u32, VkPipeline) callconv(VK_CC) void,
    CmdBindDescriptorSets: *const fn (VkCommandBuffer, u32, VkPipelineLayout, u32, u32, *const VkDescriptorSet, u32, ?*const u32) callconv(VK_CC) void,
    CmdPushConstants: *const fn (VkCommandBuffer, VkPipelineLayout, VkFlags, u32, u32, *const anyopaque) callconv(VK_CC) void,
    CmdCopyBuffer: *const fn (VkCommandBuffer, VkBuffer, VkBuffer, u32, *const VkBufferCopy) callconv(VK_CC) void,
    CmdPipelineBarrier: *const fn (VkCommandBuffer, VkFlags, VkFlags, VkFlags, u32, ?*const anyopaque, u32, ?[*]const VkBufferMemoryBarrier, u32, ?*const anyopaque) callconv(VK_CC) void,
    CmdDispatch: *const fn (VkCommandBuffer, u32, u32, u32) callconv(VK_CC) void,
    CreateFence: *const fn (VkDevice, *const VkFenceCreateInfo, ?*const anyopaque, *VkFence) callconv(VK_CC) VkResult,
    DestroyFence: *const fn (VkDevice, VkFence, ?*const anyopaque) callconv(VK_CC) void,
    QueueSubmit: *const fn (VkQueue, u32, *const VkSubmitInfo, VkFence) callconv(VK_CC) VkResult,
    WaitForFences: *const fn (VkDevice, u32, *const VkFence, VkBool32, u64) callconv(VK_CC) VkResult,
    DeviceWaitIdle: *const fn (VkDevice) callconv(VK_CC) VkResult,
};

fn loadInstFn(comptime T: type, gipa: *const fn (VkInstance, [*:0]const u8) callconv(VK_CC) ?FARPROC, inst: VkInstance, name: [:0]const u8) GpuError!T {
    const p = gipa(inst, name.ptr) orelse return error.SymbolMissing;
    return @ptrCast(@alignCast(p));
}

fn loadDevFn(comptime T: type, gdpa: *const fn (VkDevice, [*:0]const u8) callconv(VK_CC) ?FARPROC, dev: VkDevice, name: [:0]const u8) GpuError!T {
    const p = gdpa(dev, name.ptr) orelse return error.SymbolMissing;
    return @ptrCast(@alignCast(p));
}

// ============================================================================
// Descriptor Layout, SPIR-V 1.3 Inspection & Versioned GpuKernelCell Types
// ============================================================================
pub const DescriptorKind = enum(u8) {
    storage_readonly = 0,
    storage_readwrite = 1,
    uniform = 2,

    pub fn vkDescriptorType(self: DescriptorKind) u32 {
        return switch (self) {
            .storage_readonly, .storage_readwrite => VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
            .uniform => VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER,
        };
    }

    pub fn fromAddressSpace(s: []const u8) ?DescriptorKind {
        if (std.mem.eql(u8, s, "storage_readonly")) return .storage_readonly;
        if (std.mem.eql(u8, s, "storage_readwrite")) return .storage_readwrite;
        if (std.mem.eql(u8, s, "uniform")) return .uniform;
        return null;
    }
};

pub const BindingDesc = struct {
    binding: u32,
    kind: DescriptorKind,
};

pub const KernelLayoutSpec = struct {
    bindings: []const BindingDesc,
    push_constant_bytes: u32 = 0,
    entry_point: ?[]const u8 = null,
    workgroup_size: [3]u32 = .{ 64, 1, 1 },
};

pub const GpuBuffer = struct {
    buffer: VkBuffer = 0,
    memory: VkDeviceMemory = 0,
    byte_size: usize = 0,
    alloc_size: usize = 0,
    is_device_local: bool = false,
    is_uniform: bool = false,
    usage: u32 = 0,
};

pub const BoundBuffer = struct {
    binding: u32,
    buffer: GpuBuffer,
    offset: u64 = 0,
    range: u64 = 0, // 0 means full remaining range (`buffer.byte_size - offset`)
};

pub const SpirvInfo = struct {
    version: u32,
    bound: u32,
    instruction_count: u32,
    entry_point_buf: [128]u8 = [_]u8{0} ** 128,
    entry_point_len: usize = 0,
    workgroup_size: [3]u32 = .{ 64, 1, 1 },

    pub fn entryPointZ(self: *const SpirvInfo) [*:0]const u8 {
        if (self.entry_point_len == 0) return "main";
        return @ptrCast(&self.entry_point_buf);
    }

    pub fn entryPointSlice(self: *const SpirvInfo) []const u8 {
        if (self.entry_point_len == 0) return "main";
        return self.entry_point_buf[0..self.entry_point_len];
    }
};

/// Structurally validate a SPIR-V 1.x binary (magic, version, 4-byte framing, id bound,
/// `GLCompute` `OpEntryPoint`, and `LocalSize` `OpExecutionMode`) before handing to Vulkan.
pub fn validateAndInspectSpirv(spv_bytes: []const u8) GpuError!SpirvInfo {
    if (spv_bytes.len < 20 or (spv_bytes.len % 4) != 0) return error.InvalidSpirv;
    const magic = std.mem.readInt(u32, spv_bytes[0..4], .little);
    if (magic != 0x07230203) return error.InvalidSpirv;
    const version = std.mem.readInt(u32, spv_bytes[4..8], .little);
    if (version < 0x00010000 or version > 0x00010600) return error.InvalidSpirv;
    const bound = std.mem.readInt(u32, spv_bytes[12..16], .little);
    if (bound < 2) return error.InvalidSpirv;

    const total_words = spv_bytes.len / 4;
    var info = SpirvInfo{ .version = version, .bound = bound, .instruction_count = 0 };
    var has_compute_entry = false;
    var pos: usize = 5;
    while (pos < total_words) {
        const first = std.mem.readInt(u32, spv_bytes[pos * 4 ..][0..4], .little);
        const wc: usize = first >> 16;
        const op: u16 = @truncate(first & 0xffff);
        if (wc == 0 or pos + wc > total_words) return error.InvalidSpirv;

        // OpEntryPoint (15): ExecutionModel (word 1), EntryPointId (word 2), Name literal (word 3..)
        if (op == 15 and wc >= 4) {
            const exec_model = std.mem.readInt(u32, spv_bytes[(pos + 1) * 4 ..][0..4], .little);
            if (exec_model == 5) { // GLCompute
                has_compute_entry = true;
                const name_bytes = spv_bytes[(pos + 3) * 4 .. (pos + wc) * 4];
                const nul_pos = std.mem.indexOfScalar(u8, name_bytes, 0) orelse return error.InvalidSpirv;
                if (nul_pos == 0 or nul_pos >= info.entry_point_buf.len) return error.InvalidSpirv;
                @memcpy(info.entry_point_buf[0..nul_pos], name_bytes[0..nul_pos]);
                info.entry_point_buf[nul_pos] = 0;
                info.entry_point_len = nul_pos;
            }
        } else if (op == 16 and wc >= 6) {
            // OpExecutionMode (16): EntryPoint (word 1), Mode (word 2), LocalSize X,Y,Z (words 3,4,5)
            const mode = std.mem.readInt(u32, spv_bytes[(pos + 2) * 4 ..][0..4], .little);
            if (mode == 17) { // LocalSize
                info.workgroup_size = .{
                    std.mem.readInt(u32, spv_bytes[(pos + 3) * 4 ..][0..4], .little),
                    std.mem.readInt(u32, spv_bytes[(pos + 4) * 4 ..][0..4], .little),
                    std.mem.readInt(u32, spv_bytes[(pos + 5) * 4 ..][0..4], .little),
                };
            }
        }
        pos += wc;
        info.instruction_count += 1;
    }
    if (!has_compute_entry) return error.InvalidSpirv;
    return info;
}

pub const DeviceInitOptions = struct {
    loader_path: []const u8,
    fallback_icd_path: []const u8 = "",
    memory_budget_bytes: usize = 64 * 1024 * 1024,
    prefer_software: bool = false,
    max_bindings: u32 = 8,
};

fn rankPhysicalDeviceType(device_type: u32) u32 {
    return switch (device_type) {
        VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU => 100,
        VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU => 80,
        VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU => 60,
        VK_PHYSICAL_DEVICE_TYPE_CPU => 20,
        else => 10,
    };
}

pub const KernelVersion = struct {
    version: u64,
    shader: VkShaderModule,
    pipeline: VkPipeline,
    owned_desc_layout: VkDescriptorSetLayout = 0,
    owned_pipe_layout: VkPipelineLayout = 0,
    bindings: []BindingDesc = &.{},
    push_constant_bytes: u32 = 64,
    workgroup_size: [3]u32 = .{ 64, 1, 1 },
    in_flight_fences: u32 = 0,
    retired: bool = false,
};

pub const InFlightDispatch = struct {
    kernel: *KernelVersion,
    fence: VkFence,
    cmd: VkCommandBuffer,
    dset: VkDescriptorSet,
    completed: bool = false,
};

/// Fence-guarded hot-reloadable GPU compute kernel cell supporting arbitrary descriptor layouts,
/// push constants, workgroup sizes, and deferred destruction of in-flight pipelines.
pub const GpuKernelCell = struct {
    allocator: std.mem.Allocator,
    name: []u8,
    current: ?*KernelVersion = null,
    retired: std.ArrayListUnmanaged(*KernelVersion) = .empty,
    reclaimed_kernels: u64 = 0,
    deferred_reclaims: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, name: []const u8) GpuError!GpuKernelCell {
        const dup = allocator.dupe(u8, name) catch return error.OutOfMemory;
        return .{ .allocator = allocator, .name = dup };
    }

    pub fn deinit(self: *GpuKernelCell, dev: *VulkanGpuDevice) void {
        if (self.current) |k| {
            dev.destroyKernelVersion(k);
            self.current = null;
        }
        for (self.retired.items) |k| dev.destroyKernelVersion(k);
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
                dev.destroyKernelVersion(kv);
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
                dev.destroyKernelVersion(k);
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

pub const VulkanGpuDevice = struct {
    allocator: std.mem.Allocator,
    loader: HMODULE,
    vk: VkFns,
    instance: VkInstance = null,
    physical: VkPhysicalDevice = null,
    device: VkDevice = null,
    queue: VkQueue = null,
    queue_family: u32 = 0,
    mem_props: VkPhysicalDeviceMemoryProperties = undefined,
    device_name: [256]u8 = [_]u8{0} ** 256,
    device_type: u32 = 0,
    used_fallback_icd: bool = false,
    api_version: u32 = 0,
    supports_f64: bool = false,
    device_lost: bool = false,
    max_bindings: u32 = 8,

    desc_layout: VkDescriptorSetLayout = 0,
    desc_pool: VkDescriptorPool = 0,
    pipe_layout: VkPipelineLayout = 0,
    pipe_cache: VkPipelineCache = 0,
    cmd_pool: VkCommandPool = 0,

    // Strict OOM memory budget
    memory_budget_bytes: usize,
    memory_used_bytes: usize = 0,

    // Default hot-reloadable kernel cell state (backward-compatible API)
    current_kernel: ?*KernelVersion = null,
    retired_kernels: std.ArrayListUnmanaged(*KernelVersion) = .empty,
    reclaimed_kernels: u64 = 0,
    deferred_reclaims: u64 = 0,
    corrupt_cache_rejected: bool = false,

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
        const gipa: *const fn (VkInstance, [*:0]const u8) callconv(VK_CC) ?FARPROC = @ptrCast(@alignCast(gipa_raw));

        const create_inst = try loadInstFn(@TypeOf(@as(VkFns, undefined).CreateInstance), gipa, null, "vkCreateInstance");
        const app_info = VkApplicationInfo{};
        const inst_ci = VkInstanceCreateInfo{ .pApplicationInfo = &app_info };
        var instance: VkInstance = null;
        if (create_inst(&inst_ci, null, &instance) != VK_SUCCESS or instance == null) {
            if (!used_fallback and opts.fallback_icd_path.len > 0) {
                platform.setEnv(allocator, "VK_ICD_FILENAMES", opts.fallback_icd_path);
                used_fallback = true;
                if (create_inst(&inst_ci, null, &instance) != VK_SUCCESS or instance == null) return error.VulkanCallFailed;
            } else {
                return error.VulkanCallFailed;
            }
        }
        var destroy_inst = try loadInstFn(@TypeOf(@as(VkFns, undefined).DestroyInstance), gipa, instance, "vkDestroyInstance");
        errdefer destroy_inst(instance, null);

        var enum_phys = try loadInstFn(@TypeOf(@as(VkFns, undefined).EnumeratePhysicalDevices), gipa, instance, "vkEnumeratePhysicalDevices");
        var dev_count: u32 = 0;
        var enum_ok = (enum_phys(instance, &dev_count, null) == VK_SUCCESS and dev_count > 0);
        if (!enum_ok and !used_fallback and opts.fallback_icd_path.len > 0) {
            destroy_inst(instance, null);
            instance = null;
            platform.setEnv(allocator, "VK_ICD_FILENAMES", opts.fallback_icd_path);
            used_fallback = true;
            if (create_inst(&inst_ci, null, &instance) != VK_SUCCESS or instance == null) return error.NoVulkanDevice;
            destroy_inst = try loadInstFn(@TypeOf(@as(VkFns, undefined).DestroyInstance), gipa, instance, "vkDestroyInstance");
            enum_phys = try loadInstFn(@TypeOf(@as(VkFns, undefined).EnumeratePhysicalDevices), gipa, instance, "vkEnumeratePhysicalDevices");
            dev_count = 0;
            enum_ok = (enum_phys(instance, &dev_count, null) == VK_SUCCESS and dev_count > 0);
        }
        if (!enum_ok) return error.NoVulkanDevice;

        const get_props = try loadInstFn(@TypeOf(@as(VkFns, undefined).GetPhysicalDeviceProperties), gipa, instance, "vkGetPhysicalDeviceProperties");
        const get_feats = try loadInstFn(@TypeOf(@as(VkFns, undefined).GetPhysicalDeviceFeatures), gipa, instance, "vkGetPhysicalDeviceFeatures");
        const get_mem = try loadInstFn(@TypeOf(@as(VkFns, undefined).GetPhysicalDeviceMemoryProperties), gipa, instance, "vkGetPhysicalDeviceMemoryProperties");
        const get_qf = try loadInstFn(@TypeOf(@as(VkFns, undefined).GetPhysicalDeviceQueueFamilyProperties), gipa, instance, "vkGetPhysicalDeviceQueueFamilyProperties");
        const create_dev = try loadInstFn(@TypeOf(@as(VkFns, undefined).CreateDevice), gipa, instance, "vkCreateDevice");
        const gdpa = try loadInstFn(@TypeOf(@as(VkFns, undefined).GetDeviceProcAddr), gipa, instance, "vkGetDeviceProcAddr");

        var phys_list: [16]VkPhysicalDevice = undefined;
        dev_count = @min(dev_count, 16);
        if (enum_phys(instance, &dev_count, &phys_list) != VK_SUCCESS or dev_count == 0) return error.NoVulkanDevice;

        var physical = phys_list[0];
        var best_score: u32 = 0;
        var props: VkPhysicalDeviceProperties = undefined;
        for (phys_list[0..dev_count]) |p| {
            get_props(p, &props);
            const name_slice = std.mem.sliceTo(&props.deviceName, 0);
            var score = rankPhysicalDeviceType(props.deviceType);
            if (opts.prefer_software and std.mem.indexOf(u8, name_slice, "llvmpipe") != null) {
                score = 1000;
            }
            if (score > best_score) {
                best_score = score;
                physical = p;
            }
        }
        get_props(physical, &props);
        var feats: VkPhysicalDeviceFeatures = undefined;
        get_feats(physical, &feats);
        var mem_props: VkPhysicalDeviceMemoryProperties = undefined;
        get_mem(physical, &mem_props);

        var qf_count: u32 = 0;
        get_qf(physical, &qf_count, null);
        var qfs: [16]VkQueueFamilyProperties = undefined;
        qf_count = @min(qf_count, 16);
        get_qf(physical, &qf_count, &qfs);
        var qf_idx: ?u32 = null;
        for (qfs[0..qf_count], 0..) |qf, idx| {
            if ((qf.queueFlags & VK_QUEUE_COMPUTE_BIT) != 0) {
                qf_idx = @intCast(idx);
                break;
            }
        }
        const compute_qf = qf_idx orelse return error.NoComputeQueue;

        var enabled_feats = VkPhysicalDeviceFeatures{ .features = [_]VkBool32{0} ** 55 };
        if (feats.features[36] != 0) {
            enabled_feats.features[36] = 1; // shaderFloat64
        }

        const prio: f32 = 1.0;
        const qci = VkDeviceQueueCreateInfo{ .queueFamilyIndex = compute_qf, .pQueuePriorities = &prio };
        const dci = VkDeviceCreateInfo{
            .pQueueCreateInfos = &qci,
            .pEnabledFeatures = &enabled_feats,
        };
        var device: VkDevice = null;
        if (create_dev(physical, &dci, null, &device) != VK_SUCCESS or device == null) {
            return error.VulkanCallFailed;
        }

        const vk = VkFns{
            .GetInstanceProcAddr = gipa,
            .GetDeviceProcAddr = gdpa,
            .CreateInstance = create_inst,
            .DestroyInstance = destroy_inst,
            .EnumeratePhysicalDevices = enum_phys,
            .GetPhysicalDeviceProperties = get_props,
            .GetPhysicalDeviceFeatures = get_feats,
            .GetPhysicalDeviceMemoryProperties = get_mem,
            .GetPhysicalDeviceQueueFamilyProperties = get_qf,
            .CreateDevice = create_dev,
            .DestroyDevice = try loadDevFn(@TypeOf(@as(VkFns, undefined).DestroyDevice), gdpa, device, "vkDestroyDevice"),
            .GetDeviceQueue = try loadDevFn(@TypeOf(@as(VkFns, undefined).GetDeviceQueue), gdpa, device, "vkGetDeviceQueue"),
            .CreateBuffer = try loadDevFn(@TypeOf(@as(VkFns, undefined).CreateBuffer), gdpa, device, "vkCreateBuffer"),
            .DestroyBuffer = try loadDevFn(@TypeOf(@as(VkFns, undefined).DestroyBuffer), gdpa, device, "vkDestroyBuffer"),
            .GetBufferMemoryRequirements = try loadDevFn(@TypeOf(@as(VkFns, undefined).GetBufferMemoryRequirements), gdpa, device, "vkGetBufferMemoryRequirements"),
            .AllocateMemory = try loadDevFn(@TypeOf(@as(VkFns, undefined).AllocateMemory), gdpa, device, "vkAllocateMemory"),
            .FreeMemory = try loadDevFn(@TypeOf(@as(VkFns, undefined).FreeMemory), gdpa, device, "vkFreeMemory"),
            .BindBufferMemory = try loadDevFn(@TypeOf(@as(VkFns, undefined).BindBufferMemory), gdpa, device, "vkBindBufferMemory"),
            .MapMemory = try loadDevFn(@TypeOf(@as(VkFns, undefined).MapMemory), gdpa, device, "vkMapMemory"),
            .UnmapMemory = try loadDevFn(@TypeOf(@as(VkFns, undefined).UnmapMemory), gdpa, device, "vkUnmapMemory"),
            .CreateDescriptorSetLayout = try loadDevFn(@TypeOf(@as(VkFns, undefined).CreateDescriptorSetLayout), gdpa, device, "vkCreateDescriptorSetLayout"),
            .DestroyDescriptorSetLayout = try loadDevFn(@TypeOf(@as(VkFns, undefined).DestroyDescriptorSetLayout), gdpa, device, "vkDestroyDescriptorSetLayout"),
            .CreateDescriptorPool = try loadDevFn(@TypeOf(@as(VkFns, undefined).CreateDescriptorPool), gdpa, device, "vkCreateDescriptorPool"),
            .DestroyDescriptorPool = try loadDevFn(@TypeOf(@as(VkFns, undefined).DestroyDescriptorPool), gdpa, device, "vkDestroyDescriptorPool"),
            .AllocateDescriptorSets = try loadDevFn(@TypeOf(@as(VkFns, undefined).AllocateDescriptorSets), gdpa, device, "vkAllocateDescriptorSets"),
            .FreeDescriptorSets = try loadDevFn(@TypeOf(@as(VkFns, undefined).FreeDescriptorSets), gdpa, device, "vkFreeDescriptorSets"),
            .UpdateDescriptorSets = try loadDevFn(@TypeOf(@as(VkFns, undefined).UpdateDescriptorSets), gdpa, device, "vkUpdateDescriptorSets"),
            .CreatePipelineLayout = try loadDevFn(@TypeOf(@as(VkFns, undefined).CreatePipelineLayout), gdpa, device, "vkCreatePipelineLayout"),
            .DestroyPipelineLayout = try loadDevFn(@TypeOf(@as(VkFns, undefined).DestroyPipelineLayout), gdpa, device, "vkDestroyPipelineLayout"),
            .CreateShaderModule = try loadDevFn(@TypeOf(@as(VkFns, undefined).CreateShaderModule), gdpa, device, "vkCreateShaderModule"),
            .DestroyShaderModule = try loadDevFn(@TypeOf(@as(VkFns, undefined).DestroyShaderModule), gdpa, device, "vkDestroyShaderModule"),
            .CreatePipelineCache = try loadDevFn(@TypeOf(@as(VkFns, undefined).CreatePipelineCache), gdpa, device, "vkCreatePipelineCache"),
            .DestroyPipelineCache = try loadDevFn(@TypeOf(@as(VkFns, undefined).DestroyPipelineCache), gdpa, device, "vkDestroyPipelineCache"),
            .GetPipelineCacheData = try loadDevFn(@TypeOf(@as(VkFns, undefined).GetPipelineCacheData), gdpa, device, "vkGetPipelineCacheData"),
            .CreateComputePipelines = try loadDevFn(@TypeOf(@as(VkFns, undefined).CreateComputePipelines), gdpa, device, "vkCreateComputePipelines"),
            .DestroyPipeline = try loadDevFn(@TypeOf(@as(VkFns, undefined).DestroyPipeline), gdpa, device, "vkDestroyPipeline"),
            .CreateCommandPool = try loadDevFn(@TypeOf(@as(VkFns, undefined).CreateCommandPool), gdpa, device, "vkCreateCommandPool"),
            .DestroyCommandPool = try loadDevFn(@TypeOf(@as(VkFns, undefined).DestroyCommandPool), gdpa, device, "vkDestroyCommandPool"),
            .AllocateCommandBuffers = try loadDevFn(@TypeOf(@as(VkFns, undefined).AllocateCommandBuffers), gdpa, device, "vkAllocateCommandBuffers"),
            .FreeCommandBuffers = try loadDevFn(@TypeOf(@as(VkFns, undefined).FreeCommandBuffers), gdpa, device, "vkFreeCommandBuffers"),
            .BeginCommandBuffer = try loadDevFn(@TypeOf(@as(VkFns, undefined).BeginCommandBuffer), gdpa, device, "vkBeginCommandBuffer"),
            .EndCommandBuffer = try loadDevFn(@TypeOf(@as(VkFns, undefined).EndCommandBuffer), gdpa, device, "vkEndCommandBuffer"),
            .CmdBindPipeline = try loadDevFn(@TypeOf(@as(VkFns, undefined).CmdBindPipeline), gdpa, device, "vkCmdBindPipeline"),
            .CmdBindDescriptorSets = try loadDevFn(@TypeOf(@as(VkFns, undefined).CmdBindDescriptorSets), gdpa, device, "vkCmdBindDescriptorSets"),
            .CmdPushConstants = try loadDevFn(@TypeOf(@as(VkFns, undefined).CmdPushConstants), gdpa, device, "vkCmdPushConstants"),
            .CmdCopyBuffer = try loadDevFn(@TypeOf(@as(VkFns, undefined).CmdCopyBuffer), gdpa, device, "vkCmdCopyBuffer"),
            .CmdPipelineBarrier = try loadDevFn(@TypeOf(@as(VkFns, undefined).CmdPipelineBarrier), gdpa, device, "vkCmdPipelineBarrier"),
            .CmdDispatch = try loadDevFn(@TypeOf(@as(VkFns, undefined).CmdDispatch), gdpa, device, "vkCmdDispatch"),
            .CreateFence = try loadDevFn(@TypeOf(@as(VkFns, undefined).CreateFence), gdpa, device, "vkCreateFence"),
            .DestroyFence = try loadDevFn(@TypeOf(@as(VkFns, undefined).DestroyFence), gdpa, device, "vkDestroyFence"),
            .QueueSubmit = try loadDevFn(@TypeOf(@as(VkFns, undefined).QueueSubmit), gdpa, device, "vkQueueSubmit"),
            .WaitForFences = try loadDevFn(@TypeOf(@as(VkFns, undefined).WaitForFences), gdpa, device, "vkWaitForFences"),
            .DeviceWaitIdle = try loadDevFn(@TypeOf(@as(VkFns, undefined).DeviceWaitIdle), gdpa, device, "vkDeviceWaitIdle"),
        };

        const n_bindings = @min(@max(opts.max_bindings, 3), MAX_KERNEL_BINDINGS);
        var self = VulkanGpuDevice{
            .allocator = allocator,
            .loader = loader,
            .vk = vk,
            .instance = instance,
            .physical = physical,
            .device = device,
            .queue_family = compute_qf,
            .mem_props = mem_props,
            .device_name = props.deviceName,
            .device_type = props.deviceType,
            .used_fallback_icd = used_fallback,
            .api_version = props.apiVersion,
            .supports_f64 = feats.features[36] != 0,
            .max_bindings = n_bindings,
            .memory_budget_bytes = opts.memory_budget_bytes,
        };
        errdefer {
            if (self.cmd_pool != 0) vk.DestroyCommandPool(device, self.cmd_pool, null);
            if (self.pipe_cache != 0) vk.DestroyPipelineCache(device, self.pipe_cache, null);
            if (self.pipe_layout != 0) vk.DestroyPipelineLayout(device, self.pipe_layout, null);
            if (self.desc_pool != 0) vk.DestroyDescriptorPool(device, self.desc_pool, null);
            if (self.desc_layout != 0) vk.DestroyDescriptorSetLayout(device, self.desc_layout, null);
            vk.DestroyDevice(device, null);
        }
        vk.GetDeviceQueue(device, compute_qf, 0, &self.queue);

        var bindings: [MAX_KERNEL_BINDINGS]VkDescriptorSetLayoutBinding = undefined;
        for (0..n_bindings) |bi| {
            bindings[bi] = .{
                .binding = @intCast(bi),
                .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
                .descriptorCount = 1,
                .stageFlags = VK_SHADER_STAGE_COMPUTE_BIT,
            };
        }
        const dsl_ci = VkDescriptorSetLayoutCreateInfo{ .bindingCount = n_bindings, .pBindings = &bindings };
        if (vk.CreateDescriptorSetLayout(device, &dsl_ci, null, &self.desc_layout) != VK_SUCCESS) return error.VulkanCallFailed;

        const pool_sizes = [_]VkDescriptorPoolSize{
            .{ .type = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = 1024 },
            .{ .type = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .descriptorCount = 512 },
        };
        const dp_ci = VkDescriptorPoolCreateInfo{
            .flags = VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT,
            .maxSets = 256,
            .poolSizeCount = pool_sizes.len,
            .pPoolSizes = &pool_sizes,
        };
        if (vk.CreateDescriptorPool(device, &dp_ci, null, &self.desc_pool) != VK_SUCCESS) return error.VulkanCallFailed;

        const pc_range = [_]VkPushConstantRange{.{
            .stageFlags = VK_SHADER_STAGE_COMPUTE_BIT,
            .offset = 0,
            .size = MAX_PUSH_CONSTANT_BYTES,
        }};
        const pl_ci = VkPipelineLayoutCreateInfo{
            .pSetLayouts = &self.desc_layout,
            .pushConstantRangeCount = 1,
            .pPushConstantRanges = &pc_range,
        };
        if (vk.CreatePipelineLayout(device, &pl_ci, null, &self.pipe_layout) != VK_SUCCESS) return error.VulkanCallFailed;

        const pc_ci = VkPipelineCacheCreateInfo{};
        if (vk.CreatePipelineCache(device, &pc_ci, null, &self.pipe_cache) != VK_SUCCESS) return error.VulkanCallFailed;

        const cp_ci = VkCommandPoolCreateInfo{ .queueFamilyIndex = compute_qf };
        if (vk.CreateCommandPool(device, &cp_ci, null, &self.cmd_pool) != VK_SUCCESS) return error.VulkanCallFailed;

        return self;
    }

    pub fn deinit(self: *VulkanGpuDevice) void {
        if (self.device != null and !self.device_lost) {
            _ = self.vk.DeviceWaitIdle(self.device);
        }
        if (self.current_kernel) |k| {
            self.destroyKernelVersion(k);
            self.current_kernel = null;
        }
        for (self.retired_kernels.items) |k| self.destroyKernelVersion(k);
        self.retired_kernels.deinit(self.allocator);

        if (self.cmd_pool != 0) self.vk.DestroyCommandPool(self.device, self.cmd_pool, null);
        if (self.pipe_cache != 0) self.vk.DestroyPipelineCache(self.device, self.pipe_cache, null);
        if (self.pipe_layout != 0) self.vk.DestroyPipelineLayout(self.device, self.pipe_layout, null);
        if (self.desc_pool != 0) self.vk.DestroyDescriptorPool(self.device, self.desc_pool, null);
        if (self.desc_layout != 0) self.vk.DestroyDescriptorSetLayout(self.device, self.desc_layout, null);
        if (self.device != null) self.vk.DestroyDevice(self.device, null);
        if (self.instance != null) self.vk.DestroyInstance(self.instance, null);
        platform.closeLibrary(self.loader);
    }

    fn destroyKernelVersion(self: *VulkanGpuDevice, k: *KernelVersion) void {
        if (k.pipeline != 0) self.vk.DestroyPipeline(self.device, k.pipeline, null);
        if (k.shader != 0) self.vk.DestroyShaderModule(self.device, k.shader, null);
        if (k.owned_pipe_layout != 0) self.vk.DestroyPipelineLayout(self.device, k.owned_pipe_layout, null);
        if (k.owned_desc_layout != 0) self.vk.DestroyDescriptorSetLayout(self.device, k.owned_desc_layout, null);
        if (k.bindings.len > 0) self.allocator.free(k.bindings);
        self.allocator.destroy(k);
    }

    pub fn negotiateFeature(self: *const VulkanGpuDevice, feature: []const u8) GpuError!void {
        if (std.mem.eql(u8, feature, "compute_shader")) return;
        if (std.mem.eql(u8, feature, "uniform_buffer")) return;
        if (std.mem.eql(u8, feature, "push_constants")) return;
        if (std.mem.eql(u8, feature, "shader_float64")) {
            if (!self.supports_f64) return error.FeatureUnsupported;
            return;
        }
        return error.FeatureUnsupported;
    }

    pub fn loadSealedPipelineCache(self: *VulkanGpuDevice, sealed: []const u8) GpuError!void {
        if (self.device_lost) return error.DeviceLost;
        if (sealed.len < 40 or !std.mem.eql(u8, sealed[0..8], "TSFGPC1\x00")) {
            self.corrupt_cache_rejected = true;
            return error.CorruptPipelineCache;
        }
        var actual_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(sealed[40..], &actual_hash, .{});
        if (!std.mem.eql(u8, &actual_hash, sealed[8..40])) {
            self.corrupt_cache_rejected = true;
            return error.CorruptPipelineCache;
        }
        var new_cache: VkPipelineCache = 0;
        const pc_ci = VkPipelineCacheCreateInfo{
            .initialDataSize = sealed.len - 40,
            .pInitialData = if (sealed.len > 40) sealed[40..].ptr else null,
        };
        if (self.vk.CreatePipelineCache(self.device, &pc_ci, null, &new_cache) != VK_SUCCESS) {
            self.corrupt_cache_rejected = true;
            return error.CorruptPipelineCache;
        }
        if (self.pipe_cache != 0) self.vk.DestroyPipelineCache(self.device, self.pipe_cache, null);
        self.pipe_cache = new_cache;
    }

    /// Rebuild a clean empty Vulkan pipeline cache after rejecting a corrupted cache blob.
    pub fn rebuildPipelineCache(self: *VulkanGpuDevice) GpuError!void {
        if (self.device_lost) return error.DeviceLost;
        var new_cache: VkPipelineCache = 0;
        const pc_ci = VkPipelineCacheCreateInfo{};
        if (self.vk.CreatePipelineCache(self.device, &pc_ci, null, &new_cache) != VK_SUCCESS) {
            return error.VulkanCallFailed;
        }
        if (self.pipe_cache != 0) self.vk.DestroyPipelineCache(self.device, self.pipe_cache, null);
        self.pipe_cache = new_cache;
    }

    pub fn exportSealedPipelineCache(self: *VulkanGpuDevice, allocator: std.mem.Allocator) GpuError![]u8 {
        if (self.device_lost) return error.DeviceLost;
        var sz: usize = 0;
        if (self.vk.GetPipelineCacheData(self.device, self.pipe_cache, &sz, null) != VK_SUCCESS) {
            return error.VulkanCallFailed;
        }
        const out = allocator.alloc(u8, 40 + sz) catch return error.OutOfMemory;
        errdefer allocator.free(out);
        @memcpy(out[0..8], "TSFGPC1\x00");
        if (sz > 0) {
            if (self.vk.GetPipelineCacheData(self.device, self.pipe_cache, &sz, out[40..].ptr) != VK_SUCCESS) {
                return error.VulkanCallFailed;
            }
        }
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(out[40..], &digest, .{});
        @memcpy(out[8..40], &digest);
        return out;
    }

    fn findHostVisibleMemType(self: *const VulkanGpuDevice, type_bits: u32) GpuError!u32 {
        const wanted = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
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
            if ((type_bits & bit) != 0 and (flags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) != 0 and (flags & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) == 0) {
                return .{ .idx = @intCast(i), .host_visible = false };
            }
        }
        const both = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        for (0..self.mem_props.memoryTypeCount) |i| {
            const bit = @as(u32, 1) << @intCast(i);
            if ((type_bits & bit) != 0 and (self.mem_props.memoryTypes[i].propertyFlags & both) == both) {
                return .{ .idx = @intCast(i), .host_visible = true };
            }
        }
        return null;
    }

    fn createHostVisibleBufferWithUsage(self: *VulkanGpuDevice, byte_size: usize, usage: u32, is_uniform: bool) GpuError!GpuBuffer {
        if (self.device_lost) return error.DeviceLost;
        if (byte_size == 0) return error.InvalidBufferRange;
        if (self.memory_used_bytes + byte_size > self.memory_budget_bytes) {
            return error.GpuOutOfMemory;
        }
        const bci = VkBufferCreateInfo{
            .size = byte_size,
            .usage = usage,
        };
        var buf: VkBuffer = 0;
        if (self.vk.CreateBuffer(self.device, &bci, null, &buf) != VK_SUCCESS) return error.VulkanCallFailed;
        errdefer self.vk.DestroyBuffer(self.device, buf, null);

        var req: VkMemoryRequirements = undefined;
        self.vk.GetBufferMemoryRequirements(self.device, buf, &req);
        if (self.memory_used_bytes + req.size > self.memory_budget_bytes) {
            return error.GpuOutOfMemory;
        }
        const mtype = try self.findHostVisibleMemType(req.memoryTypeBits);
        const mai = VkMemoryAllocateInfo{ .allocationSize = req.size, .memoryTypeIndex = mtype };
        var mem: VkDeviceMemory = 0;
        if (self.vk.AllocateMemory(self.device, &mai, null, &mem) != VK_SUCCESS) return error.GpuOutOfMemory;
        errdefer self.vk.FreeMemory(self.device, mem, null);

        if (self.vk.BindBufferMemory(self.device, buf, mem, 0) != VK_SUCCESS) return error.VulkanCallFailed;
        const alloc_sz: usize = @intCast(req.size);
        self.memory_used_bytes += alloc_sz;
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
            VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
            false,
        );
    }

    /// Create a host-visible UniformBuffer (`UniformBuffer<T>` binding).
    pub fn createUniformBuffer(self: *VulkanGpuDevice, byte_size: usize) GpuError!GpuBuffer {
        return self.createHostVisibleBufferWithUsage(
            byte_size,
            VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
            true,
        );
    }

    pub fn createDeviceLocalBuffer(self: *VulkanGpuDevice, byte_size: usize) GpuError!GpuBuffer {
        if (self.device_lost) return error.DeviceLost;
        if (byte_size == 0) return error.InvalidBufferRange;
        if (self.memory_used_bytes + byte_size > self.memory_budget_bytes) return error.GpuOutOfMemory;
        const usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        const bci = VkBufferCreateInfo{
            .size = byte_size,
            .usage = usage,
        };
        var buf: VkBuffer = 0;
        if (self.vk.CreateBuffer(self.device, &bci, null, &buf) != VK_SUCCESS) return error.VulkanCallFailed;
        errdefer self.vk.DestroyBuffer(self.device, buf, null);

        var req: VkMemoryRequirements = undefined;
        self.vk.GetBufferMemoryRequirements(self.device, buf, &req);
        if (self.memory_used_bytes + req.size > self.memory_budget_bytes) return error.GpuOutOfMemory;

        const chosen = self.findDeviceLocalMemType(req.memoryTypeBits) orelse .{
            .idx = try self.findHostVisibleMemType(req.memoryTypeBits),
            .host_visible = true,
        };
        const mai = VkMemoryAllocateInfo{ .allocationSize = req.size, .memoryTypeIndex = chosen.idx };
        var mem: VkDeviceMemory = 0;
        if (self.vk.AllocateMemory(self.device, &mai, null, &mem) != VK_SUCCESS) return error.GpuOutOfMemory;
        errdefer self.vk.FreeMemory(self.device, mem, null);

        if (self.vk.BindBufferMemory(self.device, buf, mem, 0) != VK_SUCCESS) return error.VulkanCallFailed;
        const alloc_sz: usize = @intCast(req.size);
        self.memory_used_bytes += alloc_sz;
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
        src_buf: VkBuffer,
        dst_buf: VkBuffer,
        byte_len: usize,
        upload: bool,
    ) GpuError!void {
        var cmd: VkCommandBuffer = null;
        const cb_ai = VkCommandBufferAllocateInfo{ .commandPool = self.cmd_pool };
        if (self.vk.AllocateCommandBuffers(self.device, &cb_ai, &cmd) != VK_SUCCESS or cmd == null) return error.VulkanCallFailed;
        defer self.vk.FreeCommandBuffers(self.device, self.cmd_pool, 1, &cmd);

        const begin_info = VkCommandBufferBeginInfo{};
        if (self.vk.BeginCommandBuffer(cmd, &begin_info) != VK_SUCCESS) return error.VulkanCallFailed;
        if (!upload) {
            const pre_bar = [_]VkBufferMemoryBarrier{.{
                .srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT,
                .dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT,
                .buffer = src_buf,
                .size = byte_len,
            }};
            self.vk.CmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, null, 1, &pre_bar, 0, null);
        }
        const region = VkBufferCopy{ .size = byte_len };
        self.vk.CmdCopyBuffer(cmd, src_buf, dst_buf, 1, &region);
        if (upload) {
            const post_bar = [_]VkBufferMemoryBarrier{.{
                .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
                .dstAccessMask = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT,
                .buffer = dst_buf,
                .size = byte_len,
            }};
            self.vk.CmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, 0, 0, null, 1, &post_bar, 0, null);
        }
        if (self.vk.EndCommandBuffer(cmd) != VK_SUCCESS) return error.VulkanCallFailed;

        const fci = VkFenceCreateInfo{};
        var fence: VkFence = 0;
        if (self.vk.CreateFence(self.device, &fci, null, &fence) != VK_SUCCESS) return error.VulkanCallFailed;
        defer self.vk.DestroyFence(self.device, fence, null);

        const sub = VkSubmitInfo{ .pCommandBuffers = &cmd };
        const qres = self.vk.QueueSubmit(self.queue, 1, &sub, fence);
        if (qres == VK_ERROR_DEVICE_LOST) {
            self.device_lost = true;
            return error.DeviceLost;
        }
        if (qres != VK_SUCCESS) return error.VulkanCallFailed;
        if (self.vk.WaitForFences(self.device, 1, &fence, 1, 10_000_000_000) != VK_SUCCESS) return error.FenceTimeout;
    }

    pub fn destroyBuffer(self: *VulkanGpuDevice, b: *GpuBuffer) void {
        if (b.buffer != 0) self.vk.DestroyBuffer(self.device, b.buffer, null);
        if (b.memory != 0) self.vk.FreeMemory(self.device, b.memory, null);
        if (self.memory_used_bytes >= b.alloc_size) {
            self.memory_used_bytes -= b.alloc_size;
        } else {
            self.memory_used_bytes = 0;
        }
        b.* = .{};
    }

    pub fn uploadBytes(self: *VulkanGpuDevice, b: GpuBuffer, src: []const u8) GpuError!void {
        if (self.device_lost) return error.DeviceLost;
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
        if (self.vk.MapMemory(self.device, b.memory, 0, src.len, 0, &mapped) != VK_SUCCESS or mapped == null) {
            return error.VulkanCallFailed;
        }
        defer self.vk.UnmapMemory(self.device, b.memory);
        const dst: [*]u8 = @ptrCast(mapped.?);
        @memcpy(dst[0..src.len], src);
    }

    pub fn downloadBytes(self: *VulkanGpuDevice, b: GpuBuffer, dst: []u8) GpuError!void {
        if (self.device_lost) return error.DeviceLost;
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
        if (self.vk.MapMemory(self.device, b.memory, 0, dst.len, 0, &mapped) != VK_SUCCESS or mapped == null) {
            return error.VulkanCallFailed;
        }
        defer self.vk.UnmapMemory(self.device, b.memory);
        const src: [*]const u8 = @ptrCast(mapped.?);
        @memcpy(dst, src[0..dst.len]);
    }

    /// Compile a validated SPIR-V 1.3 compute shader into a `KernelVersion` with optional custom
    /// descriptor binding layout (`StorageBuffer` + `UniformBuffer`), push constants, and entry point.
    pub fn compileKernelVersion(
        self: *VulkanGpuDevice,
        version: u64,
        spv_bytes: []const u8,
        layout_spec: ?KernelLayoutSpec,
    ) GpuError!*KernelVersion {
        if (self.device_lost) return error.DeviceLost;
        const spv_info = try validateAndInspectSpirv(spv_bytes);

        const aligned_words = self.allocator.alloc(u32, spv_bytes.len / 4) catch return error.OutOfMemory;
        defer self.allocator.free(aligned_words);
        for (0..aligned_words.len) |i| {
            aligned_words[i] = std.mem.readInt(u32, spv_bytes[i * 4 ..][0..4], .little);
        }

        var owned_dsl: VkDescriptorSetLayout = 0;
        var owned_pl: VkPipelineLayout = 0;
        var owned_bindings: []BindingDesc = &.{};
        var pc_bytes: u32 = MAX_PUSH_CONSTANT_BYTES;
        var wg_size: [3]u32 = spv_info.workgroup_size;

        errdefer {
            if (owned_pl != 0) self.vk.DestroyPipelineLayout(self.device, owned_pl, null);
            if (owned_dsl != 0) self.vk.DestroyDescriptorSetLayout(self.device, owned_dsl, null);
            if (owned_bindings.len > 0) self.allocator.free(owned_bindings);
        }

        if (layout_spec) |spec| {
            if (spec.bindings.len == 0 or spec.bindings.len > MAX_KERNEL_BINDINGS) return error.InvalidLayout;
            if (spec.push_constant_bytes > MAX_PUSH_CONSTANT_BYTES or (spec.push_constant_bytes % 4) != 0) return error.InvalidLayout;
            // Reject duplicate binding indices
            for (spec.bindings, 0..) |b0, i| {
                for (spec.bindings[i + 1 ..]) |b1| {
                    if (b0.binding == b1.binding) return error.InvalidLayout;
                }
            }
            var vk_bindings: [MAX_KERNEL_BINDINGS]VkDescriptorSetLayoutBinding = undefined;
            for (spec.bindings, 0..) |b, i| {
                vk_bindings[i] = .{
                    .binding = b.binding,
                    .descriptorType = b.kind.vkDescriptorType(),
                    .descriptorCount = 1,
                    .stageFlags = VK_SHADER_STAGE_COMPUTE_BIT,
                };
            }
            const dsl_ci = VkDescriptorSetLayoutCreateInfo{
                .bindingCount = @intCast(spec.bindings.len),
                .pBindings = &vk_bindings,
            };
            if (self.vk.CreateDescriptorSetLayout(self.device, &dsl_ci, null, &owned_dsl) != VK_SUCCESS) {
                return error.VulkanCallFailed;
            }
            const pc_range = [_]VkPushConstantRange{.{
                .stageFlags = VK_SHADER_STAGE_COMPUTE_BIT,
                .offset = 0,
                .size = spec.push_constant_bytes,
            }};
            const pl_ci = VkPipelineLayoutCreateInfo{
                .pSetLayouts = &owned_dsl,
                .pushConstantRangeCount = if (spec.push_constant_bytes > 0) 1 else 0,
                .pPushConstantRanges = if (spec.push_constant_bytes > 0) &pc_range else null,
            };
            if (self.vk.CreatePipelineLayout(self.device, &pl_ci, null, &owned_pl) != VK_SUCCESS) {
                return error.VulkanCallFailed;
            }
            owned_bindings = self.allocator.dupe(BindingDesc, spec.bindings) catch return error.OutOfMemory;
            pc_bytes = spec.push_constant_bytes;
            if (spec.workgroup_size[0] > 0) wg_size = spec.workgroup_size;
        }

        const sm_ci = VkShaderModuleCreateInfo{
            .codeSize = spv_bytes.len,
            .pCode = aligned_words.ptr,
        };
        var shader: VkShaderModule = 0;
        if (self.vk.CreateShaderModule(self.device, &sm_ci, null, &shader) != VK_SUCCESS) return error.InvalidSpirv;
        errdefer self.vk.DestroyShaderModule(self.device, shader, null);

        var entry_buf: [128]u8 = [_]u8{0} ** 128;
        const entry_z: [*:0]const u8 = if (layout_spec != null and layout_spec.?.entry_point != null) blk: {
            const ep = layout_spec.?.entry_point.?;
            if (ep.len == 0 or ep.len >= entry_buf.len) return error.InvalidSpirv;
            @memcpy(entry_buf[0..ep.len], ep);
            entry_buf[ep.len] = 0;
            break :blk @ptrCast(&entry_buf);
        } else spv_info.entryPointZ();

        const target_pl = if (owned_pl != 0) owned_pl else self.pipe_layout;
        const cp_ci = VkComputePipelineCreateInfo{
            .stage = .{ .module = shader, .pName = entry_z },
            .layout = target_pl,
        };
        var pipeline: VkPipeline = 0;
        if (self.vk.CreateComputePipelines(self.device, self.pipe_cache, 1, &cp_ci, null, &pipeline) != VK_SUCCESS) {
            return error.VulkanCallFailed;
        }
        errdefer self.vk.DestroyPipeline(self.device, pipeline, null);

        const kv = self.allocator.create(KernelVersion) catch return error.OutOfMemory;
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
                self.destroyKernelVersion(kv);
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

        var dset: VkDescriptorSet = 0;
        const ds_ai = VkDescriptorSetAllocateInfo{ .descriptorPool = self.desc_pool, .pSetLayouts = &target_dsl };
        if (self.vk.AllocateDescriptorSets(self.device, &ds_ai, &dset) != VK_SUCCESS) return error.VulkanCallFailed;
        errdefer _ = self.vk.FreeDescriptorSets(self.device, self.desc_pool, 1, &dset);

        var buf_infos: [MAX_KERNEL_BINDINGS]VkDescriptorBufferInfo = undefined;
        var writes: [MAX_KERNEL_BINDINGS]VkWriteDescriptorSet = undefined;
        for (bound_buffers, 0..) |bb, i| {
            if (bb.buffer.buffer == 0 or bb.offset >= bb.buffer.byte_size) return error.InvalidBufferRange;
            const effective_range = if (bb.range == 0) bb.buffer.byte_size - bb.offset else bb.range;
            if (effective_range == 0 or bb.offset + effective_range > bb.buffer.byte_size) return error.InvalidBufferRange;

            var desc_type: u32 = if (bb.buffer.is_uniform) VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER else VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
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
                desc_type = kind.vkDescriptorType();
            } else {
                if (bb.binding >= self.max_bindings or bb.buffer.is_uniform) return error.InvalidLayout;
            }

            buf_infos[i] = .{ .buffer = bb.buffer.buffer, .offset = bb.offset, .range = effective_range };
            writes[i] = .{
                .dstSet = dset,
                .dstBinding = bb.binding,
                .descriptorType = desc_type,
                .pBufferInfo = &buf_infos[i],
            };
        }
        self.vk.UpdateDescriptorSets(self.device, @intCast(bound_buffers.len), &writes, 0, null);

        var cmd: VkCommandBuffer = null;
        const cb_ai = VkCommandBufferAllocateInfo{ .commandPool = self.cmd_pool };
        if (self.vk.AllocateCommandBuffers(self.device, &cb_ai, &cmd) != VK_SUCCESS or cmd == null) return error.VulkanCallFailed;
        errdefer self.vk.FreeCommandBuffers(self.device, self.cmd_pool, 1, &cmd);

        const begin_info = VkCommandBufferBeginInfo{};
        if (self.vk.BeginCommandBuffer(cmd, &begin_info) != VK_SUCCESS) return error.VulkanCallFailed;
        self.vk.CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, kv.pipeline);
        self.vk.CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, target_pl, 0, 1, &dset, 0, null);
        if (push_constants.len > 0) {
            self.vk.CmdPushConstants(cmd, target_pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, @intCast(push_constants.len), push_constants.ptr);
        }
        self.vk.CmdDispatch(cmd, @max(groups[0], 1), @max(groups[1], 1), @max(groups[2], 1));
        if (self.vk.EndCommandBuffer(cmd) != VK_SUCCESS) return error.VulkanCallFailed;

        const fci = VkFenceCreateInfo{};
        var fence: VkFence = 0;
        if (self.vk.CreateFence(self.device, &fci, null, &fence) != VK_SUCCESS) return error.VulkanCallFailed;

        const sub = VkSubmitInfo{ .pCommandBuffers = &cmd };
        const qres = self.vk.QueueSubmit(self.queue, 1, &sub, fence);
        if (qres == VK_ERROR_DEVICE_LOST) {
            self.device_lost = true;
            self.vk.DestroyFence(self.device, fence, null);
            return error.DeviceLost;
        }
        if (qres != VK_SUCCESS) {
            self.vk.DestroyFence(self.device, fence, null);
            return error.VulkanCallFailed;
        }
        kv.in_flight_fences += 1;
        return .{ .kernel = kv, .fence = fence, .cmd = cmd, .dset = dset };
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
            bound[i] = .{ .binding = @intCast(i), .buffer = b };
        }
        return self.dispatchKernelVersion(kv, bound[0..buffers.len], .{ group_count_x, group_count_y, group_count_z }, push_constants);
    }

    pub fn waitAndComplete(self: *VulkanGpuDevice, disp: *InFlightDispatch) GpuError!void {
        if (disp.completed) return;
        const wr = if (self.device_lost) VK_ERROR_DEVICE_LOST else self.vk.WaitForFences(self.device, 1, &disp.fence, 1, 10_000_000_000);
        self.vk.DestroyFence(self.device, disp.fence, null);
        self.vk.FreeCommandBuffers(self.device, self.cmd_pool, 1, &disp.cmd);
        _ = self.vk.FreeDescriptorSets(self.device, self.desc_pool, 1, &disp.dset);
        disp.completed = true;
        if (disp.kernel.in_flight_fences > 0) disp.kernel.in_flight_fences -= 1;
        if (wr == VK_ERROR_DEVICE_LOST) {
            self.device_lost = true;
            return error.DeviceLost;
        }
        if (wr != VK_SUCCESS) return error.FenceTimeout;
    }

    pub fn reclaimRetiredKernels(self: *VulkanGpuDevice) void {
        var i: usize = 0;
        while (i < self.retired_kernels.items.len) {
            const k = self.retired_kernels.items[i];
            if (k.in_flight_fences == 0) {
                self.destroyKernelVersion(k);
                _ = self.retired_kernels.swapRemove(i);
                self.reclaimed_kernels += 1;
            } else {
                self.deferred_reclaims += 1;
                i += 1;
            }
        }
    }

    pub fn simulateDeviceLost(self: *VulkanGpuDevice) void {
        self.device_lost = true;
    }
};

// ============================================================================
// Embedded R11 Vulkan 1.3 Lavapipe Unit & Adversarial Fault-Isolation Tests
// ============================================================================
fn emitTestSpirvUboPushConst(allocator: std.mem.Allocator, elem_count: u32, wg_x: u32, subtract_bias: bool) ![]u8 {
    var words: std.ArrayListUnmanaged(u32) = .empty;
    errdefer words.deinit(allocator);
    const ins = struct {
        fn push(alloc: std.mem.Allocator, w: *std.ArrayListUnmanaged(u32), op: u16, ops: []const u32) !void {
            const wc: u32 = @intCast(1 + ops.len);
            try w.append(alloc, (wc << 16) | op);
            try w.appendSlice(alloc, ops);
        }
    }.push;

    const ID_FN: u32 = 1;
    const ID_VOID: u32 = 2;
    const ID_FN_TY: u32 = 3;
    const ID_U32: u32 = 4;
    const ID_I32: u32 = 5;
    const ID_F32: u32 = 6;
    const ID_BOOL: u32 = 7;
    const ID_V3U32: u32 = 8;
    const ID_PTR_IN_V3U32: u32 = 9;
    const ID_PTR_IN_U32: u32 = 10;
    const ID_ARR_F32: u32 = 11;
    const ID_SB_STRUCT: u32 = 12;
    const ID_PTR_SB_STRUCT: u32 = 13;
    const ID_PTR_SB_F32: u32 = 14;
    const ID_UBO_STRUCT: u32 = 15;
    const ID_PTR_UBO_STRUCT: u32 = 16;
    const ID_PTR_UBO_F32: u32 = 17;
    const ID_PC_STRUCT: u32 = 18;
    const ID_PTR_PC_STRUCT: u32 = 19;
    const ID_PTR_PC_F32: u32 = 20;
    const ID_C0_U32: u32 = 21;
    const ID_C0_I32: u32 = 22;
    const ID_C_COUNT: u32 = 23;
    const ID_GL_GID: u32 = 24;
    const ID_VAR_UBO: u32 = 25;
    const ID_VAR_IN: u32 = 26;
    const ID_VAR_OUT: u32 = 27;
    const ID_VAR_PC: u32 = 28;
    const ID_ENTRY: u32 = 29;
    const ID_GID_PTR: u32 = 30;
    const ID_GID: u32 = 31;
    const ID_IN_BOUNDS: u32 = 32;
    const ID_BODY: u32 = 33;
    const ID_MERGE: u32 = 34;
    const ID_P_IN: u32 = 35;
    const ID_P_UBO: u32 = 36;
    const ID_P_PC: u32 = 37;
    const ID_P_OUT: u32 = 38;
    const ID_V_IN: u32 = 39;
    const ID_V_SCALE: u32 = 40;
    const ID_V_BIAS: u32 = 41;
    const ID_PROD: u32 = 42;
    const ID_RES: u32 = 43;
    const BOUND: u32 = 44;

    // SPIR-V 1.3 Header
    try words.appendSlice(allocator, &.{ 0x07230203, 0x00010300, 0, BOUND, 0 });
    try ins(allocator, &words, 17, &.{1}); // OpCapability Shader
    try ins(allocator, &words, 14, &.{ 0, 1 }); // OpMemoryModel Logical GLSL450
    // Entry point name: "tsfg_scale_bias\0" (4 words LE)
    try ins(allocator, &words, 15, &.{ 5, ID_FN, 0x67667374, 0x6163735f, 0x625f656c, 0x00736169, ID_GL_GID });
    try ins(allocator, &words, 16, &.{ ID_FN, 17, wg_x, 1, 1 }); // LocalSize(wg_x, 1, 1)

    // Decorations
    try ins(allocator, &words, 71, &.{ ID_GL_GID, 11, 28 }); // BuiltIn GlobalInvocationId
    try ins(allocator, &words, 71, &.{ ID_ARR_F32, 6, 4 }); // ArrayStride 4
    try ins(allocator, &words, 71, &.{ ID_SB_STRUCT, 2 }); // Block
    try ins(allocator, &words, 72, &.{ ID_SB_STRUCT, 0, 35, 0 }); // Offset 0
    try ins(allocator, &words, 71, &.{ ID_UBO_STRUCT, 2 }); // Block
    try ins(allocator, &words, 72, &.{ ID_UBO_STRUCT, 0, 35, 0 }); // Offset 0
    try ins(allocator, &words, 71, &.{ ID_PC_STRUCT, 2 }); // Block
    try ins(allocator, &words, 72, &.{ ID_PC_STRUCT, 0, 35, 0 }); // Offset 0
    // Binding 0 = UniformBuffer, Binding 1 = StorageBuffer (readonly), Binding 2 = StorageBuffer (readwrite)
    try ins(allocator, &words, 71, &.{ ID_VAR_UBO, 34, 0 });
    try ins(allocator, &words, 71, &.{ ID_VAR_UBO, 33, 0 });
    try ins(allocator, &words, 71, &.{ ID_VAR_IN, 34, 0 });
    try ins(allocator, &words, 71, &.{ ID_VAR_IN, 33, 1 });
    try ins(allocator, &words, 71, &.{ ID_VAR_IN, 24 }); // NonWritable
    try ins(allocator, &words, 71, &.{ ID_VAR_OUT, 34, 0 });
    try ins(allocator, &words, 71, &.{ ID_VAR_OUT, 33, 2 });

    // Types & Constants
    try ins(allocator, &words, 19, &.{ID_VOID});
    try ins(allocator, &words, 33, &.{ ID_FN_TY, ID_VOID });
    try ins(allocator, &words, 21, &.{ ID_U32, 32, 0 });
    try ins(allocator, &words, 21, &.{ ID_I32, 32, 1 });
    try ins(allocator, &words, 22, &.{ ID_F32, 32 });
    try ins(allocator, &words, 20, &.{ID_BOOL});
    try ins(allocator, &words, 23, &.{ ID_V3U32, ID_U32, 3 });
    try ins(allocator, &words, 32, &.{ ID_PTR_IN_V3U32, 1, ID_V3U32 });
    try ins(allocator, &words, 32, &.{ ID_PTR_IN_U32, 1, ID_U32 });
    try ins(allocator, &words, 29, &.{ ID_ARR_F32, ID_F32 });
    try ins(allocator, &words, 30, &.{ ID_SB_STRUCT, ID_ARR_F32 });
    try ins(allocator, &words, 32, &.{ ID_PTR_SB_STRUCT, 12, ID_SB_STRUCT }); // StorageBuffer=12
    try ins(allocator, &words, 32, &.{ ID_PTR_SB_F32, 12, ID_F32 });
    try ins(allocator, &words, 30, &.{ ID_UBO_STRUCT, ID_F32 });
    try ins(allocator, &words, 32, &.{ ID_PTR_UBO_STRUCT, 2, ID_UBO_STRUCT }); // Uniform=2
    try ins(allocator, &words, 32, &.{ ID_PTR_UBO_F32, 2, ID_F32 });
    try ins(allocator, &words, 30, &.{ ID_PC_STRUCT, ID_F32 });
    try ins(allocator, &words, 32, &.{ ID_PTR_PC_STRUCT, 9, ID_PC_STRUCT }); // PushConstant=9
    try ins(allocator, &words, 32, &.{ ID_PTR_PC_F32, 9, ID_F32 });
    try ins(allocator, &words, 43, &.{ ID_U32, ID_C0_U32, 0 });
    try ins(allocator, &words, 43, &.{ ID_I32, ID_C0_I32, 0 });
    try ins(allocator, &words, 43, &.{ ID_U32, ID_C_COUNT, elem_count });

    // Module Variables
    try ins(allocator, &words, 59, &.{ ID_PTR_IN_V3U32, ID_GL_GID, 1 });
    try ins(allocator, &words, 59, &.{ ID_PTR_UBO_STRUCT, ID_VAR_UBO, 2 });
    try ins(allocator, &words, 59, &.{ ID_PTR_SB_STRUCT, ID_VAR_IN, 12 });
    try ins(allocator, &words, 59, &.{ ID_PTR_SB_STRUCT, ID_VAR_OUT, 12 });
    try ins(allocator, &words, 59, &.{ ID_PTR_PC_STRUCT, ID_VAR_PC, 9 });

    // Function body: out[gid] = in[gid] * ubo.scale (+|-) pc.bias
    try ins(allocator, &words, 54, &.{ ID_VOID, ID_FN, 0, ID_FN_TY });
    try ins(allocator, &words, 248, &.{ID_ENTRY});
    try ins(allocator, &words, 65, &.{ ID_PTR_IN_U32, ID_GID_PTR, ID_GL_GID, ID_C0_U32 });
    try ins(allocator, &words, 61, &.{ ID_U32, ID_GID, ID_GID_PTR });
    try ins(allocator, &words, 176, &.{ ID_BOOL, ID_IN_BOUNDS, ID_GID, ID_C_COUNT });
    try ins(allocator, &words, 247, &.{ ID_MERGE, 0 });
    try ins(allocator, &words, 250, &.{ ID_IN_BOUNDS, ID_BODY, ID_MERGE });

    try ins(allocator, &words, 248, &.{ID_BODY});
    try ins(allocator, &words, 65, &.{ ID_PTR_SB_F32, ID_P_IN, ID_VAR_IN, ID_C0_I32, ID_GID });
    try ins(allocator, &words, 65, &.{ ID_PTR_UBO_F32, ID_P_UBO, ID_VAR_UBO, ID_C0_I32 });
    try ins(allocator, &words, 65, &.{ ID_PTR_PC_F32, ID_P_PC, ID_VAR_PC, ID_C0_I32 });
    try ins(allocator, &words, 65, &.{ ID_PTR_SB_F32, ID_P_OUT, ID_VAR_OUT, ID_C0_I32, ID_GID });
    try ins(allocator, &words, 61, &.{ ID_F32, ID_V_IN, ID_P_IN });
    try ins(allocator, &words, 61, &.{ ID_F32, ID_V_SCALE, ID_P_UBO });
    try ins(allocator, &words, 61, &.{ ID_F32, ID_V_BIAS, ID_P_PC });
    try ins(allocator, &words, 133, &.{ ID_F32, ID_PROD, ID_V_IN, ID_V_SCALE }); // OpFMul
    try ins(allocator, &words, if (subtract_bias) 131 else 129, &.{ ID_F32, ID_RES, ID_PROD, ID_V_BIAS }); // OpFSub / OpFAdd
    try ins(allocator, &words, 62, &.{ ID_P_OUT, ID_RES }); // OpStore
    try ins(allocator, &words, 249, &.{ID_MERGE});

    try ins(allocator, &words, 248, &.{ID_MERGE});
    try ins(allocator, &words, 253, &.{}); // OpReturn
    try ins(allocator, &words, 56, &.{}); // OpFunctionEnd

    const bytes = try allocator.alloc(u8, words.items.len * 4);
    for (words.items, 0..) |word, i| {
        std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    }
    words.deinit(allocator);
    return bytes;
}

test "R11 SPIR-V 1.3 validator inspects custom entry point, LocalSize, and rejects corrupt binaries" {
    const alloc = std.testing.allocator;
    const spv = try emitTestSpirvUboPushConst(alloc, 256, 32, false);
    defer alloc.free(spv);

    const info = try validateAndInspectSpirv(spv);
    try std.testing.expectEqual(@as(u32, 0x00010300), info.version);
    try std.testing.expectEqualStrings("tsfg_scale_bias", info.entryPointSlice());
    try std.testing.expectEqual(@as(u32, 32), info.workgroup_size[0]);

    // Corrupt magic must be rejected!
    const bad = try alloc.dupe(u8, spv);
    defer alloc.free(bad);
    std.mem.writeInt(u32, bad[0..4], 0xDEADBEEF, .little);
    try std.testing.expectError(error.InvalidSpirv, validateAndInspectSpirv(bad));
    // Unaligned length must be rejected!
    try std.testing.expectError(error.InvalidSpirv, validateAndInspectSpirv(spv[0 .. spv.len - 1]));
}

test "R11 Lavapipe Vulkan 1.3 UniformBuffer + StorageBuffer + PushConstants + GpuKernelCell Fence-Guarded Hot-Reload + Cache/OOM/DeviceLost" {
    const alloc = std.testing.allocator;
    var dev = try VulkanGpuDevice.init(
        alloc,
        "E:\\tsfg-cache\\lavapipe\\vulkan-1.dll",
        "E:\\tsfg-cache\\lavapipe\\lvp_icd.x86_64.json",
        2 * 1024 * 1024,
    );
    defer dev.deinit();

    // Verify Lavapipe llvmpipe selected without physical GPU requirement
    const dev_name = std.mem.sliceTo(&dev.device_name, 0);
    try std.testing.expect(std.mem.indexOf(u8, dev_name, "llvmpipe") != null);

    // Feature negotiation + unsupported rejection
    try dev.negotiateFeature("compute_shader");
    try dev.negotiateFeature("uniform_buffer");
    try dev.negotiateFeature("push_constants");
    try std.testing.expectError(error.FeatureUnsupported, dev.negotiateFeature("ray_tracing_khr"));

    // OOM budget enforcement (4MB > 2MB cap) + zero drift check
    try std.testing.expectError(error.GpuOutOfMemory, dev.createBuffer(4 * 1024 * 1024));
    const mem0 = dev.memory_used_bytes;
    var probe = try dev.createUniformBuffer(64);
    dev.destroyBuffer(&probe);
    try std.testing.expectEqual(mem0, dev.memory_used_bytes);

    // Allocate UniformBuffer (binding 0) + StorageBuffer readonly (binding 1) + StorageBuffer readwrite (binding 2)
    const count: usize = 256;
    const byte_len = count * @sizeOf(f32);
    var ubo = try dev.createUniformBuffer(16);
    defer dev.destroyBuffer(&ubo);
    var buf_in = try dev.createBuffer(byte_len);
    defer dev.destroyBuffer(&buf_in);
    var buf_out_v1 = try dev.createBuffer(byte_len);
    defer dev.destroyBuffer(&buf_out_v1);
    var buf_out_v2 = try dev.createBuffer(byte_len);
    defer dev.destroyBuffer(&buf_out_v2);

    const scale_val: [4]f32 = .{ 3.0, 0, 0, 0 };
    var host_in: [count]f32 = undefined;
    for (0..count) |i| host_in[i] = @as(f32, @floatFromInt(i)) * 0.5 + 1.0;
    try dev.uploadBytes(ubo, std.mem.sliceAsBytes(&scale_val));
    try dev.uploadBytes(buf_in, std.mem.sliceAsBytes(&host_in));

    const spv_v1 = try emitTestSpirvUboPushConst(alloc, count, 32, false); // in * scale + bias
    defer alloc.free(spv_v1);
    const spv_v2 = try emitTestSpirvUboPushConst(alloc, count, 32, true); // in * scale - bias
    defer alloc.free(spv_v2);

    const layout = KernelLayoutSpec{
        .bindings = &.{
            .{ .binding = 0, .kind = .uniform },
            .{ .binding = 1, .kind = .storage_readonly },
            .{ .binding = 2, .kind = .storage_readwrite },
        },
        .push_constant_bytes = 4,
        .entry_point = null, // auto-detected "tsfg_scale_bias" from SPIR-V!
        .workgroup_size = .{ 32, 1, 1 },
    };

    var cell = try GpuKernelCell.init(alloc, "scale_bias");
    defer cell.deinit(&dev);
    try cell.publishSpirv(&dev, 1, spv_v1, layout);

    // Negative test: binding StorageBuffer to Uniform slot MUST fail with error.InvalidLayout!
    const bad_binds = [_]BoundBuffer{
        .{ .binding = 0, .buffer = buf_in },
        .{ .binding = 1, .buffer = buf_in },
        .{ .binding = 2, .buffer = buf_out_v1 },
    };
    const bias_val: [1]f32 = .{10.0};
    try std.testing.expectError(error.InvalidLayout, cell.dispatchAsync(&dev, &bad_binds, .{ 8, 1, 1 }, std.mem.sliceAsBytes(&bias_val)));

    // Async dispatch v1 with UniformBuffer + StorageBuffer + PushConstant!
    const binds_v1 = [_]BoundBuffer{
        .{ .binding = 0, .buffer = ubo },
        .{ .binding = 1, .buffer = buf_in },
        .{ .binding = 2, .buffer = buf_out_v1 },
    };
    var disp1 = try cell.dispatchAsync(&dev, &binds_v1, .{ @intCast(count / 32), 1, 1 }, std.mem.sliceAsBytes(&bias_val));

    // Hot-reload GpuKernelCell to v2 WHILE v1 fence is STILL in-flight!
    try cell.publishSpirv(&dev, 2, spv_v2, layout);
    try std.testing.expectEqual(@as(u64, 0), cell.reclaim(&dev));
    try std.testing.expectEqual(@as(u64, 1), cell.deferred_reclaims);

    // Wait for v1 fence -> reclaim cleanly destroys retired v1 pipeline/shader/layouts!
    try dev.waitAndComplete(&disp1);
    try std.testing.expectEqual(@as(u64, 1), cell.reclaim(&dev));
    try std.testing.expectEqual(@as(u64, 1), cell.reclaimed_kernels);
    try std.testing.expectEqual(@as(usize, 0), cell.retired.items.len);

    // Dispatch v2
    const binds_v2 = [_]BoundBuffer{
        .{ .binding = 0, .buffer = ubo },
        .{ .binding = 1, .buffer = buf_in },
        .{ .binding = 2, .buffer = buf_out_v2 },
    };
    var disp2 = try cell.dispatchAsync(&dev, &binds_v2, .{ @intCast(count / 32), 1, 1 }, std.mem.sliceAsBytes(&bias_val));
    try dev.waitAndComplete(&disp2);

    var out_v1: [count]f32 = undefined;
    var out_v2: [count]f32 = undefined;
    try dev.downloadBytes(buf_out_v1, std.mem.sliceAsBytes(&out_v1));
    try dev.downloadBytes(buf_out_v2, std.mem.sliceAsBytes(&out_v2));
    for (0..count) |i| {
        const expected1 = host_in[i] * 3.0 + 10.0;
        const expected2 = host_in[i] * 3.0 - 10.0;
        try std.testing.expectApproxEqAbs(expected1, out_v1[i], 1e-4);
        try std.testing.expectApproxEqAbs(expected2, out_v2[i], 1e-4);
    }

    // Corrupted pipeline cache rejection + clean rebuild + valid reload!
    const valid_cache = try dev.exportSealedPipelineCache(alloc);
    defer alloc.free(valid_cache);
    const bad_cache = try alloc.dupe(u8, valid_cache);
    defer alloc.free(bad_cache);
    bad_cache[12] ^= 0xAA;
    try std.testing.expectError(error.CorruptPipelineCache, dev.loadSealedPipelineCache(bad_cache));
    try std.testing.expect(dev.corrupt_cache_rejected);
    try dev.rebuildPipelineCache();
    try dev.loadSealedPipelineCache(valid_cache);

    // VK_ERROR_DEVICE_LOST fault isolation & clean teardown
    dev.simulateDeviceLost();
    try std.testing.expectError(error.DeviceLost, dev.createBuffer(256));
    try std.testing.expectError(error.DeviceLost, cell.dispatchAsync(&dev, &binds_v2, .{ 1, 1, 1 }, std.mem.sliceAsBytes(&bias_val)));
}
