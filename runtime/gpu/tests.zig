// SPDX-License-Identifier: MIT
//! Embedded R11 Vulkan 1.3 Lavapipe Unit & Adversarial Fault-Isolation Tests.
const std = @import("std");
const gpu = @import("../vulkan-gpu.zig");

const VulkanGpuDevice = gpu.VulkanGpuDevice;
const GpuKernelCell = gpu.GpuKernelCell;
const KernelLayoutSpec = gpu.KernelLayoutSpec;
const BoundBuffer = gpu.BoundBuffer;
const validateAndInspectSpirv = gpu.validateAndInspectSpirv;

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
    const is_win = @import("builtin").os.tag == .windows;
    var dev = try VulkanGpuDevice.init(
        alloc,
        if (is_win) "E:\\tsfg-cache\\lavapipe\\vulkan-1.dll" else "libvulkan.so.1",
        if (is_win) "E:\\tsfg-cache\\lavapipe\\lvp_icd.x86_64.json" else "/usr/share/vulkan/icd.d/lvp_icd.x86_64.json:/usr/share/vulkan/icd.d/lvp_icd.json",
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

test {
    _ = @import("tests-external-vulkan.zig");
    _ = @import("tests-w5-conformance.zig");
}
