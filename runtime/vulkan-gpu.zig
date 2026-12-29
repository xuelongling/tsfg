// SPDX-License-Identifier: MIT
//! R11 Production Vulkan 1.3 Compute Device Backend (Zero Compiler Dependency).
//! Targets the locked Windows Lavapipe Vulkan 1.3 stack (`E:\tsfg-cache\lavapipe\vulkan-1.dll` +
//! `lvp_icd.x86_64.json`, NEVER requiring physical GPU hardware).
//!
//! Top-level facade re-exporting all public Vulkan GPU compute symbols from `runtime/gpu/`.
pub const vk_loader = @import("gpu/vk-loader.zig");
pub const types = @import("gpu/types.zig");
pub const pipeline = @import("gpu/pipeline.zig");
pub const compute_dispatch = @import("gpu/compute-dispatch.zig");
pub const shared_atomics = @import("gpu/shared-atomics.zig");
pub const ecs_gpu_bridge = @import("gpu/ecs-gpu-bridge.zig");
pub const vulkan_backend_vtable = @import("gpu/vulkan-backend-vtable.zig");
pub const mirror_columns = @import("gpu/mirror-columns.zig");

pub const GpuError = types.GpuError;
pub const MAX_KERNEL_BINDINGS = types.MAX_KERNEL_BINDINGS;
pub const MAX_PUSH_CONSTANT_BYTES = types.MAX_PUSH_CONSTANT_BYTES;
pub const MAX_WORKGROUP_INVOCATIONS = shared_atomics.MAX_WORKGROUP_INVOCATIONS;
pub const MAX_WORKGROUP_SHARED_BYTES = shared_atomics.MAX_WORKGROUP_SHARED_BYTES;
pub const MAX_MULTI_PASS_COUNT = shared_atomics.MAX_MULTI_PASS_COUNT;
pub const DescriptorKind = types.DescriptorKind;
pub const BindingDesc = types.BindingDesc;
pub const KernelLayoutSpec = types.KernelLayoutSpec;
pub const GpuBuffer = types.GpuBuffer;
pub const BoundBuffer = types.BoundBuffer;
pub const SpirvInfo = types.SpirvInfo;
pub const SpirvV2Features = shared_atomics.SpirvV2Features;
pub const validateAndInspectSpirv = types.validateAndInspectSpirv;
pub const inspectSpirvV2 = shared_atomics.inspectSpirvV2;
pub const validateWorkgroupDims = shared_atomics.validateWorkgroupDims;
pub const computeDispatchGroups3D = shared_atomics.computeDispatchGroups3D;
pub const ComputePassDesc = shared_atomics.ComputePassDesc;
pub const MultiPassStats = shared_atomics.MultiPassStats;
pub const dispatchMultiPass = shared_atomics.dispatchMultiPass;
pub const DeviceInitOptions = types.DeviceInitOptions;
pub const KernelVersion = types.KernelVersion;
pub const InFlightDispatch = types.InFlightDispatch;

pub const BridgeError = ecs_gpu_bridge.BridgeError;
pub const ColumnAccessMode = ecs_gpu_bridge.ColumnAccessMode;
pub const EcsColumnSlot = ecs_gpu_bridge.EcsColumnSlot;
pub const PassBufferSource = ecs_gpu_bridge.PassBufferSource;
pub const EcsPassBinding = ecs_gpu_bridge.EcsPassBinding;
pub const EcsGpuPass = ecs_gpu_bridge.EcsGpuPass;
pub const EcsGpuBridgeOptions = ecs_gpu_bridge.EcsGpuBridgeOptions;
pub const EcsGpuBridgeStats = ecs_gpu_bridge.EcsGpuBridgeStats;
pub const executeEcsMultiPassPipeline = ecs_gpu_bridge.executeEcsMultiPassPipeline;

pub const GpuKernelCell = pipeline.GpuKernelCell;
pub const VulkanGpuDevice = compute_dispatch.VulkanGpuDevice;

pub const VulkanBackendVtableCtx = vulkan_backend_vtable.VulkanBackendVtableCtx;
pub const ColumnAuthority = mirror_columns.ColumnAuthority;
pub const MirrorError = mirror_columns.MirrorError;
pub const MirrorColumnKey = mirror_columns.MirrorColumnKey;
pub const MirrorColumnEntry = mirror_columns.MirrorColumnEntry;
pub const MirrorReadbackReason = mirror_columns.MirrorReadbackReason;
pub const MirrorTelemetry = mirror_columns.MirrorTelemetry;
pub const GpuMirrorTable = mirror_columns.GpuMirrorTable;

test {
    _ = @import("gpu/tests.zig");
    _ = @import("gpu/shared-atomics.zig");
    _ = @import("gpu/ecs-gpu-bridge.zig");
    _ = @import("gpu/mirror-columns.zig");
    _ = @import("gpu/vulkan-backend-vtable.zig");
}
