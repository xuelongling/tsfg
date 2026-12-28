// SPDX-License-Identifier: MIT
//! Public Vulkan GPU Compute types, descriptor specs, SPIR-V 1.3 validator, and dispatch handles.
const std = @import("std");
const vk = @import("vk-loader.zig");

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
    InvalidExternalDesc,
    UnsupportedApiVersion,
    NoGpuDevice,
    InvalidBufferHandle,
    ExternalBufferReadOnly,
};

pub const MAX_KERNEL_BINDINGS: usize = 16;
pub const MAX_PUSH_CONSTANT_BYTES: u32 = 128;

pub const DescriptorKind = enum(u8) {
    storage_readonly = 0,
    storage_readwrite = 1,
    uniform = 2,

    pub fn vkDescriptorType(self: DescriptorKind) u32 {
        return switch (self) {
            .storage_readonly, .storage_readwrite => vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
            .uniform => vk.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER,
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
    buffer: vk.VkBuffer = 0,
    memory: vk.VkDeviceMemory = 0,
    byte_size: usize = 0,
    alloc_size: usize = 0,
    base_offset: u64 = 0,
    is_device_local: bool = false,
    is_uniform: bool = false,
    is_readonly: bool = false,
    owns_buffer: bool = true,
    usage: u32 = 0,
};

pub const BoundBuffer = struct {
    binding: u32,
    buffer: GpuBuffer,
    offset: u64 = 0,
    range: u64 = 0, // 0 means full remaining range (`buffer.byte_size - offset`)
    owns_buffer: bool = true,

    pub fn fromExternal(binding: u32, buffer: GpuBuffer, offset: u64, range: u64) BoundBuffer {
        var b = buffer;
        b.owns_buffer = false;
        return .{
            .binding = binding,
            .buffer = b,
            .offset = offset,
            .range = range,
            .owns_buffer = false,
        };
    }

    pub fn isOwned(self: BoundBuffer) bool {
        return self.owns_buffer and self.buffer.owns_buffer;
    }

    pub fn effectiveVkOffset(self: BoundBuffer) u64 {
        return self.buffer.base_offset + self.offset;
    }
};

pub const SpirvInfo = struct {
    version: u32,
    bound: u32,
    instruction_count: u32,
    entry_point_buf: [128]u8 = @splat(0),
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

pub const KernelVersion = struct {
    version: u64,
    shader: vk.VkShaderModule,
    pipeline: vk.VkPipeline,
    owned_desc_layout: vk.VkDescriptorSetLayout = 0,
    owned_pipe_layout: vk.VkPipelineLayout = 0,
    bindings: []BindingDesc = &.{},
    push_constant_bytes: u32 = 64,
    workgroup_size: [3]u32 = .{ 64, 1, 1 },
    in_flight_fences: u32 = 0,
    retired: bool = false,
};

pub const InFlightDispatch = struct {
    kernel: *KernelVersion,
    fence: vk.VkFence,
    cmd: vk.VkCommandBuffer,
    dset: vk.VkDescriptorSet,
    trace_t0: i64 = 0,
    completed: bool = false,
};
