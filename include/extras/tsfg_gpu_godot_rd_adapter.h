/* SPDX-License-Identifier: MIT */
/* Wave P4-4A SDK Reference Adapter: Godot 4.3+ RenderingDevice Compute Delegate
 * Single-header host adapter (NOT compiled into libtsfg_runtime).
 * Define TSFG_GPU_GODOT_HAVE_SDK in C++ when building against godot-cpp <godot_cpp/classes/rendering_device.hpp>.
 */
#ifndef TSFG_GPU_GODOT_RD_ADAPTER_H
#define TSFG_GPU_GODOT_RD_ADAPTER_H

#include "../tsfg_runtime.h"
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifdef TSFG_GPU_GODOT_HAVE_SDK
#include <godot_cpp/classes/rd_shader_spirv.hpp>
#include <godot_cpp/classes/rendering_device.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/rid.hpp>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define TSFG_GODOT_RD_MAX_PIPELINES 128u
#define TSFG_GODOT_RD_MAX_BUFFERS   1024u

typedef struct TsfgGodotRdAdapterCtx {
    void*    rd; /* godot::RenderingDevice* */
    uint64_t pipeline_rids[TSFG_GODOT_RD_MAX_PIPELINES];
    uint64_t shader_rids[TSFG_GODOT_RD_MAX_PIPELINES];
    uint64_t buffer_rids[TSFG_GODOT_RD_MAX_BUFFERS];
    uint64_t buffer_keys[TSFG_GODOT_RD_MAX_BUFFERS];
    size_t   buffer_sizes[TSFG_GODOT_RD_MAX_BUFFERS];
    uint32_t pipeline_count;
    uint32_t buffer_count;
} TsfgGodotRdAdapterCtx;

static inline int32_t tsfg_godot_rd_create_pipeline(
    void* user_ctx, const TsfgGpuPipelineDesc* desc, uint64_t* out_pipeline) {
    TsfgGodotRdAdapterCtx* ctx = (TsfgGodotRdAdapterCtx*)user_ctx;
    if (!ctx || !desc || !out_pipeline || desc->struct_size < sizeof(TsfgGpuPipelineDesc)) return -2;
    if (desc->target_format != TSFG_GPU_TARGET_SPIRV) return -3;
    if (ctx->pipeline_count >= TSFG_GODOT_RD_MAX_PIPELINES) return -4;
#ifdef TSFG_GPU_GODOT_HAVE_SDK
    godot::RenderingDevice* rd = static_cast<godot::RenderingDevice*>(ctx->rd);
    if (!rd) return -2;
    godot::PackedByteArray spv;
    spv.resize(static_cast<int64_t>(desc->code_len));
    memcpy(spv.ptrw(), desc->code_ptr, desc->code_len);
    godot::Ref<godot::RDShaderSPIRV> spirv_res;
    spirv_res.instantiate();
    spirv_res->set_stage_bytecode(godot::RenderingDevice::SHADER_STAGE_COMPUTE, spv);
    godot::RID shader = rd->shader_create_from_spirv(spirv_res);
    if (!shader.is_valid()) return -5;
    godot::RID pipe = rd->compute_pipeline_create(shader);
    if (!pipe.is_valid()) return -5;
    ctx->shader_rids[ctx->pipeline_count] = shader.get_id();
    ctx->pipeline_rids[ctx->pipeline_count] = pipe.get_id();
#endif
    *out_pipeline = (uint64_t)(++ctx->pipeline_count);
    return 0;
}

static inline int32_t tsfg_godot_rd_ensure_buffer(
    void* user_ctx, uint64_t buffer_key, size_t byte_size, uint32_t usage_flags, uint64_t* out_buffer) {
    (void)usage_flags;
    TsfgGodotRdAdapterCtx* ctx = (TsfgGodotRdAdapterCtx*)user_ctx;
    if (!ctx || !out_buffer || byte_size == 0) return -2;
    for (uint32_t i = 0; i < ctx->buffer_count; ++i) {
        if (ctx->buffer_keys[i] == buffer_key && ctx->buffer_sizes[i] >= byte_size) {
            *out_buffer = (uint64_t)(i + 1u);
            return 0;
        }
    }
    if (ctx->buffer_count >= TSFG_GODOT_RD_MAX_BUFFERS) return -4;
#ifdef TSFG_GPU_GODOT_HAVE_SDK
    godot::RenderingDevice* rd = static_cast<godot::RenderingDevice*>(ctx->rd);
    if (!rd) return -2;
    godot::RID buf = rd->storage_buffer_create(static_cast<uint32_t>(byte_size));
    if (!buf.is_valid()) return -5;
    ctx->buffer_rids[ctx->buffer_count] = buf.get_id();
#endif
    ctx->buffer_keys[ctx->buffer_count] = buffer_key;
    ctx->buffer_sizes[ctx->buffer_count] = byte_size;
    *out_buffer = (uint64_t)(++ctx->buffer_count);
    return 0;
}

static inline int32_t tsfg_godot_rd_upload_slice(
    void* user_ctx, void* cmd_ctx, uint64_t buffer, size_t dst_offset, const void* src_ptr, size_t byte_len) {
    (void)cmd_ctx; (void)dst_offset;
    TsfgGodotRdAdapterCtx* ctx = (TsfgGodotRdAdapterCtx*)user_ctx;
    if (!ctx || buffer == 0 || buffer > ctx->buffer_count || !src_ptr || byte_len == 0) return -2;
#ifdef TSFG_GPU_GODOT_HAVE_SDK
    godot::RenderingDevice* rd = static_cast<godot::RenderingDevice*>(ctx->rd);
    godot::PackedByteArray data;
    data.resize(static_cast<int64_t>(byte_len));
    memcpy(data.ptrw(), src_ptr, byte_len);
    godot::RID buf;
    buf.set_id(ctx->buffer_rids[buffer - 1u]);
    rd->buffer_update(buf, static_cast<uint32_t>(dst_offset), static_cast<uint32_t>(byte_len), data);
#endif
    return 0;
}

static inline int32_t tsfg_godot_rd_dispatch_3d(
    void* user_ctx, void* cmd_ctx, uint64_t pipeline,
    const TsfgGpuBindGroupDesc* bg, uint32_t gx, uint32_t gy, uint32_t gz) {
    TsfgGodotRdAdapterCtx* ctx = (TsfgGodotRdAdapterCtx*)user_ctx;
    if (!ctx || pipeline == 0 || pipeline > ctx->pipeline_count) return -2;
#ifdef TSFG_GPU_GODOT_HAVE_SDK
    godot::RenderingDevice* rd = static_cast<godot::RenderingDevice*>(ctx->rd);
    int64_t compute_list = static_cast<int64_t>(reinterpret_cast<uintptr_t>(cmd_ctx));
    godot::RID pipe;
    pipe.set_id(ctx->pipeline_rids[pipeline - 1u]);
    rd->compute_list_bind_compute_pipeline(compute_list, pipe);
    if (bg && bg->push_constants_ptr && bg->push_constants_len > 0) {
        godot::PackedByteArray pc;
        pc.resize(static_cast<int64_t>(bg->push_constants_len));
        memcpy(pc.ptrw(), bg->push_constants_ptr, bg->push_constants_len);
        rd->compute_list_set_push_constant(compute_list, pc, bg->push_constants_len);
    }
    rd->compute_list_dispatch(compute_list, gx, gy, gz);
#else
    (void)cmd_ctx; (void)bg; (void)gx; (void)gy; (void)gz;
#endif
    return 0;
}

static inline int32_t tsfg_godot_rd_dispatch_indirect(
    void* user_ctx, void* cmd_ctx, uint64_t pipeline,
    const TsfgGpuBindGroupDesc* bg, uint64_t args_buffer, size_t args_offset) {
    (void)bg;
    TsfgGodotRdAdapterCtx* ctx = (TsfgGodotRdAdapterCtx*)user_ctx;
    if (!ctx || pipeline == 0 || pipeline > ctx->pipeline_count ||
        args_buffer == 0 || args_buffer > ctx->buffer_count) return -2;
#ifdef TSFG_GPU_GODOT_HAVE_SDK
    godot::RenderingDevice* rd = static_cast<godot::RenderingDevice*>(ctx->rd);
    int64_t compute_list = static_cast<int64_t>(reinterpret_cast<uintptr_t>(cmd_ctx));
    godot::RID pipe, args;
    pipe.set_id(ctx->pipeline_rids[pipeline - 1u]);
    args.set_id(ctx->buffer_rids[args_buffer - 1u]);
    rd->compute_list_bind_compute_pipeline(compute_list, pipe);
    rd->compute_list_dispatch_indirect(compute_list, args, static_cast<uint32_t>(args_offset));
#else
    (void)cmd_ctx; (void)args_offset;
#endif
    return 0;
}

static inline int32_t tsfg_godot_rd_memory_barrier(void* user_ctx, void* cmd_ctx, uint32_t barrier_flags) {
    (void)barrier_flags;
#ifdef TSFG_GPU_GODOT_HAVE_SDK
    godot::RenderingDevice* rd = static_cast<godot::RenderingDevice*>(static_cast<TsfgGodotRdAdapterCtx*>(user_ctx)->rd);
    int64_t compute_list = static_cast<int64_t>(reinterpret_cast<uintptr_t>(cmd_ctx));
    rd->compute_list_add_barrier(compute_list);
#else
    (void)user_ctx; (void)cmd_ctx;
#endif
    return 0;
}

static inline int32_t tsfg_godot_rd_readback_slice(
    void* user_ctx, void* cmd_ctx, uint64_t buffer, size_t src_offset, void* dst_ptr, size_t byte_len) {
    (void)cmd_ctx; (void)src_offset;
    TsfgGodotRdAdapterCtx* ctx = (TsfgGodotRdAdapterCtx*)user_ctx;
    if (!ctx || buffer == 0 || buffer > ctx->buffer_count || !dst_ptr || byte_len == 0) return -2;
#ifdef TSFG_GPU_GODOT_HAVE_SDK
    godot::RenderingDevice* rd = static_cast<godot::RenderingDevice*>(ctx->rd);
    godot::RID buf;
    buf.set_id(ctx->buffer_rids[buffer - 1u]);
    godot::PackedByteArray data = rd->buffer_get_data(buf, static_cast<uint32_t>(src_offset), static_cast<uint32_t>(byte_len));
    if (data.size() < static_cast<int64_t>(byte_len)) return -5;
    memcpy(dst_ptr, data.ptr(), byte_len);
#endif
    return 0;
}

static inline void tsfg_gpu_godot_rd_fill_desc(TsfgComputeBackendDesc* out, TsfgGodotRdAdapterCtx* ctx) {
    memset(out, 0, sizeof(*out));
    out->struct_size = (uint32_t)sizeof(TsfgComputeBackendDesc);
    out->backend_kind = TSFG_GPU_BACKEND_GODOT_RD;
    out->flags = TSFG_GPU_CAP_BINDLESS_BUFFERS | TSFG_GPU_CAP_DISPATCH_INDIRECT | TSFG_GPU_CAP_SUBGROUPS;
    out->user_ctx = ctx;
    out->create_pipeline = tsfg_godot_rd_create_pipeline;
    out->ensure_buffer = tsfg_godot_rd_ensure_buffer;
    out->upload_slice = tsfg_godot_rd_upload_slice;
    out->dispatch_3d = tsfg_godot_rd_dispatch_3d;
    out->dispatch_indirect = tsfg_godot_rd_dispatch_indirect;
    out->memory_barrier = tsfg_godot_rd_memory_barrier;
    out->readback_slice = tsfg_godot_rd_readback_slice;
}

#ifdef __cplusplus
}
#endif

#endif /* TSFG_GPU_GODOT_RD_ADAPTER_H */
