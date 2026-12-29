// SPDX-License-Identifier: MIT
// @bench-id: awfy-bounce
// @bench-suite: awfy
// @bench-default-inner: 10
options gen2

require strings

[sideeffects]
def bounce_once() : int {
    let ball_count = 100
    var xs : int[100]
    var ys : int[100]
    var x_vels : int[100]
    var y_vels : int[100]

    var seed = 74755
    for (i in range(ball_count)) {
        seed = ((seed * 1309) + 13849) & 65535
        xs[i] = seed % 500
        seed = ((seed * 1309) + 13849) & 65535
        ys[i] = seed % 500
        seed = ((seed * 1309) + 13849) & 65535
        x_vels[i] = (seed % 300) - 150
        seed = ((seed * 1309) + 13849) & 65535
        y_vels[i] = (seed % 300) - 150
    }

    var bounces = 0
    let limit = 500
    for (_step in range(50)) {
        for (j in range(ball_count)) {
            var xv = x_vels[j]
            var yv = y_vels[j]
            var x = xs[j] + xv
            var y = ys[j] + yv
            var bounced = false

            if (x > limit) {
                x = limit
                if (xv > 0) {
                    xv = -xv
                }
                bounced = true
            }
            if (x < 0) {
                x = 0
                if (xv < 0) {
                    xv = -xv
                }
                bounced = true
            }
            if (y > limit) {
                y = limit
                if (yv > 0) {
                    yv = -yv
                }
                bounced = true
            }
            if (y < 0) {
                y = 0
                if (yv < 0) {
                    yv = -yv
                }
                bounced = true
            }

            xs[j] = x
            ys[j] = y
            x_vels[j] = xv
            y_vels[j] = yv
            if (bounced) {
                bounces += 1
            }
        }
    }
    return bounces
}

def bench_main(inner : int) : int {
    let iters = inner > 0 ? inner : 1
    var total = 0
    for (_i in range(iters)) {
        let bounces = bounce_once()
        if (bounces != 1331) {
            return -1
        }
        total += bounces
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"awfy-bounce\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
