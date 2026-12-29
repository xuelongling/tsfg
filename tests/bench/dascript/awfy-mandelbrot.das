// SPDX-License-Identifier: MIT
// @bench-id: awfy-mandelbrot
// @bench-suite: awfy
// @bench-default-inner: 500
options gen2

require strings

def mandelbrot(size : int) : int {
    var sum = 0
    var byte_acc = 0
    var bit_num = 0
    var y = 0
    let size_f = double(size)

    while (y < size) {
        let ci = (2.0lf * double(y) / size_f) - 1.0lf
        var x = 0
        while (x < size) {
            var zrzr = 0.0lf
            var zi = 0.0lf
            var zizi = 0.0lf
            let cr = (2.0lf * double(x) / size_f) - 1.5lf

            var z = 0
            var not_done = true
            var escape = 0
            while (not_done && z < 50) {
                let zr = zrzr - zizi + cr
                zi = 2.0lf * zr * zi + ci
                zrzr = zr * zr
                zizi = zi * zi
                if (zrzr + zizi > 4.0lf) {
                    not_done = false
                    escape = 1
                }
                z += 1
            }

            byte_acc = (byte_acc << 1) + escape
            bit_num += 1

            if (bit_num == 8) {
                sum ^= byte_acc
                byte_acc = 0
                bit_num = 0
            } elif (x == size - 1) {
                byte_acc <<= (8 - bit_num)
                sum ^= byte_acc
                byte_acc = 0
                bit_num = 0
            }
            x += 1
        }
        y += 1
    }
    return sum
}

def bench_main(inner : int) : int {
    let size = inner > 0 ? inner : 500
    let res = mandelbrot(size)
    if (size == 500 && res != 191) {
        return -1
    }
    return res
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
    let inner = parse_arg_int(args, base, 500)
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"awfy-mandelbrot\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
