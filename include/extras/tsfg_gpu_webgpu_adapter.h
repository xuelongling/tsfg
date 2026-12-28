/* SPDX-License-Identifier: MIT */
/* Wave P4-4A SDK Reference Adapter: WebGPU 1.0 (WGSL Mega-Buffer Virtual Page-Table + Indirect)
 * Single-header host adapter (NOT compiled into libtsfg_runtime).
 * Buffer-only Bindless ECS is supported via Mega-Buffer + page table; multi-texture Bindless is rejected.
 * Define TSFG_GPU_WEBGPU_HAVE_SDK when building against <webgpu/webgpu.h>.
 */
#ifndef TSFG_GPU_WEBGPU_ADAPTER_H
#define TSFG_GPU_WEBGPU_ADAPTER_H

#include "../tsfg_runtime.h"
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifdef TSFG_GPU_WEBGPU_HAVE_SDK
#include <webgpu/webgpu.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define TSFG_WGPU_MAX_PIPELINES 128u
#define TSFG_WGPU_MAX_BUFFERS   1024u

typedef struct TsfgWebGpuAdapterCtx {
    void*    device;       /* WGPUDevice */
    void*    queue;        /* WGPUQueue */
    void*    pipelines[TSFG_WGPU_MAX_PIPELINES];
    void*    buffers[TSFG_WGPU_MAX_BUFFERS];
    uint64_t buffer_keys[TSFG_WGPU_MAX_BUFFERS];
    size_t   buffer_sizes[TSFG_WGPU_MAX_BUFFERS];
    uint32_t pipeline_count;
    uint32_t buffer_count;
} TsfgWebGpuAdapterCtx;

static inline int32_t tsfg_wgpu_create_pipeline(
    void* user_ctx, const TsfgGpuPipelineDesc* desc, uint64_t* out_pipeline) {
    TsfgWebGpuAdapterCtx* ctx = (TsfgWebGpuAdapterCtx*)user_ctx;
    if (!ctx || !desc || !out_pipeline || desc->struct_size < sizeof(TsfgGpuPipelineDesc)) return -2;
    if (desc->target_format != TSFG_GPU_TARGET_WGSL) return -3;
    if (ctx->pipeline_count >= TSFG_WGPU_MAX_PIPELINES) return -4;
#ifdef TSFG_GPU_WEBGPU_HAVE_SDK
    WGPUShaderModuleWGSLDescriptor wgsl_desc;
    memset(&wgsl_desc, 0, sizeof(wgsl_desc));
    wgsl_desc.chain.sType = WGPUSType_ShaderModuleWGSLDescriptor;
    wgsl_desc.code = (const char*)desc->code_ptr;
    WGPUShaderModuleDescriptor sm_desc;
    memset(&sm_desc, 0, sizeof(sm_desc));
    sm_desc.nextInChain = &wgsl_desc.chain;
    WGPUShaderModule sm = wgpuDeviceCreateShaderModule((WGPUDevice)ctx->device, &sm_desc);
    if (!sm) return -5;
    WGPUComputePipelineDescriptor cp_desc;
    memset(&cp_desc, 0, sizeof(cp_desc));
    cp_desc.compute.module = sm;
    cp_desc.compute.entryPoint = desc->entry_name ? desc->entry_name : "main";
    ctx->pipelines[ctx->pipeline_count] = wgpuDeviceCreateComputePipeline((WGPUDevice)ctx->device, &cp_desc);
    wgpuShaderModuleRelease(sm);
    if (!ctx->pipelines[ctx->pipeline_count]) return -5;
#endif
    *out_pipeline = (uint64_t)(++ctx->pipeline_count);
    return 0;
}

static inline int32_t tsfg_wgpu_ensure_buffer(
    void* user_ctx, uint64_t buffer_key, size_t byte_size, uint32_t usage_flags, uint64_t* out_buffer) {
    TsfgWebGpuAdapterCtx* ctx = (TsfgWebGpuAdapterCtx*)user_ctx;
    if (!ctx || !out_buffer || byte_size == 0) return -2;
    for (uint32_t i = 0; i < ctx->buffer_count; ++i) {
        if (ctx->buffer_keys[i] == buffer_key && ctx->buffer_sizes[i] >= byte_size) {
            *out_buffer = (uint64_t)(i + 1u);
            return 0;
        }
    }
    if (ctx->buffer_count >= TSFG_WGPU_MAX_BUFFERS) return -4;
#ifdef TSFG_GPU_WEBGPU_HAVE_SDK
    WGPUBufferDescriptor bdesc;
    memset(&bdesc, 0, sizeof(bdesc));
    bdesc.size = (uint64_t)((byte_size + 3u) & ~3u);
    bdesc.usage = WGPUBufferUsage_CopyDst | WGPUBufferUsage_CopySrc;
    if (usage_flags & TSFG_GPU_BUF_STORAGE) bdesc.usage |= WGPUBufferUsage_Storage;
    if (usage_flags & TSFG_GPU_BUF_UNIFORM) bdesc.usage |= WGPUBufferUsage_Uniform;
    if (usage_flags & TSFG_GPU_BUF_INDIRECT) bdesc.usage |= WGPUBufferUsage_Indirect;
    ctx->buffers[ctx->buffer_count] = wgpuDeviceCreateBuffer((WGPUDevice)ctx->device, &bdesc);
    if (!ctx->buffers[ctx->buffer_count]) return -5;
#else
    (void)usage_flags;
#endif
    ctx->buffer_keys[ctx->buffer_count] = buffer_key;
    ctx->buffer_sizes[ctx->buffer_count] = byte_size;
    *out_buffer = (uint64_t)(++ctx->buffer_count);
    return 0;
}

static inline int32_t tsfg_wgpu_upload_slice(
    void* user_ctx, void* cmd_ctx, uint64_t buffer, size_t dst_offset, const void* src_ptr, size_t byte_len) {
    (void)cmd_ctx; (void)dst_offset;
    TsfgWebGpuAdapterCtx* ctx = (TsfgWebGpuAdapterCtx*)user_ctx;
    if (!ctx || buffer == 0 || buffer > ctx->buffer_count || !src_ptr || byte_len == 0) return -2;
#ifdef TSFG_GPU_WEBGPU_HAVE_SDK
    wgpuQueueWriteBuffer((WGPUQueue)ctx->queue, (WGPUBuffer)ctx->buffers[buffer - 1u],
                         (uint64_t)dst_offset, src_ptr, byte_len);
#endif
    return 0;
}

static inline int32_t tsfg_wgpu_dispatch_3d(
    void* user_ctx, void* cmd_ctx, uint64_t pipeline,
    const TsfgGpuBindGroupDesc* bg, uint32_t gx, uint32_t gy, uint32_t gz) {
    TsfgWebGpuAdapterCtx* ctx = (TsfgWebGpuAdapterCtx*)user_ctx;
    if (!ctx || pipeline == 0 || pipeline > ctx->pipeline_count) return -2;
    if (bg && bg->entries) {
        for (uint32_t i = 0; i < bg->binding_count; ++i) {
            if (bg->entries[i].kind == 3u) return -6; /* multi-texture Bindless rejected on WebGPU 1.0 */
        }
    }
#ifdef TSFG_GPU_WEBGPU_HAVE_SDK
    WGPUComputePassEncoder pass = (WGPUComputePassEncoder)cmd_ctx;
    wgpuComputePassEncoderSetPipeline(pass, (WGPUComputePipeline)ctx->pipelines[pipeline - 1u]);
    wgpuComputePassEncoderDispatchWorkgroups(pass, gx, gy, gz);
#else
    (void)cmd_ctx; (void)gx; (void)gy; (void)gz;
#endif
    return 0;
}

static inline int32_t tsfg_wgpu_dispatch_indirect(
    void* user_ctx, void* cmd_ctx, uint64_t pipeline,
    const TsfgGpuBindGroupDesc* bg, uint64_t args_buffer, size_t args_offset) {
    (void)bg;
    TsfgWebGpuAdapterCtx* ctx = (TsfgWebGpuAdapterCtx*)user_ctx;
    if (!ctx || pipeline == 0 || pipeline > ctx->pipeline_count ||
        args_buffer == 0 || args_buffer > ctx->buffer_count) return -2;
#ifdef TSFG_GPU_WEBGPU_HAVE_SDK
    WGPUComputePassEncoder pass = (WGPUComputePassEncoder)cmd_ctx;
    wgpuComputePassEncoderSetPipeline(pass, (WGPUComputePipeline)ctx->pipelines[pipeline - 1u]);
    wgpuComputePassEncoderDispatchWorkgroupsIndirect(
        pass, (WGPUBuffer)ctx->buffers[args_buffer - 1u], (uint64_t)args_offset);
#else
    (void)cmd_ctx; (void)args_offset;
#endif
    return 0;
}

static inline int32_t tsfg_wgpu_memory_barrier(void* user_ctx, void* cmd_ctx, uint32_t barrier_flags) {
    /* WebGPU inserts implicit synchronization barriers between compute dispatches in a pass. */
    (void)user_ctx; (void)cmd_ctx; (void)barrier_flags;
    return 0;
}

static inline int32_t tsfg_wgpu_readback_slice(
    void* user_ctx, void* cmd_ctx, uint64_t buffer, size_t src_offset, void* dst_ptr, size_t byte_len) {
    (void)cmd_ctx; (void)src_offset;
    TsfgWebGpuAdapterCtx* ctx = (TsfgWebGpuAdapterCtx*)user_ctx;
    if (!ctx || buffer == 0 || buffer > ctx->buffer_count || !dst_ptr || byte_len == 0) return -2;
#ifdef TSFG_GPU_WEBGPU_HAVE_SDK
    const void* mapped = wgpuBufferGetConstMappedRange(
        (WGPUBuffer)ctx->buffers[buffer - 1u], src_offset, byte_len);
    if (!mapped) return -5;
    memcpy(dst_ptr, mapped, byte_len);
#endif
    return 0;
}

static inline void tsfg_gpu_webgpu_fill_desc(TsfgComputeBackendDesc* out, TsfgWebGpuAdapterCtx* ctx) {
    memset(out, 0, sizeof(*out));
    out->struct_size = (uint32_t)sizeof(TsfgComputeBackendDesc);
    out->backend_kind = TSFG_GPU_BACKEND_WEBGPU;
    /* Buffer-only Mega-Buffer fallback advertised; multi-texture Bindless intentionally unset. */
    out->flags = TSFG_GPU_CAP_BINDLESS_BUFFERS | TSFG_GPU_CAP_DISPATCH_INDIRECT;
    out->user_ctx = ctx;
    out->create_pipeline = tsfg_wgpu_create_pipeline;
    out->ensure_buffer = tsfg_wgpu_ensure_buffer;
    out->upload_slice = tsfg_wgpu_upload_slice;
    out->dispatch_3d = tsfg_wgpu_dispatch_3d;
    out->dispatch_indirect = tsfg_wgpu_dispatch_indirect;
    out->memory_barrier = tsfg_wgpu_memory_barrier;
    out->readback_slice = tsfg_wgpu_readback_slice;
}

#ifdef __cplusplus
}
#endif

#endif /* TSFG_GPU_WEBGPU_ADAPTER_H */
