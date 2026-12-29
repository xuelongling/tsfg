// SPDX-License-Identifier: MIT
#include "../../shims/harness-cpp.hpp"
#include <cstdint>
#include <vector>

namespace {

int32_t sieve(std::vector<uint8_t> &flags, int32_t size) {
  int32_t primeCount = 0;

  for (int32_t i = 2; i <= size; i++) {
    if (flags[i - 1]) {
      primeCount = primeCount + 1;
      int32_t k = i + i;
      while (k <= size) {
        flags[k - 1] = 0;
        k = k + i;
      }
    }
  }
  return primeCount;
}

int32_t sieveOnce() {
  constexpr int32_t size = 5000;
  std::vector<uint8_t> flags(size, 1);
  return sieve(flags, size);
}

} // namespace

static int32_t bench_main(int32_t inner) {
  int32_t iters = inner > 0 ? inner : 1;
  uint32_t total = 0;
  for (int32_t i = 0; i < iters; i++) {
    int32_t count = sieveOnce();
    if (count != 669) {
      return -1;
    }
    total += static_cast<uint32_t>(count);
  }
  return static_cast<int32_t>(total);
}

TSFG_BENCH_MAIN(bench_main)
