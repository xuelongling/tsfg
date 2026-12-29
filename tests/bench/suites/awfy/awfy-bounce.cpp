// SPDX-License-Identifier: MIT
#include "../../shims/harness-cpp.hpp"
#include <cstdint>
#include <vector>

namespace {

class Random {
public:
  int32_t seed = 74755;
  int32_t next() {
    seed = ((seed * 1309) + 13849) & 65535;
    return seed;
  }
};

class Ball {
public:
  int32_t x;
  int32_t y;
  int32_t xVel;
  int32_t yVel;

  explicit Ball(Random &random) {
    x = random.next() % 500;
    y = random.next() % 500;
    xVel = (random.next() % 300) - 150;
    yVel = (random.next() % 300) - 150;
  }

  bool bounce() {
    const int32_t xLimit = 500;
    const int32_t yLimit = 500;
    bool bounced = false;

    x = x + xVel;
    y = y + yVel;

    if (x > xLimit) {
      x = xLimit;
      xVel = xVel > 0 ? -xVel : xVel;
      bounced = true;
    }
    if (x < 0) {
      x = 0;
      xVel = xVel < 0 ? -xVel : xVel;
      bounced = true;
    }
    if (y > yLimit) {
      y = yLimit;
      yVel = yVel > 0 ? -yVel : yVel;
      bounced = true;
    }
    if (y < 0) {
      y = 0;
      yVel = yVel < 0 ? -yVel : yVel;
      bounced = true;
    }
    return bounced;
  }
};

int32_t bounceOnce() {
  Random random;
  const int32_t ballCount = 100;
  int32_t bounces = 0;
  std::vector<Ball> balls;
  balls.reserve(ballCount);

  for (int32_t i = 0; i < ballCount; i++) {
    balls.emplace_back(random);
  }

  for (int32_t i = 0; i < 50; i++) {
    for (int32_t j = 0; j < ballCount; j++) {
      if (balls[j].bounce()) {
        bounces = bounces + 1;
      }
    }
  }
  return bounces;
}

} // namespace

static int32_t bench_main(int32_t inner) {
  int32_t iters = inner > 0 ? inner : 1;
  uint32_t total = 0;
  for (int32_t i = 0; i < iters; i++) {
    int32_t bounces = bounceOnce();
    if (bounces != 1331) {
      return -1;
    }
    total += static_cast<uint32_t>(bounces);
  }
  return static_cast<int32_t>(total);
}

TSFG_BENCH_MAIN(bench_main)
