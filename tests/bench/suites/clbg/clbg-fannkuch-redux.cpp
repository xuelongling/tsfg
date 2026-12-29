// SPDX-License-Identifier: MIT
#include <cstdint>
#include <vector>
#include "../../shims/harness-cpp.hpp"

static int32_t bench_main(int32_t inner) {
  const int32_t n = inner > 0 ? inner : 1;
  std::vector<int32_t> perm(static_cast<size_t>(n), 0);
  std::vector<int32_t> perm1(static_cast<size_t>(n), 0);
  std::vector<int32_t> count(static_cast<size_t>(n), 0);
  for (int32_t i = 0; i < n; ++i) {
    perm1[static_cast<size_t>(i)] = i;
  }

  int32_t max_flips_count = 0;
  int32_t perm_count = 0;
  int32_t checksum = 0;
  int32_t r = n;

  while (true) {
    while (r != 1) {
      count[static_cast<size_t>(r - 1)] = r;
      --r;
    }

    for (int32_t i = 0; i < n; ++i) {
      perm[static_cast<size_t>(i)] = perm1[static_cast<size_t>(i)];
    }

    int32_t flips_count = 0;
    int32_t k = perm[0];
    while (k != 0) {
      const int32_t k2 = (k + 1) >> 1;
      for (int32_t i = 0; i < k2; ++i) {
        const int32_t temp = perm[static_cast<size_t>(i)];
        perm[static_cast<size_t>(i)] = perm[static_cast<size_t>(k - i)];
        perm[static_cast<size_t>(k - i)] = temp;
      }
      ++flips_count;
      k = perm[0];
    }

    if (flips_count > max_flips_count) {
      max_flips_count = flips_count;
    }
    if ((perm_count & 1) == 0) {
      checksum += flips_count;
    } else {
      checksum -= flips_count;
    }

    bool done = false;
    while (true) {
      if (r == n) {
        done = true;
        break;
      }
      const int32_t perm0 = perm1[0];
      int32_t i = 0;
      while (i < r) {
        const int32_t j = i + 1;
        perm1[static_cast<size_t>(i)] = perm1[static_cast<size_t>(j)];
        i = j;
      }
      perm1[static_cast<size_t>(r)] = perm0;
      count[static_cast<size_t>(r)] -= 1;
      if (count[static_cast<size_t>(r)] > 0) {
        break;
      }
      ++r;
    }
    if (done) {
      break;
    }
    ++perm_count;
  }

  return static_cast<int32_t>(static_cast<uint32_t>(checksum) * 1000u + static_cast<uint32_t>(max_flips_count));
}

TSFG_BENCH_MAIN(bench_main)
