// SPDX-License-Identifier: MIT
// @bench-id: awfy-queens
// @bench-suite: awfy
// @bench-default-inner: 10
options gen2

require strings

def place_queen(c : int; var free_rows : uint8[8]; var free_maxs : uint8[16]; var free_mins : uint8[16]; var queen_rows : int[8]) : bool {
    for (r in range(8)) {
        let mx = c + r
        let mn = c - r + 7
        if (free_rows[r] != uint8(0u) && free_maxs[mx] != uint8(0u) && free_mins[mn] != uint8(0u)) {
            queen_rows[r] = c
            free_rows[r] = uint8(0u)
            free_maxs[mx] = uint8(0u)
            free_mins[mn] = uint8(0u)
            if (c == 7) {
                return true
            }
            if (place_queen(c + 1, free_rows, free_maxs, free_mins, queen_rows)) {
                return true
            }
            free_rows[r] = uint8(1u)
            free_maxs[mx] = uint8(1u)
            free_mins[mn] = uint8(1u)
        }
    }
    return false
}

[sideeffects]
def run_queens_once() : bool {
    var free_rows : uint8[8]
    var free_maxs : uint8[16]
    var free_mins : uint8[16]
    var queen_rows : int[8]
    for (i in range(8)) {
        free_rows[i] = uint8(1u)
        queen_rows[i] = -1
    }
    for (i in range(16)) {
        free_maxs[i] = uint8(1u)
        free_mins[i] = uint8(1u)
    }
    return place_queen(0, free_rows, free_maxs, free_mins, queen_rows)
}

def bench_main(inner : int) : int {
    let iters = inner > 0 ? inner : 1
    var total = 0
    for (_i in range(iters)) {
        var ok = true
        for (_k in range(10)) {
            ok = ok && run_queens_once()
        }
        if (!ok) {
            return -1
        }
        total += 1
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"awfy-queens\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
