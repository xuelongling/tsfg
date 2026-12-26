// SPDX-License-Identifier: MIT
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <time.h>

struct Vec3f { float x, y, z; };
struct Vec4f { float x, y, z, w; };
struct Quatf { float x, y, z, w; };
struct Mat4f { float m[16]; };

static inline Quatf quat_from_y_angle(float angleRad) {
    float half = angleRad * 0.5f;
    return {
        0.0f,
        static_cast<float>(std::sin(static_cast<double>(half))),
        0.0f,
        static_cast<float>(std::cos(static_cast<double>(half))),
    };
}

static inline Quatf quat_mul(Quatf a, Quatf b) {
    return {
        (a.w * b.x + a.x * b.w) + (a.y * b.z - a.z * b.y),
        (a.w * b.y - a.x * b.z) + (a.y * b.w + a.z * b.x),
        (a.w * b.z + a.x * b.y) - (a.y * b.x - a.z * b.w),
        (a.w * b.w - a.x * b.x) - (a.y * b.y + a.z * b.z),
    };
}

static inline Vec3f quat_rotate_vec3(Quatf q, Vec3f v) {
    float tx = 2.0f * (q.y * v.z - q.z * v.y);
    float ty = 2.0f * (q.z * v.x - q.x * v.z);
    float tz = 2.0f * (q.x * v.y - q.y * v.x);
    return {
        v.x + q.w * tx + (q.y * tz - q.z * ty),
        v.y + q.w * ty + (q.z * tx - q.x * tz),
        v.z + q.w * tz + (q.x * ty - q.y * tx),
    };
}

static inline Mat4f mat4_trs(Vec3f t, Quatf q, Vec3f s) {
    float x2 = q.x + q.x, y2 = q.y + q.y, z2 = q.z + q.z;
    float xx = q.x * x2, xy = q.x * y2, xz = q.x * z2;
    float yy = q.y * y2, yz = q.y * z2, zz = q.z * z2;
    float wx = q.w * x2, wy = q.w * y2, wz = q.w * z2;
    Mat4f r;
    r.m[0]  = (1.0f - (yy + zz)) * s.x;
    r.m[1]  = (xy + wz) * s.x;
    r.m[2]  = (xz - wy) * s.x;
    r.m[3]  = 0.0f;
    r.m[4]  = (xy - wz) * s.y;
    r.m[5]  = (1.0f - (xx + zz)) * s.y;
    r.m[6]  = (yz + wx) * s.y;
    r.m[7]  = 0.0f;
    r.m[8]  = (xz + wy) * s.z;
    r.m[9]  = (yz - wx) * s.z;
    r.m[10] = (1.0f - (xx + yy)) * s.z;
    r.m[11] = 0.0f;
    r.m[12] = t.x;
    r.m[13] = t.y;
    r.m[14] = t.z;
    r.m[15] = 1.0f;
    return r;
}

static inline Mat4f mat4_mul(const Mat4f& a, const Mat4f& b) {
    Mat4f out;
    for (int col = 0; col < 4; ++col) {
        float bx = b.m[col * 4 + 0];
        float by = b.m[col * 4 + 1];
        float bz = b.m[col * 4 + 2];
        float bw = b.m[col * 4 + 3];
        for (int row = 0; row < 4; ++row) {
            out.m[col * 4 + row] =
                (a.m[0 * 4 + row] * bx + a.m[1 * 4 + row] * by) +
                (a.m[2 * 4 + row] * bz + a.m[3 * 4 + row] * bw);
        }
    }
    return out;
}

static inline Vec4f mat4_transform_vec4(const Mat4f& m, Vec4f v) {
    return {
        (m.m[0] * v.x + m.m[4] * v.y) + (m.m[8]  * v.z + m.m[12] * v.w),
        (m.m[1] * v.x + m.m[5] * v.y) + (m.m[9]  * v.z + m.m[13] * v.w),
        (m.m[2] * v.x + m.m[6] * v.y) + (m.m[10] * v.z + m.m[14] * v.w),
        (m.m[3] * v.x + m.m[7] * v.y) + (m.m[11] * v.z + m.m[15] * v.w),
    };
}

__attribute__((noinline))
int32_t step_hierarchy(int32_t joints, int32_t stepIdx) {
    float angleBase = static_cast<float>(stepIdx) * 0.03125f;
    Quatf qAxis = quat_from_y_angle(angleBase);
    Quatf qStep = quat_mul({0.0f, 0.0f, 0.0f, 1.0f}, qAxis);
    Mat4f parentTrs = mat4_trs({1.25f, -0.5f, 2.0f}, qStep, {1.0f, 1.0f, 1.0f});
    float accX = 0.0f, accY = 0.0f, accZ = 0.0f;
    for (int32_t i = 0; i < joints; ++i) {
        float fi = static_cast<float>(i) * 0.00390625f;
        Vec3f localPos = {fi, fi * 0.5f, 1.0f - fi};
        Vec3f rotPos = quat_rotate_vec3(qStep, localPos);
        Mat4f localMat = mat4_trs(rotPos, qStep, {1.0f, 1.0f, 1.0f});
        Mat4f worldMat = mat4_mul(parentTrs, localMat);
        Vec4f p4 = mat4_transform_vec4(worldMat, {localPos.x, localPos.y, localPos.z, 1.0f});
        accX += p4.x;
        accY += p4.y;
        accZ += p4.z;
    }
    int32_t ix = static_cast<int32_t>(accX * 16.0f);
    int32_t iy = static_cast<int32_t>(accY * 16.0f);
    int32_t iz = static_cast<int32_t>(accZ * 16.0f);
    return ix ^ iy ^ iz;
}

__attribute__((noinline))
int32_t run_bench(int32_t inner) {
    int32_t steps = inner > 0 ? inner : 64;
    uint32_t chk = 0;
    for (int32_t s = 0; s < steps; ++s) {
        chk = static_cast<uint32_t>(chk * 31u) ^ static_cast<uint32_t>(step_hierarchy(1024, s));
    }
    return static_cast<int32_t>(chk);
}

volatile int32_t g_inner = 64;
volatile int32_t g_sink = 0;
int main() {
    for (int w = 0; w < 20; ++w) g_sink = run_bench(g_inner);
    struct timespec t0, t1;
    int iters = 300;
    int32_t chk = 0;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    for (int i = 0; i < iters; ++i) { chk = run_bench(g_inner); g_sink = chk; }
    clock_gettime(CLOCK_MONOTONIC, &t1);
    double ns = (t1.tv_sec - t0.tv_sec) * 1e9 + (t1.tv_nsec - t0.tv_nsec);
    std::printf("{\"medianMs\":%.4f,\"checksum\":%d}\n", (ns / 1e6) / iters, chk);
    return 0;
}
