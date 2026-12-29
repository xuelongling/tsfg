// SPDX-License-Identifier: MIT
// @bench-id: game-grid-astar
// @bench-suite: game
// @bench-default-inner: 16
options gen2

require strings

let GRID_W = 128
let GRID_H = 128
let GRID_N = 16384
let HEAP_CAP = 4096
let INF_COST = 1000000000

var g_terrain : int[16384]
var g_gscore : int[16384]
var g_gstamp : int[16384]
var g_closed : int[16384]
var g_hkey : int[4096]
var g_hnode : int[4096]

def build_obstacle_map() {
    for (y in range(GRID_H)) {
        for (x in range(GRID_W)) {
            let idx = (y << 7) | x
            var cost = 10
            let h = (uint(idx + 17) * 1664525u) ^ (uint(y + 31) * uint(2246822519u))
            let r = (h >> 16u) & 31u
            if (r < 6u) {
                cost = 0
            } elif (r < 12u) {
                cost = 15
            } elif (r < 16u) {
                cost = 20
            }
            if ((x == 32 || x == 64 || x == 96) && (y & 15) != 7 && (y & 15) != 8) {
                cost = 0
            }
            if ((y == 40 || y == 88) && (x & 15) != 5 && (x & 15) != 6) {
                cost = 0
            }
            if (x == 0 || y == 0 || x == GRID_W - 1 || y == GRID_H - 1) {
                cost = 10
            }
            g_terrain[idx] = cost
        }
    }
}

def abs_i(v : int) : int {
    return v < 0 ? -v : v
}

def bench_main(inner : int) : int {
    let queries = inner > 0 ? inner : 1
    build_obstacle_map()
    for (i in range(GRID_N)) {
        g_gstamp[i] = 0
        g_closed[i] = 0
    }
    var hash = 2166136261u
    for (q in range(queries)) {
        let sx0 = 2 + ((q * 19) & 63)
        let sy = 2 + ((q * 29) & 63)
        let gx0 = 64 + ((q * 23 + 11) & 61)
        let gy = 64 + ((q * 37 + 7) & 61)
        let sx = g_terrain[(sy << 7) | sx0] != 0 ? sx0 : 0
        let gx = g_terrain[(gy << 7) | gx0] != 0 ? gx0 : 127
        let stamp = q + 1

        let start_idx = (sy << 7) | sx
        let goal_idx = (gy << 7) | gx
        var res = 0u
        if (start_idx != goal_idx) {
            let start_h = (abs_i(sx - gx) + abs_i(sy - gy)) * 10
            g_gstamp[start_idx] = stamp
            g_gscore[start_idx] = 0
            g_hkey[0] = (start_h << 14) | start_idx
            g_hnode[0] = start_idx
            var heap_size = 1
            var expanded = 0
            var found_cost = -1

            while (heap_size > 0) {
                let cur = g_hnode[0]
                heap_size -= 1
                if (heap_size > 0) {
                    let last_key = g_hkey[heap_size]
                    let last_node = g_hnode[heap_size]
                    var pos = 0
                    while (true) {
                        let left = (pos << 1) + 1
                        if (left >= heap_size) {
                            break
                        }
                        var smallest = left
                        let right = left + 1
                        if (right < heap_size && g_hkey[right] < g_hkey[left]) {
                            smallest = right
                        }
                        if (g_hkey[smallest] >= last_key) {
                            break
                        }
                        g_hkey[pos] = g_hkey[smallest]
                        g_hnode[pos] = g_hnode[smallest]
                        pos = smallest
                    }
                    g_hkey[pos] = last_key
                    g_hnode[pos] = last_node
                }

                if (g_closed[cur] == stamp) {
                    continue
                }
                g_closed[cur] = stamp
                expanded += 1
                if (cur == goal_idx) {
                    found_cost = g_gscore[cur]
                    break
                }

                let cur_g = g_gscore[cur]
                let cx = cur & 127
                let cy = cur >> 7

                for (dir in range(4)) {
                    var nx = cx
                    var ny = cy
                    if (dir == 0) {
                        nx = cx + 1
                    } elif (dir == 1) {
                        nx = cx - 1
                    } elif (dir == 2) {
                        ny = cy + 1
                    } else {
                        ny = cy - 1
                    }
                    if (nx < 0 || nx >= GRID_W || ny < 0 || ny >= GRID_H) {
                        continue
                    }
                    let n_idx = (ny << 7) | nx
                    let step_cost = g_terrain[n_idx]
                    if (step_cost == 0 || g_closed[n_idx] == stamp) {
                        continue
                    }
                    let ng = cur_g + step_cost
                    let prev_g = g_gstamp[n_idx] == stamp ? g_gscore[n_idx] : INF_COST
                    if (ng < prev_g) {
                        g_gstamp[n_idx] = stamp
                        g_gscore[n_idx] = ng
                        let h_cost = (abs_i(nx - gx) + abs_i(ny - gy)) * 10
                        let f_key = ((ng + h_cost) << 14) | n_idx
                        var pos = heap_size
                        heap_size += 1
                        while (pos > 0) {
                            let parent = (pos - 1) >> 1
                            if (g_hkey[parent] <= f_key) {
                                break
                            }
                            g_hkey[pos] = g_hkey[parent]
                            g_hnode[pos] = g_hnode[parent]
                            pos = parent
                        }
                        g_hkey[pos] = f_key
                        g_hnode[pos] = n_idx
                    }
                }
            }
            res = uint(found_cost * 131) ^ uint(expanded)
        }
        hash = (hash ^ res) * 16777619u
    }
    return int(hash)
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
    let inner = parse_arg_int(args, base, 16)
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"game-grid-astar\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
