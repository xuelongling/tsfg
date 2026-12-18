// SPDX-License-Identifier: MIT
#include "../../shims/harness-cpp.hpp"
#include <cstdint>
#include <vector>

namespace {

class Permute {
public:
  int32_t count = 0;
  std::vector<int32_t> v;

  int32_t benchmark() {
    count = 0;
    v.assign(6, 0);
    permute(6);
    return count;
  }

  void permute(int32_t n) {
    count = count + 1;
    if (n != 0) {
      int32_t n1 = n - 1;
      permute(n1);
      for (int32_t i = n1; i >= 0; i--) {
        swap(n1, i);
        permute(n1);
        swap(n1, i);
      }
    }
  }

  void swap(int32_t i, int32_t j) {
    int32_t tmp = v[i];
    v[i] = v[j];
    v[j] = tmp;
  }
};

} // namespace

static int32_t bench_main(int32_t inner) {
  int32_t iters = inner > 0 ? inner : 1;
  Permute bench;
  uint32_t total = 0;
  for (int32_t i = 0; i < iters; i++) {
    int32_t count = bench.benchmark();
    if (count != 8660) {
      return -1;
    }
    total += static_cast<uint32_t>(count);
  }
  return static_cast<int32_t>(total);
}

TSFG_BENCH_MAIN(bench_main)
