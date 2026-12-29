// SPDX-License-Identifier: MIT
// @bench-id: awfy-storage
// @bench-suite: awfy
// @bench-default-inner: 1
options gen2

require strings

struct StorageNode {
    children : array<StorageNode?>
}

var g_seed = 74755
var g_count = 0

def rand_next() : int {
    g_seed = ((g_seed * 1309) + 13849) & 65535
    return g_seed
}

def build_tree_depth(depth : int) : StorageNode? {
    g_count += 1
    var node = new StorageNode()
    if (depth == 1) {
        let len = (rand_next() % 10) + 1
        resize(node.children, len)
        return node
    }
    resize(node.children, 4)
    for (i in range(4)) {
        node.children[i] = build_tree_depth(depth - 1)
    }
    return node
}

def bench_main(inner : int) : int {
    let iters = inner > 0 ? inner : 1
    var total = 0
    for (_i in range(iters)) {
        g_seed = 74755
        g_count = 0
        let root = build_tree_depth(7)
        if (length(root.children) != 4) {
            return -1
        }
        total += g_count
    }
    return total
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
    let inner = parse_arg_int(args, base, 1)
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"awfy-storage\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
