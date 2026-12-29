// SPDX-License-Identifier: MIT
// @bench-id: awfy-nbody
// @bench-suite: awfy
// @bench-default-inner: 250000
options gen2

require strings
require math

let NBODY_PI = 3.141592653589793lf
let SOLAR_MASS = 4.0lf * NBODY_PI * NBODY_PI
let DAYS_PER_YEAR = 365.24lf

def bench_main(inner : int) : int {
    let steps = inner > 0 ? inner : 250000
    var bx : double[5]
    var by : double[5]
    var bz : double[5]
    var vx : double[5]
    var vy : double[5]
    var vz : double[5]
    var mass : double[5]

    bx[0] = 0.0lf; by[0] = 0.0lf; bz[0] = 0.0lf
    vx[0] = 0.0lf; vy[0] = 0.0lf; vz[0] = 0.0lf
    mass[0] = 1.0lf * SOLAR_MASS

    bx[1] = 4.84143144246472090e+00lf
    by[1] = -1.16032004402742839e+00lf
    bz[1] = -1.03622044471123109e-01lf
    vx[1] = 1.66007664274403694e-03lf * DAYS_PER_YEAR
    vy[1] = 7.69901118419740425e-03lf * DAYS_PER_YEAR
    vz[1] = -6.90460016972063023e-05lf * DAYS_PER_YEAR
    mass[1] = 9.54791938424326609e-04lf * SOLAR_MASS

    bx[2] = 8.34336671824457987e+00lf
    by[2] = 4.12479856412430479e+00lf
    bz[2] = -4.03523417114321381e-01lf
    vx[2] = -2.76742510726862411e-03lf * DAYS_PER_YEAR
    vy[2] = 4.99852801234917238e-03lf * DAYS_PER_YEAR
    vz[2] = 2.30417297573763929e-05lf * DAYS_PER_YEAR
    mass[2] = 2.85885980666130812e-04lf * SOLAR_MASS

    bx[3] = 1.28943695621391310e+01lf
    by[3] = -1.51111514016986312e+01lf
    bz[3] = -2.23307578892655734e-01lf
    vx[3] = 2.96460137564761618e-03lf * DAYS_PER_YEAR
    vy[3] = 2.37847173959480950e-03lf * DAYS_PER_YEAR
    vz[3] = -2.96589568540237556e-05lf * DAYS_PER_YEAR
    mass[3] = 4.36624404335156298e-05lf * SOLAR_MASS

    bx[4] = 1.53796971148509165e+01lf
    by[4] = -2.59193146099879641e+01lf
    bz[4] = 1.79258772950371181e-01lf
    vx[4] = 2.68067772490389322e-03lf * DAYS_PER_YEAR
    vy[4] = 1.62824170038242295e-03lf * DAYS_PER_YEAR
    vz[4] = -9.51592254519715870e-05lf * DAYS_PER_YEAR
    mass[4] = 5.15138902046611451e-05lf * SOLAR_MASS

    var px = 0.0lf
    var py = 0.0lf
    var pz = 0.0lf
    for (i in range(5)) {
        let m = mass[i]
        px += vx[i] * m
        py += vy[i] * m
        pz += vz[i] * m
    }
    vx[0] = -(px / SOLAR_MASS)
    vy[0] = -(py / SOLAR_MASS)
    vz[0] = -(pz / SOLAR_MASS)

    let dt = 0.01lf
    for (_step in range(steps)) {
        for (i in range(5)) {
            let ix = bx[i]
            let iy = by[i]
            let iz = bz[i]
            let im = mass[i]
            var ivx = vx[i]
            var ivy = vy[i]
            var ivz = vz[i]
            for (j in range(i + 1, 5)) {
                let dx = ix - bx[j]
                let dy = iy - by[j]
                let dz = iz - bz[j]
                let d_sq = dx * dx + dy * dy + dz * dz
                let distance = sqrt(d_sq)
                let mag = dt / (d_sq * distance)
                let jm = mass[j]

                ivx -= dx * jm * mag
                ivy -= dy * jm * mag
                ivz -= dz * jm * mag

                vx[j] += dx * im * mag
                vy[j] += dy * im * mag
                vz[j] += dz * im * mag
            }
            vx[i] = ivx
            vy[i] = ivy
            vz[i] = ivz
        }
        for (i in range(5)) {
            bx[i] += dt * vx[i]
            by[i] += dt * vy[i]
            bz[i] += dt * vz[i]
        }
    }

    var e = 0.0lf
    for (i in range(5)) {
        let im = mass[i]
        let ivx = vx[i]
        let ivy = vy[i]
        let ivz = vz[i]
        e += 0.5lf * im * (ivx * ivx + ivy * ivy + ivz * ivz)
        for (j in range(i + 1, 5)) {
            let dx = bx[i] - bx[j]
            let dy = by[i] - by[j]
            let dz = bz[i] - bz[j]
            let distance = sqrt(dx * dx + dy * dy + dz * dz)
            e -= (im * mass[j]) / distance
        }
    }

    if (steps == 250000 && abs(e - (-0.1690859889909308lf)) > 1e-12lf) {
        return -1
    }
    return int(floor(e * 1000000000.0lf + 0.5lf))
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
    let inner = parse_arg_int(args, base, 250000)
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"awfy-nbody\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
