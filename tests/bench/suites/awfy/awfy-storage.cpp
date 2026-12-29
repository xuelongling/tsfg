// SPDX-License-Identifier: MIT
#include "../../shims/harness-cpp.hpp"
#include <cstdint>
#include <memory>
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

class StorageNode {
public:
  std::vector<StorageNode *> children;

  explicit StorageNode(std::vector<StorageNode *> &&ch) : children(std::move(ch)) {}

  ~StorageNode() {
    for (StorageNode *c : children) {
      delete c;
    }
  }
};

class Storage {
public:
  int32_t count = 0;

  int32_t benchmark() {
    Random random;
    count = 0;
    std::unique_ptr<StorageNode> root(buildTreeDepth(7, random));
    if (root->children.size() != 4) {
      return -1;
    }
    return count;
  }

  StorageNode *buildTreeDepth(int32_t depth, Random &random) {
    count = count + 1;
    if (depth == 1) {
      int32_t len = (random.next() % 10) + 1;
      std::vector<StorageNode *> arr(static_cast<size_t>(len), nullptr);
      return new StorageNode(std::move(arr));
    }
    std::vector<StorageNode *> arr;
    arr.reserve(4);
    for (int32_t i = 0; i < 4; i++) {
      arr.push_back(buildTreeDepth(depth - 1, random));
    }
    return new StorageNode(std::move(arr));
  }
};

} // namespace

static int32_t bench_main(int32_t inner) {
  int32_t iters = inner > 0 ? inner : 1;
  Storage bench;
  uint32_t total = 0;
  for (int32_t i = 0; i < iters; i++) {
    int32_t count = bench.benchmark();
    if (count != 5461) {
      return -1;
    }
    total += static_cast<uint32_t>(count);
  }
  return static_cast<int32_t>(total);
}

TSFG_BENCH_MAIN(bench_main)
