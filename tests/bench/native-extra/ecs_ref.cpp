
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>
#include <time.h>

__attribute__((noinline))
void integrate_soa(float* __restrict px, float* __restrict py,
                   const float* __restrict vx, const float* __restrict vy,
                   int32_t n, float dt) {
    for (int32_t i = 0; i < n; ++i) {
        px[i] = px[i] + vx[i] * dt;
        py[i] = py[i] + vy[i] * dt;
    }
}

static float bits_to_f32(uint32_t u) {
    float f;
    memcpy(&f, &u, 4);
    return f;
}

static void seed_cols(std::vector<float>& px, std::vector<float>& py,
                      std::vector<float>& vx, std::vector<float>& vy, size_t count) {
    px.resize(count); py.resize(count); vx.resize(count); vy.resize(count);
    for (size_t i = 0; i < count; ++i) {
        if (i == 0) {
            px[i] = bits_to_f32(0xbf800002u);
            py[i] = bits_to_f32(0x80000000u);
            vx[i] = bits_to_f32(0x3f800001u);
            vy[i] = bits_to_f32(0x80000000u);
        } else if (i == 1) {
            px[i] = bits_to_f32(0x00000001u);
            py[i] = bits_to_f32(0x80000001u);
            vx[i] = bits_to_f32(0x00000003u);
            vy[i] = bits_to_f32(0x80000003u);
        } else {
            px[i] = (float)((int32_t)(i % 512) - 256) * 0.25f + 1.0e-5f * (float)(i % 17);
            py[i] = (float)((int32_t)((i * 7) % 512) - 256) * 0.125f;
            vx[i] = (float)((int32_t)(i % 11) - 5) * 0.5f + 0.0009765625f;
            vy[i] = (float)((int32_t)(i % 9) - 4) * 0.375f;
        }
    }
}

int main() {
    const size_t N = 100000;
    const int FRAMES = 60;
    const float dt = bits_to_f32(0x3f800001u);
    std::vector<float> px, py, vx, vy;
    double samples[9];
    for (int r = 0; r < 9; ++r) {
        seed_cols(px, py, vx, vy, N);
        struct timespec t0, t1;
        clock_gettime(CLOCK_MONOTONIC, &t0);
        for (int f = 0; f < FRAMES; ++f) {
            for (size_t off = 0; off < N; off += 4096) {
                int32_t len = (off + 4096 <= N) ? 4096 : (int32_t)(N - off);
                integrate_soa(px.data() + off, py.data() + off, vx.data() + off, vy.data() + off, len, dt);
            }
        }
        clock_gettime(CLOCK_MONOTONIC, &t1);
        samples[r] = (t1.tv_sec - t0.tv_sec) * 1000.0 + (t1.tv_nsec - t0.tv_nsec) / 1e6;
    }
    FILE* fp = fopen("/home/spark/tsfg-bench/native-bench/cpp_pos_dump.bin", "wb");
    for (size_t off = 0; off < N; off += 4096) {
        size_t len = (off + 4096 <= N) ? 4096 : (N - off);
        fwrite(px.data() + off, 4, len, fp);
        fwrite(py.data() + off, 4, len, fp);
    }
    fclose(fp);
    printf("[");
    for (int r = 0; r < 9; ++r) printf("%s%.4f", r ? "," : "", samples[r]);
    printf("]\n");
    return 0;
}
