// SPDX-License-Identifier: MIT
// @bench-id: game-host-c-abi
// @bench-suite: game
// @bench-default-inner: 1
options gen2

require strings

let HALF_CALLS = 25000
let CMD_COUNT = 512
let CMD_BUF_BYTES = 8192

def host_tick_step(entity_id, state : int) : int {
    let mixed = (uint(state) ^ (uint(entity_id + 1) * 1103515245u)) * 16777619u
    let hi = mixed >> 13u
    return int(mixed ^ hi)
}

def local_accum(a, b : int) : int {
    return int((uint(a) + uint(b) * 31u) ^ 0x5A3C9617u)
}

def write_u32_le(var buf : uint8[8192]; pos : int; v : uint) {
    buf[pos] = uint8(v & 0xFFu)
    buf[pos + 1] = uint8((v >> 8u) & 0xFFu)
    buf[pos + 2] = uint8((v >> 16u) & 0xFFu)
    buf[pos + 3] = uint8((v >> 24u) & 0xFFu)
}

def encode_draw_commands(var buf : uint8[8192]; seed : int) : int {
    var s = uint(seed)
    var pos = 0
    for (i in range(CMD_COUNT)) {
        let iu = uint(i)
        let opcode = (iu & 7u) + 1u
        let xy = ((iu * 13u + s) & 0xFFFFu) | (((iu * 29u + 7u) & 0xFFFFu) << 16u)
        let wh = (32u + (iu & 63u)) | ((16u + ((iu * 3u) & 31u)) << 16u)
        let rgba = (s ^ iu) * 16777619u
        write_u32_le(buf, pos, opcode); pos += 4
        write_u32_le(buf, pos, xy); pos += 4
        write_u32_le(buf, pos, wh); pos += 4
        write_u32_le(buf, pos, rgba); pos += 4
        s += 1013904223u
    }
    return CMD_BUF_BYTES
}

def hash_cmd_buf(buf : uint8[8192]) : uint {
    var h = 2166136261u
    for (i in range(CMD_BUF_BYTES)) {
        h = (h ^ uint(buf[i])) * 16777619u
    }
    return h
}

def bench_main(inner : int) : int {
    let scale = inner > 0 ? inner : 1
    let half = HALF_CALLS * scale
    var acc = 1337
    for (i in range(half)) {
        acc = host_tick_step(i, acc)
    }
    for (i in range(half)) {
        acc = local_accum(acc, i)
    }
    var buf : uint8[8192]
    let written = encode_draw_commands(buf, acc)
    let buf_hash = hash_cmd_buf(buf)
    return int(uint(acc) ^ buf_hash ^ uint(written))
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
    let inner = parse_arg_int(args, base, 1)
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"game-host-c-abi\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
