// SPDX-License-Identifier: MIT
// @bench-id: game-packet-codec
// @bench-suite: game
// @bench-default-inner: 100
options gen2

require strings
require daslib/math_bits

let PACKET_BYTES = 2048
let HEADER_BYTES = 16
let ENTITY_COUNT = 120
let USED_BYTES = HEADER_BYTES + ENTITY_COUNT * 16
let PKT_MAGIC = 0x54534647u

def write_u16_le(var buf : uint8[2048]; pos : int; v : uint) {
    buf[pos] = uint8(v & 0xFFu)
    buf[pos + 1] = uint8((v >> 8u) & 0xFFu)
}

def write_u16_be(var buf : uint8[2048]; pos : int; v : uint) {
    buf[pos] = uint8((v >> 8u) & 0xFFu)
    buf[pos + 1] = uint8(v & 0xFFu)
}

def write_u32_le(var buf : uint8[2048]; pos : int; v : uint) {
    buf[pos] = uint8(v & 0xFFu)
    buf[pos + 1] = uint8((v >> 8u) & 0xFFu)
    buf[pos + 2] = uint8((v >> 16u) & 0xFFu)
    buf[pos + 3] = uint8((v >> 24u) & 0xFFu)
}

def write_u32_be(var buf : uint8[2048]; pos : int; v : uint) {
    buf[pos] = uint8((v >> 24u) & 0xFFu)
    buf[pos + 1] = uint8((v >> 16u) & 0xFFu)
    buf[pos + 2] = uint8((v >> 8u) & 0xFFu)
    buf[pos + 3] = uint8(v & 0xFFu)
}

def read_u16_le(buf : uint8[2048]; pos : int) : uint {
    return uint(buf[pos]) | (uint(buf[pos + 1]) << 8u)
}

def read_u16_be(buf : uint8[2048]; pos : int) : uint {
    return (uint(buf[pos]) << 8u) | uint(buf[pos + 1])
}

def read_u32_le(buf : uint8[2048]; pos : int) : uint {
    return uint(buf[pos]) | (uint(buf[pos + 1]) << 8u) | (uint(buf[pos + 2]) << 16u) | (uint(buf[pos + 3]) << 24u)
}

def read_u32_be(buf : uint8[2048]; pos : int) : uint {
    return (uint(buf[pos]) << 24u) | (uint(buf[pos + 1]) << 16u) | (uint(buf[pos + 2]) << 8u) | uint(buf[pos + 3])
}

def encode_snapshot_packet(var raw : uint8[2048]; round_u : uint) {
    let seq = (round_u + 1u) & 0xFFFFu
    let count_u16 = uint(ENTITY_COUNT)
    let tick = round_u * 16u + 7u
    let hdr_flags = ((round_u + 3u) * 2654435u) ^ 0x13572468u

    var pos = 0
    write_u32_be(raw, pos, PKT_MAGIC); pos += 4
    write_u16_be(raw, pos, seq); pos += 2
    write_u16_le(raw, pos, count_u16); pos += 2
    write_u32_le(raw, pos, tick); pos += 4
    write_u32_be(raw, pos, hdr_flags); pos += 4

    let half_f = 0.5
    let qtr_f = 0.25
    let r_x = float(round_u & 31u) * qtr_f
    let r_y = float(round_u & 15u) * half_f

    for (i in range(ENTITY_COUNT)) {
        let iu = uint(i)
        let eid = round_u * 256u + iu + 1u
        let st_flags = (eid * 37u) ^ 0x5A3Cu
        let hp = 1000u - ((iu * 7u + round_u * 3u) & 511u)
        let px = float(iu) * half_f + r_x
        let py = float(uint(ENTITY_COUNT) - iu) * qtr_f - r_y
        write_u32_le(raw, pos, eid); pos += 4
        write_u16_be(raw, pos, st_flags); pos += 2
        write_u16_le(raw, pos, hp); pos += 2
        write_u32_le(raw, pos, float_bits_to_uint(px)); pos += 4
        write_u32_be(raw, pos, float_bits_to_uint(py)); pos += 4
    }
}

def decode_and_hash_packet(raw : uint8[2048]) : uint {
    var pos = 0
    let magic = read_u32_be(raw, pos); pos += 4
    let seq = read_u16_be(raw, pos); pos += 2
    let count = read_u16_le(raw, pos); pos += 2
    let tick = read_u32_le(raw, pos); pos += 4
    let hdr_flags = read_u32_be(raw, pos); pos += 4

    var h = 2166136261u
    h = (h ^ magic) * 16777619u
    h = (h ^ ((seq << 16u) | count)) * 16777619u
    h = (h ^ (tick ^ hdr_flags)) * 16777619u

    for (_i in range(int(count))) {
        let eid = read_u32_le(raw, pos); pos += 4
        let st_flags = read_u16_be(raw, pos); pos += 2
        let hp = read_u16_le(raw, pos); pos += 2
        let px = uint_bits_to_float(read_u32_le(raw, pos)); pos += 4
        let py = uint_bits_to_float(read_u32_be(raw, pos)); pos += 4
        let sum_bits = float_bits_to_uint(px + py)
        let word = eid ^ ((st_flags << 16u) | hp) ^ sum_bits
        h = (h ^ word) * 16777619u
    }

    for (b in range(USED_BYTES)) {
        h = (h ^ uint(raw[b])) * 16777619u
    }
    return h
}

def bench_main(inner : int) : int {
    let rounds = inner > 0 ? inner : 1
    var raw : uint8[2048]
    var total = 2166136261u
    for (r in range(rounds)) {
        encode_snapshot_packet(raw, uint(r))
        let rh = decode_and_hash_packet(raw)
        total = (total ^ rh) * 16777619u
    }
    return int(total)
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
    let inner = parse_arg_int(args, base, 100)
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"game-packet-codec\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
