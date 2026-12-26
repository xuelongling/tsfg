// SPDX-License-Identifier: MIT
#include "../../shims/harness-cpp.hpp"
#include <array>
#include <cstdint>
#include <vector>

namespace {

class TowersDisk {
public:
  int32_t size;
  TowersDisk *next;

  explicit TowersDisk(int32_t s) : size(s), next(nullptr) {}
};

class Towers {
public:
  std::array<TowersDisk *, 3> piles = {nullptr, nullptr, nullptr};
  int32_t movesDone = 0;

  void pushDisk(TowersDisk *disk, int32_t pile) {
    TowersDisk *top = piles[pile];
    if (top != nullptr && disk->size >= top->size) {
      movesDone = -1;
      return;
    }
    disk->next = top;
    piles[pile] = disk;
  }

  TowersDisk *popDiskFrom(int32_t pile) {
    TowersDisk *top = piles[pile];
    if (top == nullptr) {
      movesDone = -1;
      return nullptr;
    }
    piles[pile] = top->next;
    top->next = nullptr;
    return top;
  }

  void moveTopDisk(int32_t fromPile, int32_t toPile) {
    TowersDisk *d = popDiskFrom(fromPile);
    if (d != nullptr) {
      pushDisk(d, toPile);
    }
    movesDone = movesDone + 1;
  }

  void buildTowerAt(int32_t pile, int32_t disks, std::vector<TowersDisk *> &owned) {
    for (int32_t i = disks; i >= 0; i--) {
      TowersDisk *d = new TowersDisk(i);
      owned.push_back(d);
      pushDisk(d, pile);
    }
  }

  void moveDisks(int32_t disks, int32_t fromPile, int32_t toPile) {
    if (disks == 1) {
      moveTopDisk(fromPile, toPile);
    } else {
      int32_t otherPile = (3 - fromPile) - toPile;
      moveDisks(disks - 1, fromPile, otherPile);
      moveTopDisk(fromPile, toPile);
      moveDisks(disks - 1, otherPile, toPile);
    }
  }

  int32_t benchmark() {
    piles = {nullptr, nullptr, nullptr};
    std::vector<TowersDisk *> owned;
    owned.reserve(16);
    buildTowerAt(0, 13, owned);
    movesDone = 0;
    moveDisks(13, 0, 1);
    int32_t res = movesDone;
    for (TowersDisk *d : owned) {
      delete d;
    }
    return res;
  }
};

} // namespace

static int32_t bench_main(int32_t inner) {
  int32_t iters = inner > 0 ? inner : 1;
  Towers bench;
  uint32_t total = 0;
  for (int32_t i = 0; i < iters; i++) {
    int32_t moves = bench.benchmark();
    if (moves != 8191) {
      return -1;
    }
    total += static_cast<uint32_t>(moves);
  }
  return static_cast<int32_t>(total);
}

TSFG_BENCH_MAIN(bench_main)
