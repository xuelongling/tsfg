// SPDX-License-Identifier: MIT
// Standalone C11 DLL exporting host_step_vec4 for cross-boundary Vec4f ping-pong benchmarks.
// Compiled into a separate shared library so no caller can LTO-inline the transform.
#include <stdint.h>

#if defined(_WIN32)
#define VEC4_HOST_API __declspec(dllexport)
#else
#define VEC4_HOST_API __attribute__((visibility("default")))
#endif

VEC4_HOST_API void host_step_vec4(const float in4[4], float out4[4], int32_t i) {
  const float bias = (float)((i & 7) - 3) * 0.03125f;
  const float x = in4[0];
  const float y = in4[1];
  const float z = in4[2];
  const float w = in4[3];
  out4[0] = (x * 0.5f - y * 0.25f) + (z * 0.125f + bias);
  out4[1] = (y * 0.5f + x * 0.25f) - (w * 0.125f - bias * 0.5f);
  out4[2] = (z * 0.5f - w * 0.25f) + (x * 0.125f + bias * 0.25f);
  out4[3] = (w * 0.5f + z * 0.25f) - (y * 0.125f - bias * 0.125f);
}
