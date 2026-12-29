// SPDX-License-Identifier: MIT
// Header-only C++20 benchmark harness implementing the unified CLI & JSON timing protocol:
//   --warmup <W> --iters <N> --inner <K> [--min-ms <M>]
#pragma once

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#if defined(__unix__) || defined(__APPLE__)
#include <sys/resource.h>
#endif

namespace tsfg_bench {

inline volatile int32_t g_blackhole_sink = 0;

inline void blackhole(int32_t v) noexcept {
  g_blackhole_sink = v;
}

inline int64_t peak_rss_kb() noexcept {
#if defined(__linux__)
  struct rusage ru {};
  if (getrusage(RUSAGE_SELF, &ru) == 0) {
    return static_cast<int64_t>(ru.ru_maxrss);
  }
#elif defined(__APPLE__)
  struct rusage ru {};
  if (getrusage(RUSAGE_SELF, &ru) == 0) {
    return static_cast<int64_t>(ru.ru_maxrss / 1024);
  }
#endif
  return 0;
}

template <typename Fn>
inline int run_main(int argc, char** argv, Fn bench_fn) {
  int warmup = 3;
  int iters = 15;
  int32_t inner = 1;
  double min_ms = 0.0;
  double max_sample_ms = 0.0;

  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--warmup") == 0 && i + 1 < argc) {
      warmup = std::atoi(argv[++i]);
    } else if (std::strcmp(argv[i], "--iters") == 0 && i + 1 < argc) {
      iters = std::atoi(argv[++i]);
    } else if (std::strcmp(argv[i], "--inner") == 0 && i + 1 < argc) {
      inner = static_cast<int32_t>(std::strtol(argv[++i], nullptr, 10));
    } else if (std::strcmp(argv[i], "--min-ms") == 0 && i + 1 < argc) {
      min_ms = std::atof(argv[++i]);
    } else if (std::strcmp(argv[i], "--max-sample-ms") == 0 && i + 1 < argc) {
      max_sample_ms = std::atof(argv[++i]);
    }
  }
  if (warmup < 0) warmup = 0;
  if (iters < 1) iters = 1;
  if (inner < 1) inner = 1;

  using Clock = std::chrono::steady_clock;

  // Cold first iteration (unwarmed)
  const auto cold_t0 = Clock::now();
  const int32_t expected_checksum = bench_fn(inner);
  const auto cold_t1 = Clock::now();
  blackhole(expected_checksum);
  const double first_iter_ns = static_cast<double>(
      std::chrono::duration_cast<std::chrono::nanoseconds>(cold_t1 - cold_t0).count());
  const double first_iter_ms = first_iter_ns / 1e6;

  // Adaptive budget for multi-second workloads
  int eff_warmup = warmup;
  int eff_iters = iters;
  bool reuse_cold = false;
  if (max_sample_ms > 0.0 && first_iter_ms * static_cast<double>(warmup + iters) > max_sample_ms) {
    if (first_iter_ms >= max_sample_ms) {
      reuse_cold = true;
      eff_warmup = 0;
      eff_iters = 1;
    } else {
      if (first_iter_ms >= 2000.0) eff_warmup = std::min(warmup, 1);
      eff_iters = std::max(1, std::min(iters, static_cast<int>(std::floor(max_sample_ms / first_iter_ms))));
    }
  }

  int batch = 1;
  std::vector<double> samples_ns;
  if (reuse_cold) {
    samples_ns.push_back(first_iter_ns);
  } else {
    double est_iter_ns = first_iter_ns;
    for (int w = 0; w < eff_warmup; ++w) {
      const auto wt0 = Clock::now();
      const int32_t c = bench_fn(inner);
      const auto wt1 = Clock::now();
      blackhole(c);
      if (c != expected_checksum) {
        std::fprintf(stderr, "CHECKSUM_MISMATCH during warmup: expected=%d got=%d\n",
                     expected_checksum, c);
        return 3;
      }
      est_iter_ns = static_cast<double>(
          std::chrono::duration_cast<std::chrono::nanoseconds>(wt1 - wt0).count());
    }

    if (min_ms > 0.0) {
      const double target_ns = min_ms * 1e6;
      const double safe_iter = std::max(est_iter_ns, 50.0);
      if (safe_iter * static_cast<double>(eff_iters) < target_ns) {
        const double needed = std::ceil(target_ns / (safe_iter * static_cast<double>(eff_iters)));
        batch = static_cast<int>(std::clamp(needed, 1.0, 200000.0));
      }
    }

    samples_ns.reserve(static_cast<size_t>(eff_iters));
    for (int i = 0; i < eff_iters; ++i) {
      const auto t0 = Clock::now();
      for (int b = 0; b < batch; ++b) {
        const int32_t c = bench_fn(inner);
        blackhole(c);
        if (c != expected_checksum) {
          std::fprintf(stderr, "CHECKSUM_MISMATCH during iter %d: expected=%d got=%d\n",
                       i, expected_checksum, c);
          return 3;
        }
      }
      const auto t1 = Clock::now();
      const double elapsed_ns = static_cast<double>(
          std::chrono::duration_cast<std::chrono::nanoseconds>(t1 - t0).count());
      samples_ns.push_back(elapsed_ns / static_cast<double>(batch));
    }
  }

  const int64_t rss_kb = peak_rss_kb();
  std::printf("{\"status\":\"ok\",\"checksum\":%d,\"firstIterNs\":%.2f,\"batch\":%d,\"samplesNs\":[",
              expected_checksum, first_iter_ns, batch);
  for (size_t i = 0; i < samples_ns.size(); ++i) {
    if (i > 0) std::putchar(',');
    std::printf("%.2f", samples_ns[i]);
  }
  std::printf("],\"peakRssKb\":%lld}\n", static_cast<long long>(rss_kb));
  std::fflush(stdout);
  return 0;
}

}  // namespace tsfg_bench

#define TSFG_BENCH_MAIN(bench_fn)                                \
  int main(int argc, char** argv) {                              \
    return ::tsfg_bench::run_main(argc, argv, (bench_fn));       \
  }
