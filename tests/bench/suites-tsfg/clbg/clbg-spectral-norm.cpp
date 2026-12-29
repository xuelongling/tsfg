// SPDX-License-Identifier: MIT
#pragma STDC FP_CONTRACT OFF
#include <cmath>
#include <cstdint>
#include <vector>
#include "../../shims/harness-cpp.hpp"

static inline double eval_a(int32_t i, int32_t j) {
  const int32_t ij = i + j;
  const int32_t denom = ((ij * (ij + 1)) >> 1) + i + 1;
  return 1.0 / static_cast<double>(denom);
}

static void multiply_av(int32_t n, const std::vector<double>& v, std::vector<double>& av) {
  for (int32_t i = 0; i < n; ++i) {
    double sum = 0.0;
    for (int32_t j = 0; j < n; ++j) {
      sum += eval_a(i, j) * v[static_cast<size_t>(j)];
    }
    av[static_cast<size_t>(i)] = sum;
  }
}

static void multiply_atv(int32_t n, const std::vector<double>& v, std::vector<double>& atv) {
  for (int32_t i = 0; i < n; ++i) {
    double sum = 0.0;
    for (int32_t j = 0; j < n; ++j) {
      sum += eval_a(j, i) * v[static_cast<size_t>(j)];
    }
    atv[static_cast<size_t>(i)] = sum;
  }
}

static void multiply_atav(
    int32_t n,
    const std::vector<double>& v,
    std::vector<double>& tmp,
    std::vector<double>& atav) {
  multiply_av(n, v, tmp);
  multiply_atv(n, tmp, atav);
}

static int32_t bench_main(int32_t inner) {
  const int32_t n = inner > 0 ? inner : 1;
  std::vector<double> u(static_cast<size_t>(n), 1.0);
  std::vector<double> v(static_cast<size_t>(n), 0.0);
  std::vector<double> tmp(static_cast<size_t>(n), 0.0);
  for (int32_t i = 0; i < 10; ++i) {
    multiply_atav(n, u, tmp, v);
    multiply_atav(n, v, tmp, u);
  }
  double vBv = 0.0;
  double vv = 0.0;
  for (int32_t i = 0; i < n; ++i) {
    const double vi = v[static_cast<size_t>(i)];
    vBv += u[static_cast<size_t>(i)] * vi;
    vv += vi * vi;
  }
  const double eigen = std::sqrt(vBv / vv);
  return static_cast<int32_t>(std::llround(eigen * 100000000.0));
}

TSFG_BENCH_MAIN(bench_main)
