// SPDX-License-Identifier: MIT
//! E6 GPU Compute v2: 3D Workgroup Dispatch, SPIR-V v2 Feature Inspection (WorkgroupShared,
//! OpControlBarrier, 32-bit Integer Atomics), and Multi-Pass Compute Pipeline Submission
//! with Explicit `VkBufferMemoryBarrier` (`SHADER_WRITE_BIT -> SHADER_READ_BIT | SHADER_WRITE_BIT`).
const std = @import("std");
const vk = @import("vk-loader.zig");
const types = @import("types.zig");
const dispatch = @import("compute-dispatch.zig");

const GpuError = types.GpuError;
const DescriptorKind = types.DescriptorKind;
const GpuBuffer = types.GpuBuffer;
const BoundBuffer = types.BoundBuffer;
const KernelVersion = types.KernelVersion;
const MAX_KERNEL_BINDINGS = types.MAX_KERNEL_BINDINGS;
const VulkanGpuDevice = dispatch.VulkanGpuDevice;

pub const MAX_WORKGROUP_INVOCATIONS: u32 = 1024;
pub const MAX_WORKGROUP_SHARED_BYTES: usize = 16384;
pub const MAX_MULTI_PASS_COUNT: usize = 32;

pub const SpirvV2Features = struct {
    base: types.SpirvInfo,
    has_workgroup_storage: bool = false,
    has_control_barrier: bool = false,
    atomic_op_count: u32 = 0,
    uses_global_invocation_id: bool = false,
    uses_local_invocation_id: bool = false,
    uses_workgroup_id: bool = false,
    uses_local_invocation_index: bool = false,
};

pub fn validateWorkgroupDims(dims: [3]u32) GpuError!u32 {
    if (dims[0] == 0 or dims[1] == 0 or dims[2] == 0) return error.InvalidLayout;
    const x: u64 = dims[0];
    const y: u64 = dims[1];
    const z: u64 = dims[2];
    if (x > MAX_WORKGROUP_INVOCATIONS or y > MAX_WORKGROUP_INVOCATIONS or z > MAX_WORKGROUP_INVOCATIONS) {
        return error.InvalidLayout;
    }
    const prod = x * y * z;
    if (prod == 0 or prod > MAX_WORKGROUP_INVOCATIONS) return error.InvalidLayout;
    return @intCast(prod);
}

pub fn computeDispatchGroups3D(grid_dims: [3]u32, local_dims: [3]u32) GpuError![3]u32 {
    _ = try validateWorkgroupDims(local_dims);
    var out: [3]u32 = .{ 1, 1, 1 };
    for (0..3) |d| {
        const g = @max(grid_dims[d], 1);
        const l = local_dims[d];
        out[d] = @intCast((@as(u64, g) + @as(u64, l) - 1) / @as(u64, l));
    }
    return out;
}

/// Structurally validate SPIR-V 1.x binary and inspect E6 GPU v2 features:
/// 3D `LocalSize`, `StorageClass::Workgroup` globals, `OpControlBarrier`, `OpAtomic*`,
/// and `GlobalInvocationId` / `LocalInvocationId` / `WorkgroupId` / `LocalInvocationIndex` BuiltIns.
pub fn inspectSpirvV2(spv_bytes: []const u8) GpuError!SpirvV2Features {
    const base = try types.validateAndInspectSpirv(spv_bytes);
    _ = try validateWorkgroupDims(base.workgroup_size);

    var feats = SpirvV2Features{ .base = base };
    const total_words = spv_bytes.len / 4;
    var pos: usize = 5;
    while (pos < total_words) {
        const first = std.mem.readInt(u32, spv_bytes[pos * 4 ..][0..4], .little);
        const wc: usize = first >> 16;
        const op: u16 = @truncate(first & 0xffff);
        if (wc == 0 or pos + wc > total_words) return error.InvalidSpirv;

        if (op == 59 and wc >= 4) {
            // OpVariable: StorageClass is word 3 (Workgroup == 4)
            const sc = std.mem.readInt(u32, spv_bytes[(pos + 3) * 4 ..][0..4], .little);
            if (sc == 4) feats.has_workgroup_storage = true;
        } else if (op == 71 and wc >= 4) {
            // OpDecorate: target (word 1), Decoration (word 2 == 11 BuiltIn), BuiltIn id (word 3)
            const deco = std.mem.readInt(u32, spv_bytes[(pos + 2) * 4 ..][0..4], .little);
            if (deco == 11) {
                const bi = std.mem.readInt(u32, spv_bytes[(pos + 3) * 4 ..][0..4], .little);
                if (bi == 26) feats.uses_workgroup_id = true;
                if (bi == 27) feats.uses_local_invocation_id = true;
                if (bi == 28) feats.uses_global_invocation_id = true;
                if (bi == 29) feats.uses_local_invocation_index = true;
            }
        } else if (op == 224) {
            // OpControlBarrier
            feats.has_control_barrier = true;
        } else if (op >= 229 and op <= 242) {
            // OpAtomicExchange .. OpAtomicXor
            feats.atomic_op_count += 1;
        }
        pos += wc;
    }
    return feats;
}

pub const ComputePassDesc = struct {
    kernel: *KernelVersion,
    bound_buffers: []const BoundBuffer,
    groups: [3]u32,
    push_constants: []const u8 = &.{},
    /// Optional explicit buffers to synchronize via `VkBufferMemoryBarrier` after this pass.
    /// When empty, every non-uniform buffer in `bound_buffers` gets a compute-to-compute barrier.
    barrier_buffers: []const GpuBuffer = &.{},
};

pub const MultiPassStats = struct {
    passes_executed: u32 = 0,
    barriers_emitted: u32 = 0,
    total_dispatches: u32 = 0,
};

fn validatePassDesc(dev: *const VulkanGpuDevice, pass: ComputePassDesc) GpuError!void {
    if (pass.bound_buffers.len == 0 or pass.bound_buffers.len > MAX_KERNEL_BINDINGS) {
        return error.InvalidBufferRange;
    }
    if (pass.groups[0] == 0 or pass.groups[1] == 0 or pass.groups[2] == 0) {
        return error.InvalidLayout;
    }
    if (pass.push_constants.len > pass.kernel.push_constant_bytes or (pass.push_constants.len % 4) != 0) {
        return error.InvalidBufferRange;
    }
    for (pass.bound_buffers) |bb| {
        if (bb.buffer.buffer == 0 or bb.offset >= bb.buffer.byte_size) return error.InvalidBufferRange;
        const effective_range = if (bb.range == 0) bb.buffer.byte_size - bb.offset else bb.range;
        const end_off = std.math.add(u64, bb.offset, effective_range) catch return error.InvalidBufferRange;
        if (effective_range == 0 or end_off > bb.buffer.byte_size) {
            return error.InvalidBufferRange;
        }
        if (pass.kernel.bindings.len > 0) {
            var matched: ?DescriptorKind = null;
            for (pass.kernel.bindings) |kb| {
                if (kb.binding == bb.binding) {
                    matched = kb.kind;
                    break;
                }
            }
            const kind = matched orelse return error.InvalidLayout;
            if (kind == .uniform and !bb.buffer.is_uniform) return error.InvalidLayout;
            if (kind != .uniform and bb.buffer.is_uniform) return error.InvalidLayout;
            if (kind == .storage_readwrite and bb.buffer.is_readonly) return error.ExternalBufferReadOnly;
        } else {
            if (bb.binding >= dev.max_bindings or bb.buffer.is_uniform) return error.InvalidLayout;
        }
    }
}

/// Record and execute a sequence of 3D Vulkan compute passes inside a single primary
/// `VkCommandBuffer`, inserting explicit `VkBufferMemoryBarrier`s
/// (`VK_ACCESS_SHADER_WRITE_BIT -> VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT`)
/// between consecutive passes and waiting synchronously on a `VkFence`.
pub fn dispatchMultiPass(
    dev: *VulkanGpuDevice,
    passes: []const ComputePassDesc,
) GpuError!MultiPassStats {
    if (dev.device_lost) return error.DeviceLost;
    if (passes.len == 0 or passes.len > MAX_MULTI_PASS_COUNT) return error.InvalidLayout;

    // Phase 1: Validate every pass layout and buffer range before allocating any Vulkan objects.
    for (passes) |pass| {
        try validatePassDesc(dev, pass);
    }

    var keep_in_flight = false;

    // Phase 2: Allocate and populate per-pass descriptor sets (released via defer unless FenceTimeout).
    var dsets: [MAX_MULTI_PASS_COUNT]vk.VkDescriptorSet = @splat(0);
    var alloc_dsets: usize = 0;
    defer if (!keep_in_flight) {
        for (0..alloc_dsets) |di| {
            _ = dev.vk.FreeDescriptorSets(dev.device, dev.desc_pool, 1, &dsets[di]);
        }
    };

    for (passes, 0..) |pass, pi| {
        const target_dsl = if (pass.kernel.owned_desc_layout != 0) pass.kernel.owned_desc_layout else dev.desc_layout;
        const ds_ai = vk.VkDescriptorSetAllocateInfo{
            .descriptorPool = dev.desc_pool,
            .pSetLayouts = &target_dsl,
        };
        if (dev.vk.AllocateDescriptorSets(dev.device, &ds_ai, &dsets[pi]) != vk.VK_SUCCESS) {
            return error.VulkanCallFailed;
        }
        alloc_dsets += 1;

        var buf_infos: [MAX_KERNEL_BINDINGS]vk.VkDescriptorBufferInfo = undefined;
        var writes: [MAX_KERNEL_BINDINGS]vk.VkWriteDescriptorSet = undefined;
        for (pass.bound_buffers, 0..) |bb, bi| {
            const effective_range = if (bb.range == 0) bb.buffer.byte_size - bb.offset else bb.range;
            var desc_type: u32 = if (bb.buffer.is_uniform) vk.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER else vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
            if (pass.kernel.bindings.len > 0) {
                for (pass.kernel.bindings) |kb| {
                    if (kb.binding == bb.binding) {
                        desc_type = kb.kind.vkDescriptorType();
                        break;
                    }
                }
            }
            buf_infos[bi] = .{
                .buffer = bb.buffer.buffer,
                .offset = bb.effectiveVkOffset(),
                .range = effective_range,
            };
            writes[bi] = .{
                .dstSet = dsets[pi],
                .dstBinding = bb.binding,
                .descriptorType = desc_type,
                .pBufferInfo = &buf_infos[bi],
            };
        }
        dev.vk.UpdateDescriptorSets(dev.device, @intCast(pass.bound_buffers.len), &writes, 0, null);
    }

    // Phase 3: Record all compute passes and inter-pass `VkBufferMemoryBarrier`s into one command buffer.
    var cmd: vk.VkCommandBuffer = null;
    const cb_ai = vk.VkCommandBufferAllocateInfo{ .commandPool = dev.cmd_pool };
    if (dev.vk.AllocateCommandBuffers(dev.device, &cb_ai, &cmd) != vk.VK_SUCCESS or cmd == null) {
        return error.VulkanCallFailed;
    }
    defer if (!keep_in_flight) dev.vk.FreeCommandBuffers(dev.device, dev.cmd_pool, 1, &cmd);

    const begin_info = vk.VkCommandBufferBeginInfo{};
    if (dev.vk.BeginCommandBuffer(cmd, &begin_info) != vk.VK_SUCCESS) {
        return error.VulkanCallFailed;
    }

    var barriers_emitted: u32 = 0;
    for (passes, 0..) |pass, pi| {
        const target_pl = if (pass.kernel.owned_pipe_layout != 0) pass.kernel.owned_pipe_layout else dev.pipe_layout;
        dev.vk.CmdBindPipeline(cmd, vk.VK_PIPELINE_BIND_POINT_COMPUTE, pass.kernel.pipeline);
        dev.vk.CmdBindDescriptorSets(cmd, vk.VK_PIPELINE_BIND_POINT_COMPUTE, target_pl, 0, 1, &dsets[pi], 0, null);
        if (pass.push_constants.len > 0) {
            dev.vk.CmdPushConstants(
                cmd,
                target_pl,
                vk.VK_SHADER_STAGE_COMPUTE_BIT,
                0,
                @intCast(pass.push_constants.len),
                pass.push_constants.ptr,
            );
        }
        dev.vk.CmdDispatch(cmd, pass.groups[0], pass.groups[1], pass.groups[2]);

        // Emit explicit compute-to-compute VkBufferMemoryBarrier between consecutive passes.
        if (pi + 1 < passes.len) {
            var barriers: [MAX_KERNEL_BINDINGS]vk.VkBufferMemoryBarrier = undefined;
            var bcount: u32 = 0;
            if (pass.barrier_buffers.len > 0) {
                for (pass.barrier_buffers) |gb| {
                    if (gb.buffer == 0 or bcount >= MAX_KERNEL_BINDINGS) continue;
                    barriers[bcount] = .{
                        .srcAccessMask = vk.VK_ACCESS_SHADER_WRITE_BIT,
                        .dstAccessMask = vk.VK_ACCESS_SHADER_READ_BIT | vk.VK_ACCESS_SHADER_WRITE_BIT,
                        .buffer = gb.buffer,
                        .offset = gb.base_offset,
                        .size = gb.byte_size,
                    };
                    bcount += 1;
                }
            } else {
                for (pass.bound_buffers) |bb| {
                    if (bb.buffer.is_uniform or bb.buffer.buffer == 0) continue;
                    const effective_range = if (bb.range == 0) bb.buffer.byte_size - bb.offset else bb.range;
                    const eff_off = bb.effectiveVkOffset();
                    // Deduplicate VkBuffer handles at the same offset while merging the max effective range.
                    var dup = false;
                    for (0..bcount) |bi| {
                        if (barriers[bi].buffer == bb.buffer.buffer and barriers[bi].offset == eff_off) {
                            if (effective_range > barriers[bi].size) {
                                barriers[bi].size = effective_range;
                            }
                            dup = true;
                            break;
                        }
                    }
                    if (dup) continue;
                    if (bcount >= MAX_KERNEL_BINDINGS) continue;
                    barriers[bcount] = .{
                        .srcAccessMask = vk.VK_ACCESS_SHADER_WRITE_BIT,
                        .dstAccessMask = vk.VK_ACCESS_SHADER_READ_BIT | vk.VK_ACCESS_SHADER_WRITE_BIT,
                        .buffer = bb.buffer.buffer,
                        .offset = eff_off,
                        .size = effective_range,
                    };
                    bcount += 1;
                }
            }
            if (bcount > 0) {
                const bt0 = if (dev.trace_recorder) |tr| tr.beginZone("gpu", "gpu.memory_barrier", bcount) else 0;
                dev.vk.CmdPipelineBarrier(
                    cmd,
                    vk.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                    vk.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                    0,
                    0,
                    null,
                    bcount,
                    &barriers,
                    0,
                    null,
                );
                if (dev.trace_recorder) |tr| tr.endZone(bt0, "gpu", "gpu.memory_barrier", bcount);
                barriers_emitted += bcount;
            }
        }
    }

    if (dev.vk.EndCommandBuffer(cmd) != vk.VK_SUCCESS) {
        return error.VulkanCallFailed;
    }

    // Phase 4: Submit with fence (honoring host queue serialization lock) and wait cleanly.
    const fci = vk.VkFenceCreateInfo{};
    var fence: vk.VkFence = 0;
    if (dev.vk.CreateFence(dev.device, &fci, null, &fence) != vk.VK_SUCCESS) {
        return error.VulkanCallFailed;
    }
    defer if (!keep_in_flight) dev.vk.DestroyFence(dev.device, fence, null);

    for (passes) |pass| pass.kernel.in_flight_fences += 1;
    defer if (!keep_in_flight) {
        for (passes) |pass| {
            if (pass.kernel.in_flight_fences > 0) pass.kernel.in_flight_fences -= 1;
        }
    };

    const mp_t0 = if (dev.trace_recorder) |tr| tr.beginZone("gpu", "gpu.dispatch_multi_pass", @intCast(passes.len)) else 0;
    defer if (dev.trace_recorder) |tr| tr.endZone(mp_t0, "gpu", "gpu.dispatch_multi_pass", @intCast(passes.len));
    const sub = vk.VkSubmitInfo{ .pCommandBuffers = &cmd };
    const qres = dev.submitToQueue(&sub, fence);
    if (qres == vk.VK_ERROR_DEVICE_LOST) {
        dev.device_lost = true;
        return error.DeviceLost;
    }
    if (qres != vk.VK_SUCCESS) return error.VulkanCallFailed;
    dev.in_flight_internal_submits += 1;
    defer if (!keep_in_flight) {
        if (dev.in_flight_internal_submits > 0) dev.in_flight_internal_submits -= 1;
    };

    const wres = dev.vk.WaitForFences(dev.device, 1, &fence, 1, 10_000_000_000);
    if (wres == vk.VK_ERROR_DEVICE_LOST) {
        dev.device_lost = true;
        return error.DeviceLost;
    }
    if (wres != vk.VK_SUCCESS) {
        keep_in_flight = true;
        dev.device_lost = true;
        return error.FenceTimeout;
    }

    return .{
        .passes_executed = @intCast(passes.len),
        .barriers_emitted = barriers_emitted,
        .total_dispatches = @intCast(passes.len),
    };
}

// ---------------------------------------------------------------------------
// Embedded Unit Tests (3D dispatch group math, SPIR-V v2 inspection, multi-pass barriers)
// ---------------------------------------------------------------------------

fn emitTestSpirvAddConst3D(
    allocator: std.mem.Allocator,
    wg_dims: [3]u32,
    width: u32,
    height: u32,
    add_val: f32,
) ![]u8 {
    var words: std.ArrayList(u32) = .empty;
    errdefer words.deinit(allocator);
    const ins = struct {
        fn push(alloc: std.mem.Allocator, w: *std.ArrayList(u32), op: u16, ops: []const u32) !void {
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
    const ID_C0_U32: u32 = 15;
    const ID_C1_U32: u32 = 16;
    const ID_C2_U32: u32 = 17;
    const ID_C0_I32: u32 = 18;
    const ID_C_W: u32 = 19;
    const ID_C_H: u32 = 20;
    const ID_C_ADD: u32 = 21;
    const ID_GL_GID: u32 = 22;
    const ID_VAR_BUF: u32 = 23;
    const ID_ENTRY: u32 = 24;
    const ID_PX: u32 = 25;
    const ID_PY: u32 = 26;
    const ID_PZ: u32 = 27;
    const ID_GX: u32 = 28;
    const ID_GY: u32 = 29;
    const ID_GZ: u32 = 30;
    const ID_YZ: u32 = 31;
    const ID_Y_PLUS_Z: u32 = 32;
    const ID_FLAT_ROW: u32 = 33;
    const ID_IDX: u32 = 34;
    const ID_P_ELEM: u32 = 35;
    const ID_OLD: u32 = 36;
    const ID_NEW: u32 = 37;
    const BOUND: u32 = 38;

    try words.appendSlice(allocator, &.{ 0x07230203, 0x00010300, 0, BOUND, 0 });
    try ins(allocator, &words, 17, &.{1}); // OpCapability Shader
    try ins(allocator, &words, 14, &.{ 0, 1 }); // OpMemoryModel Logical GLSL450
    try ins(allocator, &words, 15, &.{ 5, ID_FN, 0x6e69616d, 0, ID_GL_GID }); // EntryPoint "main"
    try ins(allocator, &words, 16, &.{ ID_FN, 17, wg_dims[0], wg_dims[1], wg_dims[2] }); // LocalSize

    try ins(allocator, &words, 71, &.{ ID_GL_GID, 11, 28 }); // BuiltIn GlobalInvocationId
    try ins(allocator, &words, 71, &.{ ID_ARR_F32, 6, 4 }); // ArrayStride 4
    try ins(allocator, &words, 71, &.{ ID_SB_STRUCT, 2 }); // Block
    try ins(allocator, &words, 72, &.{ ID_SB_STRUCT, 0, 35, 0 }); // Offset 0
    try ins(allocator, &words, 71, &.{ ID_VAR_BUF, 34, 0 }); // DescriptorSet 0
    try ins(allocator, &words, 71, &.{ ID_VAR_BUF, 33, 0 }); // Binding 0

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
    try ins(allocator, &words, 32, &.{ ID_PTR_SB_STRUCT, 12, ID_SB_STRUCT });
    try ins(allocator, &words, 32, &.{ ID_PTR_SB_F32, 12, ID_F32 });
    try ins(allocator, &words, 43, &.{ ID_U32, ID_C0_U32, 0 });
    try ins(allocator, &words, 43, &.{ ID_U32, ID_C1_U32, 1 });
    try ins(allocator, &words, 43, &.{ ID_U32, ID_C2_U32, 2 });
    try ins(allocator, &words, 43, &.{ ID_I32, ID_C0_I32, 0 });
    try ins(allocator, &words, 43, &.{ ID_U32, ID_C_W, width });
    try ins(allocator, &words, 43, &.{ ID_U32, ID_C_H, height });
    try ins(allocator, &words, 43, &.{ ID_F32, ID_C_ADD, @bitCast(add_val) });

    try ins(allocator, &words, 59, &.{ ID_PTR_IN_V3U32, ID_GL_GID, 1 });
    try ins(allocator, &words, 59, &.{ ID_PTR_SB_STRUCT, ID_VAR_BUF, 12 });

    // idx = (gz * height + gy) * width + gx; buf[idx] = buf[idx] + add_val;
    try ins(allocator, &words, 54, &.{ ID_VOID, ID_FN, 0, ID_FN_TY });
    try ins(allocator, &words, 248, &.{ID_ENTRY});
    try ins(allocator, &words, 65, &.{ ID_PTR_IN_U32, ID_PX, ID_GL_GID, ID_C0_U32 });
    try ins(allocator, &words, 65, &.{ ID_PTR_IN_U32, ID_PY, ID_GL_GID, ID_C1_U32 });
    try ins(allocator, &words, 65, &.{ ID_PTR_IN_U32, ID_PZ, ID_GL_GID, ID_C2_U32 });
    try ins(allocator, &words, 61, &.{ ID_U32, ID_GX, ID_PX });
    try ins(allocator, &words, 61, &.{ ID_U32, ID_GY, ID_PY });
    try ins(allocator, &words, 61, &.{ ID_U32, ID_GZ, ID_PZ });
    try ins(allocator, &words, 132, &.{ ID_U32, ID_YZ, ID_GZ, ID_C_H });
    try ins(allocator, &words, 128, &.{ ID_U32, ID_Y_PLUS_Z, ID_YZ, ID_GY });
    try ins(allocator, &words, 132, &.{ ID_U32, ID_FLAT_ROW, ID_Y_PLUS_Z, ID_C_W });
    try ins(allocator, &words, 128, &.{ ID_U32, ID_IDX, ID_FLAT_ROW, ID_GX });
    try ins(allocator, &words, 65, &.{ ID_PTR_SB_F32, ID_P_ELEM, ID_VAR_BUF, ID_C0_I32, ID_IDX });
    try ins(allocator, &words, 61, &.{ ID_F32, ID_OLD, ID_P_ELEM });
    try ins(allocator, &words, 129, &.{ ID_F32, ID_NEW, ID_OLD, ID_C_ADD });
    try ins(allocator, &words, 62, &.{ ID_P_ELEM, ID_NEW });
    try ins(allocator, &words, 253, &.{});
    try ins(allocator, &words, 56, &.{});

    const bytes = try allocator.alloc(u8, words.items.len * 4);
    for (words.items, 0..) |word, i| {
        std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    }
    words.deinit(allocator);
    return bytes;
}

test "E6 workgroup 3D validation, dispatch group math, and multi-pass 3D VkBufferMemoryBarrier on Lavapipe" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(u32, 1024), try validateWorkgroupDims(.{ 8, 8, 16 }));
    try std.testing.expectError(error.InvalidLayout, validateWorkgroupDims(.{ 16, 16, 8 }));
    try std.testing.expectError(error.InvalidLayout, validateWorkgroupDims(.{ 0, 4, 1 }));
    try std.testing.expectEqual([3]u32{ 3, 2, 4 }, try computeDispatchGroups3D(.{ 10, 8, 7 }, .{ 4, 4, 2 }));

    const is_win = @import("builtin").target.os.tag == .windows;
    var dev = try VulkanGpuDevice.init(
        alloc,
        if (is_win) "E:\\tsfg-cache\\lavapipe\\vulkan-1.dll" else "libvulkan.so.1",
        if (is_win) "E:\\tsfg-cache\\lavapipe\\lvp_icd.x86_64.json" else "/usr/share/vulkan/icd.d/lvp_icd.x86_64.json:/usr/share/vulkan/icd.d/lvp_icd.json",
        4 * 1024 * 1024,
    );
    defer dev.deinit();

    // 8 x 4 x 2 = 64 elements, local workgroup [4, 2, 2], dispatch groups [2, 2, 1]
    const w: u32 = 8;
    const h: u32 = 4;
    const d: u32 = 2;
    const n: usize = w * h * d;
    const spv_pass1 = try emitTestSpirvAddConst3D(alloc, .{ 4, 2, 2 }, w, h, 10.0);
    defer alloc.free(spv_pass1);
    const spv_pass2 = try emitTestSpirvAddConst3D(alloc, .{ 4, 2, 2 }, w, h, 2.5);
    defer alloc.free(spv_pass2);

    const feats = try inspectSpirvV2(spv_pass1);
    try std.testing.expectEqual([3]u32{ 4, 2, 2 }, feats.base.workgroup_size);
    try std.testing.expect(feats.uses_global_invocation_id);

    const layout = types.KernelLayoutSpec{
        .bindings = &.{.{ .binding = 0, .kind = .storage_readwrite }},
        .push_constant_bytes = 0,
        .workgroup_size = .{ 4, 2, 2 },
    };
    const kv1 = try dev.compileKernelVersion(1, spv_pass1, layout);
    defer @import("pipeline.zig").destroyKernelVersion(&dev, kv1);
    const kv2 = try dev.compileKernelVersion(2, spv_pass2, layout);
    defer @import("pipeline.zig").destroyKernelVersion(&dev, kv2);

    var buf = try dev.createBuffer(n * @sizeOf(f32));
    defer dev.destroyBuffer(&buf);
    var host_init: [n]f32 = undefined;
    for (0..n) |i| host_init[i] = @floatFromInt(i);
    try dev.uploadBytes(buf, std.mem.sliceAsBytes(&host_init));

    const bound = [_]BoundBuffer{.{ .binding = 0, .buffer = buf }};
    const groups = try computeDispatchGroups3D(.{ w, h, d }, .{ 4, 2, 2 });
    try std.testing.expectEqual([3]u32{ 2, 2, 1 }, groups);

    const passes = [_]ComputePassDesc{
        .{ .kernel = kv1, .bound_buffers = &bound, .groups = groups },
        .{ .kernel = kv2, .bound_buffers = &bound, .groups = groups },
    };
    const stats = try dispatchMultiPass(&dev, &passes);
    try std.testing.expectEqual(@as(u32, 2), stats.passes_executed);
    try std.testing.expectEqual(@as(u32, 1), stats.barriers_emitted);

    var host_out: [n]f32 = undefined;
    try dev.downloadBytes(buf, std.mem.sliceAsBytes(&host_out));
    for (0..n) |i| {
        const expected = host_init[i] + 10.0 + 2.5;
        try std.testing.expectApproxEqAbs(expected, host_out[i], 1e-5);
    }
}
