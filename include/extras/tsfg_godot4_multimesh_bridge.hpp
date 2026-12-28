// SPDX-License-Identifier: MIT
// Header-only C++20 reference bridge for zero-copy Godot 4 Stage B MultiMesh bulk transform upload.
// Converts `TsfgEcsColumnSpanView` (`Mat4f` AoS/fixed_blob/16-col SoA, or 7/10-col `Transform3D` SoA)
// into Godot 4 `RenderingServer::multimesh_set_buffer` layout (12 floats per instance, row-major 3x4
// basis + origin) and flushes the full frame in 1 single bulk submit call (0 per-entity script calls).
//
// Zero Godot SDK headers required. Example Godot 4 adapter:
//   struct GodotMultiMeshSink {
//       godot::RID multimesh;
//       void submit_multimesh_buffer(const float* data, std::size_t float_count, uint32_t) {
//           godot::PackedFloat32Array arr;
//           arr.resize(static_cast<int64_t>(float_count));
//           std::memcpy(arr.ptrw(), data, float_count * sizeof(float));
//           godot::RenderingServer::get_singleton()->multimesh_set_buffer(multimesh, arr);
//       }
//   };
#ifndef TSFG_EXTRAS_GODOT4_MULTIMESH_BRIDGE_HPP
#define TSFG_EXTRAS_GODOT4_MULTIMESH_BRIDGE_HPP

#include "../tsfg_runtime.h"

#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <vector>

namespace tsfg::extras::godot4 {

inline constexpr std::size_t kFloatsPerInstance = 12u;

enum class Mat4Layout : uint8_t {
    ColumnMajor = 0, // m[col * 4 + row] (tsfg / Vulkan / OpenGL / GLM)
    RowMajor = 1,    // m[row * 4 + col] (basis in rows 0..2, origin in col 3)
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

struct SyncResult {
    int32_t status = 0;
    uint32_t chunks_visited = 0;
    uint64_t rows_visited = 0;
    uint32_t instances_written = 0;
    uint32_t submit_calls = 0;
};

template <typename Sink>
concept MultiMeshSink = requires(
    Sink& sink,
    const float* data,
    std::size_t float_count,
    uint32_t instance_count
) {
    sink.submit_multimesh_buffer(data, float_count, instance_count);
};

inline bool is_16byte_aligned(const void* ptr) noexcept {
    return (reinterpret_cast<std::uintptr_t>(ptr) & 15u) == 0u;
}

inline float load_f32(const uint8_t* ptr) noexcept {
    float v = 0.0f;
    std::memcpy(&v, ptr, sizeof(v));
    return v;
}

// Godot 4 3D MultiMesh buffer layout (12 floats per instance, no color/custom data):
//   [basis.x.x, basis.y.x, basis.z.x, origin.x,
//    basis.x.y, basis.y.y, basis.z.y, origin.y,
//    basis.x.z, basis.y.z, basis.z.z, origin.z]
inline void pack_mat4_to_godot_3x4(
    const float* m16,
    float* dst12,
    Mat4Layout layout = Mat4Layout::ColumnMajor
) noexcept {
    if (layout == Mat4Layout::ColumnMajor) {
        dst12[0] = m16[0];
        dst12[1] = m16[4];
        dst12[2] = m16[8];
        dst12[3] = m16[12];
        dst12[4] = m16[1];
        dst12[5] = m16[5];
        dst12[6] = m16[9];
        dst12[7] = m16[13];
        dst12[8] = m16[2];
        dst12[9] = m16[6];
        dst12[10] = m16[10];
        dst12[11] = m16[14];
    } else {
        std::memcpy(dst12, m16, kFloatsPerInstance * sizeof(float));
    }
}

inline void pack_trs_to_godot_3x4(
    float px, float py, float pz,
    float qx, float qy, float qz, float qw,
    float sx, float sy, float sz,
    float* dst12
) noexcept {
    const float xx = qx * qx;
    const float yy = qy * qy;
    const float zz = qz * qz;
    const float xy = qx * qy;
    const float xz = qx * qz;
    const float yz = qy * qz;
    const float wx = qw * qx;
    const float wy = qw * qy;
    const float wz = qw * qz;

    dst12[0] = (1.0f - 2.0f * (yy + zz)) * sx;
    dst12[1] = (2.0f * (xy - wz)) * sy;
    dst12[2] = (2.0f * (xz + wy)) * sz;
    dst12[3] = px;

    dst12[4] = (2.0f * (xy + wz)) * sx;
    dst12[5] = (1.0f - 2.0f * (xx + zz)) * sy;
    dst12[6] = (2.0f * (yz - wx)) * sz;
    dst12[7] = py;

    dst12[8] = (2.0f * (xz - wy)) * sx;
    dst12[9] = (2.0f * (yz + wx)) * sy;
    dst12[10] = (1.0f - 2.0f * (xx + yy)) * sz;
    dst12[11] = pz;
}

inline bool ingest_mat4_span(
    const TsfgEcsColumnSpanView& view,
    std::vector<float>& out_buffer,
    const Mat4SourceConfig& cfg = {}
) {
    if (view.struct_size < sizeof(TsfgEcsColumnSpanView) || view.row_count == 0) {
        return view.struct_size >= sizeof(TsfgEcsColumnSpanView) && view.row_count == 0;
    }

    const std::size_t count = view.row_count;
    const std::size_t base = out_buffer.size();

    // Case 1: 16-column SoA scalar float representation (m0..m15 each in a contiguous column).
    if (view.field_count == 16u && view.soa_columns != nullptr && view.soa_column_strides != nullptr &&
        view.soa_column_strides[0] >= sizeof(float)) {
        for (uint32_t c = 0; c < 16u; ++c) {
            if (view.soa_columns[c] == nullptr || view.soa_column_strides[c] < sizeof(float)) {
                return false;
            }
        }
        out_buffer.resize(base + count * kFloatsPerInstance);
        float* dst = out_buffer.data() + base;
        float m16[16];
        for (std::size_t r = 0; r < count; ++r) {
            for (uint32_t c = 0; c < 16u; ++c) {
                m16[c] = load_f32(view.soa_columns[c] + r * view.soa_column_strides[c]);
            }
            pack_mat4_to_godot_3x4(m16, dst + r * kFloatsPerInstance, cfg.layout);
        }
        return true;
    }

    // Case 2: Single packed Mat4f `fixed_blob` SoA column (>= 64B stride).
    if (view.field_count > cfg.field_index && view.soa_columns != nullptr && view.soa_column_strides != nullptr) {
        const uint8_t* col_ptr = view.soa_columns[cfg.field_index];
        const std::size_t col_stride = view.soa_column_strides[cfg.field_index];
        if (col_ptr != nullptr && col_stride >= 16u * sizeof(float)) {
            out_buffer.resize(base + count * kFloatsPerInstance);
            float* dst = out_buffer.data() + base;
            float m16[16];
            for (std::size_t r = 0; r < count; ++r) {
                std::memcpy(m16, col_ptr + r * col_stride, sizeof(m16));
                pack_mat4_to_godot_3x4(m16, dst + r * kFloatsPerInstance, cfg.layout);
            }
            return true;
        }
    }

    // Case 3: Raw-byte AoS Mat4f component (`field_count == 0`, `elem_stride >= 64`).
    if (cfg.use_aos_if_no_soa && view.field_count == 0u && view.aos_data != nullptr &&
        view.elem_stride >= 16u * sizeof(float)) {
        out_buffer.resize(base + count * kFloatsPerInstance);
        float* dst = out_buffer.data() + base;
        float m16[16];
        for (std::size_t r = 0; r < count; ++r) {
            std::memcpy(m16, view.aos_data + r * static_cast<std::size_t>(view.elem_stride), sizeof(m16));
            pack_mat4_to_godot_3x4(m16, dst + r * kFloatsPerInstance, cfg.layout);
        }
        return true;
    }

    return false;
}

inline bool ingest_trs_soa_span(
    const TsfgEcsColumnSpanView& view,
    std::vector<float>& out_buffer,
    const Transform3DSoaLayout& layout = {}
) {
    if (view.struct_size < sizeof(TsfgEcsColumnSpanView)) {
        return false;
    }
    if (view.row_count == 0) {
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
    out_buffer.resize(base + count * kFloatsPerInstance);
    float* dst = out_buffer.data() + base;

    for (std::size_t r = 0; r < count; ++r) {
        const float sx = layout.has_scale ? load_f32(c_sx + r * s_sx) : 1.0f;
        const float sy = layout.has_scale ? load_f32(c_sy + r * s_sy) : 1.0f;
        const float sz = layout.has_scale ? load_f32(c_sz + r * s_sz) : 1.0f;
        pack_trs_to_godot_3x4(
            load_f32(c_px + r * s_px),
            load_f32(c_py + r * s_py),
            load_f32(c_pz + r * s_pz),
            load_f32(c_qx + r * s_qx),
            load_f32(c_qy + r * s_qy),
            load_f32(c_qz + r * s_qz),
            load_f32(c_qw + r * s_qw),
            sx, sy, sz,
            dst + r * kFloatsPerInstance
        );
    }
    return true;
}

// Reusable per-frame staging buffer producing exactly 1 bulk MultiMesh submit call per frame.
class MultiMeshBulkBridge {
public:
    void reserve_instances(std::size_t max_instances) {
        staging_.reserve(max_instances * kFloatsPerInstance);
    }

    void reset() noexcept {
        staging_.clear();
        instances_written_ = 0u;
    }

    bool ingest_mat4(const TsfgEcsColumnSpanView& view, const Mat4SourceConfig& cfg = {}) {
        if (!ingest_mat4_span(view, staging_, cfg)) {
            return false;
        }
        instances_written_ += view.row_count;
        return true;
    }

    bool ingest_trs_soa(const TsfgEcsColumnSpanView& view, const Transform3DSoaLayout& layout = {}) {
        if (!ingest_trs_soa_span(view, staging_, layout)) {
            return false;
        }
        instances_written_ += view.row_count;
        return true;
    }

    template <MultiMeshSink Sink>
    uint32_t flush(Sink& sink) {
        if (instances_written_ == 0u) {
            return 0u;
        }
        sink.submit_multimesh_buffer(staging_.data(), staging_.size(), instances_written_);
        return 1u;
    }

    template <MultiMeshSink Sink>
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
            eng, comp_id, min_changed_tick, &MultiMeshBulkBridge::visit_mat4, &ctx,
            &res.chunks_visited, &res.rows_visited
        );
        res.instances_written = instances_written_;
        if (res.status == 0 && instances_written_ > 0u) {
            res.submit_calls = flush(sink);
        }
        return res;
    }

    template <MultiMeshSink Sink>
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
            eng, comp_id, min_changed_tick, &MultiMeshBulkBridge::visit_trs, &ctx,
            &res.chunks_visited, &res.rows_visited
        );
        res.instances_written = instances_written_;
        if (res.status == 0 && instances_written_ > 0u) {
            res.submit_calls = flush(sink);
        }
        return res;
    }

    const std::vector<float>& buffer() const noexcept { return staging_; }
    const float* data() const noexcept { return staging_.data(); }
    std::size_t float_count() const noexcept { return staging_.size(); }
    uint32_t instance_count() const noexcept { return instances_written_; }

private:
    template <typename ConfigT>
    struct VisitorCtx {
        MultiMeshBulkBridge* self;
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

    std::vector<float> staging_;
    uint32_t instances_written_ = 0u;
};

} // namespace tsfg::extras::godot4

#endif // TSFG_EXTRAS_GODOT4_MULTIMESH_BRIDGE_HPP
