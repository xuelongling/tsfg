// SPDX-License-Identifier: MIT
// @bench-id: awfy-sieve
// @bench-suite: awfy
// @bench-default-inner: 10
options gen2

require strings

def sieve_once(var flags : uint8[5000]; size : int) : int {
    for (i in range(size)) {
        flags[i] = uint8(1u)
    }
    var prime_count = 0
    for (i in range(2, size + 1)) {
        if (flags[i - 1] != uint8(0u)) {
            prime_count += 1
            var k = i + i
            while (k <= size) {
                flags[k - 1] = uint8(0u)
                k += i
            }
        }
    }
    return prime_count
}

def bench_main(inner : int) : int {
    let iters = inner > 0 ? inner : 1
    let size = 5000
    var flags : uint8[5000]
    var total = 0
    for (_i in range(iters)) {
        let count = sieve_once(flags, size)
        if (count != 669) {
            return -1
        }
        total += count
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"awfy-sieve\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
