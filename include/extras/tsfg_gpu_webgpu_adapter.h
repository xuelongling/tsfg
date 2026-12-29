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
#include <stdlib.h>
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

static inline int tsfg_wgpu_range_fits(size_t offset, size_t len, size_t cap) {
    return offset <= cap && len <= cap - offset;
}

static inline int32_t tsfg_wgpu_validate_bg(const TsfgWebGpuAdapterCtx* ctx, const TsfgGpuBindGroupDesc* bg) {
    if (!bg) return 0;
    if (bg->binding_count > 0 && !bg->entries) return -2;
    if (bg->push_constants_len > 0 && !bg->push_constants_ptr) return -2;
    for (uint32_t i = 0; i < bg->binding_count; ++i) {
        const TsfgGpuBindingEntry* e = &bg->entries[i];
        if (e->kind == 3u) return -6; /* multi-texture Bindless rejected on WebGPU 1.0 */
        if (e->buffer_handle == 0 || e->buffer_handle > ctx->buffer_count) return -2;
        size_t bsz = ctx->buffer_sizes[e->buffer_handle - 1u];
        if (e->offset > bsz) return -2;
        size_t eff_sz = e->size ? e->size : (bsz - e->offset);
        if (eff_sz == 0 || !tsfg_wgpu_range_fits(e->offset, eff_sz, bsz)) return -2;
    }
    return 0;
}

static inline int32_t tsfg_wgpu_create_pipeline(
    void* user_ctx, const TsfgGpuPipelineDesc* desc, uint64_t* out_pipeline) {
    TsfgWebGpuAdapterCtx* ctx = (TsfgWebGpuAdapterCtx*)user_ctx;
    if (!ctx || !desc || !out_pipeline || desc->struct_size < sizeof(TsfgGpuPipelineDesc)) return -2;
    if (!desc->code_ptr || desc->code_len == 0 || desc->code_len == (size_t)-1) return -2;
    if (desc->target_format != TSFG_GPU_TARGET_WGSL) return -3;
    if (ctx->pipeline_count >= TSFG_WGPU_MAX_PIPELINES) return -4;
#ifdef TSFG_GPU_WEBGPU_HAVE_SDK
    /* Copy length-delimited WGSL source into a NUL-terminated buffer (never over-read past code_len). */
    char* wgsl_z = (char*)malloc(desc->code_len + 1u);
    if (!wgsl_z) return -4;
    memcpy(wgsl_z, desc->code_ptr, desc->code_len);
    wgsl_z[desc->code_len] = '\0';
    WGPUShaderModuleWGSLDescriptor wgsl_desc;
    memset(&wgsl_desc, 0, sizeof(wgsl_desc));
    wgsl_desc.chain.sType = WGPUSType_ShaderModuleWGSLDescriptor;
    wgsl_desc.code = wgsl_z;
    WGPUShaderModuleDescriptor sm_desc;
    memset(&sm_desc, 0, sizeof(sm_desc));
    sm_desc.nextInChain = &wgsl_desc.chain;
    WGPUShaderModule sm = wgpuDeviceCreateShaderModule((WGPUDevice)ctx->device, &sm_desc);
    free(wgsl_z);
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
    uint32_t replace_idx = TSFG_WGPU_MAX_BUFFERS;
    for (uint32_t i = 0; i < ctx->buffer_count; ++i) {
        if (ctx->buffer_keys[i] == buffer_key) {
            if (ctx->buffer_sizes[i] >= byte_size) {
                *out_buffer = (uint64_t)(i + 1u);
                return 0;
            }
            replace_idx = i;
            break;
        }
    }
    if (replace_idx == TSFG_WGPU_MAX_BUFFERS && ctx->buffer_count >= TSFG_WGPU_MAX_BUFFERS) return -4;
#ifdef TSFG_GPU_WEBGPU_HAVE_SDK
    if (byte_size > (size_t)-4) return -2;
    WGPUBufferDescriptor bdesc;
    memset(&bdesc, 0, sizeof(bdesc));
    bdesc.size = (uint64_t)((byte_size + 3u) & ~(size_t)3u);
    bdesc.usage = WGPUBufferUsage_CopyDst | WGPUBufferUsage_CopySrc;
    if (usage_flags & TSFG_GPU_BUF_STORAGE) bdesc.usage |= WGPUBufferUsage_Storage;
    if (usage_flags & TSFG_GPU_BUF_UNIFORM) bdesc.usage |= WGPUBufferUsage_Uniform;
    if (usage_flags & TSFG_GPU_BUF_INDIRECT) bdesc.usage |= WGPUBufferUsage_Indirect;
    WGPUBuffer new_buf = wgpuDeviceCreateBuffer((WGPUDevice)ctx->device, &bdesc);
    if (!new_buf) return -5;
    if (replace_idx < ctx->buffer_count) {
        if (ctx->buffers[replace_idx]) wgpuBufferRelease((WGPUBuffer)ctx->buffers[replace_idx]);
        ctx->buffers[replace_idx] = new_buf;
        ctx->buffer_sizes[replace_idx] = byte_size;
        *out_buffer = (uint64_t)(replace_idx + 1u);
        return 0;
    }
    ctx->buffers[ctx->buffer_count] = new_buf;
#else
    (void)usage_flags;
    if (replace_idx < ctx->buffer_count) {
        ctx->buffer_sizes[replace_idx] = byte_size;
        *out_buffer = (uint64_t)(replace_idx + 1u);
        return 0;
    }
#endif
    ctx->buffer_keys[ctx->buffer_count] = buffer_key;
    ctx->buffer_sizes[ctx->buffer_count] = byte_size;
    *out_buffer = (uint64_t)(++ctx->buffer_count);
    return 0;
}

static inline int32_t tsfg_wgpu_upload_slice(
    void* user_ctx, void* cmd_ctx, uint64_t buffer, size_t dst_offset, const void* src_ptr, size_t byte_len) {
    (void)cmd_ctx;
    TsfgWebGpuAdapterCtx* ctx = (TsfgWebGpuAdapterCtx*)user_ctx;
    if (!ctx || buffer == 0 || buffer > ctx->buffer_count || !src_ptr) return -2;
    if (!tsfg_wgpu_range_fits(dst_offset, byte_len, ctx->buffer_sizes[buffer - 1u])) return -2;
    if (byte_len == 0) return 0;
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
    int32_t bg_rc = tsfg_wgpu_validate_bg(ctx, bg);
    if (bg_rc != 0) return bg_rc;
#ifdef TSFG_GPU_WEBGPU_HAVE_SDK
    WGPUComputePassEncoder pass = (WGPUComputePassEncoder)cmd_ctx;
    WGPUComputePipeline pipe = (WGPUComputePipeline)ctx->pipelines[pipeline - 1u];
    WGPUBindGroup wgpu_bg = NULL;
    if (bg && bg->binding_count > 0) {
        WGPUBindGroupLayout bgl = wgpuComputePipelineGetBindGroupLayout(pipe, 0);
        if (!bgl) return -5;
        WGPUBindGroupEntry* entries = (WGPUBindGroupEntry*)calloc(bg->binding_count, sizeof(WGPUBindGroupEntry));
        if (!entries) {
            wgpuBindGroupLayoutRelease(bgl);
            return -4;
        }
        for (uint32_t i = 0; i < bg->binding_count; ++i) {
            const TsfgGpuBindingEntry* e = &bg->entries[i];
            size_t bsz = ctx->buffer_sizes[e->buffer_handle - 1u];
            entries[i].binding = e->binding;
            entries[i].buffer = (WGPUBuffer)ctx->buffers[e->buffer_handle - 1u];
            entries[i].offset = (uint64_t)e->offset;
            entries[i].size = (uint64_t)(e->size ? e->size : (bsz - e->offset));
        }
        WGPUBindGroupDescriptor bg_desc;
        memset(&bg_desc, 0, sizeof(bg_desc));
        bg_desc.layout = bgl;
        bg_desc.entryCount = bg->binding_count;
        bg_desc.entries = entries;
        wgpu_bg = wgpuDeviceCreateBindGroup((WGPUDevice)ctx->device, &bg_desc);
        free(entries);
        wgpuBindGroupLayoutRelease(bgl);
        if (!wgpu_bg) return -5;
    }
    wgpuComputePassEncoderSetPipeline(pass, pipe);
    if (wgpu_bg) wgpuComputePassEncoderSetBindGroup(pass, 0, wgpu_bg, 0, NULL);
    wgpuComputePassEncoderDispatchWorkgroups(pass, gx, gy, gz);
    if (wgpu_bg) wgpuBindGroupRelease(wgpu_bg);
#else
    (void)cmd_ctx; (void)gx; (void)gy; (void)gz;
#endif
    return 0;
}

static inline int32_t tsfg_wgpu_dispatch_indirect(
    void* user_ctx, void* cmd_ctx, uint64_t pipeline,
    const TsfgGpuBindGroupDesc* bg, uint64_t args_buffer, size_t args_offset) {
    TsfgWebGpuAdapterCtx* ctx = (TsfgWebGpuAdapterCtx*)user_ctx;
    if (!ctx || pipeline == 0 || pipeline > ctx->pipeline_count ||
        args_buffer == 0 || args_buffer > ctx->buffer_count) return -2;
    if (!tsfg_wgpu_range_fits(args_offset, 12u, ctx->buffer_sizes[args_buffer - 1u])) return -2;
    int32_t bg_rc = tsfg_wgpu_validate_bg(ctx, bg);
    if (bg_rc != 0) return bg_rc;
#ifdef TSFG_GPU_WEBGPU_HAVE_SDK
    WGPUComputePassEncoder pass = (WGPUComputePassEncoder)cmd_ctx;
    WGPUComputePipeline pipe = (WGPUComputePipeline)ctx->pipelines[pipeline - 1u];
    WGPUBindGroup wgpu_bg = NULL;
    if (bg && bg->binding_count > 0) {
        WGPUBindGroupLayout bgl = wgpuComputePipelineGetBindGroupLayout(pipe, 0);
        if (!bgl) return -5;
        WGPUBindGroupEntry* entries = (WGPUBindGroupEntry*)calloc(bg->binding_count, sizeof(WGPUBindGroupEntry));
        if (!entries) {
            wgpuBindGroupLayoutRelease(bgl);
            return -4;
        }
        for (uint32_t i = 0; i < bg->binding_count; ++i) {
            const TsfgGpuBindingEntry* e = &bg->entries[i];
            size_t bsz = ctx->buffer_sizes[e->buffer_handle - 1u];
            entries[i].binding = e->binding;
            entries[i].buffer = (WGPUBuffer)ctx->buffers[e->buffer_handle - 1u];
            entries[i].offset = (uint64_t)e->offset;
            entries[i].size = (uint64_t)(e->size ? e->size : (bsz - e->offset));
        }
        WGPUBindGroupDescriptor bg_desc;
        memset(&bg_desc, 0, sizeof(bg_desc));
        bg_desc.layout = bgl;
        bg_desc.entryCount = bg->binding_count;
        bg_desc.entries = entries;
        wgpu_bg = wgpuDeviceCreateBindGroup((WGPUDevice)ctx->device, &bg_desc);
        free(entries);
        wgpuBindGroupLayoutRelease(bgl);
        if (!wgpu_bg) return -5;
    }
    wgpuComputePassEncoderSetPipeline(pass, pipe);
    if (wgpu_bg) wgpuComputePassEncoderSetBindGroup(pass, 0, wgpu_bg, 0, NULL);
    wgpuComputePassEncoderDispatchWorkgroupsIndirect(
        pass, (WGPUBuffer)ctx->buffers[args_buffer - 1u], (uint64_t)args_offset);
    if (wgpu_bg) wgpuBindGroupRelease(wgpu_bg);
#else
    (void)cmd_ctx;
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
    (void)cmd_ctx;
    TsfgWebGpuAdapterCtx* ctx = (TsfgWebGpuAdapterCtx*)user_ctx;
    if (!ctx || buffer == 0 || buffer > ctx->buffer_count || !dst_ptr) return -2;
    if (!tsfg_wgpu_range_fits(src_offset, byte_len, ctx->buffer_sizes[buffer - 1u])) return -2;
    if (byte_len == 0) return 0;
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
