// SPDX-License-Identifier: MIT
#pragma STDC FP_CONTRACT OFF
#include "../../shims/harness-cpp.hpp"
#include <cstdint>

namespace {

int32_t mandelbrot(int32_t size) {
  int32_t sum = 0;
  int32_t byteAcc = 0;
  int32_t bitNum = 0;

  int32_t y = 0;
  const double sizeF = static_cast<double>(size);

  while (y < size) {
    const double ci = (2.0 * static_cast<double>(y) / sizeF) - 1.0;
    int32_t x = 0;

    while (x < size) {
      double zrzr = 0.0;
      double zi = 0.0;
      double zizi = 0.0;
      const double cr = (2.0 * static_cast<double>(x) / sizeF) - 1.5;

      int32_t z = 0;
      bool notDone = true;
      int32_t escape = 0;

      while (notDone && z < 50) {
        const double zr = zrzr - zizi + cr;
        zi = 2.0 * zr * zi + ci;

        zrzr = zr * zr;
        zizi = zi * zi;

        if (zrzr + zizi > 4.0) {
          notDone = false;
          escape = 1;
        }
        z = z + 1;
      }

      byteAcc = (byteAcc << 1) + escape;
      bitNum = bitNum + 1;

      if (bitNum == 8) {
        sum = sum ^ byteAcc;
        byteAcc = 0;
        bitNum = 0;
      } else if (x == size - 1) {
        byteAcc = byteAcc << (8 - bitNum);
        sum = sum ^ byteAcc;
        byteAcc = 0;
        bitNum = 0;
      }
      x = x + 1;
    }
    y = y + 1;
  }
  return sum;
}

} // namespace

static int32_t bench_main(int32_t inner) {
  int32_t size = inner > 0 ? inner : 500;
  int32_t res = mandelbrot(size);
  if (size == 500 && res != 191) {
    return -1;
  }
  if (size == 750 && res != 50) {
    return -1;
  }
  if (size == 1 && res != 128) {
    return -1;
  }
  return res;
}

TSFG_BENCH_MAIN(bench_main)
