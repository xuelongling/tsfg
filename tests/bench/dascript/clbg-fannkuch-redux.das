// SPDX-License-Identifier: MIT
// @bench-id: clbg-fannkuch-redux
// @bench-suite: clbg
// @bench-default-inner: 9
options gen2

require strings

def bench_main(inner : int) : int {
    let n = inner > 0 ? inner : 1
    var perm : array<int>
    var perm1 : array<int>
    var count : array<int>
    resize(perm, n)
    resize(perm1, n)
    resize(count, n)
    for (i in range(n)) {
        perm[i] = 0
        perm1[i] = i
        count[i] = 0
    }

    var max_flips = 0
    var perm_count = 0
    var checksum = 0
    var r = n

    while (true) {
        while (r != 1) {
            count[r - 1] = r
            r -= 1
        }

        for (i in range(n)) {
            perm[i] = perm1[i]
        }

        var flips = 0
        var k = perm[0]
        while (k != 0) {
            let k2 = (k + 1) >> 1
            for (i in range(k2)) {
                let ki = k - i
                let tmp = perm[i]
                perm[i] = perm[ki]
                perm[ki] = tmp
            }
            flips += 1
            k = perm[0]
        }

        if (flips > max_flips) {
            max_flips = flips
        }
        if ((perm_count & 1) == 0) {
            checksum += flips
        } else {
            checksum -= flips
        }

        var done = false
        while (true) {
            if (r == n) {
                done = true
                break
            }
            let perm0 = perm1[0]
            var i = 0
            while (i < r) {
                let j = i + 1
                perm1[i] = perm1[j]
                i = j
            }
            perm1[r] = perm0
            count[r] -= 1
            if (count[r] > 0) {
                break
            }
            r += 1
        }
        if (done) {
            break
        }
        perm_count += 1
    }

    return checksum * 1000 + max_flips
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
    let inner = parse_arg_int(args, base, 9)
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"clbg-fannkuch-redux\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
