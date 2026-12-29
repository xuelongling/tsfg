// SPDX-License-Identifier: MIT
// @bench-id: awfy-permute
// @bench-suite: awfy
// @bench-default-inner: 10
options gen2

require strings

var g_count = 0
var g_v : int[6]

def swap_elems(i, j : int) {
    let tmp = g_v[i]
    g_v[i] = g_v[j]
    g_v[j] = tmp
}

def permute_rec(n : int) {
    g_count += 1
    if (n != 0) {
        let n1 = n - 1
        permute_rec(n1)
        var i = n1
        while (i >= 0) {
            swap_elems(n1, i)
            permute_rec(n1)
            swap_elems(n1, i)
            i -= 1
        }
    }
}

def permute_once() : int {
    g_count = 0
    for (i in range(6)) {
        g_v[i] = 0
    }
    permute_rec(6)
    return g_count
}

def bench_main(inner : int) : int {
    let iters = inner > 0 ? inner : 1
    var total = 0
    for (_i in range(iters)) {
        let c = permute_once()
        if (c != 8660) {
            return -1
        }
        total += c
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
    let inner = parse_arg_int(args, base, 10)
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"awfy-permute\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
