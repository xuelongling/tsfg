// SPDX-License-Identifier: MIT
// @bench-id: awfy-cd
// @bench-suite: awfy
// @bench-default-inner: 2
options gen2

require strings
require math

let MIN_X = 0.0lf
let MIN_Y = 0.0lf
let MAX_X = 1000.0lf
let MAX_Y = 1000.0lf
let MIN_Z = 0.0lf
let MAX_Z = 10.0lf
let PROXIMITY_RADIUS = 1.0lf
let GOOD_VOXEL_SIZE = 2.0lf

let COLOR_RED = 0
let COLOR_BLACK = 1

def compare_f64(a, b : double) : int {
    if (a == b) { return 0; }
    if (a < b) { return -1; }
    if (a > b) { return 1; }
    if (a == a) { return 1; }
    return -1
}

def compare_key(ax, ay, bx, by : double) : int {
    let c = compare_f64(ax, bx)
    if (c != 0) {
        return c
    }
    return compare_f64(ay, by)
}

struct Vector2D {
    x : double
    y : double
}

def v2_plus(a, b : Vector2D) : Vector2D {
    return Vector2D(x = a.x + b.x, y = a.y + b.y)
}

def v2_minus(a, b : Vector2D) : Vector2D {
    return Vector2D(x = a.x - b.x, y = a.y - b.y)
}

struct Vector3D {
    x : double
    y : double
    z : double
}

def v3_plus(a, b : Vector3D) : Vector3D {
    return Vector3D(x = a.x + b.x, y = a.y + b.y, z = a.z + b.z)
}

def v3_minus(a, b : Vector3D) : Vector3D {
    return Vector3D(x = a.x - b.x, y = a.y - b.y, z = a.z - b.z)
}

def v3_dot(a, b : Vector3D) : double {
    return a.x * b.x + a.y * b.y + a.z * b.z
}

def v3_sq_mag(a : Vector3D) : double {
    return v3_dot(a, a)
}

def v3_mag(a : Vector3D) : double {
    return sqrt(v3_sq_mag(a))
}

def v3_times(a : Vector3D; amount : double) : Vector3D {
    return Vector3D(x = a.x * amount, y = a.y * amount, z = a.z * amount)
}

let HORIZONTAL = Vector2D(x = 2.0lf, y = 0.0lf)
let VERTICAL = Vector2D(x = 0.0lf, y = 2.0lf)

struct Aircraft {
    callsign : int
    position : Vector3D
}

struct Collision {
    aircraft_a : int
    aircraft_b : int
    position : Vector3D
}

struct Motion {
    callsign : int
    pos_one : Vector3D
    pos_two : Vector3D
}

def motion_find_intersection(m1, m2 : Motion; var out_pos : Vector3D&) : bool {
    let init1 = m1.pos_one
    let init2 = m2.pos_one
    let vec1 = v3_minus(m1.pos_two, m1.pos_one)
    let vec2 = v3_minus(m2.pos_two, m2.pos_one)
    let radius = PROXIMITY_RADIUS

    let a = v3_sq_mag(v3_minus(vec2, vec1))
    if (a != 0.0lf) {
        let b = 2.0lf * v3_dot(v3_minus(init1, init2), v3_minus(vec1, vec2))
        let c = -radius * radius + v3_sq_mag(v3_minus(init2, init1))
        let discr = b * b - 4.0lf * a * c
        if (discr < 0.0lf) {
            return false
        }
        let s = sqrt(discr)
        let v1 = (-b - s) / (2.0lf * a)
        let v2 = (-b + s) / (2.0lf * a)
        if (v1 <= v2 && ((v1 <= 1.0lf && 1.0lf <= v2) || (v1 <= 0.0lf && 0.0lf <= v2) || (0.0lf <= v1 && v2 <= 1.0lf))) {
            let v = v1 > 0.0lf ? v1 : 0.0lf
            let result1 = v3_plus(init1, v3_times(vec1, v))
            let result2 = v3_plus(init2, v3_times(vec2, v))
            let result = v3_times(v3_plus(result1, result2), 0.5lf)
            if (result.x >= MIN_X && result.x <= MAX_X && result.y >= MIN_Y && result.y <= MAX_Y && result.z >= MIN_Z && result.z <= MAX_Z) {
                out_pos = result
                return true
            }
        }
        return false
    }
    let dist = v3_mag(v3_minus(init2, init1))
    if (dist <= radius) {
        out_pos = v3_times(v3_plus(init1, init2), 0.5lf)
        return true
    }
    return false
}

struct RBNode {
    kx : double
    ky : double
    has_vec : bool
    val_vec : Vector3D
    has_motions : bool
    val_motions : array<Motion>
    val_bool : bool
    left : RBNode?
    right : RBNode?
    parent : RBNode?
    color : int
}

def rb_successor(var node : RBNode?) : RBNode? {
    var x = node
    if (x.right != null) {
        var cur = x.right
        while (cur.left != null) {
            cur = cur.left
        }
        return cur
    }
    var y = x.parent
    while (y != null && x == y.right) {
        x = y
        y = y.parent
    }
    return y
}

struct RedBlackTree {
    root : RBNode?
}

def rb_find_node(var tree : RedBlackTree; kx, ky : double) : RBNode? {
    var current = tree.root
    while (current != null) {
        let cmp = compare_key(kx, ky, current.kx, current.ky)
        if (cmp == 0) {
            return current
        }
        if (cmp < 0) {
            current = current.left
        } else {
            current = current.right
        }
    }
    return null
}

def rb_has_key(var tree : RedBlackTree; kx, ky : double) : bool {
    return rb_find_node(tree, kx, ky) != null
}

def rb_left_rotate(var tree : RedBlackTree; var x : RBNode?) {
    var y = x.right
    if (y == null) { return; }
    var yl = y.left
    x.right = yl
    if (yl != null) {
        yl.parent = x
    }
    var xp = x.parent
    y.parent = xp
    if (xp == null) {
        tree.root = y
    } elif (x == xp.left) {
        xp.left = y
    } else {
        xp.right = y
    }
    y.left = x
    x.parent = y
}

def rb_right_rotate(var tree : RedBlackTree; var y : RBNode?) {
    var x = y.left
    if (x == null) { return; }
    var xr = x.right
    y.left = xr
    if (xr != null) {
        xr.parent = y
    }
    var yp = y.parent
    x.parent = yp
    if (yp == null) {
        tree.root = x
    } elif (y == yp.left) {
        yp.left = x
    } else {
        yp.right = x
    }
    x.right = y
    y.parent = x
}

def rb_fix_insert(var tree : RedBlackTree; var z_in : RBNode?) {
    var x = z_in
    while (x != tree.root) {
        var p = x.parent
        if (p == null || p.color != COLOR_RED) {
            break
        }
        var gp = p.parent
        if (gp == null) {
            break
        }
        if (p == gp.left) {
            var y = gp.right
            if (y != null && y.color == COLOR_RED) {
                p.color = COLOR_BLACK
                y.color = COLOR_BLACK
                gp.color = COLOR_RED
                x = gp
            } else {
                if (x == p.right) {
                    x = p
                    rb_left_rotate(tree, x)
                }
                var xp = x.parent
                if (xp != null) {
                    xp.color = COLOR_BLACK
                    var xgp = xp.parent
                    if (xgp != null) {
                        xgp.color = COLOR_RED
                        rb_right_rotate(tree, xgp)
                    }
                }
            }
        } else {
            var y = gp.left
            if (y != null && y.color == COLOR_RED) {
                p.color = COLOR_BLACK
                y.color = COLOR_BLACK
                gp.color = COLOR_RED
                x = gp
            } else {
                if (x == p.left) {
                    x = p
                    rb_right_rotate(tree, x)
                }
                var xp = x.parent
                if (xp != null) {
                    xp.color = COLOR_BLACK
                    var xgp = xp.parent
                    if (xgp != null) {
                        xgp.color = COLOR_RED
                        rb_left_rotate(tree, xgp)
                    }
                }
            }
        }
    }
    if (tree.root != null) {
        tree.root.color = COLOR_BLACK
    }
}

def rb_insert(var tree : RedBlackTree; kx, ky : double) : RBNode? {
    var y : RBNode?
    var x = tree.root
    while (x != null) {
        y = x
        let cmp = compare_key(kx, ky, x.kx, x.ky)
        if (cmp < 0) {
            x = x.left
        } elif (cmp > 0) {
            x = x.right
        } else {
            return x
        }
    }
    var z = new RBNode(kx = kx, ky = ky, color = COLOR_RED)
    z.parent = y
    if (y == null) {
        tree.root = z
    } elif (compare_key(kx, ky, y.kx, y.ky) < 0) {
        y.left = z
    } else {
        y.right = z
    }
    rb_fix_insert(tree, z)
    return z
}

def rb_put_vec(var tree : RedBlackTree; kx, ky : double; val : Vector3D; var out_old : Vector3D&) : bool {
    var existing = rb_find_node(tree, kx, ky)
    if (existing != null) {
        let had = existing.has_vec
        if (had) {
            out_old = existing.val_vec
        }
        existing.has_vec = true
        existing.val_vec = val
        return had
    }
    var node = rb_insert(tree, kx, ky)
    node.has_vec = true
    node.val_vec = val
    return false
}

def rb_put_bool(var tree : RedBlackTree; kx, ky : double; val : bool) : bool {
    var existing = rb_find_node(tree, kx, ky)
    if (existing != null) {
        let old = existing.val_bool
        existing.val_bool = val
        return old
    }
    var node = rb_insert(tree, kx, ky)
    node.val_bool = val
    return false
}

def rb_add_motion(var tree : RedBlackTree; kx, ky : double; m : Motion) {
    var existing = rb_find_node(tree, kx, ky)
    if (existing != null) {
        existing.has_motions = true
        push(existing.val_motions, m)
        return
    }
    var node = rb_insert(tree, kx, ky)
    node.has_motions = true
    push(node.val_motions, m)
}

def rb_remove_fixup(var tree : RedBlackTree; var x_in : RBNode?; var x_parent_in : RBNode?) {
    var x = x_in
    var x_parent = x_parent_in
    while (x != tree.root && (x == null || x.color == COLOR_BLACK)) {
        var xp = x_parent
        if (xp == null) {
            break
        }
        if (x == xp.left) {
            var w = xp.right
            if (w != null && w.color == COLOR_RED) {
                w.color = COLOR_BLACK
                xp.color = COLOR_RED
                rb_left_rotate(tree, xp)
                w = xp.right
            }
            var wl : RBNode? = w != null ? w.left : null
            var wr : RBNode? = w != null ? w.right : null
            if (w == null || ((wl == null || wl.color == COLOR_BLACK) && (wr == null || wr.color == COLOR_BLACK))) {
                if (w != null) { w.color = COLOR_RED; }
                x = xp
                x_parent = xp.parent
            } else {
                if (wr == null || wr.color == COLOR_BLACK) {
                    if (wl != null) { wl.color = COLOR_BLACK; }
                    w.color = COLOR_RED
                    rb_right_rotate(tree, w)
                    w = xp.right
                }
                if (w != null) {
                    w.color = xp.color
                    if (w.right != null) { w.right.color = COLOR_BLACK; }
                }
                xp.color = COLOR_BLACK
                rb_left_rotate(tree, xp)
                x = tree.root
                x_parent = null
            }
        } else {
            var w = xp.left
            if (w != null && w.color == COLOR_RED) {
                w.color = COLOR_BLACK
                xp.color = COLOR_RED
                rb_right_rotate(tree, xp)
                w = xp.left
            }
            var wl : RBNode? = w != null ? w.left : null
            var wr : RBNode? = w != null ? w.right : null
            if (w == null || ((wr == null || wr.color == COLOR_BLACK) && (wl == null || wl.color == COLOR_BLACK))) {
                if (w != null) { w.color = COLOR_RED; }
                x = xp
                x_parent = xp.parent
            } else {
                if (wl == null || wl.color == COLOR_BLACK) {
                    if (wr != null) { wr.color = COLOR_BLACK; }
                    w.color = COLOR_RED
                    rb_left_rotate(tree, w)
                    w = xp.left
                }
                if (w != null) {
                    w.color = xp.color
                    if (w.left != null) { w.left.color = COLOR_BLACK; }
                }
                xp.color = COLOR_BLACK
                rb_right_rotate(tree, xp)
                x = tree.root
                x_parent = null
            }
        }
    }
    if (x != null) {
        x.color = COLOR_BLACK
    }
}

def rb_remove(var tree : RedBlackTree; kx, ky : double) {
    var z = rb_find_node(tree, kx, ky)
    if (z == null) {
        return
    }
    var y = z
    if (z.left != null && z.right != null) {
        var succ = rb_successor(z)
        if (succ != null) {
            y = succ
        }
    }
    var x : RBNode? = y.left != null ? y.left : y.right
    var yp = y.parent
    if (x != null) {
        x.parent = yp
    }
    if (yp == null) {
        tree.root = x
    } elif (y == yp.left) {
        yp.left = x
    } else {
        yp.right = x
    }
    if (y != z) {
        if (y.color == COLOR_BLACK) {
            rb_remove_fixup(tree, x, yp)
        }
        var zp = z.parent
        var zl = z.left
        var zr = z.right
        y.parent = zp
        y.color = z.color
        y.left = zl
        y.right = zr
        if (zl != null) { zl.parent = y; }
        if (zr != null) { zr.parent = y; }
        if (zp == null) {
            tree.root = y
        } elif (z == zp.left) {
            zp.left = y
        } else {
            zp.right = y
        }
    } elif (y.color == COLOR_BLACK) {
        rb_remove_fixup(tree, x, yp)
    }
}

def rb_collect_missing_keys(var tree : RedBlackTree; var seen : RedBlackTree; var out_keys : array<double>) {
    var cur = tree.root
    if (cur == null) { return; }
    while (cur.left != null) {
        cur = cur.left
    }
    while (cur != null) {
        if (!rb_has_key(seen, cur.kx, cur.ky)) {
            push(out_keys, cur.kx)
        }
        cur = rb_successor(cur)
    }
}

def rb_count_collisions(var tree : RedBlackTree) : int {
    var cur = tree.root
    if (cur == null) { return 0; }
    while (cur.left != null) {
        cur = cur.left
    }
    var count = 0
    var hit_pos = Vector3D()
    while (cur != null) {
        if (cur.has_motions && length(cur.val_motions) > 1) {
            let mlen = length(cur.val_motions)
            for (i in range(mlen)) {
                let m1 = cur.val_motions[i]
                for (j in range(i + 1, mlen)) {
                    let m2 = cur.val_motions[j]
                    if (motion_find_intersection(m1, m2, hit_pos)) {
                        count += 1
                    }
                }
            }
        }
        cur = rb_successor(cur)
    }
    return count
}

def is_in_voxel(voxel : Vector2D; motion : Motion) : bool {
    if (voxel.x > MAX_X || voxel.x + GOOD_VOXEL_SIZE <= MIN_X || voxel.y > MAX_Y || voxel.y + GOOD_VOXEL_SIZE <= MIN_Y) {
        return false
    }
    let init = motion.pos_one
    let fin = motion.pos_two
    let v_s = GOOD_VOXEL_SIZE
    let r = PROXIMITY_RADIUS / 2.0lf
    let v_x = voxel.x
    let x0 = init.x
    let xv = fin.x - init.x
    let v_y = voxel.y
    let y0 = init.y
    let yv = fin.y - init.y

    var low_x = (v_x - r - x0) / xv
    var high_x = (v_x + v_s + r - x0) / xv
    if (xv < 0.0lf) {
        let tmp = low_x
        low_x = high_x
        high_x = tmp
    }
    var low_y = (v_y - r - y0) / yv
    var high_y = (v_y + v_s + r - y0) / yv
    if (yv < 0.0lf) {
        let tmp = low_y
        low_y = high_y
        high_y = tmp
    }

    let ok_x = (xv == 0.0lf && v_x <= x0 + r && x0 - r <= v_x + v_s) || (low_x <= 1.0lf && 1.0lf <= high_x) || (low_x <= 0.0lf && 0.0lf <= high_x) || (0.0lf <= low_x && high_x <= 1.0lf)
    let ok_y = (yv == 0.0lf && v_y <= y0 + r && y0 - r <= v_y + v_s) || (low_y <= 1.0lf && 1.0lf <= high_y) || (low_y <= 0.0lf && 0.0lf <= high_y) || (0.0lf <= low_y && high_y <= 1.0lf)
    let ok_xy = xv == 0.0lf || yv == 0.0lf || (low_y <= high_x && high_x <= high_y) || (low_y <= low_x && low_x <= high_y) || (low_x <= low_y && high_y <= high_x)
    return ok_x && ok_y && ok_xy
}

def recurse_voxel(var voxel_map : RedBlackTree; var seen : RedBlackTree; next_voxel : Vector2D; motion : Motion) {
    if (!is_in_voxel(next_voxel, motion)) {
        return
    }
    if (rb_put_bool(seen, next_voxel.x, next_voxel.y, true)) {
        return
    }
    rb_add_motion(voxel_map, next_voxel.x, next_voxel.y, motion)
    recurse_voxel(voxel_map, seen, v2_minus(next_voxel, HORIZONTAL), motion)
    recurse_voxel(voxel_map, seen, v2_plus(next_voxel, HORIZONTAL), motion)
    recurse_voxel(voxel_map, seen, v2_minus(next_voxel, VERTICAL), motion)
    recurse_voxel(voxel_map, seen, v2_plus(next_voxel, VERTICAL), motion)
    recurse_voxel(voxel_map, seen, v2_minus(v2_minus(next_voxel, HORIZONTAL), VERTICAL), motion)
    recurse_voxel(voxel_map, seen, v2_plus(v2_minus(next_voxel, HORIZONTAL), VERTICAL), motion)
    recurse_voxel(voxel_map, seen, v2_minus(v2_plus(next_voxel, HORIZONTAL), VERTICAL), motion)
    recurse_voxel(voxel_map, seen, v2_plus(v2_plus(next_voxel, HORIZONTAL), VERTICAL), motion)
}

def voxel_hash(position : Vector3D) : Vector2D {
    let x_div = int(position.x / GOOD_VOXEL_SIZE)
    var x = GOOD_VOXEL_SIZE * double(x_div)
    if (position.x < 0.0lf) {
        x -= GOOD_VOXEL_SIZE
    }
    let y_div = int(position.y / GOOD_VOXEL_SIZE)
    var y = GOOD_VOXEL_SIZE * double(y_div)
    if (position.y < 0.0lf) {
        y -= GOOD_VOXEL_SIZE
    }
    return Vector2D(x = x, y = y)
}

def verify_collisions(actual_collisions, num_aircrafts : int) : bool {
    if (num_aircrafts == 1000) { return actual_collisions == 14484; }
    if (num_aircrafts == 500) { return actual_collisions == 14484; }
    if (num_aircrafts == 250) { return actual_collisions == 10830; }
    if (num_aircrafts == 200) { return actual_collisions == 8655; }
    if (num_aircrafts == 100) { return actual_collisions == 4305; }
    if (num_aircrafts == 10) { return actual_collisions == 390; }
    if (num_aircrafts == 2) { return actual_collisions == 42; }
    return actual_collisions >= 0
}

def handle_new_frame(var state : RedBlackTree; frame : array<Aircraft>) : int {
    var motions : array<Motion>
    var seen : RedBlackTree
    var old_pos = Vector3D()
    for (i in range(length(frame))) {
        let aircraft = frame[i]
        let key = double(aircraft.callsign)
        let had_old = rb_put_vec(state, key, 0.0lf, aircraft.position, old_pos)
        let new_pos = aircraft.position
        rb_put_bool(seen, key, 0.0lf, true)
        if (!had_old) {
            old_pos = new_pos
        }
        push(motions, Motion(callsign = aircraft.callsign, pos_one = old_pos, pos_two = new_pos))
    }
    var to_remove : array<double>
    rb_collect_missing_keys(state, seen, to_remove)
    for (i in range(length(to_remove))) {
        rb_remove(state, to_remove[i], 0.0lf)
    }
    var voxel_map : RedBlackTree
    for (i in range(length(motions))) {
        var voxel_seen : RedBlackTree
        recurse_voxel(voxel_map, voxel_seen, voxel_hash(motions[i].pos_one), motions[i])
    }
    return rb_count_collisions(voxel_map)
}

def bench_main(inner : int) : int {
    var num_aircrafts = inner < 2 ? 2 : inner
    if ((num_aircrafts & 1) != 0) {
        num_aircrafts += 1
    }
    var state : RedBlackTree
    var actual_collisions = 0
    for (i in range(200)) {
        let time = double(i) / 10.0lf
        var frame : array<Aircraft>
        var j = 0
        while (j < num_aircrafts) {
            let fi = double(j) * 3.0lf
            push(frame, Aircraft(callsign = j, position = Vector3D(x = time, y = cos(time) * 2.0lf + fi, z = 10.0lf)))
            push(frame, Aircraft(callsign = j + 1, position = Vector3D(x = time, y = sin(time) * 2.0lf + fi, z = 10.0lf)))
            j += 2
        }
        actual_collisions += handle_new_frame(state, frame)
    }
    if (!verify_collisions(actual_collisions, num_aircrafts)) {
        return -1
    }
    return actual_collisions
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
    let inner = parse_arg_int(args, base, 2)
    let warmup = parse_arg_int(args, base + 1, 1)
    let iters = parse_arg_int(args, base + 2, 1)
    var sink = 0
    for (_w in range(warmup)) {
        sink ^= bench_main(inner)
    }
    let t0 = ref_time_ticks()
    var chk = 0
    for (_r in range(iters)) {
        chk = bench_main(inner)
        sink ^= chk
    }
    let usec = get_time_usec(t0)
    let elapsed_ms = double(usec) / 1000.0lf
    print("\{\"engine\":\"dascript-interp\",\"id\":\"awfy-cd\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
