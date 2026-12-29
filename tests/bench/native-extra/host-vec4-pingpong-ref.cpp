// SPDX-License-Identifier: MIT
// Direct C++ -> vec4_host.dll C-ABI ping-pong floor (100,000 calls, zero LTO inlining).
#include "../shims/harness-cpp.hpp"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <dlfcn.h>
#endif

using HostStepVec4Fn = void (*)(const float*, float*, int32_t);

static HostStepVec4Fn load_host_fn() {
  const char* path = std::getenv("VEC4_HOST_DLL");
#if defined(_WIN32)
  if (!path || !path[0]) path = "vec4_host.dll";
  HMODULE mod = LoadLibraryA(path);
  if (!mod) {
    std::fprintf(stderr, "LoadLibraryA failed for %s\n", path);
    std::exit(2);
  }
  auto fn = reinterpret_cast<HostStepVec4Fn>(GetProcAddress(mod, "host_step_vec4"));
#else
  if (!path || !path[0]) path = "./libvec4_host.so";
  void* mod = dlopen(path, RTLD_NOW);
  if (!mod) {
    std::fprintf(stderr, "dlopen failed for %s: %s\n", path, dlerror());
    std::exit(2);
  }
  auto fn = reinterpret_cast<HostStepVec4Fn>(dlsym(mod, "host_step_vec4"));
#endif
  if (!fn) {
    std::fprintf(stderr, "symbol host_step_vec4 not found\n");
    std::exit(2);
  }
  return fn;
}

static inline uint32_t f32_bits(float v) {
  uint32_t u;
  std::memcpy(&u, &v, 4);
  return u;
}

static HostStepVec4Fn g_fn = nullptr;

static int32_t run_bench(int32_t inner) {
  if (!g_fn) g_fn = load_host_fn();
  const int32_t calls = inner > 0 ? inner : 100000;
  float buf_a[4] = {1.0f, -0.5f, 0.25f, 2.0f};
  float buf_b[4] = {0.0f, 0.0f, 0.0f, 0.0f};
  float* cur = buf_a;
  float* nxt = buf_b;
  for (int32_t i = 0; i < calls; ++i) {
    g_fn(cur, nxt, i);
    float* tmp = cur;
    cur = nxt;
    nxt = tmp;
  }
  return static_cast<int32_t>(f32_bits(cur[0]) ^ f32_bits(cur[1]) ^ f32_bits(cur[2]) ^ f32_bits(cur[3]));
}

TSFG_BENCH_MAIN(run_bench)
