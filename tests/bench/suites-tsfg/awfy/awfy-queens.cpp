// SPDX-License-Identifier: MIT
#include "../../shims/harness-cpp.hpp"
#include <cstdint>
#include <vector>

namespace {

class Queens {
public:
  std::vector<uint8_t> freeMaxs;
  std::vector<uint8_t> freeRows;
  std::vector<uint8_t> freeMins;
  std::vector<int32_t> queenRows;

  bool benchmark() {
    bool result = true;
    for (int32_t i = 0; i < 10; i++) {
      result = result && queens();
    }
    return result;
  }

  bool queens() {
    freeRows.assign(8, 1);
    freeMaxs.assign(16, 1);
    freeMins.assign(16, 1);
    queenRows.assign(8, -1);
    return placeQueen(0);
  }

  bool placeQueen(int32_t c) {
    for (int32_t r = 0; r < 8; r++) {
      if (getRowColumn(r, c)) {
        queenRows[r] = c;
        setRowColumn(r, c, 0);

        if (c == 7) {
          return true;
        }
        if (placeQueen(c + 1)) {
          return true;
        }
        setRowColumn(r, c, 1);
      }
    }
    return false;
  }

  bool getRowColumn(int32_t r, int32_t c) const {
    return freeRows[r] && freeMaxs[c + r] && freeMins[c - r + 7];
  }

  void setRowColumn(int32_t r, int32_t c, uint8_t v) {
    freeRows[r] = v;
    freeMaxs[c + r] = v;
    freeMins[c - r + 7] = v;
  }
};

} // namespace

static int32_t bench_main(int32_t inner) {
  int32_t iters = inner > 0 ? inner : 1;
  Queens bench;
  uint32_t total = 0;
  for (int32_t i = 0; i < iters; i++) {
    if (!bench.benchmark()) {
      return -1;
    }
    total += 1u;
  }
  return static_cast<int32_t>(total);
}

TSFG_BENCH_MAIN(bench_main)
