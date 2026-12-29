// SPDX-License-Identifier: MIT
// @bench-id: spatial-grid-100k
// @bench-suite: game
// @bench-default-inner: 1000
options gen2

require strings
require math

let N_POINTS = 100000
let BUCKETS = 131072
let BUCKET_MASK = 131071u
let CELL_SIZE = 4.0
let INV_CELL = 0.25
let HASH_X = 73856093u
let HASH_Y = 19349663u
let QUERY_RADIUS = 12.0

var g_xs : array<float>
var g_ys : array<float>
var g_hs : array<int>
var g_tmp_b : array<uint>
var g_offsets : array<int>
var g_sx : array<float>
var g_sy : array<float>
var g_sh : array<int>
var g_seen_stamp : array<int>
var g_query_epoch : int = 0

def next_u32(var s : uint&) : uint {
    var x = s
    x ^= x << 13u
    x ^= x >> 17u
    x ^= x << 5u
    s = x
    return x
}

def init_buffers() {
    if (length(g_xs) != N_POINTS) {
        resize(g_xs, N_POINTS)
        resize(g_ys, N_POINTS)
        resize(g_hs, N_POINTS)
        resize(g_tmp_b, N_POINTS)
        resize(g_offsets, BUCKETS + 1)
        resize(g_sx, N_POINTS)
        resize(g_sy, N_POINTS)
        resize(g_sh, N_POINTS)
        resize(g_seen_stamp, N_POINTS)
    }
    g_query_epoch = 0
    var rng = 0x12345678u
    let scale = 1.0 / 256.0
    for (i in range(N_POINTS)) {
        g_xs[i] = float(next_u32(rng) & 0xFFFFu) * scale
        g_ys[i] = float(next_u32(rng) & 0xFFFFu) * scale
        g_hs[i] = i
        g_seen_stamp[i] = 0
    }
}

def cell_coord(v : float) : int {
    return int(floor(v * INV_CELL))
}

def hash_2d(cx, cy : int) : uint {
    return ((uint(cx) * HASH_X) ^ (uint(cy) * HASH_Y)) & BUCKET_MASK
}

def rebuild_grid() {
    for (b in range(BUCKETS + 1)) {
        g_offsets[b] = 0
    }
    for (i in range(N_POINTS)) {
        let b = hash_2d(cell_coord(g_xs[i]), cell_coord(g_ys[i]))
        g_tmp_b[i] = b
        g_offsets[int(b)] += 1
    }
    var running = 0
    for (b in range(BUCKETS)) {
        running += g_offsets[b]
        g_offsets[b] = running
    }
    g_offsets[BUCKETS] = running
    var i = N_POINTS
    while (i > 0) {
        i -= 1
        let b = int(g_tmp_b[i])
        let dst_i = g_offsets[b] - 1
        g_offsets[b] = dst_i
        g_sx[dst_i] = g_xs[i]
        g_sy[dst_i] = g_ys[i]
        g_sh[dst_i] = g_hs[i]
    }
}

def query_radius_count(cx, cy, radius : float) : int {
    g_query_epoch += 1
    let epoch = g_query_epoch
    let r2 = radius * radius
    let min_cx = cell_coord(cx - radius)
    let max_cx = cell_coord(cx + radius)
    let min_cy = cell_coord(cy - radius)
    let max_cy = cell_coord(cy + radius)
    var hits = 0
    var gy = min_cy
    while (gy <= max_cy) {
        var gx = min_cx
        while (gx <= max_cx) {
            let b = int(hash_2d(gx, gy))
            let s = g_offsets[b]
            let e = g_offsets[b + 1]
            for (i in range(s, e)) {
                let dx = g_sx[i] - cx
                let dy = g_sy[i] - cy
                if (dx * dx + dy * dy <= r2) {
                    let id = g_sh[i]
                    if (g_seen_stamp[id] != epoch) {
                        g_seen_stamp[id] = epoch
                        hits += 1
                    }
                }
            }
            gx += 1
        }
        gy += 1
    }
    return hits
}

def bench_step(queries : int) : int {
    rebuild_grid()
    var rng = 0x12345678u
    let scale = 1.0 / 256.0
    for (_i in range(N_POINTS)) {
        next_u32(rng)
        next_u32(rng)
    }
    var total_hits = 0
    for (_q in range(queries)) {
        let qx = float(next_u32(rng) & 0xFFFFu) * scale
        let qy = float(next_u32(rng) & 0xFFFFu) * scale
        total_hits += query_radius_count(qx, qy, QUERY_RADIUS)
    }
    return total_hits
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
    let inner = parse_arg_int(args, base, 1000)
    let warmup = parse_arg_int(args, base + 1, 1)
    let iters = parse_arg_int(args, base + 2, 1)
    init_buffers()
    var sink = 0
    for (_w in range(warmup)) {
        sink = bench_step(inner)
    }
    let t0 = ref_time_ticks()
    var chk = 0
    for (_r in range(iters)) {
        chk = bench_step(inner)
        sink ^= chk
    }
    let usec = get_time_usec(t0)
    let elapsed_ms = double(usec) / 1000.0lf
    print("\{\"engine\":\"dascript-interp\",\"id\":\"spatial-grid-100k\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
