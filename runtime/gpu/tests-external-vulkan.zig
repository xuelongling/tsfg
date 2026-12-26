// SPDX-License-Identifier: MIT
//! Phase 4 S8: External Vulkan 1.3 Borrowed Mode Unit Tests (Mock Dispatch + Live Lavapipe/W5).
//! Covers:
//!   1. Strict ownership invariants (0 vkCreateInstance/vkCreateDevice/vkDestroyDevice/
//!      vkDestroyInstance/vkDestroyBuffer/vkFreeMemory calls in borrowed mode).
//!   2. Zero process environment mutation (`VK_ICD_FILENAMES` untouched).
//!   3. Invalid descriptor / API version < 1.3 / missing proc / readonly buffer rejection.
//!   4. Host `VkCommandBuffer` command recording & borrowed `VkQueue` lock/unlock ordering.
//!   5. Live Vulkan 1.3 (Mesa Lavapipe or physical GPU) borrowed-mode end-to-end execution,
//!      post-detach host `VkDevice` liveness, `ecs-gpu-bridge` zero-copy external buffer binding,
//!      and W5 multi-vendor conformance gates (WorkgroupShared alignment, OpControlBarrier
//!      visibility, OpAtomicIAdd reduction, external VkBuffer round-trip).

const std = @import("std");
const platform = @import("../tsfg-platform.zig");
const host_types = @import("../core/host-types.zig");
const c_eng = @import("../c-abi/engine.zig");
const c_host = @import("../c-abi/host-delegation-abi.zig");
const vk = @import("vk-loader.zig");

// ============================================================================
// SPIR-V 1.3 Generators for External Compute & W5 Conformance Kernels
// ============================================================================

fn pushSpv(alloc: std.mem.Allocator, words: *std.ArrayListUnmanaged(u32), op: u16, ops: []const u32) !void {
    const wc: u32 = @intCast(1 + ops.len);
    try words.append(alloc, (wc << 16) | op);
    try words.appendSlice(alloc, ops);
}

fn finalizeSpv(alloc: std.mem.Allocator, words: *std.ArrayListUnmanaged(u32)) ![]u8 {
    const bytes = try alloc.alloc(u8, words.items.len * 4);
    for (words.items, 0..) |w, i| {
        std.mem.writeInt(u32, bytes[i * 4 ..][0..4], w, .little);
    }
    words.deinit(alloc);
    return bytes;
}

/// SPIR-V 1.3: `if (gid < elem_count) out[gid] = in[gid] * pc.scale + pc.bias;`
/// Binding 0: StorageBuffer (NonWritable) f32[], Binding 1: StorageBuffer f32[], PushConstant { f32, f32 }.
pub fn emitScaleAddSpirv(alloc: std.mem.Allocator, elem_count: u32, wg_x: u32) ![]u8 {
    var words: std.ArrayListUnmanaged(u32) = .empty;
    errdefer words.deinit(alloc);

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
    const ID_PC_STRUCT: u32 = 15;
    const ID_PTR_PC_STRUCT: u32 = 16;
    const ID_PTR_PC_F32: u32 = 17;
    const ID_C0_U32: u32 = 18;
    const ID_C0_I32: u32 = 19;
    const ID_C1_I32: u32 = 20;
    const ID_C_COUNT: u32 = 21;
    const ID_GL_GID: u32 = 22;
    const ID_VAR_IN: u32 = 23;
    const ID_VAR_OUT: u32 = 24;
    const ID_VAR_PC: u32 = 25;
    const ID_ENTRY: u32 = 26;
    const ID_GID_PTR: u32 = 27;
    const ID_GID: u32 = 28;
    const ID_IN_BOUNDS: u32 = 29;
    const ID_BODY: u32 = 30;
    const ID_MERGE: u32 = 31;
    const ID_P_IN: u32 = 32;
    const ID_P_SCALE: u32 = 33;
    const ID_P_BIAS: u32 = 34;
    const ID_P_OUT: u32 = 35;
    const ID_V_IN: u32 = 36;
    const ID_V_SCALE: u32 = 37;
    const ID_V_BIAS: u32 = 38;
    const ID_PROD: u32 = 39;
    const ID_RES: u32 = 40;
    const BOUND: u32 = 41;

    try words.appendSlice(alloc, &.{ 0x07230203, 0x00010300, 0, BOUND, 0 });
    try pushSpv(alloc, &words, 17, &.{1});
    try pushSpv(alloc, &words, 14, &.{ 0, 1 });
    try pushSpv(alloc, &words, 15, &.{ 5, ID_FN, 0x6e69616d, 0, ID_GL_GID }); // "main\0"
    try pushSpv(alloc, &words, 16, &.{ ID_FN, 17, wg_x, 1, 1 });

    try pushSpv(alloc, &words, 71, &.{ ID_GL_GID, 11, 28 }); // BuiltIn GlobalInvocationId
    try pushSpv(alloc, &words, 71, &.{ ID_ARR_F32, 6, 4 }); // ArrayStride 4
    try pushSpv(alloc, &words, 71, &.{ ID_SB_STRUCT, 2 }); // Block
    try pushSpv(alloc, &words, 72, &.{ ID_SB_STRUCT, 0, 35, 0 }); // Offset 0
    try pushSpv(alloc, &words, 71, &.{ ID_PC_STRUCT, 2 }); // Block
    try pushSpv(alloc, &words, 72, &.{ ID_PC_STRUCT, 0, 35, 0 }); // Offset 0
    try pushSpv(alloc, &words, 72, &.{ ID_PC_STRUCT, 1, 35, 4 }); // Offset 4
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_IN, 34, 0 }); // DescriptorSet 0
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_IN, 33, 0 }); // Binding 0
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_IN, 24 }); // NonWritable
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_OUT, 34, 0 }); // DescriptorSet 0
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_OUT, 33, 1 }); // Binding 1

    try pushSpv(alloc, &words, 19, &.{ID_VOID});
    try pushSpv(alloc, &words, 33, &.{ ID_FN_TY, ID_VOID });
    try pushSpv(alloc, &words, 21, &.{ ID_U32, 32, 0 });
    try pushSpv(alloc, &words, 21, &.{ ID_I32, 32, 1 });
    try pushSpv(alloc, &words, 22, &.{ ID_F32, 32 });
    try pushSpv(alloc, &words, 20, &.{ID_BOOL});
    try pushSpv(alloc, &words, 23, &.{ ID_V3U32, ID_U32, 3 });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_IN_V3U32, 1, ID_V3U32 });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_IN_U32, 1, ID_U32 });
    try pushSpv(alloc, &words, 29, &.{ ID_ARR_F32, ID_F32 });
    try pushSpv(alloc, &words, 30, &.{ ID_SB_STRUCT, ID_ARR_F32 });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_SB_STRUCT, 12, ID_SB_STRUCT });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_SB_F32, 12, ID_F32 });
    try pushSpv(alloc, &words, 30, &.{ ID_PC_STRUCT, ID_F32, ID_F32 });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_PC_STRUCT, 9, ID_PC_STRUCT });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_PC_F32, 9, ID_F32 });
    try pushSpv(alloc, &words, 43, &.{ ID_U32, ID_C0_U32, 0 });
    try pushSpv(alloc, &words, 43, &.{ ID_I32, ID_C0_I32, 0 });
    try pushSpv(alloc, &words, 43, &.{ ID_I32, ID_C1_I32, 1 });
    try pushSpv(alloc, &words, 43, &.{ ID_U32, ID_C_COUNT, elem_count });

    try pushSpv(alloc, &words, 59, &.{ ID_PTR_IN_V3U32, ID_GL_GID, 1 });
    try pushSpv(alloc, &words, 59, &.{ ID_PTR_SB_STRUCT, ID_VAR_IN, 12 });
    try pushSpv(alloc, &words, 59, &.{ ID_PTR_SB_STRUCT, ID_VAR_OUT, 12 });
    try pushSpv(alloc, &words, 59, &.{ ID_PTR_PC_STRUCT, ID_VAR_PC, 9 });

    try pushSpv(alloc, &words, 54, &.{ ID_VOID, ID_FN, 0, ID_FN_TY });
    try pushSpv(alloc, &words, 248, &.{ID_ENTRY});
    try pushSpv(alloc, &words, 65, &.{ ID_PTR_IN_U32, ID_GID_PTR, ID_GL_GID, ID_C0_U32 });
    try pushSpv(alloc, &words, 61, &.{ ID_U32, ID_GID, ID_GID_PTR });
    try pushSpv(alloc, &words, 176, &.{ ID_BOOL, ID_IN_BOUNDS, ID_GID, ID_C_COUNT });
    try pushSpv(alloc, &words, 247, &.{ ID_MERGE, 0 });
    try pushSpv(alloc, &words, 250, &.{ ID_IN_BOUNDS, ID_BODY, ID_MERGE });

    try pushSpv(alloc, &words, 248, &.{ID_BODY});
    try pushSpv(alloc, &words, 65, &.{ ID_PTR_SB_F32, ID_P_IN, ID_VAR_IN, ID_C0_I32, ID_GID });
    try pushSpv(alloc, &words, 65, &.{ ID_PTR_PC_F32, ID_P_SCALE, ID_VAR_PC, ID_C0_I32 });
    try pushSpv(alloc, &words, 65, &.{ ID_PTR_PC_F32, ID_P_BIAS, ID_VAR_PC, ID_C1_I32 });
    try pushSpv(alloc, &words, 65, &.{ ID_PTR_SB_F32, ID_P_OUT, ID_VAR_OUT, ID_C0_I32, ID_GID });
    try pushSpv(alloc, &words, 61, &.{ ID_F32, ID_V_IN, ID_P_IN });
    try pushSpv(alloc, &words, 61, &.{ ID_F32, ID_V_SCALE, ID_P_SCALE });
    try pushSpv(alloc, &words, 61, &.{ ID_F32, ID_V_BIAS, ID_P_BIAS });
    try pushSpv(alloc, &words, 133, &.{ ID_F32, ID_PROD, ID_V_IN, ID_V_SCALE });
    try pushSpv(alloc, &words, 129, &.{ ID_F32, ID_RES, ID_PROD, ID_V_BIAS });
    try pushSpv(alloc, &words, 62, &.{ ID_P_OUT, ID_RES });
    try pushSpv(alloc, &words, 249, &.{ID_MERGE});

    try pushSpv(alloc, &words, 248, &.{ID_MERGE});
    try pushSpv(alloc, &words, 253, &.{});
    try pushSpv(alloc, &words, 56, &.{});

    return finalizeSpv(alloc, &words);
}

/// W5 Conformance Shader 1 & 2:
/// Tests 16-byte-aligned `WorkgroupShared` `uvec4[64]` boundary alignment AND `OpControlBarrier`
/// workgroup memory visibility across partner (`lid ^ 1`) and mirror (`63 - lid`) lanes.
pub fn emitW5SharedBarrierSpirv(alloc: std.mem.Allocator) ![]u8 {
    var words: std.ArrayListUnmanaged(u32) = .empty;
    errdefer words.deinit(alloc);

    const ID_FN: u32 = 1;
    const ID_VOID: u32 = 2;
    const ID_FN_TY: u32 = 3;
    const ID_U32: u32 = 4;
    const ID_I32: u32 = 5;
    const ID_V3U32: u32 = 6;
    const ID_V4U32: u32 = 7;
    const ID_PTR_IN_V3U32: u32 = 8;
    const ID_PTR_IN_U32: u32 = 9;
    const ID_ARR_U32: u32 = 10;
    const ID_SB_STRUCT: u32 = 11;
    const ID_PTR_SB_STRUCT: u32 = 12;
    const ID_PTR_SB_U32: u32 = 13;
    const ID_C64_U32: u32 = 14;
    const ID_ARR_WG_V4: u32 = 15;
    const ID_PTR_WG_ARR: u32 = 16;
    const ID_PTR_WG_V4: u32 = 17;
    const ID_C0_U32: u32 = 18;
    const ID_C1_U32: u32 = 19;
    const ID_C3_U32: u32 = 20;
    const ID_C63_U32: u32 = 21;
    const ID_C0_I32: u32 = 22;
    const ID_C_SCOPE_WG: u32 = 23;
    const ID_C_SEM_WG: u32 = 24;
    const ID_GL_GID: u32 = 25;
    const ID_GL_LID: u32 = 26;
    const ID_VAR_IN: u32 = 27;
    const ID_VAR_OUT: u32 = 28;
    const ID_VAR_WG: u32 = 29;
    const ID_ENTRY: u32 = 30;
    const ID_GID_PTR: u32 = 31;
    const ID_GID: u32 = 32;
    const ID_LID: u32 = 33;
    const ID_P_IN: u32 = 34;
    const ID_V_IN: u32 = 35;
    const ID_LID_MUL3: u32 = 36;
    const ID_LANE2: u32 = 37;
    const ID_LANE3: u32 = 38;
    const ID_VEC_VAL: u32 = 39;
    const ID_P_WG_ME: u32 = 40;
    const ID_PARTNER: u32 = 41;
    const ID_MIRROR: u32 = 42;
    const ID_P_WG_PARTNER: u32 = 43;
    const ID_P_WG_MIRROR: u32 = 44;
    const ID_V_PARTNER: u32 = 45;
    const ID_V_MIRROR: u32 = 46;
    const ID_A: u32 = 47;
    const ID_B: u32 = 48;
    const ID_C: u32 = 49;
    const ID_D: u32 = 50;
    const ID_SUM1: u32 = 51;
    const ID_SUM2: u32 = 52;
    const ID_SUM3: u32 = 53;
    const ID_P_OUT: u32 = 54;
    const BOUND: u32 = 55;

    try words.appendSlice(alloc, &.{ 0x07230203, 0x00010300, 0, BOUND, 0 });
    try pushSpv(alloc, &words, 17, &.{1});
    try pushSpv(alloc, &words, 14, &.{ 0, 1 });
    try pushSpv(alloc, &words, 15, &.{ 5, ID_FN, 0x6e69616d, 0, ID_GL_GID, ID_GL_LID });
    try pushSpv(alloc, &words, 16, &.{ ID_FN, 17, 64, 1, 1 });

    try pushSpv(alloc, &words, 71, &.{ ID_GL_GID, 11, 28 }); // BuiltIn GlobalInvocationId
    try pushSpv(alloc, &words, 71, &.{ ID_GL_LID, 11, 29 }); // BuiltIn LocalInvocationIndex
    try pushSpv(alloc, &words, 71, &.{ ID_ARR_U32, 6, 4 }); // ArrayStride 4
    try pushSpv(alloc, &words, 71, &.{ ID_SB_STRUCT, 2 }); // Block
    try pushSpv(alloc, &words, 72, &.{ ID_SB_STRUCT, 0, 35, 0 }); // Offset 0
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_IN, 34, 0 });
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_IN, 33, 0 });
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_IN, 24 }); // NonWritable
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_OUT, 34, 0 });
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_OUT, 33, 1 });

    try pushSpv(alloc, &words, 19, &.{ID_VOID});
    try pushSpv(alloc, &words, 33, &.{ ID_FN_TY, ID_VOID });
    try pushSpv(alloc, &words, 21, &.{ ID_U32, 32, 0 });
    try pushSpv(alloc, &words, 21, &.{ ID_I32, 32, 1 });
    try pushSpv(alloc, &words, 23, &.{ ID_V3U32, ID_U32, 3 });
    try pushSpv(alloc, &words, 23, &.{ ID_V4U32, ID_U32, 4 });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_IN_V3U32, 1, ID_V3U32 });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_IN_U32, 1, ID_U32 });
    try pushSpv(alloc, &words, 29, &.{ ID_ARR_U32, ID_U32 });
    try pushSpv(alloc, &words, 30, &.{ ID_SB_STRUCT, ID_ARR_U32 });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_SB_STRUCT, 12, ID_SB_STRUCT });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_SB_U32, 12, ID_U32 });
    try pushSpv(alloc, &words, 43, &.{ ID_U32, ID_C64_U32, 64 });
    try pushSpv(alloc, &words, 28, &.{ ID_ARR_WG_V4, ID_V4U32, ID_C64_U32 });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_WG_ARR, 4, ID_ARR_WG_V4 }); // Workgroup = 4
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_WG_V4, 4, ID_V4U32 });
    try pushSpv(alloc, &words, 43, &.{ ID_U32, ID_C0_U32, 0 });
    try pushSpv(alloc, &words, 43, &.{ ID_U32, ID_C1_U32, 1 });
    try pushSpv(alloc, &words, 43, &.{ ID_U32, ID_C3_U32, 3 });
    try pushSpv(alloc, &words, 43, &.{ ID_U32, ID_C63_U32, 63 });
    try pushSpv(alloc, &words, 43, &.{ ID_I32, ID_C0_I32, 0 });
    try pushSpv(alloc, &words, 43, &.{ ID_U32, ID_C_SCOPE_WG, 2 }); // Scope::Workgroup
    try pushSpv(alloc, &words, 43, &.{ ID_U32, ID_C_SEM_WG, 0x108 }); // AcquireRelease | WorkgroupMemory

    try pushSpv(alloc, &words, 59, &.{ ID_PTR_IN_V3U32, ID_GL_GID, 1 });
    try pushSpv(alloc, &words, 59, &.{ ID_PTR_IN_U32, ID_GL_LID, 1 });
    try pushSpv(alloc, &words, 59, &.{ ID_PTR_SB_STRUCT, ID_VAR_IN, 12 });
    try pushSpv(alloc, &words, 59, &.{ ID_PTR_SB_STRUCT, ID_VAR_OUT, 12 });
    try pushSpv(alloc, &words, 59, &.{ ID_PTR_WG_ARR, ID_VAR_WG, 4 });

    try pushSpv(alloc, &words, 54, &.{ ID_VOID, ID_FN, 0, ID_FN_TY });
    try pushSpv(alloc, &words, 248, &.{ID_ENTRY});
    try pushSpv(alloc, &words, 65, &.{ ID_PTR_IN_U32, ID_GID_PTR, ID_GL_GID, ID_C0_U32 });
    try pushSpv(alloc, &words, 61, &.{ ID_U32, ID_GID, ID_GID_PTR });
    try pushSpv(alloc, &words, 61, &.{ ID_U32, ID_LID, ID_GL_LID });
    try pushSpv(alloc, &words, 65, &.{ ID_PTR_SB_U32, ID_P_IN, ID_VAR_IN, ID_C0_I32, ID_GID });
    try pushSpv(alloc, &words, 61, &.{ ID_U32, ID_V_IN, ID_P_IN });
    try pushSpv(alloc, &words, 132, &.{ ID_U32, ID_LID_MUL3, ID_LID, ID_C3_U32 });
    try pushSpv(alloc, &words, 128, &.{ ID_U32, ID_LANE2, ID_LID_MUL3, ID_C1_U32 });
    try pushSpv(alloc, &words, 198, &.{ ID_U32, ID_LANE3, ID_LID, ID_C63_U32 });
    try pushSpv(alloc, &words, 80, &.{ ID_V4U32, ID_VEC_VAL, ID_V_IN, ID_LID, ID_LANE2, ID_LANE3 });
    try pushSpv(alloc, &words, 65, &.{ ID_PTR_WG_V4, ID_P_WG_ME, ID_VAR_WG, ID_LID });
    try pushSpv(alloc, &words, 62, &.{ ID_P_WG_ME, ID_VEC_VAL });
    // OpControlBarrier(Workgroup, Workgroup, AcquireRelease | WorkgroupMemory)
    try pushSpv(alloc, &words, 224, &.{ ID_C_SCOPE_WG, ID_C_SCOPE_WG, ID_C_SEM_WG });

    try pushSpv(alloc, &words, 198, &.{ ID_U32, ID_PARTNER, ID_LID, ID_C1_U32 });
    try pushSpv(alloc, &words, 130, &.{ ID_U32, ID_MIRROR, ID_C63_U32, ID_LID });
    try pushSpv(alloc, &words, 65, &.{ ID_PTR_WG_V4, ID_P_WG_PARTNER, ID_VAR_WG, ID_PARTNER });
    try pushSpv(alloc, &words, 65, &.{ ID_PTR_WG_V4, ID_P_WG_MIRROR, ID_VAR_WG, ID_MIRROR });
    try pushSpv(alloc, &words, 61, &.{ ID_V4U32, ID_V_PARTNER, ID_P_WG_PARTNER });
    try pushSpv(alloc, &words, 61, &.{ ID_V4U32, ID_V_MIRROR, ID_P_WG_MIRROR });
    try pushSpv(alloc, &words, 81, &.{ ID_U32, ID_A, ID_V_PARTNER, 0 });
    try pushSpv(alloc, &words, 81, &.{ ID_U32, ID_B, ID_V_MIRROR, 1 });
    try pushSpv(alloc, &words, 81, &.{ ID_U32, ID_C, ID_V_PARTNER, 2 });
    try pushSpv(alloc, &words, 81, &.{ ID_U32, ID_D, ID_V_MIRROR, 3 });
    try pushSpv(alloc, &words, 128, &.{ ID_U32, ID_SUM1, ID_A, ID_B });
    try pushSpv(alloc, &words, 128, &.{ ID_U32, ID_SUM2, ID_SUM1, ID_C });
    try pushSpv(alloc, &words, 128, &.{ ID_U32, ID_SUM3, ID_SUM2, ID_D });
    try pushSpv(alloc, &words, 65, &.{ ID_PTR_SB_U32, ID_P_OUT, ID_VAR_OUT, ID_C0_I32, ID_GID });
    try pushSpv(alloc, &words, 62, &.{ ID_P_OUT, ID_SUM3 });
    try pushSpv(alloc, &words, 253, &.{});
    try pushSpv(alloc, &words, 56, &.{});

    return finalizeSpv(alloc, &words);
}

/// W5 Conformance Shader 3:
/// `OpAtomicIAdd` concurrent reduction across multiple workgroups into `out[0]` (sum) & `out[1]` (count).
pub fn emitW5AtomicAddSpirv(alloc: std.mem.Allocator, elem_count: u32, wg_x: u32) ![]u8 {
    var words: std.ArrayListUnmanaged(u32) = .empty;
    errdefer words.deinit(alloc);

    const ID_FN: u32 = 1;
    const ID_VOID: u32 = 2;
    const ID_FN_TY: u32 = 3;
    const ID_U32: u32 = 4;
    const ID_I32: u32 = 5;
    const ID_BOOL: u32 = 6;
    const ID_V3U32: u32 = 7;
    const ID_PTR_IN_V3U32: u32 = 8;
    const ID_PTR_IN_U32: u32 = 9;
    const ID_ARR_U32: u32 = 10;
    const ID_SB_STRUCT: u32 = 11;
    const ID_PTR_SB_STRUCT: u32 = 12;
    const ID_PTR_SB_U32: u32 = 13;
    const ID_C0_U32: u32 = 14;
    const ID_C1_U32: u32 = 15;
    const ID_C0_I32: u32 = 16;
    const ID_C1_I32: u32 = 17;
    const ID_C_COUNT: u32 = 18;
    const ID_C_SCOPE_DEV: u32 = 19;
    const ID_C_SEM_NONE: u32 = 20;
    const ID_GL_GID: u32 = 21;
    const ID_VAR_IN: u32 = 22;
    const ID_VAR_OUT: u32 = 23;
    const ID_ENTRY: u32 = 24;
    const ID_GID_PTR: u32 = 25;
    const ID_GID: u32 = 26;
    const ID_IN_BOUNDS: u32 = 27;
    const ID_BODY: u32 = 28;
    const ID_MERGE: u32 = 29;
    const ID_P_IN: u32 = 30;
    const ID_V_IN: u32 = 31;
    const ID_P_SUM: u32 = 32;
    const ID_P_CNT: u32 = 33;
    const ID_OLD0: u32 = 34;
    const ID_OLD1: u32 = 35;
    const BOUND: u32 = 36;

    try words.appendSlice(alloc, &.{ 0x07230203, 0x00010300, 0, BOUND, 0 });
    try pushSpv(alloc, &words, 17, &.{1});
    try pushSpv(alloc, &words, 14, &.{ 0, 1 });
    try pushSpv(alloc, &words, 15, &.{ 5, ID_FN, 0x6e69616d, 0, ID_GL_GID });
    try pushSpv(alloc, &words, 16, &.{ ID_FN, 17, wg_x, 1, 1 });

    try pushSpv(alloc, &words, 71, &.{ ID_GL_GID, 11, 28 });
    try pushSpv(alloc, &words, 71, &.{ ID_ARR_U32, 6, 4 });
    try pushSpv(alloc, &words, 71, &.{ ID_SB_STRUCT, 2 });
    try pushSpv(alloc, &words, 72, &.{ ID_SB_STRUCT, 0, 35, 0 });
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_IN, 34, 0 });
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_IN, 33, 0 });
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_IN, 24 }); // NonWritable
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_OUT, 34, 0 });
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_OUT, 33, 1 });

    try pushSpv(alloc, &words, 19, &.{ID_VOID});
    try pushSpv(alloc, &words, 33, &.{ ID_FN_TY, ID_VOID });
    try pushSpv(alloc, &words, 21, &.{ ID_U32, 32, 0 });
    try pushSpv(alloc, &words, 21, &.{ ID_I32, 32, 1 });
    try pushSpv(alloc, &words, 20, &.{ID_BOOL});
    try pushSpv(alloc, &words, 23, &.{ ID_V3U32, ID_U32, 3 });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_IN_V3U32, 1, ID_V3U32 });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_IN_U32, 1, ID_U32 });
    try pushSpv(alloc, &words, 29, &.{ ID_ARR_U32, ID_U32 });
    try pushSpv(alloc, &words, 30, &.{ ID_SB_STRUCT, ID_ARR_U32 });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_SB_STRUCT, 12, ID_SB_STRUCT });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_SB_U32, 12, ID_U32 });
    try pushSpv(alloc, &words, 43, &.{ ID_U32, ID_C0_U32, 0 });
    try pushSpv(alloc, &words, 43, &.{ ID_U32, ID_C1_U32, 1 });
    try pushSpv(alloc, &words, 43, &.{ ID_I32, ID_C0_I32, 0 });
    try pushSpv(alloc, &words, 43, &.{ ID_I32, ID_C1_I32, 1 });
    try pushSpv(alloc, &words, 43, &.{ ID_U32, ID_C_COUNT, elem_count });
    try pushSpv(alloc, &words, 43, &.{ ID_U32, ID_C_SCOPE_DEV, 1 }); // Scope::Device
    try pushSpv(alloc, &words, 43, &.{ ID_U32, ID_C_SEM_NONE, 0 });

    try pushSpv(alloc, &words, 59, &.{ ID_PTR_IN_V3U32, ID_GL_GID, 1 });
    try pushSpv(alloc, &words, 59, &.{ ID_PTR_SB_STRUCT, ID_VAR_IN, 12 });
    try pushSpv(alloc, &words, 59, &.{ ID_PTR_SB_STRUCT, ID_VAR_OUT, 12 });

    try pushSpv(alloc, &words, 54, &.{ ID_VOID, ID_FN, 0, ID_FN_TY });
    try pushSpv(alloc, &words, 248, &.{ID_ENTRY});
    try pushSpv(alloc, &words, 65, &.{ ID_PTR_IN_U32, ID_GID_PTR, ID_GL_GID, ID_C0_U32 });
    try pushSpv(alloc, &words, 61, &.{ ID_U32, ID_GID, ID_GID_PTR });
    try pushSpv(alloc, &words, 176, &.{ ID_BOOL, ID_IN_BOUNDS, ID_GID, ID_C_COUNT });
    try pushSpv(alloc, &words, 247, &.{ ID_MERGE, 0 });
    try pushSpv(alloc, &words, 250, &.{ ID_IN_BOUNDS, ID_BODY, ID_MERGE });

    try pushSpv(alloc, &words, 248, &.{ID_BODY});
    try pushSpv(alloc, &words, 65, &.{ ID_PTR_SB_U32, ID_P_IN, ID_VAR_IN, ID_C0_I32, ID_GID });
    try pushSpv(alloc, &words, 61, &.{ ID_U32, ID_V_IN, ID_P_IN });
    try pushSpv(alloc, &words, 65, &.{ ID_PTR_SB_U32, ID_P_SUM, ID_VAR_OUT, ID_C0_I32, ID_C0_I32 });
    try pushSpv(alloc, &words, 65, &.{ ID_PTR_SB_U32, ID_P_CNT, ID_VAR_OUT, ID_C0_I32, ID_C1_I32 });
    try pushSpv(alloc, &words, 234, &.{ ID_U32, ID_OLD0, ID_P_SUM, ID_C_SCOPE_DEV, ID_C_SEM_NONE, ID_V_IN });
    try pushSpv(alloc, &words, 234, &.{ ID_U32, ID_OLD1, ID_P_CNT, ID_C_SCOPE_DEV, ID_C_SEM_NONE, ID_C1_U32 });
    try pushSpv(alloc, &words, 249, &.{ID_MERGE});

    try pushSpv(alloc, &words, 248, &.{ID_MERGE});
    try pushSpv(alloc, &words, 253, &.{});
    try pushSpv(alloc, &words, 56, &.{});

    return finalizeSpv(alloc, &words);
}

// ============================================================================
// Part A: Hermetic Mock Vulkan 1.3 Dispatch Table (Verifies ALL Ownership Invariants)
// ============================================================================

const MockVkState = struct {
    api_version: u32 = vk.VK_API_VERSION_1_3,
    queue_flags: u32 = vk.VK_QUEUE_COMPUTE_BIT,
    queue_family_count: u32 = 2,
    hide_gdpa: bool = false,
    hide_cmd_dispatch: bool = false,
    hide_lifecycle_procs: bool = false,

    // Forbidden call counters (MUST stay 0 in borrowed mode!)
    create_instance_calls: u32 = 0,
    destroy_instance_calls: u32 = 0,
    enum_phys_calls: u32 = 0,
    create_device_calls: u32 = 0,
    destroy_device_calls: u32 = 0,
    get_device_queue_calls: u32 = 0,
    create_buffer_calls: u32 = 0,
    destroy_buffer_calls: u32 = 0,
    alloc_mem_calls: u32 = 0,
    free_mem_calls: u32 = 0,

    // Allowed auxiliary & compute call counters
    create_dsl_calls: u32 = 0,
    destroy_dsl_calls: u32 = 0,
    create_dp_calls: u32 = 0,
    destroy_dp_calls: u32 = 0,
    alloc_dset_calls: u32 = 0,
    free_dset_calls: u32 = 0,
    update_dset_calls: u32 = 0,
    create_pl_calls: u32 = 0,
    destroy_pl_calls: u32 = 0,
    create_shader_calls: u32 = 0,
    destroy_shader_calls: u32 = 0,
    create_cache_calls: u32 = 0,
    destroy_cache_calls: u32 = 0,
    create_pipe_calls: u32 = 0,
    destroy_pipe_calls: u32 = 0,
    create_cp_calls: u32 = 0,
    destroy_cp_calls: u32 = 0,
    alloc_cmd_calls: u32 = 0,
    free_cmd_calls: u32 = 0,
    begin_cmd_calls: u32 = 0,
    end_cmd_calls: u32 = 0,
    cmd_bind_pipe_calls: u32 = 0,
    cmd_bind_dset_calls: u32 = 0,
    cmd_push_const_calls: u32 = 0,
    cmd_dispatch_calls: u32 = 0,
    create_fence_calls: u32 = 0,
    destroy_fence_calls: u32 = 0,
    queue_submit_calls: u32 = 0,
    wait_fences_calls: u32 = 0,
    device_wait_idle_calls: u32 = 0,

    // Recorded command inspection
    last_cmd_buf: vk.VkCommandBuffer = null,
    last_bound_pipeline: vk.VkPipeline = 0,
    last_dispatch_groups: [3]u32 = .{ 0, 0, 0 },
    last_push_bytes: u32 = 0,
    last_writes_count: u32 = 0,
    last_written_bufs: [8]vk.VkDescriptorBufferInfo = [_]vk.VkDescriptorBufferInfo{.{ .buffer = 0, .offset = 0, .range = 0 }} ** 8,
    last_barrier_count: u32 = 0,
    last_barriers: [8]vk.VkBufferMemoryBarrier = std.mem.zeroes([8]vk.VkBufferMemoryBarrier),
    wait_fences_result: vk.VkResult = vk.VK_SUCCESS,

    // Queue lock tracking
    lock_depth: i32 = 0,
    lock_calls: u32 = 0,
    unlock_calls: u32 = 0,
    submit_held_lock: bool = false,
    wait_held_lock: bool = false,

    next_handle: u64 = 0x100,

    fn allocHandle(self: *MockVkState) u64 {
        const h = self.next_handle;
        self.next_handle += 1;
        return h;
    }

    fn reset(self: *MockVkState) void {
        self.* = .{};
    }
};

var g_mock: MockVkState = .{};

fn mockLockQueue(ctx: ?*anyopaque) callconv(.c) void {
    const st: *MockVkState = @ptrCast(@alignCast(ctx.?));
    st.lock_depth += 1;
    st.lock_calls += 1;
}

fn mockUnlockQueue(ctx: ?*anyopaque) callconv(.c) void {
    const st: *MockVkState = @ptrCast(@alignCast(ctx.?));
    st.lock_depth -= 1;
    st.unlock_calls += 1;
}

fn mockCreateInstance(_: *const vk.VkInstanceCreateInfo, _: ?*const anyopaque, _: *vk.VkInstance) callconv(vk.VK_CC) vk.VkResult {
    g_mock.create_instance_calls += 1;
    return vk.VK_SUCCESS;
}
fn mockDestroyInstance(_: vk.VkInstance, _: ?*const anyopaque) callconv(vk.VK_CC) void {
    g_mock.destroy_instance_calls += 1;
}
fn mockEnumPhys(_: vk.VkInstance, _: *u32, _: ?[*]vk.VkPhysicalDevice) callconv(vk.VK_CC) vk.VkResult {
    g_mock.enum_phys_calls += 1;
    return vk.VK_SUCCESS;
}
fn mockCreateDevice(_: vk.VkPhysicalDevice, _: *const vk.VkDeviceCreateInfo, _: ?*const anyopaque, _: *vk.VkDevice) callconv(vk.VK_CC) vk.VkResult {
    g_mock.create_device_calls += 1;
    return vk.VK_SUCCESS;
}
fn mockDestroyDevice(_: vk.VkDevice, _: ?*const anyopaque) callconv(vk.VK_CC) void {
    g_mock.destroy_device_calls += 1;
}
fn mockGetDeviceQueue(_: vk.VkDevice, _: u32, _: u32, _: *vk.VkQueue) callconv(vk.VK_CC) void {
    g_mock.get_device_queue_calls += 1;
}
fn mockGetPhysProps(_: vk.VkPhysicalDevice, props: *vk.VkPhysicalDeviceProperties) callconv(vk.VK_CC) void {
    @memset(std.mem.asBytes(props), 0);
    props.apiVersion = g_mock.api_version;
    props.driverVersion = 42;
    props.vendorID = 0x10DE;
    props.deviceID = 0x2684;
    props.deviceType = vk.VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU;
    const name = "Mock External Vulkan 1.3 GPU";
    @memcpy(props.deviceName[0..name.len], name);
}
fn mockGetPhysFeats(_: vk.VkPhysicalDevice, feats: *vk.VkPhysicalDeviceFeatures) callconv(vk.VK_CC) void {
    @memset(std.mem.asBytes(feats), 0);
    feats.features[36] = 1;
}
fn mockGetPhysMem(_: vk.VkPhysicalDevice, mem: *vk.VkPhysicalDeviceMemoryProperties) callconv(vk.VK_CC) void {
    @memset(std.mem.asBytes(mem), 0);
    mem.memoryTypeCount = 1;
    mem.memoryTypes[0] = .{
        .propertyFlags = vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
        .heapIndex = 0,
    };
}
fn mockGetPhysQf(_: vk.VkPhysicalDevice, count: *u32, qfs: ?[*]vk.VkQueueFamilyProperties) callconv(vk.VK_CC) void {
    if (qfs == null) {
        count.* = g_mock.queue_family_count;
        return;
    }
    const n = @min(count.*, g_mock.queue_family_count);
    count.* = n;
    for (0..n) |i| {
        qfs.?[i] = .{
            .queueFlags = if (i == 0) g_mock.queue_flags else 0,
            .queueCount = 1,
            .timestampValidBits = 64,
            .minImageTransferGranularity = .{ 1, 1, 1 },
        };
    }
}
fn mockCreateBuffer(_: vk.VkDevice, _: *const vk.VkBufferCreateInfo, _: ?*const anyopaque, out: *vk.VkBuffer) callconv(vk.VK_CC) vk.VkResult {
    g_mock.create_buffer_calls += 1;
    out.* = g_mock.allocHandle();
    return vk.VK_SUCCESS;
}
fn mockDestroyBuffer(_: vk.VkDevice, _: vk.VkBuffer, _: ?*const anyopaque) callconv(vk.VK_CC) void {
    g_mock.destroy_buffer_calls += 1;
}
fn mockGetBufMemReq(_: vk.VkDevice, _: vk.VkBuffer, req: *vk.VkMemoryRequirements) callconv(vk.VK_CC) void {
    req.* = .{ .size = 256, .alignment = 16, .memoryTypeBits = 1 };
}
fn mockAllocMem(_: vk.VkDevice, _: *const vk.VkMemoryAllocateInfo, _: ?*const anyopaque, out: *vk.VkDeviceMemory) callconv(vk.VK_CC) vk.VkResult {
    g_mock.alloc_mem_calls += 1;
    out.* = g_mock.allocHandle();
    return vk.VK_SUCCESS;
}
fn mockFreeMem(_: vk.VkDevice, _: vk.VkDeviceMemory, _: ?*const anyopaque) callconv(vk.VK_CC) void {
    g_mock.free_mem_calls += 1;
}
fn mockBindBufMem(_: vk.VkDevice, _: vk.VkBuffer, _: vk.VkDeviceMemory, _: vk.VkDeviceSize) callconv(vk.VK_CC) vk.VkResult {
    return vk.VK_SUCCESS;
}
fn mockMapMem(_: vk.VkDevice, _: vk.VkDeviceMemory, _: vk.VkDeviceSize, _: vk.VkDeviceSize, _: vk.VkFlags, _: *?*anyopaque) callconv(vk.VK_CC) vk.VkResult {
    return vk.VK_SUCCESS;
}
fn mockUnmapMem(_: vk.VkDevice, _: vk.VkDeviceMemory) callconv(vk.VK_CC) void {}
fn mockCreateDsl(_: vk.VkDevice, _: *const vk.VkDescriptorSetLayoutCreateInfo, _: ?*const anyopaque, out: *vk.VkDescriptorSetLayout) callconv(vk.VK_CC) vk.VkResult {
    g_mock.create_dsl_calls += 1;
    out.* = g_mock.allocHandle();
    return vk.VK_SUCCESS;
}
fn mockDestroyDsl(_: vk.VkDevice, _: vk.VkDescriptorSetLayout, _: ?*const anyopaque) callconv(vk.VK_CC) void {
    g_mock.destroy_dsl_calls += 1;
}
fn mockCreateDp(_: vk.VkDevice, _: *const vk.VkDescriptorPoolCreateInfo, _: ?*const anyopaque, out: *vk.VkDescriptorPool) callconv(vk.VK_CC) vk.VkResult {
    g_mock.create_dp_calls += 1;
    out.* = g_mock.allocHandle();
    return vk.VK_SUCCESS;
}
fn mockDestroyDp(_: vk.VkDevice, _: vk.VkDescriptorPool, _: ?*const anyopaque) callconv(vk.VK_CC) void {
    g_mock.destroy_dp_calls += 1;
}
fn mockAllocDsets(_: vk.VkDevice, _: *const vk.VkDescriptorSetAllocateInfo, out: *vk.VkDescriptorSet) callconv(vk.VK_CC) vk.VkResult {
    g_mock.alloc_dset_calls += 1;
    out.* = g_mock.allocHandle();
    return vk.VK_SUCCESS;
}
fn mockFreeDsets(_: vk.VkDevice, _: vk.VkDescriptorPool, _: u32, _: *const vk.VkDescriptorSet) callconv(vk.VK_CC) vk.VkResult {
    g_mock.free_dset_calls += 1;
    return vk.VK_SUCCESS;
}
fn mockUpdateDsets(_: vk.VkDevice, count: u32, writes: [*]const vk.VkWriteDescriptorSet, _: u32, _: ?*const anyopaque) callconv(vk.VK_CC) void {
    g_mock.update_dset_calls += 1;
    g_mock.last_writes_count = count;
    const n = @min(count, g_mock.last_written_bufs.len);
    for (0..n) |i| {
        g_mock.last_written_bufs[i] = writes[i].pBufferInfo.*;
    }
}
fn mockCreatePl(_: vk.VkDevice, _: *const vk.VkPipelineLayoutCreateInfo, _: ?*const anyopaque, out: *vk.VkPipelineLayout) callconv(vk.VK_CC) vk.VkResult {
    g_mock.create_pl_calls += 1;
    out.* = g_mock.allocHandle();
    return vk.VK_SUCCESS;
}
fn mockDestroyPl(_: vk.VkDevice, _: vk.VkPipelineLayout, _: ?*const anyopaque) callconv(vk.VK_CC) void {
    g_mock.destroy_pl_calls += 1;
}
fn mockCreateShader(_: vk.VkDevice, _: *const vk.VkShaderModuleCreateInfo, _: ?*const anyopaque, out: *vk.VkShaderModule) callconv(vk.VK_CC) vk.VkResult {
    g_mock.create_shader_calls += 1;
    out.* = g_mock.allocHandle();
    return vk.VK_SUCCESS;
}
fn mockDestroyShader(_: vk.VkDevice, _: vk.VkShaderModule, _: ?*const anyopaque) callconv(vk.VK_CC) void {
    g_mock.destroy_shader_calls += 1;
}
fn mockCreateCache(_: vk.VkDevice, _: *const vk.VkPipelineCacheCreateInfo, _: ?*const anyopaque, out: *vk.VkPipelineCache) callconv(vk.VK_CC) vk.VkResult {
    g_mock.create_cache_calls += 1;
    out.* = g_mock.allocHandle();
    return vk.VK_SUCCESS;
}
fn mockDestroyCache(_: vk.VkDevice, _: vk.VkPipelineCache, _: ?*const anyopaque) callconv(vk.VK_CC) void {
    g_mock.destroy_cache_calls += 1;
}
fn mockGetCacheData(_: vk.VkDevice, _: vk.VkPipelineCache, sz: *usize, _: ?*anyopaque) callconv(vk.VK_CC) vk.VkResult {
    sz.* = 0;
    return vk.VK_SUCCESS;
}
fn mockCreatePipes(_: vk.VkDevice, _: vk.VkPipelineCache, _: u32, _: *const vk.VkComputePipelineCreateInfo, _: ?*const anyopaque, out: *vk.VkPipeline) callconv(vk.VK_CC) vk.VkResult {
    g_mock.create_pipe_calls += 1;
    out.* = g_mock.allocHandle();
    return vk.VK_SUCCESS;
}
fn mockDestroyPipe(_: vk.VkDevice, _: vk.VkPipeline, _: ?*const anyopaque) callconv(vk.VK_CC) void {
    g_mock.destroy_pipe_calls += 1;
}
fn mockCreateCp(_: vk.VkDevice, _: *const vk.VkCommandPoolCreateInfo, _: ?*const anyopaque, out: *vk.VkCommandPool) callconv(vk.VK_CC) vk.VkResult {
    g_mock.create_cp_calls += 1;
    out.* = g_mock.allocHandle();
    return vk.VK_SUCCESS;
}
fn mockDestroyCp(_: vk.VkDevice, _: vk.VkCommandPool, _: ?*const anyopaque) callconv(vk.VK_CC) void {
    g_mock.destroy_cp_calls += 1;
}
fn mockAllocCmds(_: vk.VkDevice, _: *const vk.VkCommandBufferAllocateInfo, out: *vk.VkCommandBuffer) callconv(vk.VK_CC) vk.VkResult {
    g_mock.alloc_cmd_calls += 1;
    out.* = @ptrFromInt(0xCAFE_0000 + g_mock.allocHandle());
    return vk.VK_SUCCESS;
}
fn mockFreeCmds(_: vk.VkDevice, _: vk.VkCommandPool, _: u32, _: *const vk.VkCommandBuffer) callconv(vk.VK_CC) void {
    g_mock.free_cmd_calls += 1;
}
fn mockBeginCmd(_: vk.VkCommandBuffer, _: *const vk.VkCommandBufferBeginInfo) callconv(vk.VK_CC) vk.VkResult {
    g_mock.begin_cmd_calls += 1;
    return vk.VK_SUCCESS;
}
fn mockEndCmd(_: vk.VkCommandBuffer) callconv(vk.VK_CC) vk.VkResult {
    g_mock.end_cmd_calls += 1;
    return vk.VK_SUCCESS;
}
fn mockCmdBindPipe(cmd: vk.VkCommandBuffer, _: u32, pipe: vk.VkPipeline) callconv(vk.VK_CC) void {
    g_mock.cmd_bind_pipe_calls += 1;
    g_mock.last_cmd_buf = cmd;
    g_mock.last_bound_pipeline = pipe;
}
fn mockCmdBindDsets(cmd: vk.VkCommandBuffer, _: u32, _: vk.VkPipelineLayout, _: u32, _: u32, _: *const vk.VkDescriptorSet, _: u32, _: ?*const u32) callconv(vk.VK_CC) void {
    g_mock.cmd_bind_dset_calls += 1;
    g_mock.last_cmd_buf = cmd;
}
fn mockCmdPushConst(_: vk.VkCommandBuffer, _: vk.VkPipelineLayout, _: vk.VkFlags, _: u32, size: u32, _: *const anyopaque) callconv(vk.VK_CC) void {
    g_mock.cmd_push_const_calls += 1;
    g_mock.last_push_bytes = size;
}
fn mockCmdCopyBuf(_: vk.VkCommandBuffer, _: vk.VkBuffer, _: vk.VkBuffer, _: u32, _: *const vk.VkBufferCopy) callconv(vk.VK_CC) void {}
fn mockCmdBarrier(_: vk.VkCommandBuffer, _: vk.VkFlags, _: vk.VkFlags, _: vk.VkFlags, _: u32, _: ?*const anyopaque, bcount: u32, barriers: ?[*]const vk.VkBufferMemoryBarrier, _: u32, _: ?*const anyopaque) callconv(vk.VK_CC) void {
    g_mock.last_barrier_count = bcount;
    if (barriers) |bs| {
        const n = @min(bcount, g_mock.last_barriers.len);
        for (0..n) |i| g_mock.last_barriers[i] = bs[i];
    }
}
fn mockCmdDispatch(cmd: vk.VkCommandBuffer, gx: u32, gy: u32, gz: u32) callconv(vk.VK_CC) void {
    g_mock.cmd_dispatch_calls += 1;
    g_mock.last_cmd_buf = cmd;
    g_mock.last_dispatch_groups = .{ gx, gy, gz };
}
fn mockCreateFence(_: vk.VkDevice, _: *const vk.VkFenceCreateInfo, _: ?*const anyopaque, out: *vk.VkFence) callconv(vk.VK_CC) vk.VkResult {
    g_mock.create_fence_calls += 1;
    out.* = g_mock.allocHandle();
    return vk.VK_SUCCESS;
}
fn mockDestroyFence(_: vk.VkDevice, _: vk.VkFence, _: ?*const anyopaque) callconv(vk.VK_CC) void {
    g_mock.destroy_fence_calls += 1;
}
fn mockQueueSubmit(_: vk.VkQueue, _: u32, _: *const vk.VkSubmitInfo, _: vk.VkFence) callconv(vk.VK_CC) vk.VkResult {
    g_mock.queue_submit_calls += 1;
    g_mock.submit_held_lock = (g_mock.lock_depth == 1);
    return vk.VK_SUCCESS;
}
fn mockWaitFences(_: vk.VkDevice, _: u32, _: *const vk.VkFence, _: vk.VkBool32, _: u64) callconv(vk.VK_CC) vk.VkResult {
    g_mock.wait_fences_calls += 1;
    g_mock.wait_held_lock = (g_mock.lock_depth != 0);
    return g_mock.wait_fences_result;
}
fn mockDeviceWaitIdle(_: vk.VkDevice) callconv(vk.VK_CC) vk.VkResult {
    g_mock.device_wait_idle_calls += 1;
    return vk.VK_SUCCESS;
}

fn mockGetDeviceProcAddr(_: vk.VkDevice, name_z: [*:0]const u8) callconv(vk.VK_CC) ?vk.FARPROC {
    const name = std.mem.span(name_z);
    if (g_mock.hide_cmd_dispatch and std.mem.eql(u8, name, "vkCmdDispatch")) return null;
    if (!g_mock.hide_lifecycle_procs) {
        if (std.mem.eql(u8, name, "vkDestroyDevice")) return @ptrCast(&mockDestroyDevice);
        if (std.mem.eql(u8, name, "vkGetDeviceQueue")) return @ptrCast(&mockGetDeviceQueue);
    }
    if (std.mem.eql(u8, name, "vkCreateBuffer")) return @ptrCast(&mockCreateBuffer);
    if (std.mem.eql(u8, name, "vkDestroyBuffer")) return @ptrCast(&mockDestroyBuffer);
    if (std.mem.eql(u8, name, "vkGetBufferMemoryRequirements")) return @ptrCast(&mockGetBufMemReq);
    if (std.mem.eql(u8, name, "vkAllocateMemory")) return @ptrCast(&mockAllocMem);
    if (std.mem.eql(u8, name, "vkFreeMemory")) return @ptrCast(&mockFreeMem);
    if (std.mem.eql(u8, name, "vkBindBufferMemory")) return @ptrCast(&mockBindBufMem);
    if (std.mem.eql(u8, name, "vkMapMemory")) return @ptrCast(&mockMapMem);
    if (std.mem.eql(u8, name, "vkUnmapMemory")) return @ptrCast(&mockUnmapMem);
    if (std.mem.eql(u8, name, "vkCreateDescriptorSetLayout")) return @ptrCast(&mockCreateDsl);
    if (std.mem.eql(u8, name, "vkDestroyDescriptorSetLayout")) return @ptrCast(&mockDestroyDsl);
    if (std.mem.eql(u8, name, "vkCreateDescriptorPool")) return @ptrCast(&mockCreateDp);
    if (std.mem.eql(u8, name, "vkDestroyDescriptorPool")) return @ptrCast(&mockDestroyDp);
    if (std.mem.eql(u8, name, "vkAllocateDescriptorSets")) return @ptrCast(&mockAllocDsets);
    if (std.mem.eql(u8, name, "vkFreeDescriptorSets")) return @ptrCast(&mockFreeDsets);
    if (std.mem.eql(u8, name, "vkUpdateDescriptorSets")) return @ptrCast(&mockUpdateDsets);
    if (std.mem.eql(u8, name, "vkCreatePipelineLayout")) return @ptrCast(&mockCreatePl);
    if (std.mem.eql(u8, name, "vkDestroyPipelineLayout")) return @ptrCast(&mockDestroyPl);
    if (std.mem.eql(u8, name, "vkCreateShaderModule")) return @ptrCast(&mockCreateShader);
    if (std.mem.eql(u8, name, "vkDestroyShaderModule")) return @ptrCast(&mockDestroyShader);
    if (std.mem.eql(u8, name, "vkCreatePipelineCache")) return @ptrCast(&mockCreateCache);
    if (std.mem.eql(u8, name, "vkDestroyPipelineCache")) return @ptrCast(&mockDestroyCache);
    if (std.mem.eql(u8, name, "vkGetPipelineCacheData")) return @ptrCast(&mockGetCacheData);
    if (std.mem.eql(u8, name, "vkCreateComputePipelines")) return @ptrCast(&mockCreatePipes);
    if (std.mem.eql(u8, name, "vkDestroyPipeline")) return @ptrCast(&mockDestroyPipe);
    if (std.mem.eql(u8, name, "vkCreateCommandPool")) return @ptrCast(&mockCreateCp);
    if (std.mem.eql(u8, name, "vkDestroyCommandPool")) return @ptrCast(&mockDestroyCp);
    if (std.mem.eql(u8, name, "vkAllocateCommandBuffers")) return @ptrCast(&mockAllocCmds);
    if (std.mem.eql(u8, name, "vkFreeCommandBuffers")) return @ptrCast(&mockFreeCmds);
    if (std.mem.eql(u8, name, "vkBeginCommandBuffer")) return @ptrCast(&mockBeginCmd);
    if (std.mem.eql(u8, name, "vkEndCommandBuffer")) return @ptrCast(&mockEndCmd);
    if (std.mem.eql(u8, name, "vkCmdBindPipeline")) return @ptrCast(&mockCmdBindPipe);
    if (std.mem.eql(u8, name, "vkCmdBindDescriptorSets")) return @ptrCast(&mockCmdBindDsets);
    if (std.mem.eql(u8, name, "vkCmdPushConstants")) return @ptrCast(&mockCmdPushConst);
    if (std.mem.eql(u8, name, "vkCmdCopyBuffer")) return @ptrCast(&mockCmdCopyBuf);
    if (std.mem.eql(u8, name, "vkCmdPipelineBarrier")) return @ptrCast(&mockCmdBarrier);
    if (std.mem.eql(u8, name, "vkCmdDispatch")) return @ptrCast(&mockCmdDispatch);
    if (std.mem.eql(u8, name, "vkCreateFence")) return @ptrCast(&mockCreateFence);
    if (std.mem.eql(u8, name, "vkDestroyFence")) return @ptrCast(&mockDestroyFence);
    if (std.mem.eql(u8, name, "vkQueueSubmit")) return @ptrCast(&mockQueueSubmit);
    if (std.mem.eql(u8, name, "vkWaitForFences")) return @ptrCast(&mockWaitFences);
    if (std.mem.eql(u8, name, "vkDeviceWaitIdle")) return @ptrCast(&mockDeviceWaitIdle);
    return null;
}

fn mockGetInstanceProcAddr(_: vk.VkInstance, name_z: [*:0]const u8) callconv(vk.VK_CC) ?vk.FARPROC {
    const name = std.mem.span(name_z);
    if (std.mem.eql(u8, name, "vkGetDeviceProcAddr")) {
        return if (g_mock.hide_gdpa) null else @ptrCast(&mockGetDeviceProcAddr);
    }
    if (!g_mock.hide_lifecycle_procs) {
        if (std.mem.eql(u8, name, "vkCreateInstance")) return @ptrCast(&mockCreateInstance);
        if (std.mem.eql(u8, name, "vkDestroyInstance")) return @ptrCast(&mockDestroyInstance);
        if (std.mem.eql(u8, name, "vkEnumeratePhysicalDevices")) return @ptrCast(&mockEnumPhys);
        if (std.mem.eql(u8, name, "vkCreateDevice")) return @ptrCast(&mockCreateDevice);
    }
    if (std.mem.eql(u8, name, "vkGetPhysicalDeviceProperties")) return @ptrCast(&mockGetPhysProps);
    if (std.mem.eql(u8, name, "vkGetPhysicalDeviceFeatures")) return @ptrCast(&mockGetPhysFeats);
    if (std.mem.eql(u8, name, "vkGetPhysicalDeviceMemoryProperties")) return @ptrCast(&mockGetPhysMem);
    if (std.mem.eql(u8, name, "vkGetPhysicalDeviceQueueFamilyProperties")) return @ptrCast(&mockGetPhysQf);
    return null;
}

fn makeValidMockDesc() host_types.TsfgExternalVulkanDesc {
    return .{
        .struct_size = @sizeOf(host_types.TsfgExternalVulkanDesc),
        .queue_family_index = 0,
        .vk_instance = @ptrFromInt(0x1001),
        .vk_physical_device = @ptrFromInt(0x1002),
        .vk_device = @ptrFromInt(0x1003),
        .vk_queue = @ptrFromInt(0x1004),
        .get_instance_proc_addr = @constCast(@ptrCast(&mockGetInstanceProcAddr)),
        .host_queue_lock_ctx = &g_mock,
        .lock_queue = &mockLockQueue,
        .unlock_queue = &mockUnlockQueue,
    };
}

test "S8 Mock Borrowed Vulkan: descriptor validation, API version < 1.3, and missing proc rejection" {
    const alloc = std.testing.allocator;
    const eng = try c_eng.TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 2, c_eng.DEFAULT_INITIAL_SCHEMA);
    defer eng.destroy();

    // Null engine handle
    try std.testing.expectEqual(@as(i32, -1), c_host.tsfg_engine_bind_external_vulkan(null, null));

    // Unbinding before binding is a clean no-op
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_bind_external_vulkan(eng, null));

    // Importing external buffer before binding fails with -3 (NoGpuDevice)
    var out_h: u32 = 0;
    try std.testing.expectEqual(
        @as(i32, -3),
        c_host.tsfg_gpu_import_external_buffer(eng, @ptrFromInt(0x2000), 0, 256, host_types.TSFG_GPU_BUFFER_READ, &out_h),
    );

    g_mock.reset();
    // Bad struct_size
    var bad = makeValidMockDesc();
    bad.struct_size = 12;
    try std.testing.expectEqual(@as(i32, -2), c_host.tsfg_engine_bind_external_vulkan(eng, &bad));

    // Null vk_device
    bad = makeValidMockDesc();
    bad.vk_device = null;
    try std.testing.expectEqual(@as(i32, -2), c_host.tsfg_engine_bind_external_vulkan(eng, &bad));

    // Null get_instance_proc_addr
    bad = makeValidMockDesc();
    bad.get_instance_proc_addr = null;
    try std.testing.expectEqual(@as(i32, -2), c_host.tsfg_engine_bind_external_vulkan(eng, &bad));

    // Unpaired lock_queue / unlock_queue
    bad = makeValidMockDesc();
    bad.unlock_queue = null;
    try std.testing.expectEqual(@as(i32, -2), c_host.tsfg_engine_bind_external_vulkan(eng, &bad));

    // Missing vkGetDeviceProcAddr
    g_mock.reset();
    g_mock.hide_gdpa = true;
    const good = makeValidMockDesc();
    try std.testing.expectEqual(@as(i32, -3), c_host.tsfg_engine_bind_external_vulkan(eng, &good));

    // Missing required device proc (vkCmdDispatch)
    g_mock.reset();
    g_mock.hide_cmd_dispatch = true;
    try std.testing.expectEqual(@as(i32, -3), c_host.tsfg_engine_bind_external_vulkan(eng, &good));

    // Vulkan 1.2 device MUST be rejected with -5 (UnsupportedApiVersion)
    g_mock.reset();
    g_mock.api_version = vk.VK_API_VERSION_1_2;
    try std.testing.expectEqual(@as(i32, -5), c_host.tsfg_engine_bind_external_vulkan(eng, &good));

    // Non-compute queue family MUST be rejected with -3 (NoComputeQueue)
    g_mock.reset();
    var non_compute = makeValidMockDesc();
    non_compute.queue_family_index = 1; // family 1 has queueFlags == 0
    try std.testing.expectEqual(@as(i32, -3), c_host.tsfg_engine_bind_external_vulkan(eng, &non_compute));

    // Out-of-range queue family MUST be rejected with -3
    var oob_qf = makeValidMockDesc();
    oob_qf.queue_family_index = 99;
    try std.testing.expectEqual(@as(i32, -3), c_host.tsfg_engine_bind_external_vulkan(eng, &oob_qf));

    // Zero forbidden lifecycle calls across all failed attempts
    try std.testing.expectEqual(@as(u32, 0), g_mock.create_instance_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.destroy_instance_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.create_device_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.destroy_device_calls);
}

test "S8 Mock Borrowed Vulkan: host-hygiene, ownership flags, host VkCommandBuffer recording, and queue lock ordering" {
    const alloc = std.testing.allocator;

    // Save & arm VK_ICD_FILENAMES sentinel to prove borrowed mode NEVER mutates process env!
    var saved_env_buf: [256]u8 = undefined;
    const saved_env = platform.getEnvBuf("VK_ICD_FILENAMES", &saved_env_buf);
    const sentinel = "/tmp/tsfg-s8-host-hygiene-sentinel.json";
    platform.setEnv(alloc, "VK_ICD_FILENAMES", sentinel);
    defer {
        if (saved_env) |prev| {
            platform.setEnv(alloc, "VK_ICD_FILENAMES", prev);
        } else {
            platform.unsetEnv(alloc, "VK_ICD_FILENAMES");
        }
    }

    g_mock.reset();
    // Even with lifecycle procs completely absent from gipa/gdpa, borrowed mode MUST succeed!
    g_mock.hide_lifecycle_procs = true;

    const eng = try c_eng.TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 2, c_eng.DEFAULT_INITIAL_SCHEMA);
    defer eng.destroy();

    const desc = makeValidMockDesc();
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_bind_external_vulkan(eng, &desc));

    // Verify VK_ICD_FILENAMES remained 100% untouched!
    var after_env_buf: [256]u8 = undefined;
    const after_env = platform.getEnvBuf("VK_ICD_FILENAMES", &after_env_buf) orelse "";
    try std.testing.expectEqualStrings(sentinel, after_env);

    // Verify all explicit ownership flags on VulkanGpuDevice
    const dev = &eng.gpu_device.?;
    try std.testing.expect(dev.isExternalBorrowed());
    try std.testing.expect(!dev.owns_loader);
    try std.testing.expect(!dev.owns_instance);
    try std.testing.expect(!dev.owns_device);
    try std.testing.expect(!dev.owns_queue);
    try std.testing.expect(dev.owns_command_pool);
    try std.testing.expect(dev.loader == null);

    // Import two host VkBuffer slices (one readonly at offset 256, one readwrite at offset 1024)
    const host_vk_buf_a: *anyopaque = @ptrFromInt(0xAAAA_0001);
    const host_vk_buf_b: *anyopaque = @ptrFromInt(0xBBBB_0002);
    var h_in: u32 = 0;
    var h_out: u32 = 0;
    try std.testing.expectEqual(
        @as(i32, 0),
        c_host.tsfg_gpu_import_external_buffer(eng, host_vk_buf_a, 256, 1024, host_types.TSFG_GPU_BUFFER_READ, &h_in),
    );
    try std.testing.expectEqual(
        @as(i32, 0),
        c_host.tsfg_gpu_import_external_buffer(
            eng,
            host_vk_buf_b,
            1024,
            1024,
            host_types.TSFG_GPU_BUFFER_READ | host_types.TSFG_GPU_BUFFER_WRITE,
            &h_out,
        ),
    );
    try std.testing.expect(h_in != 0 and h_out != 0 and h_in != h_out);

    // Verify invalid buffer import flags / ranges are rejected cleanly
    var bad_h: u32 = 0;
    try std.testing.expectEqual(@as(i32, -2), c_host.tsfg_gpu_import_external_buffer(eng, null, 0, 256, 0, &bad_h));
    try std.testing.expectEqual(@as(i32, -2), c_host.tsfg_gpu_import_external_buffer(eng, host_vk_buf_a, 0, 0, 0, &bad_h));
    try std.testing.expectEqual(@as(i32, -2), c_host.tsfg_gpu_import_external_buffer(eng, host_vk_buf_a, std.math.maxInt(u64), 16, 0, &bad_h));
    try std.testing.expectEqual(
        @as(i32, -2),
        c_host.tsfg_gpu_import_external_buffer(eng, host_vk_buf_a, 0, 64, host_types.TSFG_GPU_BUFFER_UNIFORM | host_types.TSFG_GPU_BUFFER_WRITE, &bad_h),
    );

    // Verify destroyBuffer on an external GpuBuffer is a safe no-op (0 vkDestroyBuffer / vkFreeMemory)
    var borrowed_copy = try dev.getExternalBuffer(h_in);
    try std.testing.expect(!borrowed_copy.owns_buffer);
    try std.testing.expectError(error.InvalidBufferRange, dev.uploadBytes(borrowed_copy, "abcd"));
    try std.testing.expectError(error.InvalidBufferRange, dev.downloadBytes(borrowed_copy, &after_env_buf));
    dev.destroyBuffer(&borrowed_copy);
    try std.testing.expectEqual(@as(u32, 0), g_mock.destroy_buffer_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.free_mem_calls);

    // Generate valid SPIR-V (binding 0 NonWritable in, binding 1 writable out, 8B push constants)
    const spv = try emitScaleAddSpirv(alloc, 256, 64);
    defer alloc.free(spv);
    const pc_vals = [_]f32{ 2.5, 1.0 };

    // Negative check: binding readonly h_in to writable binding 1 MUST be rejected with -2!
    const bad_binds = [_]host_types.TsfgGpuExternalBufferBinding{
        .{ .binding = 0, .buffer_handle = h_in, .offset_bytes = 0, .range_bytes = 0 },
        .{ .binding = 1, .buffer_handle = h_in, .offset_bytes = 0, .range_bytes = 0 },
    };
    const bad_disp = host_types.TsfgGpuComputeDispatchDesc{
        .struct_size = @sizeOf(host_types.TsfgGpuComputeDispatchDesc),
        .binding_count = 2,
        .spirv_bytes = spv.ptr,
        .spirv_len = spv.len,
        .bindings = &bad_binds,
        .group_count_x = 4,
        .group_count_y = 1,
        .group_count_z = 1,
        .push_constant_bytes = 8,
        .push_constants = &pc_vals,
        .host_command_buffer = null,
    };
    try std.testing.expectEqual(@as(i32, -2), c_host.tsfg_gpu_dispatch_external_compute(eng, &bad_disp));

    // Mode 1: Record into host-owned VkCommandBuffer (ZERO Begin/End/QueueSubmit/WaitForFences!)
    const host_cmd: *anyopaque = @ptrFromInt(0xF00D_1234);
    const good_binds = [_]host_types.TsfgGpuExternalBufferBinding{
        .{ .binding = 0, .buffer_handle = h_in, .offset_bytes = 64, .range_bytes = 512 },
        .{ .binding = 1, .buffer_handle = h_out, .offset_bytes = 0, .range_bytes = 512 },
    };
    const rec_disp = host_types.TsfgGpuComputeDispatchDesc{
        .struct_size = @sizeOf(host_types.TsfgGpuComputeDispatchDesc),
        .binding_count = 2,
        .spirv_bytes = spv.ptr,
        .spirv_len = spv.len,
        .bindings = &good_binds,
        .group_count_x = 4,
        .group_count_y = 2,
        .group_count_z = 1,
        .push_constant_bytes = 8,
        .push_constants = &pc_vals,
        .host_command_buffer = host_cmd,
    };
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_dispatch_external_compute(eng, &rec_disp));

    try std.testing.expectEqual(@as(u32, 0), g_mock.begin_cmd_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.end_cmd_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.queue_submit_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.wait_fences_calls);
    try std.testing.expectEqual(@as(u32, 1), g_mock.cmd_bind_pipe_calls);
    try std.testing.expectEqual(@as(u32, 1), g_mock.cmd_bind_dset_calls);
    try std.testing.expectEqual(@as(u32, 1), g_mock.cmd_push_const_calls);
    try std.testing.expectEqual(@as(u32, 8), g_mock.last_push_bytes);
    try std.testing.expectEqual(@as(u32, 1), g_mock.cmd_dispatch_calls);
    try std.testing.expectEqual(host_cmd, g_mock.last_cmd_buf.?);
    try std.testing.expectEqual([3]u32{ 4, 2, 1 }, g_mock.last_dispatch_groups);
    // Verify descriptor buffer offsets: base_offset(256) + rel(64) = 320, base_offset(1024) + 0 = 1024!
    try std.testing.expectEqual(@as(u32, 2), g_mock.last_writes_count);
    try std.testing.expectEqual(@intFromPtr(host_vk_buf_a), g_mock.last_written_bufs[0].buffer);
    try std.testing.expectEqual(@as(u64, 320), g_mock.last_written_bufs[0].offset);
    try std.testing.expectEqual(@as(u64, 512), g_mock.last_written_bufs[0].range);
    try std.testing.expectEqual(@intFromPtr(host_vk_buf_b), g_mock.last_written_bufs[1].buffer);
    try std.testing.expectEqual(@as(u64, 1024), g_mock.last_written_bufs[1].offset);
    try std.testing.expectEqual(@as(u64, 512), g_mock.last_written_bufs[1].range);

    // Reclaim recorded descriptor sets (keeps pipeline cached!)
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_reclaim_recorded(eng));
    try std.testing.expectEqual(@as(u32, 1), g_mock.free_dset_calls);
    try std.testing.expectEqual(@as(u32, 1), g_mock.create_pipe_calls);

    // Mode 2: Queue-submitted compute dispatch (reuses cached pipeline, locks queue around QueueSubmit ONLY!)
    var q_disp = rec_disp;
    q_disp.host_command_buffer = null;
    q_disp.group_count_y = 1;
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_dispatch_external_compute(eng, &q_disp));

    try std.testing.expectEqual(@as(u32, 1), g_mock.create_pipe_calls); // Cache hit!
    try std.testing.expectEqual(@as(u32, 1), g_mock.queue_submit_calls);
    try std.testing.expectEqual(@as(u32, 1), g_mock.wait_fences_calls);
    try std.testing.expectEqual(@as(u32, 1), g_mock.lock_calls);
    try std.testing.expectEqual(@as(u32, 1), g_mock.unlock_calls);
    try std.testing.expectEqual(@as(i32, 0), g_mock.lock_depth);
    try std.testing.expect(g_mock.submit_held_lock); // Lock held during vkQueueSubmit!
    try std.testing.expect(!g_mock.wait_held_lock); // Lock released before vkWaitForFences!

    // Release external buffer handles + double-release rejected cleanly
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_release_external_buffer(eng, h_in));
    try std.testing.expectEqual(@as(i32, -2), c_host.tsfg_gpu_release_external_buffer(eng, h_in));
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_release_external_buffer(eng, h_out));

    // Unbind external Vulkan cleanly
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_bind_external_vulkan(eng, null));
    try std.testing.expect(eng.gpu_device == null);

    // Assert ALL forbidden host-lifecycle counters are STRICTLY ZERO!
    try std.testing.expectEqual(@as(u32, 0), g_mock.create_instance_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.destroy_instance_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.enum_phys_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.create_device_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.destroy_device_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.get_device_queue_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.create_buffer_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.destroy_buffer_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.alloc_mem_calls);
    try std.testing.expectEqual(@as(u32, 0), g_mock.free_mem_calls);

    // Assert ALL tsfg-owned auxiliary Vulkan objects were balancedly destroyed!
    try std.testing.expectEqual(g_mock.create_dsl_calls, g_mock.destroy_dsl_calls);
    try std.testing.expectEqual(g_mock.create_dp_calls, g_mock.destroy_dp_calls);
    try std.testing.expectEqual(g_mock.create_pl_calls, g_mock.destroy_pl_calls);
    try std.testing.expectEqual(g_mock.create_cache_calls, g_mock.destroy_cache_calls);
    try std.testing.expectEqual(g_mock.create_cp_calls, g_mock.destroy_cp_calls);
    try std.testing.expectEqual(g_mock.create_shader_calls, g_mock.destroy_shader_calls);
    try std.testing.expectEqual(g_mock.create_pipe_calls, g_mock.destroy_pipe_calls);
    try std.testing.expectEqual(g_mock.alloc_dset_calls, g_mock.free_dset_calls);
    try std.testing.expectEqual(g_mock.alloc_cmd_calls, g_mock.free_cmd_calls);
    try std.testing.expectEqual(g_mock.create_fence_calls, g_mock.destroy_fence_calls);
}

/// Emit minimal valid SPIR-V 1.3 compute shader with configurable LocalSize.z, glslang-style
/// `OpMemberDecorate NonWritable` (partial or full), and optional >64 StorageBuffer variables.
fn emitMemberDecoTestSpirv(
    alloc: std.mem.Allocator,
    wg_z: u32,
    in_member_count: u32,
    in_readonly_members: u32,
    extra_dummy_vars: u32,
) ![]u8 {
    var words: std.ArrayListUnmanaged(u32) = .empty;
    errdefer words.deinit(alloc);

    const ID_FN: u32 = 1;
    const ID_VOID: u32 = 2;
    const ID_FN_TY: u32 = 3;
    const ID_F32: u32 = 4;
    const ID_ARR_F32: u32 = 5;
    const ID_SB_IN: u32 = 6;
    const ID_SB_OUT: u32 = 7;
    const ID_PTR_IN: u32 = 8;
    const ID_PTR_OUT: u32 = 9;
    const ID_VAR_IN: u32 = 10;
    const ID_VAR_OUT: u32 = 11;
    const ID_ENTRY: u32 = 12;
    const FIRST_EXTRA_VAR: u32 = 13;
    const BOUND: u32 = FIRST_EXTRA_VAR + extra_dummy_vars + 1;

    try words.appendSlice(alloc, &.{ 0x07230203, 0x00010300, 0, BOUND, 0 });
    try pushSpv(alloc, &words, 17, &.{1}); // OpCapability Shader
    try pushSpv(alloc, &words, 14, &.{ 0, 1 }); // OpMemoryModel Logical GLSL450
    try pushSpv(alloc, &words, 15, &.{ 5, ID_FN, 0x6e69616d, 0 }); // EntryPoint "main"
    try pushSpv(alloc, &words, 16, &.{ ID_FN, 17, 64, 1, wg_z }); // LocalSize

    try pushSpv(alloc, &words, 71, &.{ ID_ARR_F32, 6, 4 }); // ArrayStride 4
    try pushSpv(alloc, &words, 71, &.{ ID_SB_IN, 2 }); // Block
    try pushSpv(alloc, &words, 71, &.{ ID_SB_OUT, 2 }); // Block
    for (0..in_member_count) |m| {
        try pushSpv(alloc, &words, 72, &.{ ID_SB_IN, @intCast(m), 35, @intCast(m * 4) }); // Offset
        if (m < in_readonly_members) {
            // glslangValidator style: OpMemberDecorate NonWritable (24) on struct members (NO var-level NonWritable!)
            try pushSpv(alloc, &words, 72, &.{ ID_SB_IN, @intCast(m), 24 });
        }
    }
    try pushSpv(alloc, &words, 72, &.{ ID_SB_OUT, 0, 35, 0 });

    // Emit extra dummy StorageBuffer vars BEFORE the target binding vars to test >64 var handling!
    for (0..extra_dummy_vars) |k| {
        const vid: u32 = FIRST_EXTRA_VAR + @as(u32, @intCast(k));
        try pushSpv(alloc, &words, 71, &.{ vid, 34, 0 }); // DescriptorSet 0
        try pushSpv(alloc, &words, 71, &.{ vid, 33, @intCast(10 + k) }); // Binding 10+k
    }
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_IN, 34, 0 });
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_IN, 33, 0 });
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_OUT, 34, 0 });
    try pushSpv(alloc, &words, 71, &.{ ID_VAR_OUT, 33, 1 });

    try pushSpv(alloc, &words, 19, &.{ID_VOID});
    try pushSpv(alloc, &words, 33, &.{ ID_FN_TY, ID_VOID });
    try pushSpv(alloc, &words, 22, &.{ ID_F32, 32 });
    try pushSpv(alloc, &words, 29, &.{ ID_ARR_F32, ID_F32 });
    if (in_member_count == 2) {
        try pushSpv(alloc, &words, 30, &.{ ID_SB_IN, ID_F32, ID_ARR_F32 });
    } else {
        try pushSpv(alloc, &words, 30, &.{ ID_SB_IN, ID_ARR_F32 });
    }
    try pushSpv(alloc, &words, 30, &.{ ID_SB_OUT, ID_ARR_F32 });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_IN, 12, ID_SB_IN });
    try pushSpv(alloc, &words, 32, &.{ ID_PTR_OUT, 12, ID_SB_OUT });

    for (0..extra_dummy_vars) |k| {
        const vid: u32 = FIRST_EXTRA_VAR + @as(u32, @intCast(k));
        try pushSpv(alloc, &words, 59, &.{ ID_PTR_OUT, vid, 12 });
    }
    try pushSpv(alloc, &words, 59, &.{ ID_PTR_IN, ID_VAR_IN, 12 });
    try pushSpv(alloc, &words, 59, &.{ ID_PTR_OUT, ID_VAR_OUT, 12 });

    try pushSpv(alloc, &words, 54, &.{ ID_VOID, ID_FN, 0, ID_FN_TY });
    try pushSpv(alloc, &words, 248, &.{ID_ENTRY});
    try pushSpv(alloc, &words, 253, &.{});
    try pushSpv(alloc, &words, 56, &.{});
    return finalizeSpv(alloc, &words);
}

test "S8 Hardening: OpMemberDecorate NonWritable, >64 StorageBuffer vars, workgroup_size[2] cache key, FenceTimeout retention, and barrier range merge" {
    const alloc = std.testing.allocator;
    const shared_atomics = @import("shared-atomics.zig");
    const gpu_types = @import("types.zig");

    g_mock.reset();
    g_mock.hide_lifecycle_procs = true;

    const eng = try c_eng.TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 2, c_eng.DEFAULT_INITIAL_SCHEMA);
    defer eng.destroy();

    const desc = makeValidMockDesc();
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_bind_external_vulkan(eng, &desc));

    var h_ro: u32 = 0;
    var h_rw: u32 = 0;
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_import_external_buffer(eng, @ptrFromInt(0xC001), 0, 1024, host_types.TSFG_GPU_BUFFER_READ, &h_ro));
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_import_external_buffer(eng, @ptrFromInt(0xC002), 0, 1024, host_types.TSFG_GPU_BUFFER_READ | host_types.TSFG_GPU_BUFFER_WRITE, &h_rw));

    const host_cmd: *anyopaque = @ptrFromInt(0xF00D_9999);
    const binds_ok = [_]host_types.TsfgGpuExternalBufferBinding{
        .{ .binding = 0, .buffer_handle = h_ro, .offset_bytes = 0, .range_bytes = 256 },
        .{ .binding = 1, .buffer_handle = h_rw, .offset_bytes = 0, .range_bytes = 256 },
    };

    // 1. glslang-style OpMemberDecorate NonWritable on ALL members (with 70 extra StorageBuffer vars!) -> ACCEPTED!
    const spv_all_ro_70 = try emitMemberDecoTestSpirv(alloc, 1, 2, 2, 70);
    defer alloc.free(spv_all_ro_70);
    var disp = host_types.TsfgGpuComputeDispatchDesc{
        .struct_size = @sizeOf(host_types.TsfgGpuComputeDispatchDesc),
        .binding_count = 2,
        .spirv_bytes = spv_all_ro_70.ptr,
        .spirv_len = spv_all_ro_70.len,
        .bindings = &binds_ok,
        .group_count_x = 1,
        .group_count_y = 1,
        .group_count_z = 1,
        .host_command_buffer = host_cmd,
    };
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_dispatch_external_compute(eng, &disp));
    try std.testing.expectEqual(@as(u32, 1), g_mock.create_pipe_calls);

    // 2. Binding readonly h_ro to writable binding 1 AFTER 70 extra vars MUST still be rejected (-2) (no 64-var truncation!)
    const binds_bad = [_]host_types.TsfgGpuExternalBufferBinding{
        .{ .binding = 0, .buffer_handle = h_ro, .offset_bytes = 0, .range_bytes = 256 },
        .{ .binding = 1, .buffer_handle = h_ro, .offset_bytes = 0, .range_bytes = 256 },
    };
    disp.bindings = &binds_bad;
    try std.testing.expectEqual(@as(i32, -2), c_host.tsfg_gpu_dispatch_external_compute(eng, &disp));

    // 3. Partial-readonly struct (only 1 of 2 members NonWritable) MUST reject readonly h_ro on binding 0 (-2)!
    const spv_partial_ro = try emitMemberDecoTestSpirv(alloc, 1, 2, 1, 0);
    defer alloc.free(spv_partial_ro);
    disp.spirv_bytes = spv_partial_ro.ptr;
    disp.spirv_len = spv_partial_ro.len;
    disp.bindings = &binds_ok;
    try std.testing.expectEqual(@as(i32, -2), c_host.tsfg_gpu_dispatch_external_compute(eng, &disp));

    // 4. workgroup_size[2] change MUST miss cache even for identical spv_bytes!
    const ext_dev = @import("external-device.zig");
    const dev = &eng.gpu_device.?;
    const spec_z1 = gpu_types.KernelLayoutSpec{
        .bindings = &.{
            .{ .binding = 0, .kind = .storage_readonly },
            .{ .binding = 1, .kind = .storage_readwrite },
        },
        .push_constant_bytes = 0,
        .workgroup_size = .{ 64, 1, 1 },
    };
    const spec_z2 = gpu_types.KernelLayoutSpec{
        .bindings = spec_z1.bindings,
        .push_constant_bytes = 0,
        .workgroup_size = .{ 64, 1, 2 },
    };
    const kv_z1 = try ext_dev.getOrCompileExternalKernel(dev, spv_all_ro_70, spec_z1);
    const kv_z2 = try ext_dev.getOrCompileExternalKernel(dev, spv_all_ro_70, spec_z2);
    try std.testing.expect(kv_z1 != kv_z2);
    try std.testing.expectEqual(@as(u32, 2), g_mock.create_pipe_calls);

    // 5. Multi-pass barrier dedup MUST merge max effective_range (128 then 512 at offset 0 -> barrier.size == 512)!
    const kv = dev.recorded_kernels.items[0].kv;
    const rw_buf = try dev.getExternalBuffer(h_rw);
    const overlap_binds = [_]gpu_types.BoundBuffer{
        .{ .binding = 0, .buffer = rw_buf, .offset = 0, .range = 128 },
        .{ .binding = 1, .buffer = rw_buf, .offset = 0, .range = 512 },
    };
    const passes = [_]shared_atomics.ComputePassDesc{
        .{ .kernel = kv, .bound_buffers = &overlap_binds, .groups = .{ 1, 1, 1 } },
        .{ .kernel = kv, .bound_buffers = &overlap_binds, .groups = .{ 1, 1, 1 } },
    };
    const mp_stats = try dev.dispatchMultiPass(&passes);
    try std.testing.expectEqual(@as(u32, 1), mp_stats.barriers_emitted);
    try std.testing.expectEqual(@as(u32, 1), g_mock.last_barrier_count);
    try std.testing.expectEqual(@as(u64, 512), g_mock.last_barriers[0].size);

    // 6. FenceTimeout MUST mark device_lost = true and retain in-flight fence/cmdbuf/dset (ZERO Vulkan destroys!)
    const pre_destroy_fence = g_mock.destroy_fence_calls;
    const pre_free_cmd = g_mock.free_cmd_calls;
    const pre_free_dset = g_mock.free_dset_calls;
    g_mock.wait_fences_result = 1; // VK_TIMEOUT
    disp.spirv_bytes = spv_all_ro_70.ptr;
    disp.spirv_len = spv_all_ro_70.len;
    disp.bindings = &binds_ok;
    disp.host_command_buffer = null;
    try std.testing.expectEqual(@as(i32, -6), c_host.tsfg_gpu_dispatch_external_compute(eng, &disp));
    try std.testing.expect(dev.device_lost);
    try std.testing.expectEqual(pre_destroy_fence, g_mock.destroy_fence_calls);
    try std.testing.expectEqual(pre_free_cmd, g_mock.free_cmd_calls);
    try std.testing.expectEqual(pre_free_dset, g_mock.free_dset_calls);
    try std.testing.expect(dev.in_flight_internal_submits > 0);
    // Subsequent dispatch fails closed with -6 (DeviceLost)
    try std.testing.expectEqual(@as(i32, -6), c_host.tsfg_gpu_dispatch_external_compute(eng, &disp));
}
