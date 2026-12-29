// SPDX-License-Identifier: MIT
// @bench-id: clbg-binary-trees
// @bench-suite: clbg
// @bench-default-inner: 6
// @bench-fuel: 100000000
// Computer Language Benchmarks Game: binary-trees (generational GC promotion & allocation stress).

class TreeNode {
  left: TreeNode | null;
  right: TreeNode | null;

  constructor(left: TreeNode | null, right: TreeNode | null) {
    this.left = left;
    this.right = right;
  }
}

function bottomUpTree(depth: i32): TreeNode {
  if (depth > 0) {
    const next: i32 = depth - 1;
    return new TreeNode(bottomUpTree(next), bottomUpTree(next));
  }
  return new TreeNode(null, null);
}

function itemCheck(node: TreeNode): i32 {
  const l: TreeNode | null = node.left;
  const r: TreeNode | null = node.right;
  if (l === null || r === null) {
    return 1;
  }
  return 1 + itemCheck(l) + itemCheck(r);
}

export function main(inner: i32): i32 {
  const minDepth: i32 = 4;
  const maxDepth: i32 = inner < minDepth + 2 ? minDepth + 2 : inner;
  const stretchDepth: i32 = maxDepth + 1;

  let totalCheck: i32 = itemCheck(bottomUpTree(stretchDepth));
  const longLivedTree: TreeNode = bottomUpTree(maxDepth);

  for (let depth: i32 = minDepth; depth <= maxDepth; depth = depth + 2) {
    const iterations: i32 = 1 << (maxDepth - depth + minDepth);
    let check: i32 = 0;
    for (let i: i32 = 0; i < iterations; i = i + 1) {
      check = check + itemCheck(bottomUpTree(depth));
    }
    totalCheck = wrapI32(totalCheck + check);
  }

  totalCheck = wrapI32(totalCheck + itemCheck(longLivedTree));
  return totalCheck;
}
