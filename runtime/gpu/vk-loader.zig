// SPDX-License-Identifier: MIT
//! Minimal Vulkan 1.3 C ABI constants, handle types, structures, and dynamic loader helpers
//! (Windows x86-64 / cross-platform calling convention via `tsfg-platform.zig`).
const platform = @import("../tsfg-platform.zig");

pub const HMODULE = platform.DynLibHandle;
pub const FARPROC = platform.SymbolPtr;
pub const VK_CC = platform.VK_CALLCONV;

pub const VkResult = i32;
pub const VK_SUCCESS: VkResult = 0;
pub const VK_ERROR_DEVICE_LOST: VkResult = -4;
pub const VkBool32 = u32;
pub const VkFlags = u32;
pub const VkDeviceSize = u64;

pub const VkInstance = ?*anyopaque;
pub const VkPhysicalDevice = ?*anyopaque;
pub const VkDevice = ?*anyopaque;
pub const VkQueue = ?*anyopaque;
pub const VkCommandBuffer = ?*anyopaque;

pub const VkBuffer = u64;
pub const VkDeviceMemory = u64;
pub const VkDescriptorSetLayout = u64;
pub const VkDescriptorPool = u64;
pub const VkDescriptorSet = u64;
pub const VkPipelineLayout = u64;
pub const VkShaderModule = u64;
pub const VkPipeline = u64;
pub const VkPipelineCache = u64;
pub const VkCommandPool = u64;
pub const VkFence = u64;

pub const VK_STRUCTURE_TYPE_APPLICATION_INFO: u32 = 0;
pub const VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO: u32 = 1;
pub const VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO: u32 = 2;
pub const VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO: u32 = 3;
pub const VK_STRUCTURE_TYPE_SUBMIT_INFO: u32 = 4;
pub const VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO: u32 = 5;
pub const VK_STRUCTURE_TYPE_FENCE_CREATE_INFO: u32 = 8;
pub const VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO: u32 = 12;
pub const VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO: u32 = 16;
pub const VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO: u32 = 17;
pub const VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO: u32 = 18;
pub const VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO: u32 = 29;
pub const VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO: u32 = 30;
pub const VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO: u32 = 32;
pub const VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO: u32 = 33;
pub const VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO: u32 = 34;
pub const VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET: u32 = 35;
pub const VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO: u32 = 39;
pub const VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO: u32 = 40;
pub const VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO: u32 = 42;
pub const VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER: u32 = 44;
pub const VK_STRUCTURE_TYPE_MEMORY_BARRIER: u32 = 46;

pub const VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU: u32 = 1;
pub const VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU: u32 = 2;
pub const VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU: u32 = 3;
pub const VK_PHYSICAL_DEVICE_TYPE_CPU: u32 = 4;

pub const VK_QUEUE_COMPUTE_BIT: u32 = 0x00000002;
pub const VK_BUFFER_USAGE_TRANSFER_SRC_BIT: u32 = 0x00000001;
pub const VK_BUFFER_USAGE_TRANSFER_DST_BIT: u32 = 0x00000002;
pub const VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT: u32 = 0x00000010;
pub const VK_BUFFER_USAGE_STORAGE_BUFFER_BIT: u32 = 0x00000080;
pub const VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT: u32 = 0x00000100;
pub const VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT: u32 = 0x00000001;
pub const VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT: u32 = 0x00000002;
pub const VK_MEMORY_PROPERTY_HOST_COHERENT_BIT: u32 = 0x00000004;
pub const VK_ACCESS_INDIRECT_COMMAND_READ_BIT: u32 = 0x00000001;
pub const VK_ACCESS_SHADER_READ_BIT: u32 = 0x00000020;
pub const VK_ACCESS_SHADER_WRITE_BIT: u32 = 0x00000040;
pub const VK_ACCESS_TRANSFER_READ_BIT: u32 = 0x00000800;
pub const VK_ACCESS_TRANSFER_WRITE_BIT: u32 = 0x00001000;
pub const VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT: u32 = 0x00000002;
pub const VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT: u32 = 0x00000800;
pub const VK_PIPELINE_STAGE_TRANSFER_BIT: u32 = 0x00001000;
pub const VK_QUEUE_FAMILY_IGNORED: u32 = 0xFFFFFFFF;
pub const VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER: u32 = 6;
pub const VK_DESCRIPTOR_TYPE_STORAGE_BUFFER: u32 = 7;
pub const VK_SHADER_STAGE_COMPUTE_BIT: u32 = 0x00000020;
pub const VK_PIPELINE_BIND_POINT_COMPUTE: u32 = 1;
pub const VK_COMMAND_BUFFER_LEVEL_PRIMARY: u32 = 0;
pub const VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT: u32 = 0x00000001;
pub const VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT: u32 = 0x00000002;
pub const VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT: u32 = 0x00000001;

pub const VkApplicationInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_APPLICATION_INFO,
    pNext: ?*const anyopaque = null,
    pApplicationName: [*:0]const u8 = "tsfg-r11",
    applicationVersion: u32 = 1,
    pEngineName: [*:0]const u8 = "tsfg",
    engineVersion: u32 = 1,
    apiVersion: u32 = (1 << 22) | (3 << 12), // Vulkan 1.3
};

pub const VkInstanceCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    pApplicationInfo: ?*const VkApplicationInfo = null,
    enabledLayerCount: u32 = 0,
    ppEnabledLayerNames: ?[*]const [*:0]const u8 = null,
    enabledExtensionCount: u32 = 0,
    ppEnabledExtensionNames: ?[*]const [*:0]const u8 = null,
};

pub const VkPhysicalDeviceProperties = extern struct {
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

pub const VkPhysicalDeviceFeatures = extern struct {
    features: [55]VkBool32,
};

pub const VkQueueFamilyProperties = extern struct {
    queueFlags: VkFlags,
    queueCount: u32,
    timestampValidBits: u32,
    minImageTransferGranularity: [3]u32,
};

pub const VkMemoryType = extern struct {
    propertyFlags: VkFlags,
    heapIndex: u32,
};

pub const VkMemoryHeap = extern struct {
    size: VkDeviceSize,
    flags: VkFlags,
};

pub const VkPhysicalDeviceMemoryProperties = extern struct {
    memoryTypeCount: u32,
    memoryTypes: [32]VkMemoryType,
    memoryHeapCount: u32,
    memoryHeaps: [16]VkMemoryHeap,
};

pub const VkDeviceQueueCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    queueFamilyIndex: u32,
    queueCount: u32 = 1,
    pQueuePriorities: *const f32,
};

pub const VkDeviceCreateInfo = extern struct {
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

pub const VkBufferCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    size: VkDeviceSize,
    usage: VkFlags,
    sharingMode: u32 = 0,
    queueFamilyIndexCount: u32 = 0,
    pQueueFamilyIndices: ?[*]const u32 = null,
};

pub const VkMemoryRequirements = extern struct {
    size: VkDeviceSize,
    alignment: VkDeviceSize,
    memoryTypeBits: u32,
};

pub const VkMemoryAllocateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
    pNext: ?*const anyopaque = null,
    allocationSize: VkDeviceSize,
    memoryTypeIndex: u32,
};

pub const VkDescriptorSetLayoutBinding = extern struct {
    binding: u32,
    descriptorType: u32,
    descriptorCount: u32,
    stageFlags: VkFlags,
    pImmutableSamplers: ?*const anyopaque = null,
};

pub const VkDescriptorSetLayoutCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    bindingCount: u32,
    pBindings: [*]const VkDescriptorSetLayoutBinding,
};

pub const VkDescriptorPoolSize = extern struct {
    type: u32,
    descriptorCount: u32,
};

pub const VkDescriptorPoolCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    maxSets: u32,
    poolSizeCount: u32,
    pPoolSizes: [*]const VkDescriptorPoolSize,
};

pub const VkDescriptorSetAllocateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
    pNext: ?*const anyopaque = null,
    descriptorPool: VkDescriptorPool,
    descriptorSetCount: u32 = 1,
    pSetLayouts: *const VkDescriptorSetLayout,
};

pub const VkDescriptorBufferInfo = extern struct {
    buffer: VkBuffer,
    offset: VkDeviceSize = 0,
    range: VkDeviceSize,
};

pub const VkWriteDescriptorSet = extern struct {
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

pub const VkPushConstantRange = extern struct {
    stageFlags: VkFlags,
    offset: u32,
    size: u32,
};

pub const VkBufferCopy = extern struct {
    srcOffset: VkDeviceSize = 0,
    dstOffset: VkDeviceSize = 0,
    size: VkDeviceSize,
};

pub const VkBufferMemoryBarrier = extern struct {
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

pub const VkPipelineLayoutCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    setLayoutCount: u32 = 1,
    pSetLayouts: *const VkDescriptorSetLayout,
    pushConstantRangeCount: u32 = 0,
    pPushConstantRanges: ?[*]const VkPushConstantRange = null,
};

pub const VkShaderModuleCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    codeSize: usize,
    pCode: [*]const u32,
};

pub const VkPipelineCacheCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    initialDataSize: usize = 0,
    pInitialData: ?*const anyopaque = null,
};

pub const VkPipelineShaderStageCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    stage: VkFlags = VK_SHADER_STAGE_COMPUTE_BIT,
    module: VkShaderModule,
    pName: [*:0]const u8 = "main",
    pSpecializationInfo: ?*const anyopaque = null,
};

pub const VkComputePipelineCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
    stage: VkPipelineShaderStageCreateInfo,
    layout: VkPipelineLayout,
    basePipelineHandle: VkPipeline = 0,
    basePipelineIndex: i32 = -1,
};

pub const VkCommandPoolCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
    queueFamilyIndex: u32,
};

pub const VkCommandBufferAllocateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
    pNext: ?*const anyopaque = null,
    commandPool: VkCommandPool,
    level: u32 = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
    commandBufferCount: u32 = 1,
};

pub const VkCommandBufferBeginInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    pInheritanceInfo: ?*const anyopaque = null,
};

pub const VkFenceCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    flags: VkFlags = 0,
};

pub const VkSubmitInfo = extern struct {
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

pub const VK_API_VERSION_1_0: u32 = (1 << 22);
pub const VK_API_VERSION_1_2: u32 = (1 << 22) | (2 << 12);
pub const VK_API_VERSION_1_3: u32 = (1 << 22) | (3 << 12);

pub fn vkApiVersionMajor(api_version: u32) u32 {
    return (api_version >> 22) & 0x7F;
}

pub fn vkApiVersionMinor(api_version: u32) u32 {
    return (api_version >> 12) & 0x3FF;
}

pub fn vkApiVersionPatch(api_version: u32) u32 {
    return api_version & 0xFFF;
}

pub fn isVulkan13OrNewer(api_version: u32) bool {
    if ((api_version >> 29) != 0) return false;
    return api_version >= VK_API_VERSION_1_3;
}

pub const GetInstanceProcAddrFn = *const fn (VkInstance, [*:0]const u8) callconv(VK_CC) ?FARPROC;
pub const GetDeviceProcAddrFn = *const fn (VkDevice, [*:0]const u8) callconv(VK_CC) ?FARPROC;

pub const CreateInstanceFn = *const fn (*const VkInstanceCreateInfo, ?*const anyopaque, *VkInstance) callconv(VK_CC) VkResult;
pub const DestroyInstanceFn = *const fn (VkInstance, ?*const anyopaque) callconv(VK_CC) void;
pub const EnumeratePhysicalDevicesFn = *const fn (VkInstance, *u32, ?[*]VkPhysicalDevice) callconv(VK_CC) VkResult;
pub const CreateDeviceFn = *const fn (VkPhysicalDevice, *const VkDeviceCreateInfo, ?*const anyopaque, *VkDevice) callconv(VK_CC) VkResult;
pub const DestroyDeviceFn = *const fn (VkDevice, ?*const anyopaque) callconv(VK_CC) void;
pub const GetDeviceQueueFn = *const fn (VkDevice, u32, u32, *VkQueue) callconv(VK_CC) void;

pub const VkFns = struct {
    GetInstanceProcAddr: GetInstanceProcAddrFn,
    GetDeviceProcAddr: GetDeviceProcAddrFn,
    CreateInstance: ?CreateInstanceFn = null,
    DestroyInstance: ?DestroyInstanceFn = null,
    EnumeratePhysicalDevices: ?EnumeratePhysicalDevicesFn = null,
    GetPhysicalDeviceProperties: *const fn (VkPhysicalDevice, *VkPhysicalDeviceProperties) callconv(VK_CC) void,
    GetPhysicalDeviceFeatures: *const fn (VkPhysicalDevice, *VkPhysicalDeviceFeatures) callconv(VK_CC) void,
    GetPhysicalDeviceMemoryProperties: *const fn (VkPhysicalDevice, *VkPhysicalDeviceMemoryProperties) callconv(VK_CC) void,
    GetPhysicalDeviceQueueFamilyProperties: *const fn (VkPhysicalDevice, *u32, ?[*]VkQueueFamilyProperties) callconv(VK_CC) void,
    CreateDevice: ?CreateDeviceFn = null,
    DestroyDevice: ?DestroyDeviceFn = null,
    GetDeviceQueue: ?GetDeviceQueueFn = null,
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
    CmdDispatchIndirect: ?*const fn (VkCommandBuffer, VkBuffer, VkDeviceSize) callconv(VK_CC) void = null,
    CreateFence: *const fn (VkDevice, *const VkFenceCreateInfo, ?*const anyopaque, *VkFence) callconv(VK_CC) VkResult,
    DestroyFence: *const fn (VkDevice, VkFence, ?*const anyopaque) callconv(VK_CC) void,
    QueueSubmit: *const fn (VkQueue, u32, *const VkSubmitInfo, VkFence) callconv(VK_CC) VkResult,
    WaitForFences: *const fn (VkDevice, u32, *const VkFence, VkBool32, u64) callconv(VK_CC) VkResult,
    DeviceWaitIdle: *const fn (VkDevice) callconv(VK_CC) VkResult,
};

pub fn loadInstFn(comptime T: type, gipa: GetInstanceProcAddrFn, inst: VkInstance, name: [:0]const u8) error{SymbolMissing}!T {
    const p = gipa(inst, name.ptr) orelse return error.SymbolMissing;
    return @ptrCast(@alignCast(p));
}

pub fn loadDevFn(comptime T: type, gdpa: GetDeviceProcAddrFn, dev: VkDevice, name: [:0]const u8) error{SymbolMissing}!T {
    const p = gdpa(dev, name.ptr) orelse return error.SymbolMissing;
    return @ptrCast(@alignCast(p));
}

fn loadCommonDeviceFns(
    gipa: GetInstanceProcAddrFn,
    gdpa: GetDeviceProcAddrFn,
    create_inst: ?CreateInstanceFn,
    destroy_inst: ?DestroyInstanceFn,
    enum_phys: ?EnumeratePhysicalDevicesFn,
    get_props: @TypeOf(@as(VkFns, undefined).GetPhysicalDeviceProperties),
    get_feats: @TypeOf(@as(VkFns, undefined).GetPhysicalDeviceFeatures),
    get_mem: @TypeOf(@as(VkFns, undefined).GetPhysicalDeviceMemoryProperties),
    get_qf: @TypeOf(@as(VkFns, undefined).GetPhysicalDeviceQueueFamilyProperties),
    create_dev: ?CreateDeviceFn,
    destroy_dev: ?DestroyDeviceFn,
    get_queue: ?GetDeviceQueueFn,
    device: VkDevice,
) error{SymbolMissing}!VkFns {
    return .{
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
        .DestroyDevice = destroy_dev,
        .GetDeviceQueue = get_queue,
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
        .CmdDispatchIndirect = if (gdpa(device, "vkCmdDispatchIndirect")) |p| @ptrCast(@alignCast(p)) else null,
        .CreateFence = try loadDevFn(@TypeOf(@as(VkFns, undefined).CreateFence), gdpa, device, "vkCreateFence"),
        .DestroyFence = try loadDevFn(@TypeOf(@as(VkFns, undefined).DestroyFence), gdpa, device, "vkDestroyFence"),
        .QueueSubmit = try loadDevFn(@TypeOf(@as(VkFns, undefined).QueueSubmit), gdpa, device, "vkQueueSubmit"),
        .WaitForFences = try loadDevFn(@TypeOf(@as(VkFns, undefined).WaitForFences), gdpa, device, "vkWaitForFences"),
        .DeviceWaitIdle = try loadDevFn(@TypeOf(@as(VkFns, undefined).DeviceWaitIdle), gdpa, device, "vkDeviceWaitIdle"),
    };
}

pub fn loadDeviceFns(
    gipa: GetInstanceProcAddrFn,
    gdpa: GetDeviceProcAddrFn,
    create_inst: CreateInstanceFn,
    destroy_inst: DestroyInstanceFn,
    enum_phys: EnumeratePhysicalDevicesFn,
    get_props: @TypeOf(@as(VkFns, undefined).GetPhysicalDeviceProperties),
    get_feats: @TypeOf(@as(VkFns, undefined).GetPhysicalDeviceFeatures),
    get_mem: @TypeOf(@as(VkFns, undefined).GetPhysicalDeviceMemoryProperties),
    get_qf: @TypeOf(@as(VkFns, undefined).GetPhysicalDeviceQueueFamilyProperties),
    create_dev: CreateDeviceFn,
    device: VkDevice,
) error{SymbolMissing}!VkFns {
    if (comptime platform.IS_WASM) return error.SymbolMissing;
    const destroy_dev = try loadDevFn(DestroyDeviceFn, gdpa, device, "vkDestroyDevice");
    const get_queue = try loadDevFn(GetDeviceQueueFn, gdpa, device, "vkGetDeviceQueue");
    return loadCommonDeviceFns(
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
        destroy_dev,
        get_queue,
        device,
    );
}

/// Resolve Vulkan function pointers for an externally owned (borrowed) host `VkInstance` and `VkDevice`.
/// Never queries or binds `vkCreateInstance`, `vkDestroyInstance`, `vkEnumeratePhysicalDevices`,
/// `vkCreateDevice`, `vkDestroyDevice`, or `vkGetDeviceQueue`.
pub fn loadExternalDeviceFns(
    gipa: GetInstanceProcAddrFn,
    instance: VkInstance,
    device: VkDevice,
) error{SymbolMissing}!VkFns {
    if (comptime platform.IS_WASM) return error.SymbolMissing;
    const gdpa = try loadInstFn(GetDeviceProcAddrFn, gipa, instance, "vkGetDeviceProcAddr");
    const get_props = try loadInstFn(@TypeOf(@as(VkFns, undefined).GetPhysicalDeviceProperties), gipa, instance, "vkGetPhysicalDeviceProperties");
    const get_feats = try loadInstFn(@TypeOf(@as(VkFns, undefined).GetPhysicalDeviceFeatures), gipa, instance, "vkGetPhysicalDeviceFeatures");
    const get_mem = try loadInstFn(@TypeOf(@as(VkFns, undefined).GetPhysicalDeviceMemoryProperties), gipa, instance, "vkGetPhysicalDeviceMemoryProperties");
    const get_qf = try loadInstFn(@TypeOf(@as(VkFns, undefined).GetPhysicalDeviceQueueFamilyProperties), gipa, instance, "vkGetPhysicalDeviceQueueFamilyProperties");
    return loadCommonDeviceFns(
        gipa,
        gdpa,
        null,
        null,
        null,
        get_props,
        get_feats,
        get_mem,
        get_qf,
        null,
        null,
        null,
        device,
    );
}

pub fn rankPhysicalDeviceType(device_type: u32) u32 {
    return switch (device_type) {
        VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU => 100,
        VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU => 80,
        VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU => 60,
        VK_PHYSICAL_DEVICE_TYPE_CPU => 20,
        else => 10,
    };
}

/// Forward-compatible R11 WebGPU / WGSL opaque capability handle placeholders (`docs/tsfg-web-platform.md` §6.4).
/// Vulkan 1.3 is disabled on `wasm32-web`; WebGPU compute device & storage-buffer handles live in a
/// separate opaque namespace decoupled from CPU value-plane layouts.
pub const WEB_GPU_BACKEND_AVAILABLE: bool = false;
pub const WebGpuDeviceHandle = extern struct {
    index: u32 = 0,
    generation: u32 = 0,
};
pub const WebGpuQueueHandle = extern struct {
    index: u32 = 0,
    generation: u32 = 0,
};
pub const WebGpuBufferHandle = extern struct {
    index: u32 = 0,
    generation: u32 = 0,
};
