// SPDX-License-Identifier: MIT
// @bench-id: awfy-list
// @bench-suite: awfy
// @bench-default-inner: 10
options gen2

require strings

struct ListElem {
    val : int
    next : ListElem?
}

def list_length(e : ListElem?) : int {
    var cur = e
    var len = 0
    while (cur != null) {
        len += 1
        cur = cur.next
    }
    return len
}

def make_list(length : int) : ListElem? {
    if (length == 0) {
        return null
    }
    return new ListElem(val = length, next = make_list(length - 1))
}

def is_shorter_than(x, y : ListElem?) : bool {
    var x_tail = x
    var y_tail = y
    while (y_tail != null) {
        if (x_tail == null) {
            return true
        }
        x_tail = x_tail.next
        y_tail = y_tail.next
    }
    return false
}

def tail(var x, y, z : ListElem?) : ListElem? {
    if (is_shorter_than(y, x)) {
        var xn = x != null ? x.next : null
        var yn = y != null ? y.next : null
        var zn = z != null ? z.next : null
        return tail(
            tail(xn, y, z),
            tail(yn, z, x),
            tail(zn, x, y)
        )
    }
    return z
}

def list_once() : int {
    let result = tail(make_list(15), make_list(10), make_list(6))
    if (result == null) {
        return -1
    }
    return list_length(result)
}

def bench_main(inner : int) : int {
    let iters = inner > 0 ? inner : 1
    var total = 0
    for (_i in range(iters)) {
        let len = list_once()
        if (len != 10) {
            return -1
        }
        total += len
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"awfy-list\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
