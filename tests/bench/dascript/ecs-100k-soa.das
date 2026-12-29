// SPDX-License-Identifier: MIT
// @bench-id: ecs-100k-soa
// @bench-suite: game
// @bench-default-inner: 60
options gen2

require strings
require daslib/math_bits

let ENTITY_COUNT = 100000
let CHUNK_SIZE = 4096

var g_px : array<float>
var g_py : array<float>
var g_vx : array<float>
var g_vy : array<float>

def seed_cols() {
    if (length(g_px) != ENTITY_COUNT) {
        resize(g_px, ENTITY_COUNT)
        resize(g_py, ENTITY_COUNT)
        resize(g_vx, ENTITY_COUNT)
        resize(g_vy, ENTITY_COUNT)
    }
    for (i in range(ENTITY_COUNT)) {
        if (i == 0) {
            g_px[0] = uint_bits_to_float(0xbf800002u)
            g_py[0] = uint_bits_to_float(0x80000000u)
            g_vx[0] = uint_bits_to_float(0x3f800001u)
            g_vy[0] = uint_bits_to_float(0x80000000u)
        } elif (i == 1) {
            g_px[1] = uint_bits_to_float(0x00000001u)
            g_py[1] = uint_bits_to_float(0x80000001u)
            g_vx[1] = uint_bits_to_float(0x00000003u)
            g_vy[1] = uint_bits_to_float(0x80000003u)
        } else {
            g_px[i] = float((i % 512) - 256) * 0.25 + 1.0e-5 * float(i % 17)
            g_py[i] = float(((i * 7) % 512) - 256) * 0.125
            g_vx[i] = float((i % 11) - 5) * 0.5 + 0.0009765625
            g_vy[i] = float((i % 9) - 4) * 0.375
        }
    }
}

def integrate_chunk(off : int; len : int; dt : float) {
    let end_idx = off + len
    for (i in range(off, end_idx)) {
        g_px[i] = g_px[i] + g_vx[i] * dt
        g_py[i] = g_py[i] + g_vy[i] * dt
    }
}

def hash_pos() : int {
    var h = 0u
    for (i in range(ENTITY_COUNT)) {
        h = (h * 31u) ^ float_bits_to_uint(g_px[i]) ^ float_bits_to_uint(g_py[i])
    }
    return int(h)
}

def bench_step(frames : int) : int {
    let dt = uint_bits_to_float(0x3f800001u)
    for (_f in range(frames)) {
        var off = 0
        while (off < ENTITY_COUNT) {
            let len = (off + CHUNK_SIZE <= ENTITY_COUNT) ? CHUNK_SIZE : (ENTITY_COUNT - off)
            integrate_chunk(off, len, dt)
            off += CHUNK_SIZE
        }
    }
    return hash_pos()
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
    let inner = parse_arg_int(args, base, 60)
    let warmup = parse_arg_int(args, base + 1, 1)
    let iters = parse_arg_int(args, base + 2, 1)
    var sink = 0
    for (_w in range(warmup)) {
        seed_cols()
        sink = bench_step(inner)
    }
    var total_usec = 0l
    var chk = 0
    for (_r in range(iters)) {
        seed_cols()
        let t0 = ref_time_ticks()
        chk = bench_step(inner)
        total_usec += int64(get_time_usec(t0))
        sink ^= chk
    }
    let elapsed_ms = double(total_usec) / 1000.0lf
    print("\{\"engine\":\"dascript-interp\",\"id\":\"ecs-100k-soa\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
