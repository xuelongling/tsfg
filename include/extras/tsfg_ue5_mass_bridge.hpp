// SPDX-License-Identifier: MIT
// Header-only C++20 reference bridge for zero-copy Unreal Engine 5 InstancedStaticMesh / Mass
// bulk transform ingestion (`UInstancedStaticMeshComponent::BatchUpdateInstancesTransforms` and
// Mass `FTransformFragment` / `FMatrix` view contract).
// Converts `TsfgEcsColumnSpanView` (`Mat4f` AoS/fixed_blob/16-col SoA, or 7/10-col `Transform3D` SoA)
// into contiguous 16B-aligned bulk buffers with 1 single submit call per frame (0 per-entity script calls).
//
// Zero Unreal Engine headers required. Example UE5 adapter:
//   struct Ue5IsmSink {
//       UInstancedStaticMeshComponent* ism = nullptr;
//       void batch_update_instances_transforms(const tsfg::extras::ue5::Ue5Transform3d* items, uint32_t count) {
//           TArrayView<const FTransform> view(reinterpret_cast<const FTransform*>(items), static_cast<int32>(count));
//           ism->BatchUpdateInstancesTransforms(0, view, /*bWorldSpace=*/true, /*bMarkRenderStateDirty=*/true, false);
//       }
//   };
#ifndef TSFG_EXTRAS_UE5_MASS_BRIDGE_HPP
#define TSFG_EXTRAS_UE5_MASS_BRIDGE_HPP

#include "../tsfg_runtime.h"

#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <vector>

namespace tsfg::extras::ue5 {

enum class Mat4Layout : uint8_t {
    ColumnMajor = 0, // m[col * 4 + row] (tsfg / Vulkan / OpenGL; matches UE5 row-vector FMatrix flat layout)
    RowMajor = 1,    // m[row * 4 + col] (basis in rows 0..2, translation in col 3; transposed into UE5 FMatrix)
};

struct Mat4SourceConfig {
    uint32_t field_index = 0;
    bool use_aos_if_no_soa = true;
    Mat4Layout layout = Mat4Layout::ColumnMajor;
};

struct Transform3DSoaLayout {
    uint32_t px = 0;
    uint32_t py = 1;
    uint32_t pz = 2;
    uint32_t qx = 3;
    uint32_t qy = 4;
    uint32_t qz = 5;
    uint32_t qw = 6;
    uint32_t sx = 7;
    uint32_t sy = 8;
    uint32_t sz = 9;
    bool has_scale = true;
};

// Mirrors UE5 FMatrix44f / FMatrix44d row-vector layout (translation in m[12..14]).
struct alignas(16) Ue5Matrix44f {
    float m[16];
};
static_assert(sizeof(Ue5Matrix44f) == 64 && alignof(Ue5Matrix44f) == 16);

struct alignas(16) Ue5Matrix44d {
    double m[16];
};
static_assert(sizeof(Ue5Matrix44d) == 128 && alignof(Ue5Matrix44d) == 16);

// Mirrors UE5 SIMD FTransform3f (48B) / FTransform3d (96B) layout: rot(xyzw), translation(xyz,0), scale(xyz,0).
struct alignas(16) Ue5Transform3f {
    float rot[4];
    float translation[4];
    float scale[4];
};
static_assert(sizeof(Ue5Transform3f) == 48 && alignof(Ue5Transform3f) == 16);

struct alignas(16) Ue5Transform3d {
    double rot[4];
    double translation[4];
    double scale[4];
};
static_assert(sizeof(Ue5Transform3d) == 96 && alignof(Ue5Transform3d) == 16);

// Non-owning Mass Entity fragment chunk view mirroring `FMassExecutionContext::GetMutableFragmentView`.
template <typename TransformT>
struct MassTransformChunkView {
    const TransformT* transforms = nullptr;
    uint32_t count = 0;
    uint32_t archetype_id = 0;
    uint64_t chunk_id = 0;
    uint64_t last_changed_tick = 0;
};

struct SyncResult {
    int32_t status = 0;
    uint32_t chunks_visited = 0;
    uint64_t rows_visited = 0;
    uint32_t instances_written = 0;
    uint32_t submit_calls = 0;
};

template <typename Sink, typename TransformT>
concept IsmTransformBatchSink = requires(
    Sink& sink,
    const TransformT* transforms,
    uint32_t instance_count
) {
    sink.batch_update_instances_transforms(transforms, instance_count);
};

template <typename Sink, typename MatrixT>
concept MatrixBatchSink = requires(
    Sink& sink,
    const MatrixT* matrices,
    uint32_t instance_count
) {
    sink.submit_instance_matrices(matrices, instance_count);
};

inline bool is_16byte_aligned(const void* ptr) noexcept {
    return (reinterpret_cast<std::uintptr_t>(ptr) & 15u) == 0u;
}

inline float load_f32(const uint8_t* ptr) noexcept {
    float v = 0.0f;
    std::memcpy(&v, ptr, sizeof(v));
    return v;
}

inline void pack_mat4_to_ue5_matrix(
    const float* m16,
    Ue5Matrix44f& out,
    Mat4Layout layout = Mat4Layout::ColumnMajor
) noexcept {
    if (layout == Mat4Layout::ColumnMajor) {
        std::memcpy(out.m, m16, sizeof(out.m));
    } else {
        for (int r = 0; r < 4; ++r) {
            for (int c = 0; c < 4; ++c) {
                out.m[c * 4 + r] = m16[r * 4 + c];
            }
        }
    }
}

inline void pack_mat4_to_ue5_matrix(
    const float* m16,
    Ue5Matrix44d& out,
    Mat4Layout layout = Mat4Layout::ColumnMajor
) noexcept {
    if (layout == Mat4Layout::ColumnMajor) {
        for (int i = 0; i < 16; ++i) {
            out.m[i] = static_cast<double>(m16[i]);
        }
    } else {
        for (int r = 0; r < 4; ++r) {
            for (int c = 0; c < 4; ++c) {
                out.m[c * 4 + r] = static_cast<double>(m16[r * 4 + c]);
            }
        }
    }
}

template <typename MatrixT>
inline void pack_trs_to_ue5_matrix(
    float px, float py, float pz,
    float qx, float qy, float qz, float qw,
    float sx, float sy, float sz,
    MatrixT& out
) noexcept {
    using Scalar = std::remove_reference_t<decltype(out.m[0])>;
    const float xx = qx * qx;
    const float yy = qy * qy;
    const float zz = qz * qz;
    const float xy = qx * qy;
    const float xz = qx * qz;
    const float yz = qy * qz;
    const float wx = qw * qx;
    const float wy = qw * qy;
    const float wz = qw * qz;

    out.m[0] = static_cast<Scalar>((1.0f - 2.0f * (yy + zz)) * sx);
    out.m[1] = static_cast<Scalar>((2.0f * (xy + wz)) * sx);
    out.m[2] = static_cast<Scalar>((2.0f * (xz - wy)) * sx);
    out.m[3] = static_cast<Scalar>(0);

    out.m[4] = static_cast<Scalar>((2.0f * (xy - wz)) * sy);
    out.m[5] = static_cast<Scalar>((1.0f - 2.0f * (xx + zz)) * sy);
    out.m[6] = static_cast<Scalar>((2.0f * (yz + wx)) * sy);
    out.m[7] = static_cast<Scalar>(0);

    out.m[8] = static_cast<Scalar>((2.0f * (xz + wy)) * sz);
    out.m[9] = static_cast<Scalar>((2.0f * (yz - wx)) * sz);
    out.m[10] = static_cast<Scalar>((1.0f - 2.0f * (xx + yy)) * sz);
    out.m[11] = static_cast<Scalar>(0);

    out.m[12] = static_cast<Scalar>(px);
    out.m[13] = static_cast<Scalar>(py);
    out.m[14] = static_cast<Scalar>(pz);
    out.m[15] = static_cast<Scalar>(1);
}

// Decompose an affine Mat4f into UE5 FTransform (rot xyzw, translation xyz0, scale xyz0).
template <typename TransformT>
inline void decompose_mat4_to_ue5_transform(
    const float* m16,
    TransformT& out,
    Mat4Layout layout = Mat4Layout::ColumnMajor
) noexcept {
    using Scalar = std::remove_reference_t<decltype(out.rot[0])>;
    Ue5Matrix44f colm{};
    pack_mat4_to_ue5_matrix(m16, colm, layout);

    const float c0x = colm.m[0], c0y = colm.m[1], c0z = colm.m[2];
    const float c1x = colm.m[4], c1y = colm.m[5], c1z = colm.m[6];
    const float c2x = colm.m[8], c2y = colm.m[9], c2z = colm.m[10];

    const float sx = std::sqrt(c0x * c0x + c0y * c0y + c0z * c0z);
    const float sy = std::sqrt(c1x * c1x + c1y * c1y + c1z * c1z);
    const float sz = std::sqrt(c2x * c2x + c2y * c2y + c2z * c2z);
    const float inv_sx = (sx > 1e-8f) ? (1.0f / sx) : 0.0f;
    const float inv_sy = (sy > 1e-8f) ? (1.0f / sy) : 0.0f;
    const float inv_sz = (sz > 1e-8f) ? (1.0f / sz) : 0.0f;

    const float r00 = c0x * inv_sx, r10 = c0y * inv_sx, r20 = c0z * inv_sx;
    const float r01 = c1x * inv_sy, r11 = c1y * inv_sy, r21 = c1z * inv_sy;
    const float r02 = c2x * inv_sz, r12 = c2y * inv_sz, r22 = c2z * inv_sz;

    float qx = 0.0f, qy = 0.0f, qz = 0.0f, qw = 1.0f;
    if ((sx > 1e-8f) && (sy > 1e-8f) && (sz > 1e-8f)) {
        const float trace = r00 + r11 + r22;
        if (trace > 0.0f) {
            const float s = std::sqrt(std::fmax(0.0f, trace + 1.0f)) * 2.0f;
            if (s > 1e-8f) {
                qw = 0.25f * s;
                qx = (r21 - r12) / s;
                qy = (r02 - r20) / s;
                qz = (r10 - r01) / s;
            }
        } else if (r00 > r11 && r00 > r22) {
            const float s = std::sqrt(std::fmax(0.0f, 1.0f + r00 - r11 - r22)) * 2.0f;
            if (s > 1e-8f) {
                qw = (r21 - r12) / s;
                qx = 0.25f * s;
                qy = (r01 + r10) / s;
                qz = (r02 + r20) / s;
            }
        } else if (r11 > r22) {
            const float s = std::sqrt(std::fmax(0.0f, 1.0f + r11 - r00 - r22)) * 2.0f;
            if (s > 1e-8f) {
                qw = (r02 - r20) / s;
                qx = (r01 + r10) / s;
                qy = 0.25f * s;
                qz = (r12 + r21) / s;
            }
        } else {
            const float s = std::sqrt(std::fmax(0.0f, 1.0f + r22 - r00 - r11)) * 2.0f;
            if (s > 1e-8f) {
                qw = (r10 - r01) / s;
                qx = (r02 + r20) / s;
                qy = (r12 + r21) / s;
                qz = 0.25f * s;
            }
        }
        const float qn = std::sqrt(qx * qx + qy * qy + qz * qz + qw * qw);
        if (qn > 1e-8f && std::isfinite(qn)) {
            const float inv_qn = 1.0f / qn;
            qx *= inv_qn;
            qy *= inv_qn;
            qz *= inv_qn;
            qw *= inv_qn;
        } else {
            qx = 0.0f;
            qy = 0.0f;
            qz = 0.0f;
            qw = 1.0f;
        }
    }

    out.rot[0] = static_cast<Scalar>(qx);
    out.rot[1] = static_cast<Scalar>(qy);
    out.rot[2] = static_cast<Scalar>(qz);
    out.rot[3] = static_cast<Scalar>(qw);
    out.translation[0] = static_cast<Scalar>(colm.m[12]);
    out.translation[1] = static_cast<Scalar>(colm.m[13]);
    out.translation[2] = static_cast<Scalar>(colm.m[14]);
    out.translation[3] = static_cast<Scalar>(0);
    out.scale[0] = static_cast<Scalar>(sx);
    out.scale[1] = static_cast<Scalar>(sy);
    out.scale[2] = static_cast<Scalar>(sz);
    out.scale[3] = static_cast<Scalar>(0);
}

template <typename TransformT>
inline void pack_trs_to_ue5_transform(
    float px, float py, float pz,
    float qx, float qy, float qz, float qw,
    float sx, float sy, float sz,
    TransformT& out
) noexcept {
    using Scalar = std::remove_reference_t<decltype(out.rot[0])>;
    out.rot[0] = static_cast<Scalar>(qx);
    out.rot[1] = static_cast<Scalar>(qy);
    out.rot[2] = static_cast<Scalar>(qz);
    out.rot[3] = static_cast<Scalar>(qw);
    out.translation[0] = static_cast<Scalar>(px);
    out.translation[1] = static_cast<Scalar>(py);
    out.translation[2] = static_cast<Scalar>(pz);
    out.translation[3] = static_cast<Scalar>(0);
    out.scale[0] = static_cast<Scalar>(sx);
    out.scale[1] = static_cast<Scalar>(sy);
    out.scale[2] = static_cast<Scalar>(sz);
    out.scale[3] = static_cast<Scalar>(0);
}

namespace detail {

template <typename ElemT, typename EmitFn>
inline bool visit_mat4_rows(
    const TsfgEcsColumnSpanView& view,
    std::vector<ElemT>& out_buffer,
    const Mat4SourceConfig& cfg,
    EmitFn&& emit_fn
) {
    if (view.struct_size < sizeof(TsfgEcsColumnSpanView)) {
        return false;
    }
    if (view.row_count == 0u) {
        return true;
    }

    const std::size_t count = view.row_count;
    const std::size_t base = out_buffer.size();

    if (view.field_count == 16u && view.soa_columns != nullptr && view.soa_column_strides != nullptr &&
        view.soa_column_strides[0] >= sizeof(float)) {
        for (uint32_t c = 0; c < 16u; ++c) {
            if (view.soa_columns[c] == nullptr || view.soa_column_strides[c] < sizeof(float)) {
                return false;
            }
        }
        out_buffer.resize(base + count);
        float m16[16];
        for (std::size_t r = 0; r < count; ++r) {
            for (uint32_t c = 0; c < 16u; ++c) {
                m16[c] = load_f32(view.soa_columns[c] + r * view.soa_column_strides[c]);
            }
            emit_fn(m16, out_buffer[base + r], cfg.layout);
        }
        return true;
    }

    if (view.field_count > cfg.field_index && view.soa_columns != nullptr && view.soa_column_strides != nullptr) {
        const uint8_t* col_ptr = view.soa_columns[cfg.field_index];
        const std::size_t col_stride = view.soa_column_strides[cfg.field_index];
        if (col_ptr != nullptr && col_stride >= 16u * sizeof(float)) {
            out_buffer.resize(base + count);
            float m16[16];
            for (std::size_t r = 0; r < count; ++r) {
                std::memcpy(m16, col_ptr + r * col_stride, sizeof(m16));
                emit_fn(m16, out_buffer[base + r], cfg.layout);
            }
            return true;
        }
    }

    if (cfg.use_aos_if_no_soa && view.field_count == 0u && view.aos_data != nullptr &&
        view.elem_stride >= 16u * sizeof(float)) {
        out_buffer.resize(base + count);
        float m16[16];
        for (std::size_t r = 0; r < count; ++r) {
            std::memcpy(m16, view.aos_data + r * static_cast<std::size_t>(view.elem_stride), sizeof(m16));
            emit_fn(m16, out_buffer[base + r], cfg.layout);
        }
        return true;
    }

    return false;
}

template <typename ElemT, typename EmitFn>
inline bool visit_trs_rows(
    const TsfgEcsColumnSpanView& view,
    std::vector<ElemT>& out_buffer,
    const Transform3DSoaLayout& layout,
    EmitFn&& emit_fn
) {
    if (view.struct_size < sizeof(TsfgEcsColumnSpanView)) {
        return false;
    }
    if (view.row_count == 0u) {
        return true;
    }
    if (view.soa_columns == nullptr || view.soa_column_strides == nullptr) {
        return false;
    }

    uint32_t max_idx = layout.px;
    for (uint32_t idx : {layout.py, layout.pz, layout.qx, layout.qy, layout.qz, layout.qw}) {
        if (idx > max_idx) max_idx = idx;
    }
    if (layout.has_scale) {
        for (uint32_t idx : {layout.sx, layout.sy, layout.sz}) {
            if (idx > max_idx) max_idx = idx;
        }
    }
    if (max_idx >= view.field_count) {
        return false;
    }

    const uint8_t* c_px = view.soa_columns[layout.px];
    const uint8_t* c_py = view.soa_columns[layout.py];
    const uint8_t* c_pz = view.soa_columns[layout.pz];
    const uint8_t* c_qx = view.soa_columns[layout.qx];
    const uint8_t* c_qy = view.soa_columns[layout.qy];
    const uint8_t* c_qz = view.soa_columns[layout.qz];
    const uint8_t* c_qw = view.soa_columns[layout.qw];
    const std::size_t s_px = view.soa_column_strides[layout.px];
    const std::size_t s_py = view.soa_column_strides[layout.py];
    const std::size_t s_pz = view.soa_column_strides[layout.pz];
    const std::size_t s_qx = view.soa_column_strides[layout.qx];
    const std::size_t s_qy = view.soa_column_strides[layout.qy];
    const std::size_t s_qz = view.soa_column_strides[layout.qz];
    const std::size_t s_qw = view.soa_column_strides[layout.qw];
    if (!c_px || !c_py || !c_pz || !c_qx || !c_qy || !c_qz || !c_qw ||
        s_px < 4u || s_py < 4u || s_pz < 4u || s_qx < 4u || s_qy < 4u || s_qz < 4u || s_qw < 4u) {
        return false;
    }

    const uint8_t* c_sx = layout.has_scale ? view.soa_columns[layout.sx] : nullptr;
    const uint8_t* c_sy = layout.has_scale ? view.soa_columns[layout.sy] : nullptr;
    const uint8_t* c_sz = layout.has_scale ? view.soa_columns[layout.sz] : nullptr;
    const std::size_t s_sx = layout.has_scale ? view.soa_column_strides[layout.sx] : 0u;
    const std::size_t s_sy = layout.has_scale ? view.soa_column_strides[layout.sy] : 0u;
    const std::size_t s_sz = layout.has_scale ? view.soa_column_strides[layout.sz] : 0u;
    if (layout.has_scale && (!c_sx || !c_sy || !c_sz || s_sx < 4u || s_sy < 4u || s_sz < 4u)) {
        return false;
    }

    const std::size_t count = view.row_count;
    const std::size_t base = out_buffer.size();
    out_buffer.resize(base + count);
    for (std::size_t r = 0; r < count; ++r) {
        const float sx = layout.has_scale ? load_f32(c_sx + r * s_sx) : 1.0f;
        const float sy = layout.has_scale ? load_f32(c_sy + r * s_sy) : 1.0f;
        const float sz = layout.has_scale ? load_f32(c_sz + r * s_sz) : 1.0f;
        emit_fn(
            load_f32(c_px + r * s_px),
            load_f32(c_py + r * s_py),
            load_f32(c_pz + r * s_pz),
            load_f32(c_qx + r * s_qx),
            load_f32(c_qy + r * s_qy),
            load_f32(c_qz + r * s_qz),
            load_f32(c_qw + r * s_qw),
            sx, sy, sz,
            out_buffer[base + r]
        );
    }
    return true;
}

} // namespace detail

// Reusable per-frame staging bridge for UE5 `UInstancedStaticMeshComponent::BatchUpdateInstancesTransforms`
// and Mass Fragment views (1 single bulk submit call per frame).
template <typename TransformT = Ue5Transform3d>
class IsmTransformBulkBridge {
public:
    void reserve_instances(std::size_t max_instances) {
        staging_.reserve(max_instances);
    }

    void reset() noexcept {
        staging_.clear();
    }

    bool ingest_mat4(const TsfgEcsColumnSpanView& view, const Mat4SourceConfig& cfg = {}) {
        return detail::visit_mat4_rows(
            view, staging_, cfg,
            [](const float* m16, TransformT& dst, Mat4Layout layout) {
                decompose_mat4_to_ue5_transform(m16, dst, layout);
            }
        );
    }

    bool ingest_trs_soa(const TsfgEcsColumnSpanView& view, const Transform3DSoaLayout& layout = {}) {
        return detail::visit_trs_rows(
            view, staging_, layout,
            [](float px, float py, float pz, float qx, float qy, float qz, float qw,
               float sx, float sy, float sz, TransformT& dst) {
                pack_trs_to_ue5_transform(px, py, pz, qx, qy, qz, qw, sx, sy, sz, dst);
            }
        );
    }

    MassTransformChunkView<TransformT> as_mass_view(
        uint32_t archetype_id = 0,
        uint64_t chunk_id = 0,
        uint64_t last_changed_tick = 0
    ) const noexcept {
        return {staging_.data(), static_cast<uint32_t>(staging_.size()), archetype_id, chunk_id, last_changed_tick};
    }

    template <typename Sink>
        requires IsmTransformBatchSink<Sink, TransformT>
    uint32_t flush(Sink& sink) {
        if (staging_.empty()) {
            return 0u;
        }
        sink.batch_update_instances_transforms(staging_.data(), static_cast<uint32_t>(staging_.size()));
        return 1u;
    }

    template <typename Sink>
        requires IsmTransformBatchSink<Sink, TransformT>
    SyncResult sync_mat4(
        TsfgEngineHandle eng,
        uint32_t comp_id,
        uint64_t min_changed_tick,
        Sink& sink,
        const Mat4SourceConfig& cfg = {}
    ) {
        reset();
        VisitorCtx<Mat4SourceConfig> ctx{this, cfg};
        SyncResult res{};
        res.status = tsfg_ecs_iter_component_columns_ro(
            eng, comp_id, min_changed_tick, &IsmTransformBulkBridge::visit_mat4, &ctx,
            &res.chunks_visited, &res.rows_visited
        );
        res.instances_written = static_cast<uint32_t>(staging_.size());
        if (res.status == 0 && !staging_.empty()) {
            res.submit_calls = flush(sink);
        }
        return res;
    }

    template <typename Sink>
        requires IsmTransformBatchSink<Sink, TransformT>
    SyncResult sync_trs_soa(
        TsfgEngineHandle eng,
        uint32_t comp_id,
        uint64_t min_changed_tick,
        Sink& sink,
        const Transform3DSoaLayout& layout = {}
    ) {
        reset();
        VisitorCtx<Transform3DSoaLayout> ctx{this, layout};
        SyncResult res{};
        res.status = tsfg_ecs_iter_component_columns_ro(
            eng, comp_id, min_changed_tick, &IsmTransformBulkBridge::visit_trs, &ctx,
            &res.chunks_visited, &res.rows_visited
        );
        res.instances_written = static_cast<uint32_t>(staging_.size());
        if (res.status == 0 && !staging_.empty()) {
            res.submit_calls = flush(sink);
        }
        return res;
    }

    const std::vector<TransformT>& buffer() const noexcept { return staging_; }
    const TransformT* data() const noexcept { return staging_.data(); }
    uint32_t instance_count() const noexcept { return static_cast<uint32_t>(staging_.size()); }

private:
    template <typename ConfigT>
    struct VisitorCtx {
        IsmTransformBulkBridge* self;
        ConfigT cfg;
    };

    static int32_t visit_mat4(const TsfgEcsColumnSpanView* view, void* user_ctx) {
        if (!view || !user_ctx) return -2;
        auto* ctx = static_cast<VisitorCtx<Mat4SourceConfig>*>(user_ctx);
        return ctx->self->ingest_mat4(*view, ctx->cfg) ? 0 : -4;
    }

    static int32_t visit_trs(const TsfgEcsColumnSpanView* view, void* user_ctx) {
        if (!view || !user_ctx) return -2;
        auto* ctx = static_cast<VisitorCtx<Transform3DSoaLayout>*>(user_ctx);
        return ctx->self->ingest_trs_soa(*view, ctx->cfg) ? 0 : -4;
    }

    std::vector<TransformT> staging_;
};

// Reusable per-frame staging bridge for UE5 `FMatrix44f` / `FMatrix44d` GPU instance buffers.
template <typename MatrixT = Ue5Matrix44f>
class MatrixBulkBridge {
public:
    void reserve_instances(std::size_t max_instances) {
        staging_.reserve(max_instances);
    }

    void reset() noexcept {
        staging_.clear();
    }

    bool ingest_mat4(const TsfgEcsColumnSpanView& view, const Mat4SourceConfig& cfg = {}) {
        return detail::visit_mat4_rows(
            view, staging_, cfg,
            [](const float* m16, MatrixT& dst, Mat4Layout layout) {
                pack_mat4_to_ue5_matrix(m16, dst, layout);
            }
        );
    }

    bool ingest_trs_soa(const TsfgEcsColumnSpanView& view, const Transform3DSoaLayout& layout = {}) {
        return detail::visit_trs_rows(
            view, staging_, layout,
            [](float px, float py, float pz, float qx, float qy, float qz, float qw,
               float sx, float sy, float sz, MatrixT& dst) {
                pack_trs_to_ue5_matrix(px, py, pz, qx, qy, qz, qw, sx, sy, sz, dst);
            }
        );
    }

    template <typename Sink>
        requires MatrixBatchSink<Sink, MatrixT>
    uint32_t flush(Sink& sink) {
        if (staging_.empty()) {
            return 0u;
        }
        sink.submit_instance_matrices(staging_.data(), static_cast<uint32_t>(staging_.size()));
        return 1u;
    }

    template <typename Sink>
        requires MatrixBatchSink<Sink, MatrixT>
    SyncResult sync_mat4(
        TsfgEngineHandle eng,
        uint32_t comp_id,
        uint64_t min_changed_tick,
        Sink& sink,
        const Mat4SourceConfig& cfg = {}
    ) {
        reset();
        VisitorCtx<Mat4SourceConfig> ctx{this, cfg};
        SyncResult res{};
        res.status = tsfg_ecs_iter_component_columns_ro(
            eng, comp_id, min_changed_tick, &MatrixBulkBridge::visit_mat4, &ctx,
            &res.chunks_visited, &res.rows_visited
        );
        res.instances_written = static_cast<uint32_t>(staging_.size());
        if (res.status == 0 && !staging_.empty()) {
            res.submit_calls = flush(sink);
        }
        return res;
    }

    template <typename Sink>
        requires MatrixBatchSink<Sink, MatrixT>
    SyncResult sync_trs_soa(
        TsfgEngineHandle eng,
        uint32_t comp_id,
        uint64_t min_changed_tick,
        Sink& sink,
        const Transform3DSoaLayout& layout = {}
    ) {
        reset();
        VisitorCtx<Transform3DSoaLayout> ctx{this, layout};
        SyncResult res{};
        res.status = tsfg_ecs_iter_component_columns_ro(
            eng, comp_id, min_changed_tick, &MatrixBulkBridge::visit_trs, &ctx,
            &res.chunks_visited, &res.rows_visited
        );
        res.instances_written = static_cast<uint32_t>(staging_.size());
        if (res.status == 0 && !staging_.empty()) {
            res.submit_calls = flush(sink);
        }
        return res;
    }

    const std::vector<MatrixT>& buffer() const noexcept { return staging_; }
    const MatrixT* data() const noexcept { return staging_.data(); }
    uint32_t instance_count() const noexcept { return static_cast<uint32_t>(staging_.size()); }

private:
    template <typename ConfigT>
    struct VisitorCtx {
        MatrixBulkBridge* self;
        ConfigT cfg;
    };

    static int32_t visit_mat4(const TsfgEcsColumnSpanView* view, void* user_ctx) {
        if (!view || !user_ctx) return -2;
        auto* ctx = static_cast<VisitorCtx<Mat4SourceConfig>*>(user_ctx);
        return ctx->self->ingest_mat4(*view, ctx->cfg) ? 0 : -4;
    }

    static int32_t visit_trs(const TsfgEcsColumnSpanView* view, void* user_ctx) {
        if (!view || !user_ctx) return -2;
        auto* ctx = static_cast<VisitorCtx<Transform3DSoaLayout>*>(user_ctx);
        return ctx->self->ingest_trs_soa(*view, ctx->cfg) ? 0 : -4;
    }

    std::vector<MatrixT> staging_;
};

} // namespace tsfg::extras::ue5

#endif // TSFG_EXTRAS_UE5_MASS_BRIDGE_HPP
