// SPDX-License-Identifier: MIT
// @bench-id: game-ecs-boids
// @bench-suite: game
// @bench-default-inner: 5
options gen2

require strings
require math
require daslib/math_bits

let NUM_BOIDS = 10000
let GRID_BUCKETS = 256
let WORLD_SIZE = 256.0
let WORLD_HALF = 128.0
let WORLD_BOUNCE = 512.0
let INV_CELL = 0.0625
let DT = 0.015625
let MAX_SPEED = 16.0
let MIN_SPEED = -16.0
let COH_W = 0.0625
let ALI_W = 0.125
let SEP_W = 0.00390625
let GRAV_W = 0.0078125

var g_pos : array<float2>
var g_vel : array<float2>
var g_cell_cnt : int[256]
var g_cell_pos : float2[256]
var g_cell_vel : float2[256]

def init_swarm() {
    if (length(g_pos) != NUM_BOIDS) {
        resize(g_pos, NUM_BOIDS)
        resize(g_vel, NUM_BOIDS)
    }
    let scale_pos = 0.00390625
    let scale_vel = 0.25
    for (i in range(NUM_BOIDS)) {
        let idx1 = uint(i) + 1u
        let hx = ((idx1 * 1664525u) ^ 0x5A3C9617u) & 0xFFFFu
        let hy = ((idx1 * 214013u) ^ 0x3C6EF372u) & 0xFFFFu
        let svx = int(((idx1 * 1103515245u + 12345u) >> 16u) & 63u) - 32
        let svy = int(((idx1 * 69069u + 1u) >> 16u) & 63u) - 32
        g_pos[i] = float2(float(hx) * scale_pos, float(hy) * scale_pos)
        g_vel[i] = float2(float(svx) * scale_vel, float(svy) * scale_vel)
    }
}

def cell_index(p : float2) : int {
    var cx = int(p.x * INV_CELL)
    var cy = int(p.y * INV_CELL)
    if (cx < 0) {
        cx = 0
    }
    if (cx >= 16) {
        cx = 15
    }
    if (cy < 0) {
        cy = 0
    }
    if (cy >= 16) {
        cy = 15
    }
    return (cy << 4) | cx
}

def step_boids_tick() {
    for (b in range(GRID_BUCKETS)) {
        g_cell_cnt[b] = 0
        g_cell_pos[b] = float2(0.0, 0.0)
        g_cell_vel[b] = float2(0.0, 0.0)
    }
    for (i in range(NUM_BOIDS)) {
        let p = g_pos[i]
        let b = cell_index(p)
        g_cell_cnt[b] += 1
        g_cell_pos[b] += p
        g_cell_vel[b] += g_vel[i]
    }
    for (b in range(GRID_BUCKETS)) {
        let cnt = g_cell_cnt[b]
        if (cnt > 0) {
            let inv = 1.0 / float(cnt)
            g_cell_pos[b] *= inv
            g_cell_vel[b] *= inv
        }
    }

    let world_center = float2(WORLD_HALF, WORLD_HALF)
    let min_vel = float2(MIN_SPEED, MIN_SPEED)
    let max_vel = float2(MAX_SPEED, MAX_SPEED)

    for (i in range(NUM_BOIDS)) {
        let pos0 = g_pos[i]
        let vel0 = g_vel[i]
        let b = cell_index(pos0)
        let avg_pos = g_cell_pos[b]
        let avg_vel = g_cell_vel[b]
        let cnt = g_cell_cnt[b]

        let coh = (avg_pos - pos0) * COH_W
        let ali = (avg_vel - vel0) * ALI_W
        let sep_s = cnt > 1 ? (float(cnt - 1) * SEP_W) : 0.0
        let sep = (pos0 - avg_pos) * sep_s
        let grav = (world_center - pos0) * GRAV_W

        let acc = (coh + ali) + (sep + grav)
        let next_vel = clamp(vel0 + acc * DT, min_vel, max_vel)
        let next_pos = pos0 + next_vel * DT

        var px = next_pos.x
        var py = next_pos.y
        var vx = next_vel.x
        var vy = next_vel.y

        if (px < 0.0) {
            px = -px
            vx = -vx
        } elif (px >= WORLD_SIZE) {
            px = WORLD_BOUNCE - px
            vx = -vx
        }
        if (py < 0.0) {
            py = -py
            vy = -vy
        } elif (py >= WORLD_SIZE) {
            py = WORLD_BOUNCE - py
            vy = -vy
        }

        g_pos[i] = float2(px, py)
        g_vel[i] = float2(vx, vy)
    }
}

def hash_swarm() : int {
    var h = 2166136261u
    for (b in range(GRID_BUCKETS)) {
        h = (h ^ uint(g_cell_cnt[b])) * 16777619u
    }
    for (i in range(NUM_BOIDS)) {
        let p = g_pos[i]
        h = (h ^ float_bits_to_uint(p.x)) * 16777619u
        h = (h ^ float_bits_to_uint(p.y)) * 16777619u
    }
    return int(h)
}

def bench_main(inner : int) : int {
    let ticks = inner > 0 ? inner : 1
    init_swarm()
    for (_t in range(ticks)) {
        step_boids_tick()
    }
    return hash_swarm()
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
    let inner = parse_arg_int(args, base, 5)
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"game-ecs-boids\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
