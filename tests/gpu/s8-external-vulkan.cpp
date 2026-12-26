// SPDX-License-Identifier: MIT
// Standalone C++20 External Vulkan 1.3 Borrowed Mode & W5 Hardware Conformance Harness (Phase 4 S8).
// Zero static Vulkan loader dependency: dynamically opens libvulkan.so.1 / vulkan-1.dll at runtime.
// Build example (Linux):
//   g++ -std=c++20 -O2 -Wall -Wextra -Werror -pthread -Iinclude tests/gpu/s8-external-vulkan.cpp runtime/zig-out/lib/libtsfg_runtime.a -ldl -o s8-external-vulkan

#include "tsfg_runtime.h"

#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

#if defined(_WIN32)
#include <malloc.h>
#include <windows.h>
#define TSFG_VK_CALL __stdcall
#else
#include <dlfcn.h>
#define TSFG_VK_CALL
#endif

// ============================================================================
// 1. Compile-Time 64-bit C-ABI Layout Assertions
// ============================================================================
static_assert(sizeof(void*) != 8 || sizeof(TsfgExternalVulkanDesc) == 72, "TsfgExternalVulkanDesc must be 72 bytes");
static_assert(sizeof(void*) != 8 || offsetof(TsfgExternalVulkanDesc, struct_size) == 0, "struct_size");
static_assert(sizeof(void*) != 8 || offsetof(TsfgExternalVulkanDesc, queue_family_index) == 4, "queue_family_index");
static_assert(sizeof(void*) != 8 || offsetof(TsfgExternalVulkanDesc, vk_instance) == 8, "vk_instance");
static_assert(sizeof(void*) != 8 || offsetof(TsfgExternalVulkanDesc, vk_physical_device) == 16, "vk_physical_device");
static_assert(sizeof(void*) != 8 || offsetof(TsfgExternalVulkanDesc, vk_device) == 24, "vk_device");
static_assert(sizeof(void*) != 8 || offsetof(TsfgExternalVulkanDesc, vk_queue) == 32, "vk_queue");
static_assert(sizeof(void*) != 8 || offsetof(TsfgExternalVulkanDesc, get_instance_proc_addr) == 40, "get_instance_proc_addr");
static_assert(sizeof(void*) != 8 || offsetof(TsfgExternalVulkanDesc, host_queue_lock_ctx) == 48, "host_queue_lock_ctx");
static_assert(sizeof(void*) != 8 || offsetof(TsfgExternalVulkanDesc, lock_queue) == 56, "lock_queue");
static_assert(sizeof(void*) != 8 || offsetof(TsfgExternalVulkanDesc, unlock_queue) == 64, "unlock_queue");

static_assert(sizeof(void*) != 8 || sizeof(TsfgGpuExternalBufferBinding) == 24, "TsfgGpuExternalBufferBinding must be 24 bytes");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuExternalBufferBinding, binding) == 0, "binding");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuExternalBufferBinding, buffer_handle) == 4, "buffer_handle");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuExternalBufferBinding, offset_bytes) == 8, "offset_bytes");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuExternalBufferBinding, range_bytes) == 16, "range_bytes");

static_assert(sizeof(void*) != 8 || sizeof(TsfgGpuComputeDispatchDesc) == 72, "TsfgGpuComputeDispatchDesc must be 72 bytes");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuComputeDispatchDesc, struct_size) == 0, "struct_size");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuComputeDispatchDesc, binding_count) == 4, "binding_count");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuComputeDispatchDesc, spirv_bytes) == 8, "spirv_bytes");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuComputeDispatchDesc, spirv_len) == 16, "spirv_len");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuComputeDispatchDesc, entry_point) == 24, "entry_point");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuComputeDispatchDesc, bindings) == 32, "bindings");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuComputeDispatchDesc, group_count_x) == 40, "group_count_x");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuComputeDispatchDesc, group_count_y) == 44, "group_count_y");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuComputeDispatchDesc, group_count_z) == 48, "group_count_z");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuComputeDispatchDesc, push_constant_bytes) == 52, "push_constant_bytes");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuComputeDispatchDesc, push_constants) == 56, "push_constants");
static_assert(sizeof(void*) != 8 || offsetof(TsfgGpuComputeDispatchDesc, host_command_buffer) == 64, "host_command_buffer");

namespace {

#define CHECK(cond, msg)                                                                        \
    do {                                                                                        \
        if (!(cond)) {                                                                          \
            std::fprintf(stderr, "[S8 FAIL] %s:%d: %s\n", __FILE__, __LINE__, (msg));           \
            std::exit(1);                                                                       \
        }                                                                                       \
    } while (0)

// Minimal Vulkan 1.3 ABI definitions (zero dependency on <vulkan/vulkan.h> SDK headers)
using VkResult = int32_t;
using VkFlags = uint32_t;
using VkBool32 = uint32_t;
using VkDeviceSize = uint64_t;
using VkInstance = void*;
using VkPhysicalDevice = void*;
using VkDevice = void*;
using VkQueue = void*;
using VkCommandBuffer = void*;
using VkBuffer = uint64_t;
using VkDeviceMemory = uint64_t;
using VkDescriptorSetLayout = uint64_t;
using VkDescriptorPool = uint64_t;
using VkDescriptorSet = uint64_t;
using VkPipelineLayout = uint64_t;
using VkShaderModule = uint64_t;
using VkPipeline = uint64_t;
using VkPipelineCache = uint64_t;
using VkCommandPool = uint64_t;
using VkFence = uint64_t;
using PFN_vkVoidFunction = void (TSFG_VK_CALL*)();
using PFN_vkGetInstanceProcAddr = PFN_vkVoidFunction (TSFG_VK_CALL*)(VkInstance, const char*);
using PFN_vkGetDeviceProcAddr = PFN_vkVoidFunction (TSFG_VK_CALL*)(VkDevice, const char*);

constexpr VkResult VK_SUCCESS = 0;
constexpr uint32_t VK_API_VERSION_1_2 = (1u << 22) | (2u << 12);
constexpr uint32_t VK_API_VERSION_1_3 = (1u << 22) | (3u << 12);
constexpr uint32_t VK_QUEUE_COMPUTE_BIT = 0x00000002u;
constexpr uint32_t VK_BUFFER_USAGE_TRANSFER_SRC_BIT = 0x00000001u;
constexpr uint32_t VK_BUFFER_USAGE_TRANSFER_DST_BIT = 0x00000002u;
constexpr uint32_t VK_BUFFER_USAGE_STORAGE_BUFFER_BIT = 0x00000080u;
constexpr uint32_t VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT = 0x00000002u;
constexpr uint32_t VK_MEMORY_PROPERTY_HOST_COHERENT_BIT = 0x00000004u;
constexpr uint32_t VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT = 0x00000002u;
constexpr uint32_t VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT = 0x00000001u;

struct VkApplicationInfo {
    uint32_t sType = 0;
    const void* pNext = nullptr;
    const char* pApplicationName = "tsfg-s8-cpp";
    uint32_t applicationVersion = 1;
    const char* pEngineName = "tsfg";
    uint32_t engineVersion = 1;
    uint32_t apiVersion = VK_API_VERSION_1_3;
};

struct VkInstanceCreateInfo {
    uint32_t sType = 1;
    const void* pNext = nullptr;
    VkFlags flags = 0;
    const VkApplicationInfo* pApplicationInfo = nullptr;
    uint32_t enabledLayerCount = 0;
    const char* const* ppEnabledLayerNames = nullptr;
    uint32_t enabledExtensionCount = 0;
    const char* const* ppEnabledExtensionNames = nullptr;
};

struct VkPhysicalDeviceProperties {
    uint32_t apiVersion;
    uint32_t driverVersion;
    uint32_t vendorID;
    uint32_t deviceID;
    uint32_t deviceType;
    char deviceName[256];
    uint8_t pipelineCacheUUID[16];
    uint8_t limits_pad[512];
    uint8_t sparse_pad[32];
};

struct VkPhysicalDeviceFeatures {
    VkBool32 features[55];
};

struct VkQueueFamilyProperties {
    VkFlags queueFlags;
    uint32_t queueCount;
    uint32_t timestampValidBits;
    uint32_t minImageTransferGranularity[3];
};

struct VkMemoryType {
    VkFlags propertyFlags;
    uint32_t heapIndex;
};

struct VkMemoryHeap {
    VkDeviceSize size;
    VkFlags flags;
};

struct VkPhysicalDeviceMemoryProperties {
    uint32_t memoryTypeCount;
    VkMemoryType memoryTypes[32];
    uint32_t memoryHeapCount;
    VkMemoryHeap memoryHeaps[16];
};

struct VkDeviceQueueCreateInfo {
    uint32_t sType = 2;
    const void* pNext = nullptr;
    VkFlags flags = 0;
    uint32_t queueFamilyIndex = 0;
    uint32_t queueCount = 1;
    const float* pQueuePriorities = nullptr;
};

struct VkDeviceCreateInfo {
    uint32_t sType = 3;
    const void* pNext = nullptr;
    VkFlags flags = 0;
    uint32_t queueCreateInfoCount = 1;
    const VkDeviceQueueCreateInfo* pQueueCreateInfos = nullptr;
    uint32_t enabledLayerCount = 0;
    const char* const* ppEnabledLayerNames = nullptr;
    uint32_t enabledExtensionCount = 0;
    const char* const* ppEnabledExtensionNames = nullptr;
    const VkPhysicalDeviceFeatures* pEnabledFeatures = nullptr;
};

struct VkBufferCreateInfo {
    uint32_t sType = 12;
    const void* pNext = nullptr;
    VkFlags flags = 0;
    VkDeviceSize size = 0;
    VkFlags usage = 0;
    uint32_t sharingMode = 0;
    uint32_t queueFamilyIndexCount = 0;
    const uint32_t* pQueueFamilyIndices = nullptr;
};

struct VkMemoryRequirements {
    VkDeviceSize size;
    VkDeviceSize alignment;
    uint32_t memoryTypeBits;
};

struct VkMemoryAllocateInfo {
    uint32_t sType = 5;
    const void* pNext = nullptr;
    VkDeviceSize allocationSize = 0;
    uint32_t memoryTypeIndex = 0;
};

struct VkDescriptorBufferInfo {
    VkBuffer buffer;
    VkDeviceSize offset;
    VkDeviceSize range;
};

struct VkWriteDescriptorSet {
    uint32_t sType;
    const void* pNext;
    VkDescriptorSet dstSet;
    uint32_t dstBinding;
    uint32_t dstArrayElement;
    uint32_t descriptorCount;
    uint32_t descriptorType;
    const void* pImageInfo;
    const VkDescriptorBufferInfo* pBufferInfo;
    const void* pTexelBufferView;
};

struct VkCommandPoolCreateInfo {
    uint32_t sType = 39;
    const void* pNext = nullptr;
    VkFlags flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
    uint32_t queueFamilyIndex = 0;
};

struct VkCommandBufferAllocateInfo {
    uint32_t sType = 40;
    const void* pNext = nullptr;
    VkCommandPool commandPool = 0;
    uint32_t level = 0;
    uint32_t commandBufferCount = 1;
};

struct VkCommandBufferBeginInfo {
    uint32_t sType = 42;
    const void* pNext = nullptr;
    VkFlags flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    const void* pInheritanceInfo = nullptr;
};

struct VkFenceCreateInfo {
    uint32_t sType = 8;
    const void* pNext = nullptr;
    VkFlags flags = 0;
};

struct VkSubmitInfo {
    uint32_t sType = 4;
    const void* pNext = nullptr;
    uint32_t waitSemaphoreCount = 0;
    const void* pWaitSemaphores = nullptr;
    const uint32_t* pWaitDstStageMask = nullptr;
    uint32_t commandBufferCount = 1;
    const VkCommandBuffer* pCommandBuffers = nullptr;
    uint32_t signalSemaphoreCount = 0;
    const void* pSignalSemaphores = nullptr;
};

struct VkBufferCopy {
    VkDeviceSize srcOffset = 0;
    VkDeviceSize dstOffset = 0;
    VkDeviceSize size = 0;
};

// ============================================================================
// 2. SPIR-V 1.3 Generators (ScaleAdd, W5 WorkgroupShared+Barrier, W5 AtomicAdd)
// ============================================================================
void pushIns(std::vector<uint32_t>& w, uint16_t op, std::initializer_list<uint32_t> ops) {
    w.push_back((static_cast<uint32_t>(1 + ops.size()) << 16) | op);
    for (uint32_t v : ops) w.push_back(v);
}

std::vector<uint8_t> toBytes(const std::vector<uint32_t>& words) {
    std::vector<uint8_t> out(words.size() * 4);
    std::memcpy(out.data(), words.data(), out.size());
    return out;
}

std::vector<uint8_t> makeScaleAddSpirv(uint32_t elem_count, uint32_t wg_x) {
    std::vector<uint32_t> w = {0x07230203u, 0x00010300u, 0u, 41u, 0u};
    pushIns(w, 17, {1});
    pushIns(w, 14, {0, 1});
    pushIns(w, 15, {5, 1, 0x6e69616du, 0, 22});
    pushIns(w, 16, {1, 17, wg_x, 1, 1});
    pushIns(w, 71, {22, 11, 28});
    pushIns(w, 71, {11, 6, 4});
    pushIns(w, 71, {12, 2});
    pushIns(w, 72, {12, 0, 35, 0});
    pushIns(w, 71, {15, 2});
    pushIns(w, 72, {15, 0, 35, 0});
    pushIns(w, 72, {15, 1, 35, 4});
    pushIns(w, 71, {23, 34, 0});
    pushIns(w, 71, {23, 33, 0});
    pushIns(w, 71, {23, 24});
    pushIns(w, 71, {24, 34, 0});
    pushIns(w, 71, {24, 33, 1});
    pushIns(w, 19, {2});
    pushIns(w, 33, {3, 2});
    pushIns(w, 21, {4, 32, 0});
    pushIns(w, 21, {5, 32, 1});
    pushIns(w, 22, {6, 32});
    pushIns(w, 20, {7});
    pushIns(w, 23, {8, 4, 3});
    pushIns(w, 32, {9, 1, 8});
    pushIns(w, 32, {10, 1, 4});
    pushIns(w, 29, {11, 6});
    pushIns(w, 30, {12, 11});
    pushIns(w, 32, {13, 12, 12});
    pushIns(w, 32, {14, 12, 6});
    pushIns(w, 30, {15, 6, 6});
    pushIns(w, 32, {16, 9, 15});
    pushIns(w, 32, {17, 9, 6});
    pushIns(w, 43, {4, 18, 0});
    pushIns(w, 43, {5, 19, 0});
    pushIns(w, 43, {5, 20, 1});
    pushIns(w, 43, {4, 21, elem_count});
    pushIns(w, 59, {9, 22, 1});
    pushIns(w, 59, {13, 23, 12});
    pushIns(w, 59, {13, 24, 12});
    pushIns(w, 59, {16, 25, 9});
    pushIns(w, 54, {2, 1, 0, 3});
    pushIns(w, 248, {26});
    pushIns(w, 65, {10, 27, 22, 18});
    pushIns(w, 61, {4, 28, 27});
    pushIns(w, 176, {7, 29, 28, 21});
    pushIns(w, 247, {31, 0});
    pushIns(w, 250, {29, 30, 31});
    pushIns(w, 248, {30});
    pushIns(w, 65, {14, 32, 23, 19, 28});
    pushIns(w, 65, {17, 33, 25, 19});
    pushIns(w, 65, {17, 34, 25, 20});
    pushIns(w, 65, {14, 35, 24, 19, 28});
    pushIns(w, 61, {6, 36, 32});
    pushIns(w, 61, {6, 37, 33});
    pushIns(w, 61, {6, 38, 34});
    pushIns(w, 133, {6, 39, 36, 37});
    pushIns(w, 129, {6, 40, 39, 38});
    pushIns(w, 62, {35, 40});
    pushIns(w, 249, {31});
    pushIns(w, 248, {31});
    pushIns(w, 253, {});
    pushIns(w, 56, {});
    return toBytes(w);
}

std::vector<uint8_t> makeW5SharedBarrierSpirv() {
    std::vector<uint32_t> w = {0x07230203u, 0x00010300u, 0u, 55u, 0u};
    pushIns(w, 17, {1});
    pushIns(w, 14, {0, 1});
    pushIns(w, 15, {5, 1, 0x6e69616du, 0, 25, 26});
    pushIns(w, 16, {1, 17, 64, 1, 1});
    pushIns(w, 71, {25, 11, 28});
    pushIns(w, 71, {26, 11, 29});
    pushIns(w, 71, {10, 6, 4});
    pushIns(w, 71, {11, 2});
    pushIns(w, 72, {11, 0, 35, 0});
    pushIns(w, 71, {27, 34, 0});
    pushIns(w, 71, {27, 33, 0});
    pushIns(w, 71, {27, 24});
    pushIns(w, 71, {28, 34, 0});
    pushIns(w, 71, {28, 33, 1});
    pushIns(w, 19, {2});
    pushIns(w, 33, {3, 2});
    pushIns(w, 21, {4, 32, 0});
    pushIns(w, 21, {5, 32, 1});
    pushIns(w, 23, {6, 4, 3});
    pushIns(w, 23, {7, 4, 4});
    pushIns(w, 32, {8, 1, 6});
    pushIns(w, 32, {9, 1, 4});
    pushIns(w, 29, {10, 4});
    pushIns(w, 30, {11, 10});
    pushIns(w, 32, {12, 12, 11});
    pushIns(w, 32, {13, 12, 4});
    pushIns(w, 43, {4, 14, 64});
    pushIns(w, 28, {15, 7, 14});
    pushIns(w, 32, {16, 4, 15});
    pushIns(w, 32, {17, 4, 7});
    pushIns(w, 43, {4, 18, 0});
    pushIns(w, 43, {4, 19, 1});
    pushIns(w, 43, {4, 20, 3});
    pushIns(w, 43, {4, 21, 63});
    pushIns(w, 43, {5, 22, 0});
    pushIns(w, 43, {4, 23, 2});
    pushIns(w, 43, {4, 24, 0x108});
    pushIns(w, 59, {8, 25, 1});
    pushIns(w, 59, {9, 26, 1});
    pushIns(w, 59, {12, 27, 12});
    pushIns(w, 59, {12, 28, 12});
    pushIns(w, 59, {16, 29, 4});
    pushIns(w, 54, {2, 1, 0, 3});
    pushIns(w, 248, {30});
    pushIns(w, 65, {9, 31, 25, 18});
    pushIns(w, 61, {4, 32, 31});
    pushIns(w, 61, {4, 33, 26});
    pushIns(w, 65, {13, 34, 27, 22, 32});
    pushIns(w, 61, {4, 35, 34});
    pushIns(w, 132, {4, 36, 33, 20});
    pushIns(w, 128, {4, 37, 36, 19});
    pushIns(w, 198, {4, 38, 33, 21});
    pushIns(w, 80, {7, 39, 35, 33, 37, 38});
    pushIns(w, 65, {17, 40, 29, 33});
    pushIns(w, 62, {40, 39});
    pushIns(w, 224, {23, 23, 24});
    pushIns(w, 198, {4, 41, 33, 19});
    pushIns(w, 130, {4, 42, 21, 33});
    pushIns(w, 65, {17, 43, 29, 41});
    pushIns(w, 65, {17, 44, 29, 42});
    pushIns(w, 61, {7, 45, 43});
    pushIns(w, 61, {7, 46, 44});
    pushIns(w, 81, {4, 47, 45, 0});
    pushIns(w, 81, {4, 48, 46, 1});
    pushIns(w, 81, {4, 49, 45, 2});
    pushIns(w, 81, {4, 50, 46, 3});
    pushIns(w, 128, {4, 51, 47, 48});
    pushIns(w, 128, {4, 52, 51, 49});
    pushIns(w, 128, {4, 53, 52, 50});
    pushIns(w, 65, {13, 54, 28, 22, 32});
    pushIns(w, 62, {54, 53});
    pushIns(w, 253, {});
    pushIns(w, 56, {});
    return toBytes(w);
}

std::vector<uint8_t> makeW5AtomicAddSpirv(uint32_t elem_count, uint32_t wg_x) {
    std::vector<uint32_t> w = {0x07230203u, 0x00010300u, 0u, 36u, 0u};
    pushIns(w, 17, {1});
    pushIns(w, 14, {0, 1});
    pushIns(w, 15, {5, 1, 0x6e69616du, 0, 21});
    pushIns(w, 16, {1, 17, wg_x, 1, 1});
    pushIns(w, 71, {21, 11, 28});
    pushIns(w, 71, {10, 6, 4});
    pushIns(w, 71, {11, 2});
    pushIns(w, 72, {11, 0, 35, 0});
    pushIns(w, 71, {22, 34, 0});
    pushIns(w, 71, {22, 33, 0});
    pushIns(w, 71, {22, 24});
    pushIns(w, 71, {23, 34, 0});
    pushIns(w, 71, {23, 33, 1});
    pushIns(w, 19, {2});
    pushIns(w, 33, {3, 2});
    pushIns(w, 21, {4, 32, 0});
    pushIns(w, 21, {5, 32, 1});
    pushIns(w, 20, {6});
    pushIns(w, 23, {7, 4, 3});
    pushIns(w, 32, {8, 1, 7});
    pushIns(w, 32, {9, 1, 4});
    pushIns(w, 29, {10, 4});
    pushIns(w, 30, {11, 10});
    pushIns(w, 32, {12, 12, 11});
    pushIns(w, 32, {13, 12, 4});
    pushIns(w, 43, {4, 14, 0});
    pushIns(w, 43, {4, 15, 1});
    pushIns(w, 43, {5, 16, 0});
    pushIns(w, 43, {5, 17, 1});
    pushIns(w, 43, {4, 18, elem_count});
    pushIns(w, 43, {4, 19, 1});
    pushIns(w, 43, {4, 20, 0});
    pushIns(w, 59, {8, 21, 1});
    pushIns(w, 59, {12, 22, 12});
    pushIns(w, 59, {12, 23, 12});
    pushIns(w, 54, {2, 1, 0, 3});
    pushIns(w, 248, {24});
    pushIns(w, 65, {9, 25, 21, 14});
    pushIns(w, 61, {4, 26, 25});
    pushIns(w, 176, {6, 27, 26, 18});
    pushIns(w, 247, {29, 0});
    pushIns(w, 250, {27, 28, 29});
    pushIns(w, 248, {28});
    pushIns(w, 65, {13, 30, 22, 16, 26});
    pushIns(w, 61, {4, 31, 30});
    pushIns(w, 65, {13, 32, 23, 16, 16});
    pushIns(w, 65, {13, 33, 23, 16, 17});
    pushIns(w, 234, {4, 34, 32, 19, 20, 31});
    pushIns(w, 234, {4, 35, 33, 19, 20, 15});
    pushIns(w, 249, {29});
    pushIns(w, 248, {29});
    pushIns(w, 253, {});
    pushIns(w, 56, {});
    return toBytes(w);
}

// ============================================================================
// 3. Tracking Host Allocator (Validates 0 Leaks Across S7 + S8 Combined)
// ============================================================================
struct TrackingAllocator {
    std::atomic<int64_t> live_bytes{0};
    std::atomic<int64_t> live_allocs{0};

    static void* allocRaw(size_t sz, size_t align) {
        const size_t n = sz == 0 ? 1 : sz;
        const size_t a = align < sizeof(void*) ? sizeof(void*) : align;
#if defined(_WIN32)
        return _aligned_malloc(n, a);
#else
        void* p = nullptr;
        return posix_memalign(&p, a, n) == 0 ? p : nullptr;
#endif
    }
    static void freeRaw(void* p) {
        if (!p) return;
#if defined(_WIN32)
        _aligned_free(p);
#else
        std::free(p);
#endif
    }
    static void* allocCb(void* ud, size_t sz, size_t align) {
        auto* s = static_cast<TrackingAllocator*>(ud);
        void* p = allocRaw(sz, align);
        if (p) {
            s->live_allocs.fetch_add(1, std::memory_order_relaxed);
            s->live_bytes.fetch_add(static_cast<int64_t>(sz), std::memory_order_relaxed);
        }
        return p;
    }
    static void freeCb(void* ud, void* p, size_t sz, size_t) {
        if (!p) return;
        auto* s = static_cast<TrackingAllocator*>(ud);
        freeRaw(p);
        s->live_allocs.fetch_sub(1, std::memory_order_relaxed);
        s->live_bytes.fetch_sub(static_cast<int64_t>(sz), std::memory_order_relaxed);
    }
    TsfgAllocatorDesc desc() {
        return {static_cast<uint32_t>(sizeof(TsfgAllocatorDesc)), 0, this, &allocCb, nullptr, &freeCb};
    }
};

// ============================================================================
// 4. Test 1: C++20 Mock Borrowed Vulkan Ownership & Host-Hygiene Suite
// ============================================================================
struct MockState {
    uint32_t api_version = VK_API_VERSION_1_3;
    uint32_t create_inst = 0, destroy_inst = 0, create_dev = 0, destroy_dev = 0;
    uint32_t create_buf = 0, destroy_buf = 0, alloc_mem = 0, free_mem = 0;
    uint32_t cmd_bind_pipe = 0, cmd_dispatch = 0, queue_submit = 0, wait_fences = 0;
    uint32_t begin_cmd = 0, end_cmd = 0, lock_calls = 0, unlock_calls = 0;
    int32_t lock_depth = 0;
    bool submit_held_lock = false;
    bool wait_held_lock = false;
    uint32_t last_gx = 0, last_gy = 0, last_gz = 0;
    VkCommandBuffer last_cmd = nullptr;
    uint64_t next_h = 100;
};
MockState g_mock{};

void mockLock(void* ctx) {
    auto* m = static_cast<MockState*>(ctx);
    ++m->lock_depth;
    ++m->lock_calls;
}
void mockUnlock(void* ctx) {
    auto* m = static_cast<MockState*>(ctx);
    --m->lock_depth;
    ++m->unlock_calls;
}

VkResult TSFG_VK_CALL mCreateInst(const void*, const void*, void**) { ++g_mock.create_inst; return VK_SUCCESS; }
void TSFG_VK_CALL mDestroyInst(VkInstance, const void*) { ++g_mock.destroy_inst; }
VkResult TSFG_VK_CALL mCreateDev(VkPhysicalDevice, const void*, const void*, void**) { ++g_mock.create_dev; return VK_SUCCESS; }
void TSFG_VK_CALL mDestroyDev(VkDevice, const void*) { ++g_mock.destroy_dev; }
VkResult TSFG_VK_CALL mCreateBuf(VkDevice, const void*, const void*, VkBuffer* o) { ++g_mock.create_buf; *o = ++g_mock.next_h; return VK_SUCCESS; }
void TSFG_VK_CALL mDestroyBuf(VkDevice, VkBuffer, const void*) { ++g_mock.destroy_buf; }
void TSFG_VK_CALL mGetBufMemReq(VkDevice, VkBuffer, VkMemoryRequirements* r) { *r = {256, 16, 1}; }
VkResult TSFG_VK_CALL mAllocMem(VkDevice, const void*, const void*, VkDeviceMemory* o) { ++g_mock.alloc_mem; *o = ++g_mock.next_h; return VK_SUCCESS; }
void TSFG_VK_CALL mFreeMem(VkDevice, VkDeviceMemory, const void*) { ++g_mock.free_mem; }
VkResult TSFG_VK_CALL mOk4(VkDevice, const void*, const void*, uint64_t* o) { *o = ++g_mock.next_h; return VK_SUCCESS; }
VkResult TSFG_VK_CALL mOk3(VkDevice, const void*, uint64_t* o) { *o = ++g_mock.next_h; return VK_SUCCESS; }
VkResult TSFG_VK_CALL mOkCmd(VkDevice, const void*, VkCommandBuffer* o) { *o = reinterpret_cast<void*>(static_cast<uintptr_t>(0xBEEF0000u + (++g_mock.next_h))); return VK_SUCCESS; }
VkResult TSFG_VK_CALL mCreatePipes(VkDevice, VkPipelineCache, uint32_t, const void*, const void*, VkPipeline* o) { *o = ++g_mock.next_h; return VK_SUCCESS; }
void TSFG_VK_CALL mNoopDestroy(VkDevice, uint64_t, const void*) {}
VkResult TSFG_VK_CALL mFreeDsets(VkDevice, VkDescriptorPool, uint32_t, const VkDescriptorSet*) { return VK_SUCCESS; }
void TSFG_VK_CALL mUpdateDsets(VkDevice, uint32_t, const VkWriteDescriptorSet*, uint32_t, const void*) {}
VkResult TSFG_VK_CALL mGetCacheData(VkDevice, VkPipelineCache, size_t* s, void*) { *s = 0; return VK_SUCCESS; }
void TSFG_VK_CALL mFreeCmds(VkDevice, VkCommandPool, uint32_t, const VkCommandBuffer*) {}
VkResult TSFG_VK_CALL mBeginCmd(VkCommandBuffer, const void*) { ++g_mock.begin_cmd; return VK_SUCCESS; }
VkResult TSFG_VK_CALL mEndCmd(VkCommandBuffer) { ++g_mock.end_cmd; return VK_SUCCESS; }
void TSFG_VK_CALL mCmdBindPipe(VkCommandBuffer c, uint32_t, VkPipeline) { ++g_mock.cmd_bind_pipe; g_mock.last_cmd = c; }
void TSFG_VK_CALL mCmdBindDsets(VkCommandBuffer, uint32_t, VkPipelineLayout, uint32_t, uint32_t, const VkDescriptorSet*, uint32_t, const uint32_t*) {}
void TSFG_VK_CALL mCmdPush(VkCommandBuffer, VkPipelineLayout, VkFlags, uint32_t, uint32_t, const void*) {}
void TSFG_VK_CALL mCmdCopy(VkCommandBuffer, VkBuffer, VkBuffer, uint32_t, const VkBufferCopy*) {}
void TSFG_VK_CALL mCmdBar(VkCommandBuffer, VkFlags, VkFlags, VkFlags, uint32_t, const void*, uint32_t, const void*, uint32_t, const void*) {}
void TSFG_VK_CALL mCmdDispatch(VkCommandBuffer c, uint32_t x, uint32_t y, uint32_t z) {
    ++g_mock.cmd_dispatch;
    g_mock.last_cmd = c;
    g_mock.last_gx = x;
    g_mock.last_gy = y;
    g_mock.last_gz = z;
}
VkResult TSFG_VK_CALL mSubmit(VkQueue, uint32_t, const VkSubmitInfo*, VkFence) {
    ++g_mock.queue_submit;
    g_mock.submit_held_lock = (g_mock.lock_depth == 1);
    return VK_SUCCESS;
}
VkResult TSFG_VK_CALL mWaitFences(VkDevice, uint32_t, const VkFence*, VkBool32, uint64_t) {
    ++g_mock.wait_fences;
    g_mock.wait_held_lock = (g_mock.lock_depth != 0);
    return VK_SUCCESS;
}
VkResult TSFG_VK_CALL mWaitIdle(VkDevice) { return VK_SUCCESS; }
VkResult TSFG_VK_CALL mBindMem(VkDevice, VkBuffer, VkDeviceMemory, VkDeviceSize) { return VK_SUCCESS; }
VkResult TSFG_VK_CALL mMapMem(VkDevice, VkDeviceMemory, VkDeviceSize, VkDeviceSize, VkFlags, void**) { return VK_SUCCESS; }
void TSFG_VK_CALL mUnmapMem(VkDevice, VkDeviceMemory) {}
void TSFG_VK_CALL mGetProps(VkPhysicalDevice, VkPhysicalDeviceProperties* p) {
    std::memset(p, 0, sizeof(*p));
    p->apiVersion = g_mock.api_version;
    p->vendorID = 0x10DE;
    p->deviceType = 2;
    std::strcpy(p->deviceName, "MockCppVulkan13");
}
void TSFG_VK_CALL mGetFeats(VkPhysicalDevice, VkPhysicalDeviceFeatures* f) { std::memset(f, 0, sizeof(*f)); }
void TSFG_VK_CALL mGetMem(VkPhysicalDevice, VkPhysicalDeviceMemoryProperties* m) { std::memset(m, 0, sizeof(*m)); }
void TSFG_VK_CALL mGetQf(VkPhysicalDevice, uint32_t* n, VkQueueFamilyProperties* q) {
    if (!q) { *n = 1; return; }
    *n = 1;
    q[0] = {VK_QUEUE_COMPUTE_BIT, 1, 64, {1, 1, 1}};
}

PFN_vkVoidFunction TSFG_VK_CALL mockGdpa(VkDevice, const char* name) {
    if (std::strcmp(name, "vkDestroyDevice") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mDestroyDev);
    if (std::strcmp(name, "vkCreateBuffer") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mCreateBuf);
    if (std::strcmp(name, "vkDestroyBuffer") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mDestroyBuf);
    if (std::strcmp(name, "vkGetBufferMemoryRequirements") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mGetBufMemReq);
    if (std::strcmp(name, "vkAllocateMemory") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mAllocMem);
    if (std::strcmp(name, "vkFreeMemory") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mFreeMem);
    if (std::strcmp(name, "vkBindBufferMemory") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mBindMem);
    if (std::strcmp(name, "vkMapMemory") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mMapMem);
    if (std::strcmp(name, "vkUnmapMemory") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mUnmapMem);
    if (std::strcmp(name, "vkCreateDescriptorSetLayout") == 0 || std::strcmp(name, "vkCreateDescriptorPool") == 0 ||
        std::strcmp(name, "vkCreatePipelineLayout") == 0 || std::strcmp(name, "vkCreateShaderModule") == 0 ||
        std::strcmp(name, "vkCreatePipelineCache") == 0 || std::strcmp(name, "vkCreateCommandPool") == 0 ||
        std::strcmp(name, "vkCreateFence") == 0) {
        return reinterpret_cast<PFN_vkVoidFunction>(&mOk4);
    }
    if (std::strcmp(name, "vkDestroyDescriptorSetLayout") == 0 || std::strcmp(name, "vkDestroyDescriptorPool") == 0 ||
        std::strcmp(name, "vkDestroyPipelineLayout") == 0 || std::strcmp(name, "vkDestroyShaderModule") == 0 ||
        std::strcmp(name, "vkDestroyPipelineCache") == 0 || std::strcmp(name, "vkDestroyPipeline") == 0 ||
        std::strcmp(name, "vkDestroyCommandPool") == 0 || std::strcmp(name, "vkDestroyFence") == 0) {
        return reinterpret_cast<PFN_vkVoidFunction>(&mNoopDestroy);
    }
    if (std::strcmp(name, "vkAllocateDescriptorSets") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mOk3);
    if (std::strcmp(name, "vkFreeDescriptorSets") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mFreeDsets);
    if (std::strcmp(name, "vkUpdateDescriptorSets") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mUpdateDsets);
    if (std::strcmp(name, "vkGetPipelineCacheData") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mGetCacheData);
    if (std::strcmp(name, "vkCreateComputePipelines") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mCreatePipes);
    if (std::strcmp(name, "vkAllocateCommandBuffers") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mOkCmd);
    if (std::strcmp(name, "vkFreeCommandBuffers") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mFreeCmds);
    if (std::strcmp(name, "vkBeginCommandBuffer") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mBeginCmd);
    if (std::strcmp(name, "vkEndCommandBuffer") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mEndCmd);
    if (std::strcmp(name, "vkCmdBindPipeline") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mCmdBindPipe);
    if (std::strcmp(name, "vkCmdBindDescriptorSets") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mCmdBindDsets);
    if (std::strcmp(name, "vkCmdPushConstants") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mCmdPush);
    if (std::strcmp(name, "vkCmdCopyBuffer") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mCmdCopy);
    if (std::strcmp(name, "vkCmdPipelineBarrier") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mCmdBar);
    if (std::strcmp(name, "vkCmdDispatch") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mCmdDispatch);
    if (std::strcmp(name, "vkQueueSubmit") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mSubmit);
    if (std::strcmp(name, "vkWaitForFences") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mWaitFences);
    if (std::strcmp(name, "vkDeviceWaitIdle") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mWaitIdle);
    return nullptr;
}

PFN_vkVoidFunction TSFG_VK_CALL mockGipa(VkInstance, const char* name) {
    if (std::strcmp(name, "vkGetDeviceProcAddr") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mockGdpa);
    if (std::strcmp(name, "vkCreateInstance") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mCreateInst);
    if (std::strcmp(name, "vkDestroyInstance") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mDestroyInst);
    if (std::strcmp(name, "vkCreateDevice") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mCreateDev);
    if (std::strcmp(name, "vkGetPhysicalDeviceProperties") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mGetProps);
    if (std::strcmp(name, "vkGetPhysicalDeviceFeatures") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mGetFeats);
    if (std::strcmp(name, "vkGetPhysicalDeviceMemoryProperties") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mGetMem);
    if (std::strcmp(name, "vkGetPhysicalDeviceQueueFamilyProperties") == 0) return reinterpret_cast<PFN_vkVoidFunction>(&mGetQf);
    return nullptr;
}

void runMockSuite() {
    TrackingAllocator ta{};
    const TsfgAllocatorDesc ad = ta.desc();
    TsfgEngineHandle eng = tsfg_engine_create_with_allocator(4 * 1024 * 1024, 65536, 2, &ad);
    CHECK(eng != nullptr, "tsfg_engine_create_with_allocator failed");

#if !defined(_WIN32)
    const char* prev_icd = std::getenv("VK_ICD_FILENAMES");
    std::string saved_icd = prev_icd ? prev_icd : "";
    const bool had_icd = (prev_icd != nullptr);
    const char* sentinel = "/tmp/tsfg-cpp-host-hygiene-sentinel.json";
    setenv("VK_ICD_FILENAMES", sentinel, 1);
#endif

    g_mock = {};
    TsfgExternalVulkanDesc vk_desc{};
    vk_desc.struct_size = static_cast<uint32_t>(sizeof(TsfgExternalVulkanDesc));
    vk_desc.queue_family_index = 0;
    vk_desc.vk_instance = reinterpret_cast<void*>(0x1100);
    vk_desc.vk_physical_device = reinterpret_cast<void*>(0x1200);
    vk_desc.vk_device = reinterpret_cast<void*>(0x1300);
    vk_desc.vk_queue = reinterpret_cast<void*>(0x1400);
    vk_desc.get_instance_proc_addr = reinterpret_cast<void*>(&mockGipa);
    vk_desc.host_queue_lock_ctx = &g_mock;
    vk_desc.lock_queue = &mockLock;
    vk_desc.unlock_queue = &mockUnlock;

    // Vulkan 1.2 rejected with -5
    g_mock.api_version = VK_API_VERSION_1_2;
    CHECK(tsfg_engine_bind_external_vulkan(eng, &vk_desc) == -5, "Vulkan 1.2 must return -5");

    // Vulkan 1.3 accepted
    g_mock.api_version = VK_API_VERSION_1_3;
    CHECK(tsfg_engine_bind_external_vulkan(eng, &vk_desc) == 0, "Vulkan 1.3 bind failed");

#if !defined(_WIN32)
    const char* now_icd = std::getenv("VK_ICD_FILENAMES");
    CHECK(now_icd && std::strcmp(now_icd, sentinel) == 0, "VK_ICD_FILENAMES mutated in borrowed mode!");
    if (had_icd) setenv("VK_ICD_FILENAMES", saved_icd.c_str(), 1);
    else unsetenv("VK_ICD_FILENAMES");
#endif

    uint32_t h_in = 0, h_out = 0;
    CHECK(tsfg_gpu_import_external_buffer(eng, reinterpret_cast<void*>(0xA000), 0, 1024, TSFG_GPU_BUFFER_READ, &h_in) == 0, "import in");
    CHECK(tsfg_gpu_import_external_buffer(eng, reinterpret_cast<void*>(0xB000), 256, 1024, TSFG_GPU_BUFFER_READ | TSFG_GPU_BUFFER_WRITE, &h_out) == 0, "import out");

    const auto spv = makeScaleAddSpirv(256, 64);
    const float pc[2] = {2.0f, 1.0f};
    const TsfgGpuExternalBufferBinding binds[2] = {
        {0, h_in, 0, 0},
        {1, h_out, 0, 0},
    };
    void* host_cmd = reinterpret_cast<void*>(0xC0DE1234);
    TsfgGpuComputeDispatchDesc dd{};
    dd.struct_size = static_cast<uint32_t>(sizeof(dd));
    dd.binding_count = 2;
    dd.spirv_bytes = spv.data();
    dd.spirv_len = spv.size();
    dd.bindings = binds;
    dd.group_count_x = 4;
    dd.group_count_y = 1;
    dd.group_count_z = 1;
    dd.push_constant_bytes = sizeof(pc);
    dd.push_constants = pc;
    dd.host_command_buffer = host_cmd;

    CHECK(tsfg_gpu_dispatch_external_compute(eng, &dd) == 0, "host cmd record failed");
    CHECK(g_mock.begin_cmd == 0 && g_mock.end_cmd == 0 && g_mock.queue_submit == 0, "host cmd must not submit");
    CHECK(g_mock.cmd_bind_pipe == 1 && g_mock.cmd_dispatch == 1 && g_mock.last_cmd == host_cmd && g_mock.last_gx == 4, "host cmd record mismatch");
    CHECK(tsfg_gpu_reclaim_recorded(eng) == 0, "reclaim recorded failed");

    // Borrowed queue submit with lock_queue/unlock_queue
    dd.host_command_buffer = nullptr;
    CHECK(tsfg_gpu_dispatch_external_compute(eng, &dd) == 0, "borrowed queue submit failed");
    CHECK(g_mock.queue_submit == 1 && g_mock.wait_fences == 1, "queue submit/wait count");
    CHECK(g_mock.lock_calls == 1 && g_mock.unlock_calls == 1 && g_mock.lock_depth == 0, "queue lock balanced");
    CHECK(g_mock.submit_held_lock && !g_mock.wait_held_lock, "queue lock must wrap submit only");

    CHECK(tsfg_gpu_release_external_buffer(eng, h_in) == 0, "release in");
    CHECK(tsfg_gpu_release_external_buffer(eng, h_out) == 0, "release out");

    // Auto-detach via engine destroy (without calling tsfg_engine_bind_external_vulkan(eng, nullptr)!)
    tsfg_engine_destroy(eng);

    CHECK(g_mock.create_inst == 0 && g_mock.destroy_inst == 0, "forbidden instance lifecycle call");
    CHECK(g_mock.create_dev == 0 && g_mock.destroy_dev == 0, "forbidden device lifecycle call");
    CHECK(g_mock.create_buf == 0 && g_mock.destroy_buf == 0, "forbidden buffer lifecycle call");
    CHECK(g_mock.alloc_mem == 0 && g_mock.free_mem == 0, "forbidden memory lifecycle call");
    CHECK(ta.live_allocs.load() == 0 && ta.live_bytes.load() == 0, "memory leak detected in S7+S8 tracking allocator!");
    std::printf("[S8 C++20] Mock borrowed Vulkan ownership, host-hygiene, recording & 0-leak test: PASS\n");
}

// ============================================================================
// 5. Test 2: Live Vulkan 1.3 (Lavapipe / Physical GPU) Borrowed Mode & W5 Suite
// ============================================================================
struct LiveHostMutex {
    std::mutex mu;
    std::atomic<uint32_t> locks{0};
    std::atomic<uint32_t> unlocks{0};
    static void lock(void* ctx) {
        auto* self = static_cast<LiveHostMutex*>(ctx);
        self->mu.lock();
        self->locks.fetch_add(1, std::memory_order_relaxed);
    }
    static void unlock(void* ctx) {
        auto* self = static_cast<LiveHostMutex*>(ctx);
        self->unlocks.fetch_add(1, std::memory_order_relaxed);
        self->mu.unlock();
    }
};

void runLiveW5Suite(bool report_json) {
#if defined(_WIN32)
    HMODULE lib = LoadLibraryA("vulkan-1.dll");
    if (!lib) lib = LoadLibraryA("E:\\tsfg-cache\\lavapipe\\vulkan-1.dll");
    if (!lib) {
        std::printf("[S8 C++20] Live Vulkan 1.3 W5 suite SKIPPED (vulkan-1.dll not found)\n");
        return;
    }
    auto gipa = reinterpret_cast<PFN_vkGetInstanceProcAddr>(GetProcAddress(lib, "vkGetInstanceProcAddr"));
#else
    void* lib = dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
    if (!lib) {
        std::printf("[S8 C++20] Live Vulkan 1.3 W5 suite SKIPPED (libvulkan.so.1 not found)\n");
        return;
    }
    auto gipa = reinterpret_cast<PFN_vkGetInstanceProcAddr>(dlsym(lib, "vkGetInstanceProcAddr"));
#endif
    CHECK(gipa != nullptr, "vkGetInstanceProcAddr missing");

    auto loadInst = [&](VkInstance inst, const char* n) { return gipa(inst, n); };
    auto vkCreateInstance = reinterpret_cast<VkResult (TSFG_VK_CALL*)(const VkInstanceCreateInfo*, const void*, VkInstance*)>(loadInst(nullptr, "vkCreateInstance"));
    VkApplicationInfo app{};
    VkInstanceCreateInfo ici{};
    ici.pApplicationInfo = &app;
    VkInstance instance = nullptr;
    if (!vkCreateInstance || vkCreateInstance(&ici, nullptr, &instance) != VK_SUCCESS || !instance) {
        std::printf("[S8 C++20] Live Vulkan 1.3 W5 suite SKIPPED (vkCreateInstance failed)\n");
        return;
    }

    auto vkDestroyInstance = reinterpret_cast<void (TSFG_VK_CALL*)(VkInstance, const void*)>(loadInst(instance, "vkDestroyInstance"));
    auto vkEnumPhys = reinterpret_cast<VkResult (TSFG_VK_CALL*)(VkInstance, uint32_t*, VkPhysicalDevice*)>(loadInst(instance, "vkEnumeratePhysicalDevices"));
    auto vkGetProps = reinterpret_cast<void (TSFG_VK_CALL*)(VkPhysicalDevice, VkPhysicalDeviceProperties*)>(loadInst(instance, "vkGetPhysicalDeviceProperties"));
    auto vkGetMem = reinterpret_cast<void (TSFG_VK_CALL*)(VkPhysicalDevice, VkPhysicalDeviceMemoryProperties*)>(loadInst(instance, "vkGetPhysicalDeviceMemoryProperties"));
    auto vkGetQf = reinterpret_cast<void (TSFG_VK_CALL*)(VkPhysicalDevice, uint32_t*, VkQueueFamilyProperties*)>(loadInst(instance, "vkGetPhysicalDeviceQueueFamilyProperties"));
    auto vkCreateDevice = reinterpret_cast<VkResult (TSFG_VK_CALL*)(VkPhysicalDevice, const VkDeviceCreateInfo*, const void*, VkDevice*)>(loadInst(instance, "vkCreateDevice"));
    auto vkGdpa = reinterpret_cast<PFN_vkGetDeviceProcAddr>(loadInst(instance, "vkGetDeviceProcAddr"));

    uint32_t pcount = 0;
    if (vkEnumPhys(instance, &pcount, nullptr) != VK_SUCCESS || pcount == 0) {
        vkDestroyInstance(instance, nullptr);
        std::printf("[S8 C++20] Live Vulkan 1.3 W5 suite SKIPPED (no Vulkan physical devices)\n");
        return;
    }
    std::vector<VkPhysicalDevice> phys_list(pcount);
    CHECK(vkEnumPhys(instance, &pcount, phys_list.data()) == VK_SUCCESS, "vkEnumeratePhysicalDevices failed");

    VkPhysicalDevice phys = nullptr;
    VkPhysicalDeviceProperties chosen_props{};
    uint32_t best_rank = 0;
    for (VkPhysicalDevice p : phys_list) {
        VkPhysicalDeviceProperties pr{};
        vkGetProps(p, &pr);
        if (pr.apiVersion < VK_API_VERSION_1_3) continue;
        uint32_t rank = (pr.deviceType == 2) ? 100u : (pr.deviceType == 1 ? 80u : (pr.deviceType == 3 ? 60u : 20u));
        if (rank > best_rank) {
            best_rank = rank;
            phys = p;
            chosen_props = pr;
        }
    }
    if (!phys) {
        vkDestroyInstance(instance, nullptr);
        std::printf("[S8 C++20] Live Vulkan 1.3 W5 suite SKIPPED (no Vulkan >= 1.3 device)\n");
        return;
    }

    uint32_t qfc = 0;
    vkGetQf(phys, &qfc, nullptr);
    std::vector<VkQueueFamilyProperties> qfs(qfc);
    vkGetQf(phys, &qfc, qfs.data());
    uint32_t qf_idx = UINT32_MAX;
    for (uint32_t i = 0; i < qfc; ++i) {
        if ((qfs[i].queueFlags & VK_QUEUE_COMPUTE_BIT) != 0) { qf_idx = i; break; }
    }
    CHECK(qf_idx != UINT32_MAX, "no compute queue family");

    float prio = 1.0f;
    VkDeviceQueueCreateInfo qci{};
    qci.queueFamilyIndex = qf_idx;
    qci.pQueuePriorities = &prio;
    VkDeviceCreateInfo dci{};
    dci.pQueueCreateInfos = &qci;
    VkDevice device = nullptr;
    CHECK(vkCreateDevice(phys, &dci, nullptr, &device) == VK_SUCCESS && device, "vkCreateDevice failed");

    auto vkDestroyDevice = reinterpret_cast<void (TSFG_VK_CALL*)(VkDevice, const void*)>(vkGdpa(device, "vkDestroyDevice"));
    auto vkGetDeviceQueue = reinterpret_cast<void (TSFG_VK_CALL*)(VkDevice, uint32_t, uint32_t, VkQueue*)>(vkGdpa(device, "vkGetDeviceQueue"));
    auto vkCreateBuffer = reinterpret_cast<VkResult (TSFG_VK_CALL*)(VkDevice, const VkBufferCreateInfo*, const void*, VkBuffer*)>(vkGdpa(device, "vkCreateBuffer"));
    auto vkDestroyBuffer = reinterpret_cast<void (TSFG_VK_CALL*)(VkDevice, VkBuffer, const void*)>(vkGdpa(device, "vkDestroyBuffer"));
    auto vkGetBufMemReq = reinterpret_cast<void (TSFG_VK_CALL*)(VkDevice, VkBuffer, VkMemoryRequirements*)>(vkGdpa(device, "vkGetBufferMemoryRequirements"));
    auto vkAllocateMemory = reinterpret_cast<VkResult (TSFG_VK_CALL*)(VkDevice, const VkMemoryAllocateInfo*, const void*, VkDeviceMemory*)>(vkGdpa(device, "vkAllocateMemory"));
    auto vkFreeMemory = reinterpret_cast<void (TSFG_VK_CALL*)(VkDevice, VkDeviceMemory, const void*)>(vkGdpa(device, "vkFreeMemory"));
    auto vkBindBufferMemory = reinterpret_cast<VkResult (TSFG_VK_CALL*)(VkDevice, VkBuffer, VkDeviceMemory, VkDeviceSize)>(vkGdpa(device, "vkBindBufferMemory"));
    auto vkMapMemory = reinterpret_cast<VkResult (TSFG_VK_CALL*)(VkDevice, VkDeviceMemory, VkDeviceSize, VkDeviceSize, VkFlags, void**)>(vkGdpa(device, "vkMapMemory"));
    auto vkUnmapMemory = reinterpret_cast<void (TSFG_VK_CALL*)(VkDevice, VkDeviceMemory)>(vkGdpa(device, "vkUnmapMemory"));
    auto vkCreateCommandPool = reinterpret_cast<VkResult (TSFG_VK_CALL*)(VkDevice, const VkCommandPoolCreateInfo*, const void*, VkCommandPool*)>(vkGdpa(device, "vkCreateCommandPool"));
    auto vkDestroyCommandPool = reinterpret_cast<void (TSFG_VK_CALL*)(VkDevice, VkCommandPool, const void*)>(vkGdpa(device, "vkDestroyCommandPool"));
    auto vkAllocateCommandBuffers = reinterpret_cast<VkResult (TSFG_VK_CALL*)(VkDevice, const VkCommandBufferAllocateInfo*, VkCommandBuffer*)>(vkGdpa(device, "vkAllocateCommandBuffers"));
    auto vkFreeCommandBuffers = reinterpret_cast<void (TSFG_VK_CALL*)(VkDevice, VkCommandPool, uint32_t, const VkCommandBuffer*)>(vkGdpa(device, "vkFreeCommandBuffers"));
    auto vkBeginCommandBuffer = reinterpret_cast<VkResult (TSFG_VK_CALL*)(VkCommandBuffer, const VkCommandBufferBeginInfo*)>(vkGdpa(device, "vkBeginCommandBuffer"));
    auto vkEndCommandBuffer = reinterpret_cast<VkResult (TSFG_VK_CALL*)(VkCommandBuffer)>(vkGdpa(device, "vkEndCommandBuffer"));
    auto vkCmdCopyBuffer = reinterpret_cast<void (TSFG_VK_CALL*)(VkCommandBuffer, VkBuffer, VkBuffer, uint32_t, const VkBufferCopy*)>(vkGdpa(device, "vkCmdCopyBuffer"));
    auto vkCreateFence = reinterpret_cast<VkResult (TSFG_VK_CALL*)(VkDevice, const VkFenceCreateInfo*, const void*, VkFence*)>(vkGdpa(device, "vkCreateFence"));
    auto vkDestroyFence = reinterpret_cast<void (TSFG_VK_CALL*)(VkDevice, VkFence, const void*)>(vkGdpa(device, "vkDestroyFence"));
    auto vkQueueSubmit = reinterpret_cast<VkResult (TSFG_VK_CALL*)(VkQueue, uint32_t, const VkSubmitInfo*, VkFence)>(vkGdpa(device, "vkQueueSubmit"));
    auto vkWaitForFences = reinterpret_cast<VkResult (TSFG_VK_CALL*)(VkDevice, uint32_t, const VkFence*, VkBool32, uint64_t)>(vkGdpa(device, "vkWaitForFences"));
    auto vkDeviceWaitIdle = reinterpret_cast<VkResult (TSFG_VK_CALL*)(VkDevice)>(vkGdpa(device, "vkDeviceWaitIdle"));

    VkQueue queue = nullptr;
    vkGetDeviceQueue(device, qf_idx, 0, &queue);
    VkPhysicalDeviceMemoryProperties mem_props{};
    vkGetMem(phys, &mem_props);

    VkCommandPool host_pool = 0;
    VkCommandPoolCreateInfo cpci{};
    cpci.queueFamilyIndex = qf_idx;
    CHECK(vkCreateCommandPool(device, &cpci, nullptr, &host_pool) == VK_SUCCESS, "host vkCreateCommandPool failed");

    auto allocHostBuf = [&](size_t bytes, VkBuffer& out_buf, VkDeviceMemory& out_mem) {
        VkBufferCreateInfo bci{};
        bci.size = bytes;
        bci.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        CHECK(vkCreateBuffer(device, &bci, nullptr, &out_buf) == VK_SUCCESS, "vkCreateBuffer");
        VkMemoryRequirements req{};
        vkGetBufMemReq(device, out_buf, &req);
        uint32_t mt = UINT32_MAX;
        const uint32_t want = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        for (uint32_t i = 0; i < mem_props.memoryTypeCount; ++i) {
            if ((req.memoryTypeBits & (1u << i)) && (mem_props.memoryTypes[i].propertyFlags & want) == want) { mt = i; break; }
        }
        CHECK(mt != UINT32_MAX, "no host-visible memory type");
        VkMemoryAllocateInfo mai{};
        mai.allocationSize = req.size;
        mai.memoryTypeIndex = mt;
        CHECK(vkAllocateMemory(device, &mai, nullptr, &out_mem) == VK_SUCCESS, "vkAllocateMemory");
        CHECK(vkBindBufferMemory(device, out_buf, out_mem, 0) == VK_SUCCESS, "vkBindBufferMemory");
    };

    // Host allocates a 16 KiB shared storage buffer partitioned into 256B-aligned slices
    VkBuffer shared_buf = 0;
    VkDeviceMemory shared_mem = 0;
    allocHostBuf(16384, shared_buf, shared_mem);

    constexpr size_t N = 256;
    std::vector<float> in_vals(N);
    for (size_t i = 0; i < N; ++i) in_vals[i] = static_cast<float>(i) * 0.5f + 1.0f;
    void* mapped = nullptr;
    CHECK(vkMapMemory(device, shared_mem, 0, 16384, 0, &mapped) == VK_SUCCESS && mapped, "vkMapMemory");
    std::memcpy(mapped, in_vals.data(), N * sizeof(float));
    vkUnmapMemory(device, shared_mem);

    LiveHostMutex q_mu{};
    TrackingAllocator ta{};
    const TsfgAllocatorDesc ad = ta.desc();
    {
        TsfgEngineHandle eng = tsfg_engine_create_with_allocator(4 * 1024 * 1024, 65536, 2, &ad);
        CHECK(eng != nullptr, "engine create");

        TsfgExternalVulkanDesc vk_desc{};
        vk_desc.struct_size = static_cast<uint32_t>(sizeof(vk_desc));
        vk_desc.queue_family_index = qf_idx;
        vk_desc.vk_instance = instance;
        vk_desc.vk_physical_device = phys;
        vk_desc.vk_device = device;
        vk_desc.vk_queue = queue;
        vk_desc.get_instance_proc_addr = reinterpret_cast<void*>(gipa);
        vk_desc.host_queue_lock_ctx = &q_mu;
        vk_desc.lock_queue = &LiveHostMutex::lock;
        vk_desc.unlock_queue = &LiveHostMutex::unlock;
        CHECK(tsfg_engine_bind_external_vulkan(eng, &vk_desc) == 0, "bind external vulkan failed");

        void* vk_buf_ptr = reinterpret_cast<void*>(static_cast<uintptr_t>(shared_buf));
        uint32_t h_in = 0, h_out = 0;
        CHECK(tsfg_gpu_import_external_buffer(eng, vk_buf_ptr, 0, 1024, TSFG_GPU_BUFFER_READ, &h_in) == 0, "import h_in");
        CHECK(tsfg_gpu_import_external_buffer(eng, vk_buf_ptr, 1024, 1024, TSFG_GPU_BUFFER_READ | TSFG_GPU_BUFFER_WRITE, &h_out) == 0, "import h_out");

        // W5 Gate 4: Zero-copy queue submit + host VkCommandBuffer record on host VkBuffer
        const auto spv_scale = makeScaleAddSpirv(N, 64);
        const float pc1[2] = {3.0f, 2.0f};
        const TsfgGpuExternalBufferBinding b_scale[2] = {{0, h_in, 0, 0}, {1, h_out, 0, 0}};
        TsfgGpuComputeDispatchDesc d_scale{};
        d_scale.struct_size = static_cast<uint32_t>(sizeof(d_scale));
        d_scale.binding_count = 2;
        d_scale.spirv_bytes = spv_scale.data();
        d_scale.spirv_len = spv_scale.size();
        d_scale.bindings = b_scale;
        d_scale.group_count_x = 4;
        d_scale.group_count_y = 1;
        d_scale.group_count_z = 1;
        d_scale.push_constant_bytes = sizeof(pc1);
        d_scale.push_constants = pc1;
        CHECK(tsfg_gpu_dispatch_external_compute(eng, &d_scale) == 0, "live queue dispatch");
        CHECK(q_mu.locks.load() >= 1 && q_mu.locks.load() == q_mu.unlocks.load(), "live queue lock mismatch");

        std::vector<float> out_vals(N);
        CHECK(vkMapMemory(device, shared_mem, 1024, 1024, 0, &mapped) == VK_SUCCESS, "map out");
        std::memcpy(out_vals.data(), mapped, 1024);
        vkUnmapMemory(device, shared_mem);
        for (size_t i = 0; i < N; ++i) {
            CHECK(std::fabs(out_vals[i] - (in_vals[i] * 3.0f + 2.0f)) < 1e-4f, "queue dispatch math mismatch");
        }

        // Host VkCommandBuffer recording
        VkCommandBuffer hcmd = nullptr;
        VkCommandBufferAllocateInfo cbai{};
        cbai.commandPool = host_pool;
        CHECK(vkAllocateCommandBuffers(device, &cbai, &hcmd) == VK_SUCCESS && hcmd, "alloc host cmd");
        VkCommandBufferBeginInfo cbbi{};
        CHECK(vkBeginCommandBuffer(hcmd, &cbbi) == VK_SUCCESS, "begin host cmd");
        const float pc2[2] = {5.0f, -4.0f};
        d_scale.push_constants = pc2;
        d_scale.host_command_buffer = hcmd;
        CHECK(tsfg_gpu_dispatch_external_compute(eng, &d_scale) == 0, "live host cmd record");
        CHECK(vkEndCommandBuffer(hcmd) == VK_SUCCESS, "end host cmd");
        VkFence fence = 0;
        VkFenceCreateInfo fci{};
        CHECK(vkCreateFence(device, &fci, nullptr, &fence) == VK_SUCCESS, "create fence");
        VkSubmitInfo si{};
        si.pCommandBuffers = &hcmd;
        CHECK(vkQueueSubmit(queue, 1, &si, fence) == VK_SUCCESS, "host queue submit");
        CHECK(vkWaitForFences(device, 1, &fence, 1, 10000000000ULL) == VK_SUCCESS, "host wait fence");
        vkDestroyFence(device, fence, nullptr);
        vkFreeCommandBuffers(device, host_pool, 1, &hcmd);
        CHECK(tsfg_gpu_reclaim_recorded(eng) == 0, "reclaim recorded");

        CHECK(vkMapMemory(device, shared_mem, 1024, 1024, 0, &mapped) == VK_SUCCESS, "map rec out");
        std::memcpy(out_vals.data(), mapped, 1024);
        vkUnmapMemory(device, shared_mem);
        for (size_t i = 0; i < N; ++i) {
            CHECK(std::fabs(out_vals[i] - (in_vals[i] * 5.0f - 4.0f)) < 1e-4f, "host cmd math mismatch");
        }

        // W5 Gate 1 & 2: WorkgroupShared uvec4[64] alignment + OpControlBarrier visibility
        constexpr size_t WGN = 128;
        std::vector<uint32_t> wg_in(WGN);
        for (size_t i = 0; i < WGN; ++i) wg_in[i] = static_cast<uint32_t>(500 + i * 11);
        CHECK(vkMapMemory(device, shared_mem, 4096, 512, 0, &mapped) == VK_SUCCESS, "map wg_in");
        std::memcpy(mapped, wg_in.data(), 512);
        vkUnmapMemory(device, shared_mem);

        uint32_t h_wgin = 0, h_wgout = 0;
        CHECK(tsfg_gpu_import_external_buffer(eng, vk_buf_ptr, 4096, 512, TSFG_GPU_BUFFER_READ, &h_wgin) == 0, "import wg_in");
        CHECK(tsfg_gpu_import_external_buffer(eng, vk_buf_ptr, 5120, 512, TSFG_GPU_BUFFER_READ | TSFG_GPU_BUFFER_WRITE, &h_wgout) == 0, "import wg_out");
        const auto spv_wg = makeW5SharedBarrierSpirv();
        const TsfgGpuExternalBufferBinding b_wg[2] = {{0, h_wgin, 0, 0}, {1, h_wgout, 0, 0}};
        TsfgGpuComputeDispatchDesc d_wg{};
        d_wg.struct_size = static_cast<uint32_t>(sizeof(d_wg));
        d_wg.binding_count = 2;
        d_wg.spirv_bytes = spv_wg.data();
        d_wg.spirv_len = spv_wg.size();
        d_wg.bindings = b_wg;
        d_wg.group_count_x = 2;
        d_wg.group_count_y = 1;
        d_wg.group_count_z = 1;
        CHECK(tsfg_gpu_dispatch_external_compute(eng, &d_wg) == 0, "W5 WorkgroupShared+Barrier dispatch");

        std::vector<uint32_t> wg_out(WGN);
        CHECK(vkMapMemory(device, shared_mem, 5120, 512, 0, &mapped) == VK_SUCCESS, "map wg_out");
        std::memcpy(wg_out.data(), mapped, 512);
        vkUnmapMemory(device, shared_mem);
        for (size_t gid = 0; gid < WGN; ++gid) {
            const size_t base = (gid / 64) * 64;
            const uint32_t lid = static_cast<uint32_t>(gid % 64);
            const uint32_t partner = lid ^ 1u;
            const uint32_t mirror = 63u - lid;
            const uint32_t exp = wg_in[base + partner] + mirror + (partner * 3u + 1u) + (mirror ^ 63u);
            CHECK(wg_out[gid] == exp, "W5 WorkgroupShared/Barrier mismatch");
        }

        // W5 Gate 3: OpAtomicIAdd 512-thread concurrent reduction across 8 workgroups
        constexpr size_t ATN = 512;
        std::vector<uint32_t> at_in(ATN);
        for (size_t i = 0; i < ATN; ++i) at_in[i] = static_cast<uint32_t>(i + 1);
        const uint32_t zeros[2] = {0, 0};
        CHECK(vkMapMemory(device, shared_mem, 8192, 2048, 0, &mapped) == VK_SUCCESS, "map at_in");
        std::memcpy(mapped, at_in.data(), 2048);
        vkUnmapMemory(device, shared_mem);
        CHECK(vkMapMemory(device, shared_mem, 10240, 8, 0, &mapped) == VK_SUCCESS, "map at_out");
        std::memcpy(mapped, zeros, 8);
        vkUnmapMemory(device, shared_mem);

        uint32_t h_atin = 0, h_atout = 0;
        CHECK(tsfg_gpu_import_external_buffer(eng, vk_buf_ptr, 8192, 2048, TSFG_GPU_BUFFER_READ, &h_atin) == 0, "import at_in");
        CHECK(tsfg_gpu_import_external_buffer(eng, vk_buf_ptr, 10240, 256, TSFG_GPU_BUFFER_READ | TSFG_GPU_BUFFER_WRITE, &h_atout) == 0, "import at_out");
        const auto spv_at = makeW5AtomicAddSpirv(ATN, 64);
        const TsfgGpuExternalBufferBinding b_at[2] = {{0, h_atin, 0, 0}, {1, h_atout, 0, 0}};
        TsfgGpuComputeDispatchDesc d_at{};
        d_at.struct_size = static_cast<uint32_t>(sizeof(d_at));
        d_at.binding_count = 2;
        d_at.spirv_bytes = spv_at.data();
        d_at.spirv_len = spv_at.size();
        d_at.bindings = b_at;
        d_at.group_count_x = 8;
        d_at.group_count_y = 1;
        d_at.group_count_z = 1;
        CHECK(tsfg_gpu_dispatch_external_compute(eng, &d_at) == 0, "W5 AtomicAdd dispatch");

        uint32_t at_out[2] = {0, 0};
        CHECK(vkMapMemory(device, shared_mem, 10240, 8, 0, &mapped) == VK_SUCCESS, "map at_out read");
        std::memcpy(at_out, mapped, 8);
        vkUnmapMemory(device, shared_mem);
        CHECK(at_out[0] == (512u * 513u / 2u) && at_out[1] == 512u, "W5 AtomicAdd sum/count mismatch");

        tsfg_engine_destroy(eng);
    }
    CHECK(ta.live_allocs.load() == 0 && ta.live_bytes.load() == 0, "live S8 tracking allocator leak!");

    // Engine is destroyed: verify host VkDevice, VkQueue, and VkBuffer remain 100% ALIVE!
    VkCommandBuffer pcmd = nullptr;
    VkCommandBufferAllocateInfo pcbai{};
    pcbai.commandPool = host_pool;
    CHECK(vkAllocateCommandBuffers(device, &pcbai, &pcmd) == VK_SUCCESS && pcmd, "post-destroy host cmd alloc");
    VkCommandBufferBeginInfo pcbbi{};
    CHECK(vkBeginCommandBuffer(pcmd, &pcbbi) == VK_SUCCESS, "post-destroy begin");
    VkBufferCopy reg{1024, 2048, 1024};
    vkCmdCopyBuffer(pcmd, shared_buf, shared_buf, 1, &reg);
    CHECK(vkEndCommandBuffer(pcmd) == VK_SUCCESS, "post-destroy end");
    VkFence pfence = 0;
    VkFenceCreateInfo pfci{};
    CHECK(vkCreateFence(device, &pfci, nullptr, &pfence) == VK_SUCCESS, "post-destroy fence");
    VkSubmitInfo psi{};
    psi.pCommandBuffers = &pcmd;
    CHECK(vkQueueSubmit(queue, 1, &psi, pfence) == VK_SUCCESS, "post-destroy host submit");
    CHECK(vkWaitForFences(device, 1, &pfence, 1, 10000000000ULL) == VK_SUCCESS, "post-destroy wait");
    vkDestroyFence(device, pfence, nullptr);
    vkFreeCommandBuffers(device, host_pool, 1, &pcmd);

    std::vector<float> post_vals(N);
    CHECK(vkMapMemory(device, shared_mem, 2048, 1024, 0, &mapped) == VK_SUCCESS, "post-destroy map");
    std::memcpy(post_vals.data(), mapped, 1024);
    vkUnmapMemory(device, shared_mem);
    for (size_t i = 0; i < N; ++i) {
        CHECK(std::fabs(post_vals[i] - (in_vals[i] * 5.0f - 4.0f)) < 1e-4f, "post-destroy readback mismatch");
    }

    const uint32_t major = (chosen_props.apiVersion >> 22) & 0x7Fu;
    const uint32_t minor = (chosen_props.apiVersion >> 12) & 0x3FFu;
    const uint32_t patch = chosen_props.apiVersion & 0xFFFu;
    if (report_json) {
        std::printf("{\"suite\":\"w5-vulkan-1.3-conformance\",\"deviceName\":\"%s\",\"vendorId\":%u,"
                    "\"apiVersion\":\"%u.%u.%u\",\"borrowedMode\":true,\"postDestroyHostAlive\":true,"
                    "\"gates\":{\"workgroupSharedAlignment\":true,\"workgroupBarrierVisibility\":true,"
                    "\"atomicAddReduction\":true,\"externalBufferZeroCopy\":true},\"passed\":true}\n",
                    chosen_props.deviceName, chosen_props.vendorID, major, minor, patch);
    } else {
        std::printf("[S8 C++20] Live Vulkan %u.%u.%u (%s) borrowed-mode + W5 4/4 gates + post-destroy liveness: PASS\n",
                    major, minor, patch, chosen_props.deviceName);
    }

    vkDeviceWaitIdle(device);
    vkDestroyBuffer(device, shared_buf, nullptr);
    vkFreeMemory(device, shared_mem, nullptr);
    vkDestroyCommandPool(device, host_pool, nullptr);
    vkDestroyDevice(device, nullptr);
    vkDestroyInstance(instance, nullptr);
#if defined(_WIN32)
    FreeLibrary(lib);
#else
    dlclose(lib);
#endif
}

} // namespace

int main(int argc, char** argv) {
    bool report_json = false;
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--report-json") == 0) report_json = true;
    }
    runMockSuite();
    runLiveW5Suite(report_json);
    return 0;
}
