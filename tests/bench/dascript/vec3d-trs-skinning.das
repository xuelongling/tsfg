// SPDX-License-Identifier: MIT
// @bench-id: vec3d-trs-skinning
// @bench-suite: game
// @bench-default-inner: 64
options gen2

require strings
require math

def step_hierarchy(joints : int; step_idx : int) : int {
    let angle_base = float(step_idx) * 0.03125
    let q_axis = quat_from_unit_vec_ang(float3(0.0, 1.0, 0.0), angle_base)
    let q_step = quat_mul(float4(0.0, 0.0, 0.0, 1.0), q_axis)
    let parent_trs = compose(float3(1.25, -0.5, 2.0), q_step, float3(1.0, 1.0, 1.0))
    var acc = float3(0.0, 0.0, 0.0)

    for (i in range(joints)) {
        let fi = float(i) * 0.00390625
        let local_pos = float3(fi, fi * 0.5, 1.0 - fi)
        let rot_pos = quat_mul_vec(q_step, local_pos)
        let local_mat = compose(rot_pos, q_step, float3(1.0, 1.0, 1.0))
        let world_mat = parent_trs * local_mat
        let p4 = world_mat * float4(local_pos.x, local_pos.y, local_pos.z, 1.0)
        acc += p4.xyz
    }
    return int(acc.x * 16.0) ^ int(acc.y * 16.0) ^ int(acc.z * 16.0)
}

def bench_main(inner : int) : int {
    let steps = inner > 0 ? inner : 64
    var chk = 0u
    for (s in range(steps)) {
        chk = (chk * 31u) ^ uint(step_hierarchy(1024, s))
    }
    return int(chk)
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
    let inner = parse_arg_int(args, base, 64)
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"vec3d-trs-skinning\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
