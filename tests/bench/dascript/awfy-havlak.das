// SPDX-License-Identifier: MIT
// @bench-id: awfy-havlak
// @bench-suite: awfy
// @bench-default-inner: 1
options gen2

require strings

let UNVISITED = 2147483647
let MAXNONBACKPREDS = 32768

let BB_TOP = 0
let BB_NONHEADER = 1
let BB_REDUCIBLE = 2
let BB_SELF = 3
let BB_IRREDUCIBLE = 4
let BB_DEAD = 5

struct BasicBlock {
    name : int
    in_edges : array<BasicBlock?>
    out_edges : array<BasicBlock?>
}

struct BasicBlockEdge {
    from_bb : BasicBlock?
    to_bb : BasicBlock?
}

struct ControlFlowGraph {
    basic_block_map : table<int; BasicBlock?>
    blocks : array<BasicBlock?>
    edge_list : array<BasicBlockEdge?>
    start_node : BasicBlock?
}

def cfg_create_node(var cfg : ControlFlowGraph; name : int) : BasicBlock? {
    if (key_exists(cfg.basic_block_map, name)) {
        return unsafe(cfg.basic_block_map[name])
    }
    var node = new BasicBlock(name = name)
    unsafe(cfg.basic_block_map[name]) = node
    push(cfg.blocks, node)
    if (length(cfg.blocks) == 1) {
        cfg.start_node = node
    }
    return node
}

def cfg_add_edge(var cfg : ControlFlowGraph; from_name, to_name : int) {
    var from_bb = cfg_create_node(cfg, from_name)
    var to_bb = cfg_create_node(cfg, to_name)
    push(from_bb.out_edges, to_bb)
    push(to_bb.in_edges, from_bb)
    push(cfg.edge_list, new BasicBlockEdge(from_bb = from_bb, to_bb = to_bb))
}

struct SimpleLoop {
    counter : int
    basic_blocks : table<int; bool>
    children : array<SimpleLoop?>
    child_ids : table<int; bool>
    parent : SimpleLoop?
    header : BasicBlock?
    is_root : bool
    is_reducible : bool
    nesting_level : int
    depth_level : int
}

def loop_add_node(var lp : SimpleLoop?; bb : BasicBlock?) {
    unsafe(lp.basic_blocks[bb.name]) = true
}

def loop_add_child(var lp : SimpleLoop?; var child : SimpleLoop?) {
    if (!key_exists(lp.child_ids, child.counter)) {
        unsafe(lp.child_ids[child.counter]) = true
        push(lp.children, child)
    }
}

def loop_set_parent(var lp : SimpleLoop?; var parent : SimpleLoop?) {
    lp.parent = parent
    loop_add_child(parent, lp)
}

def loop_set_nesting_level(var lp : SimpleLoop?; level : int) {
    lp.nesting_level = level
    if (level == 0) {
        lp.is_root = true
    }
}

struct LoopStructureGraph {
    root : SimpleLoop?
    loops : array<SimpleLoop?>
    loop_counter : int
}

def lsg_create_new_loop(var lsg : LoopStructureGraph?; var bb : BasicBlock?; is_reducible : bool) : SimpleLoop? {
    var lp = new SimpleLoop(counter = lsg.loop_counter, header = bb, is_reducible = is_reducible)
    if (bb != null) {
        unsafe(lp.basic_blocks[bb.name]) = true
    }
    lsg.loop_counter += 1
    push(lsg.loops, lp)
    return lp
}

def lsg_new() : LoopStructureGraph? {
    var lsg = new LoopStructureGraph()
    var nil_bb : BasicBlock?
    var root = lsg_create_new_loop(lsg, nil_bb, true)
    loop_set_nesting_level(root, 0)
    lsg.root = root
    return lsg
}

def lsg_calc_nesting_rec(var lp : SimpleLoop?; depth : int) {
    lp.depth_level = depth
    for (i in range(length(lp.children))) {
        var liter = lp.children[i]
        lsg_calc_nesting_rec(liter, depth + 1)
        let next_level = 1 + liter.nesting_level
        if (next_level > lp.nesting_level) {
            loop_set_nesting_level(lp, next_level)
        }
    }
}

def lsg_calc_nesting(var lsg : LoopStructureGraph?) {
    for (i in range(length(lsg.loops))) {
        var liter = lsg.loops[i]
        if (!liter.is_root && liter.parent == null) {
            loop_set_parent(liter, lsg.root)
        }
    }
    lsg_calc_nesting_rec(lsg.root, 0)
}

struct UnionFindNode {
    parent : UnionFindNode?
    bb : BasicBlock?
    loop_ptr : SimpleLoop?
    dfs_number : int
}

def uf_init(var node : UnionFindNode?; var bb : BasicBlock?; dfs_number : int) {
    node.parent = node
    node.bb = bb
    node.dfs_number = dfs_number
    node.loop_ptr = null
}

def uf_find_set(var self_node : UnionFindNode?) : UnionFindNode? {
    var node_list : array<UnionFindNode?>
    var node = self_node
    var p = node.parent
    while (p != null && node != p) {
        let pp = p.parent
        if (pp != null && p != pp) {
            push(node_list, node)
        }
        node = p
        p = node.parent
    }
    for (i in range(length(node_list))) {
        node_list[i].parent = node
    }
    return node
}

def pool_contains(pool : array<UnionFindNode?>; target : UnionFindNode?) : bool {
    for (i in range(length(pool))) {
        if (pool[i] == target) {
            return true
        }
    }
    return false
}

def find_loops(var cfg : ControlFlowGraph; var lsg : LoopStructureGraph?) {
    if (cfg.start_node == null) { return; }
    let size = length(cfg.blocks)
    if (size <= 0) { return; }

    var non_back_preds : array<table<int; bool>>
    var non_back_pred_counts : array<int>
    var back_preds : array<array<int>>
    var header : array<int>
    var btype : array<int>
    var last : array<int>
    var nodes : array<UnionFindNode?>
    var num_map : table<int; int>

    resize(non_back_preds, size)
    resize(non_back_pred_counts, size)
    resize(back_preds, size)
    resize(header, size)
    resize(btype, size)
    resize(last, size)
    resize(nodes, size)

    for (i in range(size)) {
        non_back_pred_counts[i] = 0
        header[i] = 0
        btype[i] = BB_TOP
        last[i] = 0
        nodes[i] = new UnionFindNode()
    }

    for (i in range(size)) {
        unsafe(num_map[cfg.blocks[i].name]) = UNVISITED
    }

    // Iterative DFS
    var last_id = 0
    uf_init(nodes[0], cfg.start_node, 0)
    unsafe(num_map[cfg.start_node.name]) = 0
    var stack_node : array<BasicBlock?>
    var stack_cur : array<int>
    var stack_idx : array<int>
    push(stack_node, cfg.start_node)
    push(stack_cur, 0)
    push(stack_idx, 0)

    while (length(stack_node) > 0) {
        let top = length(stack_node) - 1
        var cur_node = stack_node[top]
        let edge_idx = stack_idx[top]
        if (edge_idx < length(cur_node.out_edges)) {
            stack_idx[top] = edge_idx + 1
            var target = cur_node.out_edges[edge_idx]
            let num = get_value(num_map, target.name)
            if (num == UNVISITED) {
                last_id += 1
                uf_init(nodes[last_id], target, last_id)
                unsafe(num_map[target.name]) = last_id
                push(stack_node, target)
                push(stack_cur, last_id)
                push(stack_idx, 0)
            }
        } else {
            let cur_dfs = stack_cur[top]
            last[cur_dfs] = last_id
            pop(stack_node)
            pop(stack_cur)
            pop(stack_idx)
        }
    }

    // Identify edges
    for (w in range(size)) {
        header[w] = 0
        btype[w] = BB_NONHEADER
        var node_w = nodes[w].bb
        if (node_w == null) {
            btype[w] = BB_DEAD
        } else {
            let in_len = length(node_w.in_edges)
            for (i in range(in_len)) {
                var node_v = node_w.in_edges[i]
                let v = get_value(num_map, node_v.name)
                if (v != UNVISITED) {
                    if (w <= v && v <= last[w]) {
                        push(back_preds[w], v)
                    } elif (!key_exists(non_back_preds[w], v)) {
                        unsafe(non_back_preds[w][v]) = true
                        non_back_pred_counts[w] += 1
                    }
                }
            }
        }
    }
    header[0] = 0

    // Bottom-up loop discovery
    var node_pool : array<UnionFindNode?>
    var work_list : array<UnionFindNode?>
    var w = size - 1
    while (w >= 0) {
        var node_w = nodes[w].bb
        if (node_w != null) {
            let bn = length(back_preds[w])
            if (bn > 0) {
                clear(node_pool)
                clear(work_list)
                for (i in range(bn)) {
                    let v = back_preds[w][i]
                    if (v != w) {
                        push(node_pool, uf_find_set(nodes[v]))
                    } else {
                        btype[w] = BB_SELF
                    }
                }
                let pn = length(node_pool)
                if (pn != 0) {
                    btype[w] = BB_REDUCIBLE
                    for (i in range(pn)) {
                        push(work_list, node_pool[i])
                    }
                    var wl_head = 0
                    while (wl_head < length(work_list)) {
                        var x = work_list[wl_head]
                        wl_head += 1
                        let xd = x.dfs_number
                        if (non_back_pred_counts[xd] > MAXNONBACKPREDS) {
                            return
                        }
                        for (iter in keys(non_back_preds[xd])) {
                            var y = nodes[iter]
                            var ydash = uf_find_set(y)
                            let yd_dfs = ydash.dfs_number
                            if (!(w <= yd_dfs && yd_dfs <= last[w])) {
                                btype[w] = BB_IRREDUCIBLE
                                if (!key_exists(non_back_preds[w], yd_dfs)) {
                                    unsafe(non_back_preds[w][yd_dfs]) = true
                                    non_back_pred_counts[w] += 1
                                }
                            } elif (yd_dfs != w) {
                                if (!pool_contains(node_pool, ydash)) {
                                    push(work_list, ydash)
                                    push(node_pool, ydash)
                                }
                            }
                        }
                    }
                }
                if (length(node_pool) > 0 || btype[w] == BB_SELF) {
                    var lp = lsg_create_new_loop(lsg, node_w, btype[w] != BB_IRREDUCIBLE)
                    nodes[w].loop_ptr = lp
                    for (i in range(length(node_pool))) {
                        var node = node_pool[i]
                        header[node.dfs_number] = w
                        node.parent = nodes[w]
                        if (node.loop_ptr != null) {
                            loop_set_parent(node.loop_ptr, lp)
                        } elif (node.bb != null) {
                            loop_add_node(lp, node.bb)
                        }
                    }
                }
            }
        }
        w -= 1
    }
}

def build_diamond(var cfg : ControlFlowGraph; start : int) : int {
    let bb0 = start
    cfg_add_edge(cfg, bb0, bb0 + 1)
    cfg_add_edge(cfg, bb0, bb0 + 2)
    cfg_add_edge(cfg, bb0 + 1, bb0 + 3)
    cfg_add_edge(cfg, bb0 + 2, bb0 + 3)
    return bb0 + 3
}

def build_straight(var cfg : ControlFlowGraph; start, n : int) : int {
    for (i in range(n)) {
        cfg_add_edge(cfg, start + i, start + i + 1)
    }
    return start + n
}

def build_base_loop(var cfg : ControlFlowGraph; from_id : int) : int {
    let hdr = build_straight(cfg, from_id, 1)
    let diamond1 = build_diamond(cfg, hdr)
    let d11 = build_straight(cfg, diamond1, 1)
    let diamond2 = build_diamond(cfg, d11)
    var footer = build_straight(cfg, diamond2, 1)
    cfg_add_edge(cfg, diamond2, d11)
    cfg_add_edge(cfg, diamond1, hdr)
    cfg_add_edge(cfg, footer, from_id)
    footer = build_straight(cfg, footer, 1)
    return footer
}

def construct_simple_cfg(var cfg : ControlFlowGraph) {
    cfg_create_node(cfg, 0)
    build_base_loop(cfg, 0)
    cfg_create_node(cfg, 1)
    cfg_add_edge(cfg, 0, 2)
}

def construct_cfg(var cfg : ControlFlowGraph; par_loops, ppar_loops, pppar_loops : int) {
    var n = 2
    for (_p in range(par_loops)) {
        cfg_create_node(cfg, n + 1)
        cfg_add_edge(cfg, 2, n + 1)
        n += 1
        for (_i in range(ppar_loops)) {
            let top = n
            n = build_straight(cfg, n, 1)
            for (_j in range(pppar_loops)) {
                n = build_base_loop(cfg, n)
            }
            let bottom = build_straight(cfg, n, 1)
            cfg_add_edge(cfg, n, top)
            n = bottom
        }
        cfg_add_edge(cfg, n, 1)
    }
}

def verify_havlak(found_loops, num_nodes, inner : int) : bool {
    if (num_nodes != 5213) {
        return false
    }
    if (inner == 15000) { return found_loops == 46602; }
    if (inner == 1500) { return found_loops == 6102; }
    if (inner == 150) { return found_loops == 2052; }
    if (inner == 15) { return found_loops == 1647; }
    if (inner == 1) { return found_loops == 1605; }
    return found_loops == 1602 + 3 * inner
}

def bench_main(inner : int) : int {
    let n = inner < 1 ? 1 : inner
    var cfg : ControlFlowGraph
    var lsg = lsg_new()
    cfg_create_node(cfg, 0)
    construct_simple_cfg(cfg)
    for (_i in range(n)) {
        find_loops(cfg, lsg)
    }
    construct_cfg(cfg, 10, 10, 5)
    find_loops(cfg, lsg)
    for (_i in range(50)) {
        var tmp_lsg = lsg_new()
        find_loops(cfg, tmp_lsg)
    }
    lsg_calc_nesting(lsg)
    let found_loops = length(lsg.loops)
    let num_nodes = length(cfg.blocks)
    if (!verify_havlak(found_loops, num_nodes, n)) {
        return -1
    }
    return found_loops * 10000 + num_nodes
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"awfy-havlak\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
