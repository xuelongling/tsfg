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

pub const GpuError = types.GpuError;
pub const MAX_KERNEL_BINDINGS = types.MAX_KERNEL_BINDINGS;
pub const MAX_PUSH_CONSTANT_BYTES = types.MAX_PUSH_CONSTANT_BYTES;
pub const DescriptorKind = types.DescriptorKind;
pub const BindingDesc = types.BindingDesc;
pub const KernelLayoutSpec = types.KernelLayoutSpec;
pub const GpuBuffer = types.GpuBuffer;
pub const BoundBuffer = types.BoundBuffer;
pub const SpirvInfo = types.SpirvInfo;
pub const validateAndInspectSpirv = types.validateAndInspectSpirv;
pub const DeviceInitOptions = types.DeviceInitOptions;
pub const KernelVersion = types.KernelVersion;
pub const InFlightDispatch = types.InFlightDispatch;

pub const GpuKernelCell = pipeline.GpuKernelCell;
pub const VulkanGpuDevice = compute_dispatch.VulkanGpuDevice;

test {
    _ = @import("gpu/tests.zig");
}
