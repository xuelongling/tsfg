/* SPDX-License-Identifier: MIT */
/* Wave P4-4A SDK Reference Adapter: Apple Metal 3.0 (Argument Buffers Tier 2 + Indirect Dispatch)
 * Single-header host adapter (NOT compiled into libtsfg_runtime).
 * Define TSFG_GPU_METAL_HAVE_SDK in Objective-C++ (.mm) when building against <Metal/Metal.h>.
 */
#ifndef TSFG_GPU_METAL_ADAPTER_H
#define TSFG_GPU_METAL_ADAPTER_H

#include "../tsfg_runtime.h"
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifdef TSFG_GPU_METAL_HAVE_SDK
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define TSFG_MTL_MAX_PIPELINES 128u
#define TSFG_MTL_MAX_BUFFERS   1024u

typedef struct TsfgMetalAdapterCtx {
    void*    device;      /* id<MTLDevice> */
    void*    pipelines[TSFG_MTL_MAX_PIPELINES];
    void*    buffers[TSFG_MTL_MAX_BUFFERS];
    uint64_t buffer_keys[TSFG_MTL_MAX_BUFFERS];
    size_t   buffer_sizes[TSFG_MTL_MAX_BUFFERS];
    uint32_t wg_x[TSFG_MTL_MAX_PIPELINES];
    uint32_t wg_y[TSFG_MTL_MAX_PIPELINES];
    uint32_t wg_z[TSFG_MTL_MAX_PIPELINES];
    uint32_t pipeline_count;
    uint32_t buffer_count;
} TsfgMetalAdapterCtx;

static inline int tsfg_mtl_range_fits(size_t offset, size_t len, size_t cap) {
    return offset <= cap && len <= cap - offset;
}

static inline int32_t tsfg_mtl_validate_bg(const TsfgMetalAdapterCtx* ctx, const TsfgGpuBindGroupDesc* bg) {
    if (!bg) return 0;
    if (bg->binding_count > 0 && !bg->entries) return -2;
    if (bg->push_constants_len > 0 && !bg->push_constants_ptr) return -2;
    for (uint32_t i = 0; i < bg->binding_count; ++i) {
        const TsfgGpuBindingEntry* e = &bg->entries[i];
        if (e->buffer_handle == 0 || e->buffer_handle > ctx->buffer_count) return -2;
        size_t bsz = ctx->buffer_sizes[e->buffer_handle - 1u];
        if (e->offset > bsz) return -2;
        size_t eff_sz = e->size ? e->size : (bsz - e->offset);
        if (eff_sz == 0 || !tsfg_mtl_range_fits(e->offset, eff_sz, bsz)) return -2;
    }
    return 0;
}

static inline int32_t tsfg_mtl_create_pipeline(
    void* user_ctx, const TsfgGpuPipelineDesc* desc, uint64_t* out_pipeline) {
    TsfgMetalAdapterCtx* ctx = (TsfgMetalAdapterCtx*)user_ctx;
    if (!ctx || !desc || !out_pipeline || desc->struct_size < sizeof(TsfgGpuPipelineDesc)) return -2;
    if (!desc->code_ptr || desc->code_len == 0) return -2;
    if (desc->target_format != TSFG_GPU_TARGET_MSL) return -3;
    if (ctx->pipeline_count >= TSFG_MTL_MAX_PIPELINES) return -4;
#ifdef TSFG_GPU_METAL_HAVE_SDK
    id<MTLDevice> dev = (__bridge id<MTLDevice>)ctx->device;
    NSString* src = [[NSString alloc] initWithBytes:desc->code_ptr length:desc->code_len encoding:NSUTF8StringEncoding];
    NSError* err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) return -5;
    NSString* entry = [NSString stringWithUTF8String:desc->entry_name ? desc->entry_name : "main"];
    id<MTLFunction> fn = [lib newFunctionWithName:entry];
    if (!fn) return -5;
    id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&err];
    if (!pso) return -5;
    ctx->pipelines[ctx->pipeline_count] = (__bridge_retained void*)pso;
#endif
    ctx->wg_x[ctx->pipeline_count] = desc->workgroup_size[0] ? desc->workgroup_size[0] : 64u;
    ctx->wg_y[ctx->pipeline_count] = desc->workgroup_size[1] ? desc->workgroup_size[1] : 1u;
    ctx->wg_z[ctx->pipeline_count] = desc->workgroup_size[2] ? desc->workgroup_size[2] : 1u;
    *out_pipeline = (uint64_t)(++ctx->pipeline_count);
    return 0;
}

static inline int32_t tsfg_mtl_ensure_buffer(
    void* user_ctx, uint64_t buffer_key, size_t byte_size, uint32_t usage_flags, uint64_t* out_buffer) {
    (void)usage_flags;
    TsfgMetalAdapterCtx* ctx = (TsfgMetalAdapterCtx*)user_ctx;
    if (!ctx || !out_buffer || byte_size == 0) return -2;
    uint32_t replace_idx = TSFG_MTL_MAX_BUFFERS;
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
    if (replace_idx == TSFG_MTL_MAX_BUFFERS && ctx->buffer_count >= TSFG_MTL_MAX_BUFFERS) return -4;
#ifdef TSFG_GPU_METAL_HAVE_SDK
    id<MTLDevice> dev = (__bridge id<MTLDevice>)ctx->device;
    id<MTLBuffer> buf = [dev newBufferWithLength:byte_size options:MTLResourceStorageModeShared];
    if (!buf) return -5;
    if (replace_idx < ctx->buffer_count) {
        if (ctx->buffers[replace_idx]) {
            id<MTLBuffer> old_buf = (__bridge_transfer id<MTLBuffer>)ctx->buffers[replace_idx];
            (void)old_buf;
        }
        ctx->buffers[replace_idx] = (__bridge_retained void*)buf;
        ctx->buffer_sizes[replace_idx] = byte_size;
        *out_buffer = (uint64_t)(replace_idx + 1u);
        return 0;
    }
    ctx->buffers[ctx->buffer_count] = (__bridge_retained void*)buf;
#else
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

static inline int32_t tsfg_mtl_upload_slice(
    void* user_ctx, void* cmd_ctx, uint64_t buffer, size_t dst_offset, const void* src_ptr, size_t byte_len) {
    (void)cmd_ctx;
    TsfgMetalAdapterCtx* ctx = (TsfgMetalAdapterCtx*)user_ctx;
    if (!ctx || buffer == 0 || buffer > ctx->buffer_count || !src_ptr) return -2;
    if (!tsfg_mtl_range_fits(dst_offset, byte_len, ctx->buffer_sizes[buffer - 1u])) return -2;
    if (byte_len == 0) return 0;
#ifdef TSFG_GPU_METAL_HAVE_SDK
    id<MTLBuffer> buf = (__bridge id<MTLBuffer>)ctx->buffers[buffer - 1u];
    memcpy((uint8_t*)buf.contents + dst_offset, src_ptr, byte_len);
#endif
    return 0;
}

static inline int32_t tsfg_mtl_dispatch_3d(
    void* user_ctx, void* cmd_ctx, uint64_t pipeline,
    const TsfgGpuBindGroupDesc* bg, uint32_t gx, uint32_t gy, uint32_t gz) {
    TsfgMetalAdapterCtx* ctx = (TsfgMetalAdapterCtx*)user_ctx;
    if (!ctx || pipeline == 0 || pipeline > ctx->pipeline_count) return -2;
    int32_t bg_rc = tsfg_mtl_validate_bg(ctx, bg);
    if (bg_rc != 0) return bg_rc;
#ifdef TSFG_GPU_METAL_HAVE_SDK
    id<MTLComputeCommandEncoder> enc = (__bridge id<MTLComputeCommandEncoder>)cmd_ctx;
    uint32_t idx = (uint32_t)(pipeline - 1u);
    [enc setComputePipelineState:(__bridge id<MTLComputePipelineState>)ctx->pipelines[idx]];
    if (bg && bg->entries) {
        for (uint32_t i = 0; i < bg->binding_count; ++i) {
            const TsfgGpuBindingEntry* e = &bg->entries[i];
            [enc setBuffer:(__bridge id<MTLBuffer>)ctx->buffers[e->buffer_handle - 1u] offset:e->offset atIndex:e->binding];
        }
    }
    if (bg && bg->push_constants_ptr && bg->push_constants_len > 0) {
        /* Slot 30 reserved for push constants so bindings 0..29 never collide. */
        [enc setBytes:bg->push_constants_ptr length:bg->push_constants_len atIndex:30];
    }
    MTLSize tg = MTLSizeMake(gx, gy, gz);
    MTLSize tptg = MTLSizeMake(ctx->wg_x[idx], ctx->wg_y[idx], ctx->wg_z[idx]);
    [enc dispatchThreadgroups:tg threadsPerThreadgroup:tptg];
#else
    (void)cmd_ctx; (void)gx; (void)gy; (void)gz;
#endif
    return 0;
}

static inline int32_t tsfg_mtl_dispatch_indirect(
    void* user_ctx, void* cmd_ctx, uint64_t pipeline,
    const TsfgGpuBindGroupDesc* bg, uint64_t args_buffer, size_t args_offset) {
    TsfgMetalAdapterCtx* ctx = (TsfgMetalAdapterCtx*)user_ctx;
    if (!ctx || pipeline == 0 || pipeline > ctx->pipeline_count ||
        args_buffer == 0 || args_buffer > ctx->buffer_count) return -2;
    if (!tsfg_mtl_range_fits(args_offset, 12u, ctx->buffer_sizes[args_buffer - 1u])) return -2;
    int32_t bg_rc = tsfg_mtl_validate_bg(ctx, bg);
    if (bg_rc != 0) return bg_rc;
#ifdef TSFG_GPU_METAL_HAVE_SDK
    id<MTLComputeCommandEncoder> enc = (__bridge id<MTLComputeCommandEncoder>)cmd_ctx;
    uint32_t idx = (uint32_t)(pipeline - 1u);
    [enc setComputePipelineState:(__bridge id<MTLComputePipelineState>)ctx->pipelines[idx]];
    if (bg && bg->entries) {
        for (uint32_t i = 0; i < bg->binding_count; ++i) {
            const TsfgGpuBindingEntry* e = &bg->entries[i];
            [enc setBuffer:(__bridge id<MTLBuffer>)ctx->buffers[e->buffer_handle - 1u] offset:e->offset atIndex:e->binding];
        }
    }
    if (bg && bg->push_constants_ptr && bg->push_constants_len > 0) {
        [enc setBytes:bg->push_constants_ptr length:bg->push_constants_len atIndex:30];
    }
    id<MTLBuffer> args = (__bridge id<MTLBuffer>)ctx->buffers[args_buffer - 1u];
    MTLSize tptg = MTLSizeMake(ctx->wg_x[idx], ctx->wg_y[idx], ctx->wg_z[idx]);
    [enc dispatchThreadgroupsWithIndirectBuffer:args indirectBufferOffset:args_offset threadsPerThreadgroup:tptg];
#else
    (void)cmd_ctx;
#endif
    return 0;
}

static inline int32_t tsfg_mtl_memory_barrier(void* user_ctx, void* cmd_ctx, uint32_t barrier_flags) {
    (void)user_ctx; (void)barrier_flags;
#ifdef TSFG_GPU_METAL_HAVE_SDK
    id<MTLComputeCommandEncoder> enc = (__bridge id<MTLComputeCommandEncoder>)cmd_ctx;
    [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
#else
    (void)cmd_ctx;
#endif
    return 0;
}

static inline int32_t tsfg_mtl_readback_slice(
    void* user_ctx, void* cmd_ctx, uint64_t buffer, size_t src_offset, void* dst_ptr, size_t byte_len) {
    (void)cmd_ctx;
    TsfgMetalAdapterCtx* ctx = (TsfgMetalAdapterCtx*)user_ctx;
    if (!ctx || buffer == 0 || buffer > ctx->buffer_count || !dst_ptr) return -2;
    if (!tsfg_mtl_range_fits(src_offset, byte_len, ctx->buffer_sizes[buffer - 1u])) return -2;
    if (byte_len == 0) return 0;
#ifdef TSFG_GPU_METAL_HAVE_SDK
    id<MTLBuffer> buf = (__bridge id<MTLBuffer>)ctx->buffers[buffer - 1u];
    memcpy(dst_ptr, (const uint8_t*)buf.contents + src_offset, byte_len);
#endif
    return 0;
}

static inline void tsfg_gpu_metal_fill_desc(TsfgComputeBackendDesc* out, TsfgMetalAdapterCtx* ctx) {
    memset(out, 0, sizeof(*out));
    out->struct_size = (uint32_t)sizeof(TsfgComputeBackendDesc);
    out->backend_kind = TSFG_GPU_BACKEND_METAL;
    out->flags = TSFG_GPU_CAP_BINDLESS_BUFFERS | TSFG_GPU_CAP_BINDLESS_TEXTURES |
                 TSFG_GPU_CAP_DISPATCH_INDIRECT | TSFG_GPU_CAP_SUBGROUPS | TSFG_GPU_CAP_FLOAT16;
    out->user_ctx = ctx;
    out->create_pipeline = tsfg_mtl_create_pipeline;
    out->ensure_buffer = tsfg_mtl_ensure_buffer;
    out->upload_slice = tsfg_mtl_upload_slice;
    out->dispatch_3d = tsfg_mtl_dispatch_3d;
    out->dispatch_indirect = tsfg_mtl_dispatch_indirect;
    out->memory_barrier = tsfg_mtl_memory_barrier;
    out->readback_slice = tsfg_mtl_readback_slice;
}

#ifdef __cplusplus
}
#endif

#endif /* TSFG_GPU_METAL_ADAPTER_H */
