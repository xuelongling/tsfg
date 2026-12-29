/* SPDX-License-Identifier: MIT */
/* Wave P4-4A SDK Reference Adapter: Direct3D 12 (SM 6.6 ResourceDescriptorHeap + ExecuteIndirect)
 * Single-header host adapter (NOT compiled into libtsfg_runtime).
 * Define TSFG_GPU_D3D12_HAVE_SDK before including when building against <d3d12.h>.
 */
#ifndef TSFG_GPU_D3D12_ADAPTER_H
#define TSFG_GPU_D3D12_ADAPTER_H

#include "../tsfg_runtime.h"
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifdef TSFG_GPU_D3D12_HAVE_SDK
#include <d3d12.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define TSFG_D3D12_MAX_CACHED_BUFFERS 1024u
#define TSFG_D3D12_MAX_PIPELINES      128u

typedef struct TsfgD3D12AdapterCtx {
#ifdef TSFG_GPU_D3D12_HAVE_SDK
    ID3D12Device*             device;
    ID3D12CommandSignature*   indirect_sig;
    ID3D12RootSignature*      bindless_root_sig;
    ID3D12PipelineState*      pipelines[TSFG_D3D12_MAX_PIPELINES];
    ID3D12Resource*           buffers[TSFG_D3D12_MAX_CACHED_BUFFERS];
#else
    void*                     device;
    void*                     indirect_sig;
    void*                     bindless_root_sig;
    void*                     pipelines[TSFG_D3D12_MAX_PIPELINES];
    void*                     buffers[TSFG_D3D12_MAX_CACHED_BUFFERS];
#endif
    uint64_t                  buffer_keys[TSFG_D3D12_MAX_CACHED_BUFFERS];
    size_t                    buffer_sizes[TSFG_D3D12_MAX_CACHED_BUFFERS];
    uint32_t                  pipeline_count;
    uint32_t                  buffer_count;
} TsfgD3D12AdapterCtx;

static inline int tsfg_d3d12_range_fits(size_t offset, size_t len, size_t cap) {
    return offset <= cap && len <= cap - offset;
}

static inline int32_t tsfg_d3d12_validate_bg(const TsfgD3D12AdapterCtx* ctx, const TsfgGpuBindGroupDesc* bg) {
    if (!bg) return 0;
    if (bg->binding_count > 0 && !bg->entries) return -2;
    if (bg->push_constants_len > 0 && !bg->push_constants_ptr) return -2;
    for (uint32_t i = 0; i < bg->binding_count; ++i) {
        const TsfgGpuBindingEntry* e = &bg->entries[i];
        if (e->buffer_handle == 0 || e->buffer_handle > ctx->buffer_count) return -2;
        size_t bsz = ctx->buffer_sizes[e->buffer_handle - 1u];
        if (e->offset > bsz) return -2;
        size_t eff_sz = e->size ? e->size : (bsz - e->offset);
        if (eff_sz == 0 || !tsfg_d3d12_range_fits(e->offset, eff_sz, bsz)) return -2;
    }
    return 0;
}

static inline int32_t tsfg_d3d12_create_pipeline(
    void* user_ctx,
    const TsfgGpuPipelineDesc* desc,
    uint64_t* out_pipeline) {
    TsfgD3D12AdapterCtx* ctx = (TsfgD3D12AdapterCtx*)user_ctx;
    if (!ctx || !desc || !out_pipeline || desc->struct_size < sizeof(TsfgGpuPipelineDesc)) return -2;
    if (!desc->code_ptr || desc->code_len == 0) return -2;
    if (desc->target_format != TSFG_GPU_TARGET_DXIL && desc->target_format != TSFG_GPU_TARGET_HLSL) return -3;
    if (ctx->pipeline_count >= TSFG_D3D12_MAX_PIPELINES) return -4;
#ifdef TSFG_GPU_D3D12_HAVE_SDK
    D3D12_COMPUTE_PIPELINE_STATE_DESC pso_desc;
    memset(&pso_desc, 0, sizeof(pso_desc));
    pso_desc.pRootSignature = ctx->bindless_root_sig;
    pso_desc.CS.pShaderBytecode = desc->code_ptr;
    pso_desc.CS.BytecodeLength = desc->code_len;
    ID3D12PipelineState* pso = NULL;
    if (FAILED(ctx->device->lpVtbl->CreateComputePipelineState(
            ctx->device, &pso_desc, &IID_ID3D12PipelineState, (void**)&pso))) {
        return -5;
    }
    ctx->pipelines[ctx->pipeline_count] = pso;
#endif
    *out_pipeline = (uint64_t)(++ctx->pipeline_count);
    return 0;
}

static inline int32_t tsfg_d3d12_ensure_buffer(
    void* user_ctx,
    uint64_t buffer_key,
    size_t byte_size,
    uint32_t usage_flags,
    uint64_t* out_buffer) {
    TsfgD3D12AdapterCtx* ctx = (TsfgD3D12AdapterCtx*)user_ctx;
    if (!ctx || !out_buffer || byte_size == 0) return -2;
    uint32_t replace_idx = TSFG_D3D12_MAX_CACHED_BUFFERS;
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
    if (replace_idx == TSFG_D3D12_MAX_CACHED_BUFFERS && ctx->buffer_count >= TSFG_D3D12_MAX_CACHED_BUFFERS) return -4;
#ifdef TSFG_GPU_D3D12_HAVE_SDK
    D3D12_HEAP_PROPERTIES heap;
    memset(&heap, 0, sizeof(heap));
    heap.Type = (usage_flags & TSFG_GPU_BUF_READBACK) ? D3D12_HEAP_TYPE_READBACK
              : ((usage_flags & TSFG_GPU_BUF_UPLOAD) ? D3D12_HEAP_TYPE_UPLOAD : D3D12_HEAP_TYPE_DEFAULT);
    D3D12_RESOURCE_DESC rdesc;
    memset(&rdesc, 0, sizeof(rdesc));
    rdesc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    rdesc.Width = (UINT64)byte_size;
    rdesc.Height = 1;
    rdesc.DepthOrArraySize = 1;
    rdesc.MipLevels = 1;
    rdesc.SampleDesc.Count = 1;
    rdesc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    if (usage_flags & TSFG_GPU_BUF_STORAGE) rdesc.Flags |= D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
    ID3D12Resource* res = NULL;
    D3D12_RESOURCE_STATES init_state = (usage_flags & TSFG_GPU_BUF_INDIRECT)
        ? D3D12_RESOURCE_STATE_INDIRECT_ARGUMENT : D3D12_RESOURCE_STATE_COMMON;
    if (FAILED(ctx->device->lpVtbl->CreateCommittedResource(
            ctx->device, &heap, D3D12_HEAP_FLAG_NONE, &rdesc, init_state, NULL,
            &IID_ID3D12Resource, (void**)&res))) {
        return -5;
    }
    if (replace_idx < ctx->buffer_count) {
        if (ctx->buffers[replace_idx]) ctx->buffers[replace_idx]->lpVtbl->Release(ctx->buffers[replace_idx]);
        ctx->buffers[replace_idx] = res;
        ctx->buffer_sizes[replace_idx] = byte_size;
        *out_buffer = (uint64_t)(replace_idx + 1u);
        return 0;
    }
    ctx->buffers[ctx->buffer_count] = res;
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

static inline int32_t tsfg_d3d12_upload_slice(
    void* user_ctx, void* cmd_ctx, uint64_t buffer,
    size_t dst_offset, const void* src_ptr, size_t byte_len) {
    (void)cmd_ctx;
    TsfgD3D12AdapterCtx* ctx = (TsfgD3D12AdapterCtx*)user_ctx;
    if (!ctx || buffer == 0 || buffer > ctx->buffer_count || !src_ptr) return -2;
    if (!tsfg_d3d12_range_fits(dst_offset, byte_len, ctx->buffer_sizes[buffer - 1u])) return -2;
    if (byte_len == 0) return 0;
#ifdef TSFG_GPU_D3D12_HAVE_SDK
    ID3D12Resource* res = ctx->buffers[buffer - 1u];
    void* mapped = NULL;
    D3D12_RANGE read_none = {0, 0};
    if (FAILED(res->lpVtbl->Map(res, 0, &read_none, &mapped))) return -5;
    memcpy((uint8_t*)mapped + dst_offset, src_ptr, byte_len);
    res->lpVtbl->Unmap(res, 0, NULL);
#endif
    return 0;
}

static inline int32_t tsfg_d3d12_dispatch_3d(
    void* user_ctx, void* cmd_ctx, uint64_t pipeline,
    const TsfgGpuBindGroupDesc* bg, uint32_t gx, uint32_t gy, uint32_t gz) {
    TsfgD3D12AdapterCtx* ctx = (TsfgD3D12AdapterCtx*)user_ctx;
    if (!ctx || pipeline == 0 || pipeline > ctx->pipeline_count) return -2;
    int32_t bg_rc = tsfg_d3d12_validate_bg(ctx, bg);
    if (bg_rc != 0) return bg_rc;
#ifdef TSFG_GPU_D3D12_HAVE_SDK
    ID3D12GraphicsCommandList* cl = (ID3D12GraphicsCommandList*)cmd_ctx;
    if (!cl) return -2;
    cl->lpVtbl->SetComputeRootSignature(cl, ctx->bindless_root_sig);
    cl->lpVtbl->SetPipelineState(cl, ctx->pipelines[pipeline - 1u]);
    if (bg && bg->entries) {
        for (uint32_t i = 0; i < bg->binding_count; ++i) {
            const TsfgGpuBindingEntry* e = &bg->entries[i];
            if (e->is_bindless) continue;
            ID3D12Resource* res = ctx->buffers[e->buffer_handle - 1u];
            D3D12_GPU_VIRTUAL_ADDRESS addr = res->lpVtbl->GetGPUVirtualAddress(res) + (D3D12_GPU_VIRTUAL_ADDRESS)e->offset;
            if (e->kind == 1u) {
                cl->lpVtbl->SetComputeRootConstantBufferView(cl, e->binding, addr);
            } else {
                cl->lpVtbl->SetComputeRootUnorderedAccessView(cl, e->binding, addr);
            }
        }
    }
    if (bg && bg->push_constants_ptr && bg->push_constants_len > 0) {
        cl->lpVtbl->SetComputeRoot32BitConstants(
            cl, 0, (bg->push_constants_len + 3u) / 4u, bg->push_constants_ptr, 0);
    }
    cl->lpVtbl->Dispatch(cl, gx, gy, gz);
#else
    (void)cmd_ctx; (void)gx; (void)gy; (void)gz;
#endif
    return 0;
}

static inline int32_t tsfg_d3d12_dispatch_indirect(
    void* user_ctx, void* cmd_ctx, uint64_t pipeline,
    const TsfgGpuBindGroupDesc* bg, uint64_t args_buffer, size_t args_offset) {
    TsfgD3D12AdapterCtx* ctx = (TsfgD3D12AdapterCtx*)user_ctx;
    if (!ctx || pipeline == 0 || pipeline > ctx->pipeline_count ||
        args_buffer == 0 || args_buffer > ctx->buffer_count) return -2;
    if (!tsfg_d3d12_range_fits(args_offset, 12u, ctx->buffer_sizes[args_buffer - 1u])) return -2;
    int32_t bg_rc = tsfg_d3d12_validate_bg(ctx, bg);
    if (bg_rc != 0) return bg_rc;
#ifdef TSFG_GPU_D3D12_HAVE_SDK
    ID3D12GraphicsCommandList* cl = (ID3D12GraphicsCommandList*)cmd_ctx;
    if (!cl) return -2;
    cl->lpVtbl->SetComputeRootSignature(cl, ctx->bindless_root_sig);
    cl->lpVtbl->SetPipelineState(cl, ctx->pipelines[pipeline - 1u]);
    if (bg && bg->entries) {
        for (uint32_t i = 0; i < bg->binding_count; ++i) {
            const TsfgGpuBindingEntry* e = &bg->entries[i];
            if (e->is_bindless) continue;
            ID3D12Resource* res = ctx->buffers[e->buffer_handle - 1u];
            D3D12_GPU_VIRTUAL_ADDRESS addr = res->lpVtbl->GetGPUVirtualAddress(res) + (D3D12_GPU_VIRTUAL_ADDRESS)e->offset;
            if (e->kind == 1u) {
                cl->lpVtbl->SetComputeRootConstantBufferView(cl, e->binding, addr);
            } else {
                cl->lpVtbl->SetComputeRootUnorderedAccessView(cl, e->binding, addr);
            }
        }
    }
    if (bg && bg->push_constants_ptr && bg->push_constants_len > 0) {
        cl->lpVtbl->SetComputeRoot32BitConstants(
            cl, 0, (bg->push_constants_len + 3u) / 4u, bg->push_constants_ptr, 0);
    }
    cl->lpVtbl->ExecuteIndirect(
        cl, ctx->indirect_sig, 1, ctx->buffers[args_buffer - 1u], (UINT64)args_offset, NULL, 0);
#else
    (void)cmd_ctx;
#endif
    return 0;
}

static inline int32_t tsfg_d3d12_memory_barrier(void* user_ctx, void* cmd_ctx, uint32_t barrier_flags) {
    (void)user_ctx;
#ifdef TSFG_GPU_D3D12_HAVE_SDK
    ID3D12GraphicsCommandList* cl = (ID3D12GraphicsCommandList*)cmd_ctx;
    if (!cl) return -2;
    D3D12_RESOURCE_BARRIER b;
    memset(&b, 0, sizeof(b));
    b.Type = D3D12_RESOURCE_BARRIER_TYPE_UAV;
    cl->lpVtbl->ResourceBarrier(cl, 1, &b);
#else
    (void)cmd_ctx;
#endif
    (void)barrier_flags;
    return 0;
}

static inline int32_t tsfg_d3d12_readback_slice(
    void* user_ctx, void* cmd_ctx, uint64_t buffer,
    size_t src_offset, void* dst_ptr, size_t byte_len) {
    (void)cmd_ctx;
    TsfgD3D12AdapterCtx* ctx = (TsfgD3D12AdapterCtx*)user_ctx;
    if (!ctx || buffer == 0 || buffer > ctx->buffer_count || !dst_ptr) return -2;
    if (!tsfg_d3d12_range_fits(src_offset, byte_len, ctx->buffer_sizes[buffer - 1u])) return -2;
    if (byte_len == 0) return 0;
#ifdef TSFG_GPU_D3D12_HAVE_SDK
    ID3D12Resource* res = ctx->buffers[buffer - 1u];
    void* mapped = NULL;
    D3D12_RANGE range = {src_offset, src_offset + byte_len};
    if (FAILED(res->lpVtbl->Map(res, 0, &range, &mapped))) return -5;
    memcpy(dst_ptr, (const uint8_t*)mapped + src_offset, byte_len);
    D3D12_RANGE write_none = {0, 0};
    res->lpVtbl->Unmap(res, 0, &write_none);
#endif
    return 0;
}

static inline void tsfg_gpu_d3d12_fill_desc(TsfgComputeBackendDesc* out, TsfgD3D12AdapterCtx* ctx) {
    memset(out, 0, sizeof(*out));
    out->struct_size = (uint32_t)sizeof(TsfgComputeBackendDesc);
    out->backend_kind = TSFG_GPU_BACKEND_D3D12;
    out->flags = TSFG_GPU_CAP_BINDLESS_BUFFERS | TSFG_GPU_CAP_BINDLESS_TEXTURES |
                 TSFG_GPU_CAP_DISPATCH_INDIRECT | TSFG_GPU_CAP_SUBGROUPS | TSFG_GPU_CAP_FLOAT16;
    out->user_ctx = ctx;
    out->create_pipeline = tsfg_d3d12_create_pipeline;
    out->ensure_buffer = tsfg_d3d12_ensure_buffer;
    out->upload_slice = tsfg_d3d12_upload_slice;
    out->dispatch_3d = tsfg_d3d12_dispatch_3d;
    out->dispatch_indirect = tsfg_d3d12_dispatch_indirect;
    out->memory_barrier = tsfg_d3d12_memory_barrier;
    out->readback_slice = tsfg_d3d12_readback_slice;
}

#ifdef __cplusplus
}
#endif

#endif /* TSFG_GPU_D3D12_ADAPTER_H */
