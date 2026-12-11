/* SPDX-License-Identifier: MIT */
/* Header-only C99 / C++ Value Boxing, Unboxing & GC Shadow-Frame Helpers for `tsfg_runtime.h`. */
#ifndef TSFG_VAL_HELPERS_H
#define TSFG_VAL_HELPERS_H

#include "tsfg_runtime.h"

#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define TSFG_CANON_NAN_F32_BITS 0x7fc00000u
#define TSFG_CANON_NAN_F64_BITS 0x7ff8000000000000ULL

typedef struct TsfgVec2f {
    float x;
    float y;
} TsfgVec2f;

static inline uint32_t tsfg_detail_canon_f32_bits(float v) {
    if (isnan(v)) {
        return TSFG_CANON_NAN_F32_BITS;
    }
    uint32_t bits = 0u;
    memcpy(&bits, &v, sizeof(bits));
    return bits;
}

static inline uint64_t tsfg_detail_canon_f64_bits(double v) {
    if (isnan(v)) {
        return TSFG_CANON_NAN_F64_BITS;
    }
    uint64_t bits = 0ULL;
    memcpy(&bits, &v, sizeof(bits));
    return bits;
}

static inline float tsfg_detail_bits_to_f32(uint32_t bits) {
    float v = 0.0f;
    memcpy(&v, &bits, sizeof(v));
    if (isnan(v)) {
        uint32_t canon = TSFG_CANON_NAN_F32_BITS;
        memcpy(&v, &canon, sizeof(v));
    }
    return v;
}

static inline double tsfg_detail_bits_to_f64(uint64_t bits) {
    double v = 0.0;
    memcpy(&v, &bits, sizeof(v));
    if (isnan(v)) {
        uint64_t canon = TSFG_CANON_NAN_F64_BITS;
        memcpy(&v, &canon, sizeof(v));
    }
    return v;
}

/* ========================================================================= */
/* TsfgVal Constructors                                                      */
/* ========================================================================= */

static inline TsfgVal tsfg_val_undef(void) {
    TsfgVal v;
    v.tag = (uint16_t)TSFG_TAG_UNDEFINED;
    v.flags = 0u;
    v.aux = 0u;
    v.payload = 0ULL;
    return v;
}

static inline TsfgVal tsfg_val_null(void) {
    TsfgVal v;
    v.tag = (uint16_t)TSFG_TAG_NULL;
    v.flags = 0u;
    v.aux = 0u;
    v.payload = 0ULL;
    return v;
}

static inline TsfgVal tsfg_val_bool(bool b) {
    TsfgVal v;
    v.tag = (uint16_t)TSFG_TAG_BOOL;
    v.flags = 0u;
    v.aux = 0u;
    v.payload = b ? 1ULL : 0ULL;
    return v;
}

static inline TsfgVal tsfg_val_i32(int32_t x) {
    TsfgVal v;
    v.tag = (uint16_t)TSFG_TAG_I32;
    v.flags = 0u;
    v.aux = 0u;
    v.payload = (uint64_t)(uint32_t)x;
    return v;
}

static inline TsfgVal tsfg_val_u32(uint32_t x) {
    TsfgVal v;
    v.tag = (uint16_t)TSFG_TAG_U32;
    v.flags = 0u;
    v.aux = 0u;
    v.payload = (uint64_t)x;
    return v;
}

static inline TsfgVal tsfg_val_i64(int64_t x) {
    TsfgVal v;
    v.tag = (uint16_t)TSFG_TAG_I64;
    v.flags = 0u;
    v.aux = 0u;
    v.payload = (uint64_t)x;
    return v;
}

static inline TsfgVal tsfg_val_u64(uint64_t x) {
    TsfgVal v;
    v.tag = (uint16_t)TSFG_TAG_U64;
    v.flags = 0u;
    v.aux = 0u;
    v.payload = x;
    return v;
}

static inline TsfgVal tsfg_val_f32(float x) {
    TsfgVal v;
    v.tag = (uint16_t)TSFG_TAG_F32;
    v.flags = 0u;
    v.aux = 0u;
    v.payload = (uint64_t)tsfg_detail_canon_f32_bits(x);
    return v;
}

static inline TsfgVal tsfg_val_f64(double x) {
    TsfgVal v;
    v.tag = (uint16_t)TSFG_TAG_F64;
    v.flags = 0u;
    v.aux = 0u;
    v.payload = tsfg_detail_canon_f64_bits(x);
    return v;
}

static inline TsfgVal tsfg_val_vec2f(float x, float y) {
    uint64_t lo = (uint64_t)tsfg_detail_canon_f32_bits(x);
    uint64_t hi = (uint64_t)tsfg_detail_canon_f32_bits(y);
    TsfgVal v;
    v.tag = (uint16_t)TSFG_TAG_VEC2F;
    v.flags = 0u;
    v.aux = 0u;
    v.payload = lo | (hi << 32);
    return v;
}

static inline TsfgVal tsfg_val_string(void* str_obj) {
    TsfgVal v;
    v.tag = str_obj ? (uint16_t)TSFG_TAG_STRING : (uint16_t)TSFG_TAG_NULL;
    v.flags = 0u;
    v.aux = 0u;
    v.payload = (uint64_t)(uintptr_t)str_obj;
    return v;
}

static inline TsfgVal tsfg_val_ref(void* obj) {
    TsfgVal v;
    v.tag = obj ? (uint16_t)TSFG_TAG_REF : (uint16_t)TSFG_TAG_NULL;
    v.flags = 0u;
    v.aux = 0u;
    v.payload = (uint64_t)(uintptr_t)obj;
    return v;
}

static inline TsfgVal tsfg_val_array(void* arr_obj) {
    TsfgVal v;
    v.tag = arr_obj ? (uint16_t)TSFG_TAG_ARRAY : (uint16_t)TSFG_TAG_NULL;
    v.flags = 0u;
    v.aux = 0u;
    v.payload = (uint64_t)(uintptr_t)arr_obj;
    return v;
}

static inline TsfgVal tsfg_val_scratch_span(uint64_t handle) {
    TsfgVal v;
    v.tag = (uint16_t)TSFG_TAG_SCRATCH_SPAN;
    v.flags = 0u;
    v.aux = 0u;
    v.payload = handle;
    return v;
}

/* ========================================================================= */
/* TsfgVal Extractors                                                        */
/* ========================================================================= */

static inline bool tsfg_val_as_bool(TsfgVal v) {
    if (v.tag == (uint16_t)TSFG_TAG_UNDEFINED || v.tag == (uint16_t)TSFG_TAG_NULL) {
        return false;
    }
    if (v.tag == (uint16_t)TSFG_TAG_F64) {
        double d = tsfg_detail_bits_to_f64(v.payload);
        return !isnan(d) && d != 0.0;
    }
    if (v.tag == (uint16_t)TSFG_TAG_F32) {
        float f = tsfg_detail_bits_to_f32((uint32_t)v.payload);
        return !isnan(f) && f != 0.0f;
    }
    return v.payload != 0ULL;
}

static inline int32_t tsfg_val_as_i32(TsfgVal v) {
    switch (v.tag) {
        case TSFG_TAG_I32:
        case TSFG_TAG_U32:
        case TSFG_TAG_BOOL:
            return (int32_t)(uint32_t)v.payload;
        case TSFG_TAG_I64:
        case TSFG_TAG_U64:
            return (int32_t)v.payload;
        case TSFG_TAG_F32: {
            float f = tsfg_detail_bits_to_f32((uint32_t)v.payload);
            return (isfinite(f) && f >= -2147483648.0f && f < 2147483648.0f) ? (int32_t)f : 0;
        }
        case TSFG_TAG_F64: {
            double d = tsfg_detail_bits_to_f64(v.payload);
            return (isfinite(d) && d >= -2147483648.0 && d < 2147483648.0) ? (int32_t)d : 0;
        }
        default:
            return 0;
    }
}

static inline uint32_t tsfg_val_as_u32(TsfgVal v) {
    switch (v.tag) {
        case TSFG_TAG_I32:
        case TSFG_TAG_U32:
        case TSFG_TAG_BOOL:
            return (uint32_t)v.payload;
        case TSFG_TAG_I64:
        case TSFG_TAG_U64:
            return (uint32_t)v.payload;
        case TSFG_TAG_F32: {
            float f = tsfg_detail_bits_to_f32((uint32_t)v.payload);
            return (isfinite(f) && f >= 0.0f && f < 4294967296.0f) ? (uint32_t)f : 0u;
        }
        case TSFG_TAG_F64: {
            double d = tsfg_detail_bits_to_f64(v.payload);
            return (isfinite(d) && d >= 0.0 && d < 4294967296.0) ? (uint32_t)d : 0u;
        }
        default:
            return 0u;
    }
}

static inline int64_t tsfg_val_as_i64(TsfgVal v) {
    switch (v.tag) {
        case TSFG_TAG_I64:
        case TSFG_TAG_U64:
            return (int64_t)v.payload;
        case TSFG_TAG_I32:
            return (int64_t)(int32_t)(uint32_t)v.payload;
        case TSFG_TAG_U32:
        case TSFG_TAG_BOOL:
            return (int64_t)(uint32_t)v.payload;
        case TSFG_TAG_F32: {
            float f = tsfg_detail_bits_to_f32((uint32_t)v.payload);
            return (isfinite(f) && f >= -9223372036854775808.0f && f < 9223372036854775808.0f) ? (int64_t)f : 0LL;
        }
        case TSFG_TAG_F64: {
            double d = tsfg_detail_bits_to_f64(v.payload);
            return (isfinite(d) && d >= -9223372036854775808.0 && d < 9223372036854775808.0) ? (int64_t)d : 0LL;
        }
        default:
            return 0LL;
    }
}

static inline uint64_t tsfg_val_as_u64(TsfgVal v) {
    switch (v.tag) {
        case TSFG_TAG_U64:
        case TSFG_TAG_I64:
            return v.payload;
        case TSFG_TAG_U32:
        case TSFG_TAG_BOOL:
            return (uint64_t)(uint32_t)v.payload;
        case TSFG_TAG_I32:
            return (uint64_t)(int64_t)(int32_t)(uint32_t)v.payload;
        case TSFG_TAG_F32: {
            float f = tsfg_detail_bits_to_f32((uint32_t)v.payload);
            return (isfinite(f) && f >= 0.0f && f < 18446744073709551616.0f) ? (uint64_t)f : 0ULL;
        }
        case TSFG_TAG_F64: {
            double d = tsfg_detail_bits_to_f64(v.payload);
            return (isfinite(d) && d >= 0.0 && d < 18446744073709551616.0) ? (uint64_t)d : 0ULL;
        }
        default:
            return 0ULL;
    }
}

static inline float tsfg_val_as_f32(TsfgVal v) {
    switch (v.tag) {
        case TSFG_TAG_F32:
            return tsfg_detail_bits_to_f32((uint32_t)v.payload);
        case TSFG_TAG_F64: {
            float f = (float)tsfg_detail_bits_to_f64(v.payload);
            return tsfg_detail_bits_to_f32(tsfg_detail_canon_f32_bits(f));
        }
        case TSFG_TAG_I32:
            return (float)(int32_t)(uint32_t)v.payload;
        case TSFG_TAG_U32:
        case TSFG_TAG_BOOL:
            return (float)(uint32_t)v.payload;
        case TSFG_TAG_I64:
            return (float)(int64_t)v.payload;
        case TSFG_TAG_U64:
            return (float)v.payload;
        default:
            return 0.0f;
    }
}

static inline double tsfg_val_as_f64(TsfgVal v) {
    switch (v.tag) {
        case TSFG_TAG_F64:
            return tsfg_detail_bits_to_f64(v.payload);
        case TSFG_TAG_F32:
            return (double)tsfg_detail_bits_to_f32((uint32_t)v.payload);
        case TSFG_TAG_I32:
            return (double)(int32_t)(uint32_t)v.payload;
        case TSFG_TAG_U32:
        case TSFG_TAG_BOOL:
            return (double)(uint32_t)v.payload;
        case TSFG_TAG_I64:
            return (double)(int64_t)v.payload;
        case TSFG_TAG_U64:
            return (double)v.payload;
        default:
            return 0.0;
    }
}

static inline TsfgVec2f tsfg_val_as_vec2f(TsfgVal v) {
    TsfgVec2f out;
    if (v.tag != (uint16_t)TSFG_TAG_VEC2F) {
        out.x = 0.0f;
        out.y = 0.0f;
        return out;
    }
    out.x = tsfg_detail_bits_to_f32((uint32_t)(v.payload & 0xffffffffULL));
    out.y = tsfg_detail_bits_to_f32((uint32_t)(v.payload >> 32));
    return out;
}

static inline void* tsfg_val_as_ptr(TsfgVal v) {
    switch (v.tag) {
        case TSFG_TAG_REF:
        case TSFG_TAG_CLOSURE:
        case TSFG_TAG_ARRAY:
        case TSFG_TAG_SPAN:
        case TSFG_TAG_STRING:
        case TSFG_TAG_MAP:
        case TSFG_TAG_SET:
            return (void*)(uintptr_t)v.payload;
        default:
            return NULL;
    }
}

#ifdef __cplusplus
namespace tsfg {

class ScopedShadowFrame {
public:
    ScopedShadowFrame(TsfgEngineHandle eng, TsfgVal* slots, size_t count) noexcept
        : eng_(eng), active_(eng != nullptr && slots != nullptr && count > 0) {
        frame_.code_id = 0u;
        frame_.pc_offset = 0u;
        frame_.reserved = 0u;
        frame_.frame_mem = reinterpret_cast<uint8_t*>(slots);
        frame_.frame_len = count * sizeof(TsfgVal);
        frame_.prev = nullptr;
        if (active_) {
            tsfg_rt_push_shadow_frame(eng_, &frame_);
        }
    }

    ~ScopedShadowFrame() noexcept {
        if (active_) {
            tsfg_rt_pop_shadow_frame(eng_, &frame_);
        }
    }

    ScopedShadowFrame(const ScopedShadowFrame&) = delete;
    ScopedShadowFrame& operator=(const ScopedShadowFrame&) = delete;
    ScopedShadowFrame(ScopedShadowFrame&&) = delete;
    ScopedShadowFrame& operator=(ScopedShadowFrame&&) = delete;

private:
    TsfgEngineHandle eng_ = nullptr;
    TsfgAotShadowFrame frame_{};
    bool active_ = false;
};

} /* namespace tsfg */
#endif /* __cplusplus */

#endif /* TSFG_VAL_HELPERS_H */
