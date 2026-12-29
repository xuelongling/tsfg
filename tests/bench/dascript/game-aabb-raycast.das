// SPDX-License-Identifier: MIT
// @bench-id: game-aabb-raycast
// @bench-suite: game
// @bench-default-inner: 4
options gen2

require strings

let NUM_BOXES = 512
let NUM_RAYS = 128
let MAX_DIST = 256.0
let BIG_T = 1000000.0
let INV_DIRS = fixed_array<float>(-2.0, -1.0, -0.5, -0.25, 0.25, 0.5, 1.0, 2.0)

def init_boxes(var boxes : float4[512]; round_seed : int) {
    let q_step = 0.25
    for (i in range(NUM_BOXES)) {
        let k = uint(i) + uint(round_seed) * 31u + 1u
        let hx = (k * 1664525u) ^ 0x5A3C9617u
        let hy = (k * 214013u) ^ 0x3C6EF372u
        let x0 = float((hx >> 16u) & 511u) * q_step
        let y0 = float((hy >> 16u) & 511u) * q_step
        let w = float(((hx >> 8u) & 31u) + 4u) * q_step
        let h = float(((hy >> 8u) & 31u) + 4u) * q_step
        boxes[i] = float4(x0, y0, x0 + w, y0 + h)
    }
}

def trace_ray(boxes : float4[512]; origin : float2; inv_dir : float2) : float2 {
    var best_t = BIG_T
    var best_idx = -1
    for (i in range(NUM_BOXES)) {
        let b = boxes[i]
        let t1 = (b.xy - origin) * inv_dir
        let t2 = (b.zw - origin) * inv_dir
        let tmin_x = t1.x < t2.x ? t1.x : t2.x
        let tmax_x = t1.x > t2.x ? t1.x : t2.x
        let tmin_y = t1.y < t2.y ? t1.y : t2.y
        let tmax_y = t1.y > t2.y ? t1.y : t2.y
        let tmin = tmin_x > tmin_y ? tmin_x : tmin_y
        let tmax = tmax_x < tmax_y ? tmax_x : tmax_y
        let enter_t = tmin > 0.0 ? tmin : 0.0
        if (tmax >= enter_t && enter_t <= MAX_DIST && enter_t < best_t) {
            best_t = enter_t
            best_idx = i
        }
    }
    return float2(float(best_idx), best_idx >= 0 ? best_t : 0.0)
}

def count_window_overlaps(boxes : float4[512]) : int {
    var overlaps = 0
    for (i in range(NUM_BOXES)) {
        let a = boxes[i]
        let limit = (i + 32 < NUM_BOXES) ? (i + 32) : NUM_BOXES
        for (j in range(i + 1, limit)) {
            let b = boxes[j]
            if (a.x <= b.z && a.z >= b.x && a.y <= b.w && a.w >= b.y) {
                overlaps += 1
            }
        }
    }
    return overlaps
}

def run_raycast_round(boxes : float4[512]; round_idx : int) : uint {
    let q_step = 0.25
    let quant_scale = 16.0
    var h = 2166136261u
    for (r in range(NUM_RAYS)) {
        let k = uint(r) + uint(round_idx) * 131u + 7u
        let rx = k * 1103515245u + 12345u
        let ry = k * 69069u + 1u
        let ox = float((rx >> 16u) & 511u) * q_step
        let oy = float((ry >> 16u) & 511u) * q_step
        let inv_dx = INV_DIRS[int((rx >> 8u) & 7u)]
        let inv_dy = INV_DIRS[int((ry >> 8u) & 7u)]
        let hit = trace_ray(boxes, float2(ox, oy), float2(inv_dx, inv_dy))
        let hit_idx = int(hit.x)
        let q_dist = int(hit.y * quant_scale)
        h = (h ^ uint(hit_idx)) * 16777619u
        h = (h ^ uint(q_dist)) * 16777619u
    }
    let overlaps = count_window_overlaps(boxes)
    return (h ^ uint(overlaps)) * 16777619u
}

def bench_main(inner : int) : int {
    let rounds = inner > 0 ? inner : 1
    var boxes : float4[512]
    var total_hash = 2166136261u
    for (r in range(rounds)) {
        init_boxes(boxes, r)
        let rh = run_raycast_round(boxes, r)
        total_hash = (total_hash ^ rh) * 16777619u
    }
    return int(total_hash)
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
    let inner = parse_arg_int(args, base, 4)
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"game-aabb-raycast\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
