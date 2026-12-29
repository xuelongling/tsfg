// SPDX-License-Identifier: MIT
// @bench-id: snapshot-cow-100k
// @bench-suite: specialty
// @bench-default-inner: 600
options gen2

require strings

let N_ENTITIES = 100000
let PAGE_SIZE = 4096
let NUM_PAGES = 25 // ceil(100000 / 4096)
let RING_CAP = 64
let ENTITY_BYTES = 16

struct Entity16 {
    px : float
    py : float
    vx : float
    vy : float
}

struct CowPage {
    refs : int
    data : Entity16[4096]
}

def seed_flat(var buf : array<Entity16>) {
    resize(buf, N_ENTITIES)
    for (i in range(N_ENTITIES)) {
        buf[i].px = float((i & 1023) - 512) * 0.25
        buf[i].py = float(((i * 3) & 1023) - 512) * 0.125
        buf[i].vx = 0.25
        buf[i].vy = -0.125
    }
}

def checksum_flat(buf : array<Entity16>) : int {
    var chk = 0u
    for (i in range(N_ENTITIES)) {
        let px_bits = unsafe(reinterpret<uint>(buf[i].px))
        let py_bits = unsafe(reinterpret<uint>(buf[i].py))
        chk = (chk * 31u) ^ px_bits ^ py_bits
    }
    return int(chk)
}

def checksum_pages(pages : array<CowPage?>) : int {
    var chk = 0u
    for (i in range(N_ENTITIES)) {
        let pg = pages[i / PAGE_SIZE]
        let off = i % PAGE_SIZE
        let px_bits = unsafe(reinterpret<uint>(pg.data[off].px))
        let py_bits = unsafe(reinterpret<uint>(pg.data[off].py))
        chk = (chk * 31u) ^ px_bits ^ py_bits
    }
    return int(chk)
}

def release_page(var p : CowPage?) {
    if (p != null) {
        p.refs -= 1
        if (p.refs == 0) {
            unsafe {
                delete p
            }
        }
    }
}

def bench_snapshot_once(frames : int; var full_ms : double&; var cow_ms : double&) : int {
    // 1. Full-copy naive ring (memcpy 1.6 MB/frame into pre-allocated 64-slot ring)
    var live_full : array<Entity16>
    seed_flat(live_full)
    var full_ring : array<array<Entity16>>
    resize(full_ring, RING_CAP)
    for (s in range(RING_CAP)) {
        resize(full_ring[s], N_ENTITIES)
    }

    let tf0 = ref_time_ticks()
    for (f in range(frames)) {
        let slot = f % RING_CAP
        unsafe {
            memcpy(addr(full_ring[slot][0]), addr(live_full[0]), N_ENTITIES * ENTITY_BYTES)
        }
        let page = f % NUM_PAGES
        let start_i = page * PAGE_SIZE
        var end_i = start_i + PAGE_SIZE
        if (end_i > N_ENTITIES) {
            end_i = N_ENTITIES
        }
        for (i in range(start_i, end_i)) {
            live_full[i].px += live_full[i].vx
            live_full[i].py += live_full[i].vy
        }
    }
    let full_usec = get_time_usec(tf0)
    full_ms = double(full_usec) / 1000.0lf
    let full_chk = checksum_flat(live_full)

    // 2. 4,096-entity page-CoW ring (ref-counted pages, copy only 1 dirty 64 KB page/frame)
    seed_flat(live_full)
    var live_pages : array<CowPage?>
    resize(live_pages, NUM_PAGES)
    for (p in range(NUM_PAGES)) {
        var pg = new CowPage()
        pg.refs = 1
        let start_i = p * PAGE_SIZE
        var count = N_ENTITIES - start_i
        if (count > PAGE_SIZE) {
            count = PAGE_SIZE
        }
        unsafe {
            memcpy(addr(pg.data[0]), addr(live_full[start_i]), count * ENTITY_BYTES)
        }
        live_pages[p] = pg
    }

    var cow_ring : array<array<CowPage?>>
    resize(cow_ring, RING_CAP)
    for (s in range(RING_CAP)) {
        resize(cow_ring[s], NUM_PAGES)
    }

    let tc0 = ref_time_ticks()
    for (f in range(frames)) {
        let slot = f % RING_CAP
        for (p in range(NUM_PAGES)) {
            release_page(cow_ring[slot][p])
            var lp = live_pages[p]
            lp.refs += 1
            cow_ring[slot][p] = lp
        }
        let page = f % NUM_PAGES
        let start_i = page * PAGE_SIZE
        var count = N_ENTITIES - start_i
        if (count > PAGE_SIZE) {
            count = PAGE_SIZE
        }
        var cur = live_pages[page]
        if (cur.refs > 1) {
            var copy = new CowPage()
            copy.refs = 1
            unsafe {
                memcpy(addr(copy.data[0]), addr(cur.data[0]), count * ENTITY_BYTES)
            }
            cur.refs -= 1
            live_pages[page] = copy
            cur = copy
        }
        for (k in range(count)) {
            cur.data[k].px += cur.data[k].vx
            cur.data[k].py += cur.data[k].vy
        }
    }
    let cow_usec = get_time_usec(tc0)
    cow_ms = double(cow_usec) / 1000.0lf
    let cow_chk = checksum_pages(live_pages)

    // Clean up ref-counted pages before returning
    for (s in range(RING_CAP)) {
        for (p in range(NUM_PAGES)) {
            release_page(cow_ring[s][p])
            cow_ring[s][p] = null
        }
    }
    for (p in range(NUM_PAGES)) {
        release_page(live_pages[p])
        live_pages[p] = null
    }
    if (full_chk != cow_chk) {
        return -1
    }
    return cow_chk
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
    let frames = parse_arg_int(args, base, 600)
    let warmup = parse_arg_int(args, base + 1, 1)
    let iters = parse_arg_int(args, base + 2, 1)
    let n_frames = frames > 0 ? frames : 600

    var sink = 0
    var tmp_full = 0.0lf
    var tmp_cow = 0.0lf
    for (_w in range(warmup)) {
        sink ^= bench_snapshot_once(n_frames, tmp_full, tmp_cow)
    }

    var sum_full_ms = 0.0lf
    var sum_cow_ms = 0.0lf
    var chk = 0
    for (_r in range(iters)) {
        var fm = 0.0lf
        var cm = 0.0lf
        chk = bench_snapshot_once(n_frames, fm, cm)
        sum_full_ms += fm
        sum_cow_ms += cm
        sink ^= chk
    }
    let div_iters = double(iters > 0 ? iters : 1)
    let full_per_iter = sum_full_ms / div_iters
    let cow_per_iter = sum_cow_ms / div_iters
    let full_us_per_frame = full_per_iter * 1000.0lf / double(n_frames)
    let cow_us_per_frame = cow_per_iter * 1000.0lf / double(n_frames)
    print("\{\"engine\":\"dascript-interp\",\"id\":\"snapshot-cow-100k\",\"inner\":{n_frames},\"iters\":{iters},\"elapsedMs\":{sum_cow_ms},\"checksum\":{chk},\"fullCopyTotalMs\":{full_per_iter},\"fullCopyUsPerFrame\":{full_us_per_frame},\"cow4096PageTotalMs\":{cow_per_iter},\"cow4096PageUsPerFrame\":{cow_us_per_frame}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
