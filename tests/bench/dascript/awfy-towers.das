// SPDX-License-Identifier: MIT
// @bench-id: awfy-towers
// @bench-suite: awfy
// @bench-default-inner: 10
options gen2

require strings

struct TowersDisk {
    size : int
    next : TowersDisk?
}

class Towers {
    piles : TowersDisk? [3]
    moves_done : int

    def push_disk(var disk : TowersDisk?; pile : int) {
        var top = piles[pile]
        if (top != null && disk.size >= top.size) {
            moves_done = -1
            return
        }
        disk.next = top
        piles[pile] = disk
    }

    def pop_disk_from(pile : int) : TowersDisk? {
        var top = piles[pile]
        if (top == null) {
            moves_done = -1
            return new TowersDisk(size = -1)
        }
        piles[pile] = top.next
        top.next = null
        return top
    }

    def move_top_disk(from_pile, to_pile : int) {
        push_disk(pop_disk_from(from_pile), to_pile)
        moves_done += 1
    }

    def build_tower_at(pile, disks : int) {
        var i = disks
        while (i >= 0) {
            push_disk(new TowersDisk(size = i), pile)
            i -= 1
        }
    }

    def move_disks(disks, from_pile, to_pile : int) {
        if (disks == 1) {
            move_top_disk(from_pile, to_pile)
        } else {
            let other_pile = (3 - from_pile) - to_pile
            move_disks(disks - 1, from_pile, other_pile)
            move_top_disk(from_pile, to_pile)
            move_disks(disks - 1, other_pile, to_pile)
        }
    }

    def benchmark() : int {
        piles[0] = null
        piles[1] = null
        piles[2] = null
        build_tower_at(0, 13)
        moves_done = 0
        move_disks(13, 0, 1)
        return moves_done
    }
}

def bench_main(inner : int) : int {
    let iters = inner > 0 ? inner : 1
    var bench = new Towers()
    var total = 0
    for (_i in range(iters)) {
        let moves = bench->benchmark()
        if (moves != 8191) {
            return -1
        }
        total += moves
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"awfy-towers\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
