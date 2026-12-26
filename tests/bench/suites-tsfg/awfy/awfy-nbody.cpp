// SPDX-License-Identifier: MIT
#pragma STDC FP_CONTRACT OFF
#include "../../shims/harness-cpp.hpp"
#include <array>
#include <cmath>
#include <cstdint>

namespace {

constexpr double PI = 3.141592653589793;
constexpr double SOLAR_MASS = 4.0 * PI * PI;
constexpr double DAYS_PER_YEAR = 365.24;

class Body {
public:
  double x;
  double y;
  double z;
  double vx;
  double vy;
  double vz;
  double mass;

  Body(double x_, double y_, double z_, double vx_, double vy_, double vz_, double mass_)
      : x(x_),
        y(y_),
        z(z_),
        vx(vx_ * DAYS_PER_YEAR),
        vy(vy_ * DAYS_PER_YEAR),
        vz(vz_ * DAYS_PER_YEAR),
        mass(mass_ * SOLAR_MASS) {}

  void offsetMomentum(double px, double py, double pz) {
    vx = 0.0 - (px / SOLAR_MASS);
    vy = 0.0 - (py / SOLAR_MASS);
    vz = 0.0 - (pz / SOLAR_MASS);
  }
};

Body makeSun() {
  return Body(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0);
}

Body makeJupiter() {
  return Body(
      4.84143144246472090e+00,
      -1.16032004402742839e+00,
      -1.03622044471123109e-01,
      1.66007664274403694e-03,
      7.69901118419740425e-03,
      -6.90460016972063023e-05,
      9.54791938424326609e-04);
}

Body makeSaturn() {
  return Body(
      8.34336671824457987e+00,
      4.12479856412430479e+00,
      -4.03523417114321381e-01,
      -2.76742510726862411e-03,
      4.99852801234917238e-03,
      2.30417297573763929e-05,
      2.85885980666130812e-04);
}

Body makeUranus() {
  return Body(
      1.28943695621391310e+01,
      -1.51111514016986312e+01,
      -2.23307578892655734e-01,
      2.96460137564761618e-03,
      2.37847173959480950e-03,
      -2.96589568540237556e-05,
      4.36624404335156298e-05);
}

Body makeNeptune() {
  return Body(
      1.53796971148509165e+01,
      -2.59193146099879641e+01,
      1.79258772950371181e-01,
      2.68067772490389322e-03,
      1.62824170038242295e-03,
      -9.51592254519715870e-05,
      5.15138902046611451e-05);
}

class NBodySystem {
public:
  std::array<Body, 5> bodies;

  NBodySystem()
      : bodies{makeSun(), makeJupiter(), makeSaturn(), makeUranus(), makeNeptune()} {
    double px = 0.0;
    double py = 0.0;
    double pz = 0.0;
    for (int32_t i = 0; i < 5; i++) {
      const Body &b = bodies[i];
      px = px + b.vx * b.mass;
      py = py + b.vy * b.mass;
      pz = pz + b.vz * b.mass;
    }
    bodies[0].offsetMomentum(px, py, pz);
  }

  void advance(double dt) {
    constexpr int32_t n = 5;
    for (int32_t i = 0; i < n; i++) {
      Body &iBody = bodies[i];
      for (int32_t j = i + 1; j < n; j++) {
        Body &jBody = bodies[j];
        const double dx = iBody.x - jBody.x;
        const double dy = iBody.y - jBody.y;
        const double dz = iBody.z - jBody.z;

        const double dSquared = dx * dx + dy * dy + dz * dz;
        const double distance = std::sqrt(dSquared);
        const double mag = dt / (dSquared * distance);

        iBody.vx = iBody.vx - (dx * jBody.mass * mag);
        iBody.vy = iBody.vy - (dy * jBody.mass * mag);
        iBody.vz = iBody.vz - (dz * jBody.mass * mag);

        jBody.vx = jBody.vx + (dx * iBody.mass * mag);
        jBody.vy = jBody.vy + (dy * iBody.mass * mag);
        jBody.vz = jBody.vz + (dz * iBody.mass * mag);
      }
    }

    for (int32_t i = 0; i < n; i++) {
      Body &body = bodies[i];
      body.x = body.x + dt * body.vx;
      body.y = body.y + dt * body.vy;
      body.z = body.z + dt * body.vz;
    }
  }

  double energy() const {
    double e = 0.0;
    constexpr int32_t n = 5;
    for (int32_t i = 0; i < n; i++) {
      const Body &iBody = bodies[i];
      e = e + (0.5 * iBody.mass * (iBody.vx * iBody.vx + iBody.vy * iBody.vy + iBody.vz * iBody.vz));
      for (int32_t j = i + 1; j < n; j++) {
        const Body &jBody = bodies[j];
        const double dx = iBody.x - jBody.x;
        const double dy = iBody.y - jBody.y;
        const double dz = iBody.z - jBody.z;
        const double distance = std::sqrt(dx * dx + dy * dy + dz * dz);
        e = e - ((iBody.mass * jBody.mass) / distance);
      }
    }
    return e;
  }
};

} // namespace

static int32_t bench_main(int32_t inner) {
  int32_t steps = inner > 0 ? inner : 250000;
  NBodySystem system;
  for (int32_t i = 0; i < steps; i++) {
    system.advance(0.01);
  }
  double e = system.energy();
  if (steps == 250000 && std::abs(e - (-0.1690859889909308)) > 1e-12) {
    return -1;
  }
  if (steps == 1 && std::abs(e - (-0.16907495402506745)) > 1e-12) {
    return -1;
  }
  return static_cast<int32_t>(std::floor(e * 1000000000.0 + 0.5));
}

TSFG_BENCH_MAIN(bench_main)
