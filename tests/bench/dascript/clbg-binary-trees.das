// SPDX-License-Identifier: MIT
// @bench-id: clbg-binary-trees
// @bench-suite: clbg
// @bench-default-inner: 6
options gen2

require strings

struct TreeNode {
    left : TreeNode?
    right : TreeNode?
}

def bottom_up_tree(depth : int) : TreeNode? {
    if (depth > 0) {
        let next = depth - 1
        return new TreeNode(left = bottom_up_tree(next), right = bottom_up_tree(next))
    }
    return new TreeNode(left = null, right = null)
}

def item_check(node : TreeNode?) : int {
    if (node.left == null || node.right == null) {
        return 1
    }
    return 1 + item_check(node.left) + item_check(node.right)
}

def bench_main(inner : int) : int {
    let min_depth = 4
    let max_depth = inner < min_depth + 2 ? min_depth + 2 : inner
    let stretch_depth = max_depth + 1

    var total_check = item_check(bottom_up_tree(stretch_depth))
    let long_lived_tree = bottom_up_tree(max_depth)

    var depth = min_depth
    while (depth <= max_depth) {
        let iterations = 1 << (max_depth - depth + min_depth)
        var check = 0
        for (_i in range(iterations)) {
            check += item_check(bottom_up_tree(depth))
        }
        total_check += check
        depth += 2
    }

    total_check += item_check(long_lived_tree)
    return total_check
}

def parse_arg_int(args : array<string>; idx : int; fallback : int) : int {
    if (idx < length(args)) {
        return to_int(args[idx])
    }
    return fallback
}

[export]
def main() {
    let args <- get_command_line_arguments()
    var base = length(args)
    for (i in range(length(args))) {
        if (args[i] == "--") {
            base = i + 1
            break
        }
    }
    let inner = parse_arg_int(args, base, 6)
    let warmup = parse_arg_int(args, base + 1, 1)
    let iters = parse_arg_int(args, base + 2, 1)
    var sink = 0
    for (_w in range(warmup)) {
        sink = bench_main(inner)
    }
    let t0 = ref_time_ticks()
    var chk = 0
    for (_r in range(iters)) {
        chk = bench_main(inner)
        sink ^= chk
    }
    let usec = get_time_usec(t0)
    let elapsed_ms = double(usec) / 1000.0lf
    print("\{\"engine\":\"dascript-interp\",\"id\":\"clbg-binary-trees\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
