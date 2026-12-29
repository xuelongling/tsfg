// SPDX-License-Identifier: MIT
// @bench-id: clbg-spectral-norm
// @bench-suite: clbg
// @bench-default-inner: 150
options gen2

require strings
require math

def eval_a(i, j : int) : double {
    let ij = i + j
    let denom = ((ij * (ij + 1)) >> 1) + i + 1
    return 1.0lf / double(denom)
}

def multiply_av(n : int; v : array<double>; var av : array<double>) {
    for (i in range(n)) {
        var sum = 0.0lf
        for (j in range(n)) {
            sum += eval_a(i, j) * v[j]
        }
        av[i] = sum
    }
}

def multiply_atv(n : int; v : array<double>; var atv : array<double>) {
    for (i in range(n)) {
        var sum = 0.0lf
        for (j in range(n)) {
            sum += eval_a(j, i) * v[j]
        }
        atv[i] = sum
    }
}

def multiply_at_av(n : int; v : array<double>; var tmp : array<double>; var atav : array<double>) {
    multiply_av(n, v, tmp)
    multiply_atv(n, tmp, atav)
}

def bench_main(inner : int) : int {
    let n = inner > 0 ? inner : 1
    var u : array<double>
    var v : array<double>
    var tmp : array<double>
    resize(u, n)
    resize(v, n)
    resize(tmp, n)
    for (i in range(n)) {
        u[i] = 1.0lf
        v[i] = 0.0lf
        tmp[i] = 0.0lf
    }
    for (_i in range(10)) {
        multiply_at_av(n, u, tmp, v)
        multiply_at_av(n, v, tmp, u)
    }
    var v_bv = 0.0lf
    var vv = 0.0lf
    for (i in range(n)) {
        let vi = v[i]
        v_bv += u[i] * vi
        vv += vi * vi
    }
    let eigen = sqrt(v_bv / vv)
    return int(floor(eigen * 100000000.0lf + 0.5lf))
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
    let inner = parse_arg_int(args, base, 150)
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"clbg-spectral-norm\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
