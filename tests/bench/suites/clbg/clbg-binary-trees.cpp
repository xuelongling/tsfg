// SPDX-License-Identifier: MIT
#include <cstdint>
#include "../../shims/harness-cpp.hpp"

struct TreeNode {
  TreeNode* left;
  TreeNode* right;

  TreeNode(TreeNode* l, TreeNode* r) : left(l), right(r) {}
};

static TreeNode* bottom_up_tree(int32_t depth) {
  if (depth > 0) {
    const int32_t next = depth - 1;
    return new TreeNode(bottom_up_tree(next), bottom_up_tree(next));
  }
  return new TreeNode(nullptr, nullptr);
}

static int32_t item_check(const TreeNode* node) {
  if (node->left == nullptr || node->right == nullptr) {
    return 1;
  }
  return 1 + item_check(node->left) + item_check(node->right);
}

static void delete_tree(TreeNode* node) {
  if (node == nullptr) {
    return;
  }
  delete_tree(node->left);
  delete_tree(node->right);
  delete node;
}

static int32_t bench_main(int32_t inner) {
  const int32_t min_depth = 4;
  const int32_t max_depth = inner < min_depth + 2 ? min_depth + 2 : inner;
  const int32_t stretch_depth = max_depth + 1;

  TreeNode* stretch_tree = bottom_up_tree(stretch_depth);
  uint32_t total_check = static_cast<uint32_t>(item_check(stretch_tree));
  delete_tree(stretch_tree);

  TreeNode* long_lived_tree = bottom_up_tree(max_depth);

  for (int32_t depth = min_depth; depth <= max_depth; depth += 2) {
    const int32_t iterations = 1 << (max_depth - depth + min_depth);
    int32_t check = 0;
    for (int32_t i = 0; i < iterations; ++i) {
      TreeNode* t = bottom_up_tree(depth);
      check += item_check(t);
      delete_tree(t);
    }
    total_check += static_cast<uint32_t>(check);
  }

  total_check += static_cast<uint32_t>(item_check(long_lived_tree));
  delete_tree(long_lived_tree);
  return static_cast<int32_t>(total_check);
}

TSFG_BENCH_MAIN(bench_main)
