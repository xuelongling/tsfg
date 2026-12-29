// SPDX-License-Identifier: MIT
// @bench-id: awfy-deltablue
// @bench-suite: awfy
// @bench-default-inner: 100
options gen2

require strings

let SYM_ABSOLUTE_STRONGEST = 0
let SYM_REQUIRED = 1
let SYM_STRONG_PREFERRED = 2
let SYM_PREFERRED = 3
let SYM_STRONG_DEFAULT = 4
let SYM_DEFAULT = 5
let SYM_WEAK_DEFAULT = 6
let SYM_ABSOLUTE_WEAKEST = 7

let DIR_NONE = 0
let DIR_FORWARD = 1
let DIR_BACKWARD = 2

def strength_value_of(sym : int) : int {
    if (sym == SYM_ABSOLUTE_STRONGEST) { return -10000; }
    if (sym == SYM_REQUIRED) { return 0; }
    if (sym == SYM_STRONG_PREFERRED) { return 1; }
    if (sym == SYM_PREFERRED) { return 2; }
    if (sym == SYM_STRONG_DEFAULT) { return 3; }
    if (sym == SYM_DEFAULT) { return 4; }
    if (sym == SYM_WEAK_DEFAULT) { return 5; }
    return 6
}

class Strength {
    arithmetic_value : int
    symbolic_value : int

    def Strength(sym : int) {
        symbolic_value = sym
        arithmetic_value = strength_value_of(sym)
    }

    def stronger(s : Strength?) : bool {
        return arithmetic_value < s.arithmetic_value
    }

    def weaker(s : Strength?) : bool {
        return arithmetic_value > s.arithmetic_value
    }

    def weakest(var s : Strength?) : Strength? {
        return weaker(s) ? unsafe(addr(self)) : s
    }
}

var g_abs_weakest : Strength?

class Variable {
    value : int
    constraints : array<Constraint?>
    determined_by : Constraint?
    mark : int = 0
    walk_strength : Strength?
    stay : bool = true

    def Variable(v : int) {
        value = v
        walk_strength = g_abs_weakest
    }

    def add_constraint(var c : Constraint?) {
        push(constraints, c)
    }

    def remove_constraint(var c : Constraint?) {
        var out : array<Constraint?>
        for (cur in constraints) {
            if (cur != c) {
                push(out, cur)
            }
        }
        constraints <- out
        if (determined_by == c) {
            determined_by = null
        }
    }
}

class Constraint {
    strength : Strength?

    def Constraint(sym : int) {
        strength = new Strength(sym)
    }

    def const is_satisfied() : bool { return false; }
    def const is_input() : bool { return false; }
    def add_to_graph() {}
    def remove_from_graph() {}
    def choose_method(mark : int) : int { return DIR_NONE; }
    def execute() {}
    def mark_unsatisfied() {}
    def get_output() : Variable? { return null; }
    def recalculate() {}
    def inputs_known(mark : int) : bool { return true; }
    def mark_inputs(mark : int) {}

    def add_constraint(var planner : Planner?) {
        add_to_graph()
        planner->incremental_add(unsafe(addr(self)))
    }

    def destroy_constraint(var planner : Planner?) {
        if (is_satisfied()) {
            planner->incremental_remove(unsafe(addr(self)))
        }
        remove_from_graph()
    }

    def satisfy(mark : int; var planner : Planner?) : Constraint? {
        choose_method(mark)
        if (is_satisfied()) {
            mark_inputs(mark)
            var out = get_output()
            if (out == null) {
                return null
            }
            var overridden = out.determined_by
            if (overridden != null) {
                overridden->mark_unsatisfied()
            }
            out.determined_by = unsafe(addr(self))
            if (!planner->add_propagate(unsafe(addr(self)), mark)) {
                return null
            }
            out.mark = mark
            return overridden
        }
        return null
    }
}

class UnaryConstraint : Constraint {
    output_var : Variable?
    satisfied : bool = false

    def UnaryConstraint(var v : Variable?; sym : int; var planner : Planner?) {
        Constraint`Constraint(self, sym)
        output_var = v
        add_constraint(planner)
    }

    def override const is_satisfied() : bool { return satisfied; }
    def override add_to_graph() {
        output_var->add_constraint(unsafe(addr(self)))
        satisfied = false
    }
    def override remove_from_graph() {
        output_var->remove_constraint(unsafe(addr(self)))
        satisfied = false
    }
    def override choose_method(mark : int) : int {
        satisfied = output_var.mark != mark && strength->stronger(output_var.walk_strength)
        return DIR_NONE
    }
    def override mark_unsatisfied() { satisfied = false; }
    def override get_output() : Variable? { return output_var; }
    def override recalculate() {
        output_var.walk_strength = strength
        output_var.stay = !is_input()
        if (output_var.stay) {
            execute()
        }
    }
}

class StayConstraint : UnaryConstraint {
    def StayConstraint(var v : Variable?; sym : int; var planner : Planner?) {
        UnaryConstraint`UnaryConstraint(self, v, sym, planner)
    }
    def override execute() {}
}

class EditConstraint : UnaryConstraint {
    def EditConstraint(var v : Variable?; sym : int; var planner : Planner?) {
        UnaryConstraint`UnaryConstraint(self, v, sym, planner)
    }
    def override const is_input() : bool { return true; }
    def override execute() {}
}

class BinaryConstraint : Constraint {
    v1 : Variable?
    v2 : Variable?
    direction : int = DIR_NONE

    def BinaryConstraint(var var1 : Variable?; var var2 : Variable?; sym : int) {
        Constraint`Constraint(self, sym)
        v1 = var1
        v2 = var2
    }

    def override const is_satisfied() : bool { return direction != DIR_NONE; }
    def override add_to_graph() {
        v1->add_constraint(unsafe(addr(self)))
        v2->add_constraint(unsafe(addr(self)))
        direction = DIR_NONE
    }
    def override remove_from_graph() {
        v1->remove_constraint(unsafe(addr(self)))
        v2->remove_constraint(unsafe(addr(self)))
        direction = DIR_NONE
    }
    def override choose_method(mark : int) : int {
        if (v1.mark == mark) {
            if (v2.mark != mark && strength->stronger(v2.walk_strength)) {
                direction = DIR_FORWARD
                return direction
            }
            direction = DIR_NONE
            return direction
        }
        if (v2.mark == mark) {
            if (v1.mark != mark && strength->stronger(v1.walk_strength)) {
                direction = DIR_BACKWARD
                return direction
            }
            direction = DIR_NONE
            return direction
        }
        if (v1.walk_strength->weaker(v2.walk_strength)) {
            if (strength->stronger(v1.walk_strength)) {
                direction = DIR_BACKWARD
                return direction
            }
            direction = DIR_NONE
            return direction
        }
        if (strength->stronger(v2.walk_strength)) {
            direction = DIR_FORWARD
            return direction
        }
        direction = DIR_NONE
        return direction
    }
    def override mark_unsatisfied() { direction = DIR_NONE; }
    def override get_output() : Variable? { return direction == DIR_FORWARD ? v2 : v1; }
    def get_input() : Variable? { return direction == DIR_FORWARD ? v1 : v2; }
    def override mark_inputs(mark : int) { get_input().mark = mark; }
    def override inputs_known(mark : int) : bool {
        let inp = get_input()
        return inp.mark == mark || inp.stay || inp.determined_by == null
    }
    def override recalculate() {
        var ihn = get_input()
        var out = direction == DIR_FORWARD ? v2 : v1
        out.walk_strength = strength->weakest(ihn.walk_strength)
        out.stay = ihn.stay
        if (out.stay) {
            execute()
        }
    }
}

class EqualityConstraint : BinaryConstraint {
    def EqualityConstraint(var var1 : Variable?; var var2 : Variable?; sym : int; var planner : Planner?) {
        BinaryConstraint`BinaryConstraint(self, var1, var2, sym)
        add_constraint(planner)
    }
    def override execute() {
        if (direction == DIR_FORWARD) {
            v2.value = v1.value
        } else {
            v1.value = v2.value
        }
    }
}

class ScaleConstraint : BinaryConstraint {
    scale : Variable?
    offset : Variable?

    def ScaleConstraint(var src : Variable?; var sc : Variable?; var off : Variable?; var dst : Variable?; sym : int; var planner : Planner?) {
        BinaryConstraint`BinaryConstraint(self, src, dst, sym)
        scale = sc
        offset = off
        add_constraint(planner)
    }
    def override add_to_graph() {
        v1->add_constraint(unsafe(addr(self)))
        v2->add_constraint(unsafe(addr(self)))
        scale->add_constraint(unsafe(addr(self)))
        offset->add_constraint(unsafe(addr(self)))
        direction = DIR_NONE
    }
    def override remove_from_graph() {
        v1->remove_constraint(unsafe(addr(self)))
        v2->remove_constraint(unsafe(addr(self)))
        scale->remove_constraint(unsafe(addr(self)))
        offset->remove_constraint(unsafe(addr(self)))
        direction = DIR_NONE
    }
    def override execute() {
        if (direction == DIR_FORWARD) {
            v2.value = v1.value * scale.value + offset.value
        } else {
            v1.value = (v2.value - offset.value) / scale.value
        }
    }
    def override mark_inputs(mark : int) {
        get_input().mark = mark
        scale.mark = mark
        offset.mark = mark
    }
    def override inputs_known(mark : int) : bool {
        let inp = get_input()
        let ok_in = inp.mark == mark || inp.stay || inp.determined_by == null
        let ok_sc = scale.mark == mark || scale.stay || scale.determined_by == null
        let ok_of = offset.mark == mark || offset.stay || offset.determined_by == null
        return ok_in && ok_sc && ok_of
    }
    def override recalculate() {
        var inp = get_input()
        var out = direction == DIR_FORWARD ? v2 : v1
        out.walk_strength = strength->weakest(inp.walk_strength)
        out.stay = inp.stay && scale.stay && offset.stay
        if (out.stay) {
            execute()
        }
    }
}

class Plan {
    list : array<Constraint?>
    def add_constraint(var c : Constraint?) { push(list, c); }
    def execute() {
        for (c in list) {
            c->execute()
        }
    }
}

class Planner {
    current_mark : int = 1

    def new_mark() : int {
        current_mark += 1
        return current_mark
    }

    def incremental_add(var c : Constraint?) {
        let mark = new_mark()
        var overridden = c->satisfy(mark, unsafe(addr(self)))
        while (overridden != null) {
            overridden = overridden->satisfy(mark, unsafe(addr(self)))
        }
    }

    def incremental_remove(var c : Constraint?) {
        var out = c->get_output()
        c->mark_unsatisfied()
        c->remove_from_graph()
        if (out == null) { return; }
        var unsatisfied <- remove_propagate_from(out)
        for (u in unsatisfied) {
            incremental_add(u)
        }
    }

    def extract_plan_from_constraints(var constraints : array<Constraint?>) : Plan? {
        var sources : array<Constraint?>
        for (c in constraints) {
            if (c->is_input() && c->is_satisfied()) {
                push(sources, c)
            }
        }
        return make_plan(sources)
    }

    def make_plan(var sources : array<Constraint?>) : Plan? {
        let mark = new_mark()
        var plan = new Plan()
        var todo : array<Constraint?>
        for (s in sources) {
            push(todo, s)
        }
        while (length(todo) > 0) {
            let last_idx = length(todo) - 1
            var c = todo[last_idx]
            pop(todo)
            var out = c->get_output()
            if (out != null && out.mark != mark && c->inputs_known(mark)) {
                plan->add_constraint(c)
                out.mark = mark
                add_constraints_consuming_to(out, todo)
            }
        }
        return plan
    }

    def add_propagate(var c : Constraint?; mark : int) : bool {
        var todo : array<Constraint?>
        push(todo, c)
        while (length(todo) > 0) {
            let last_idx = length(todo) - 1
            var d = todo[last_idx]
            pop(todo)
            var out = d->get_output()
            if (out != null && out.mark == mark) {
                incremental_remove(c)
                return false
            }
            d->recalculate()
            if (out != null) {
                add_constraints_consuming_to(out, todo)
            }
        }
        return true
    }

    def add_constraints_consuming_to(var v : Variable?; var coll : array<Constraint?>) {
        let determining_c = v.determined_by
        for (c in v.constraints) {
            if (c != determining_c && c->is_satisfied()) {
                push(coll, c)
            }
        }
    }

    def remove_propagate_from(var out : Variable?) : array<Constraint?> {
        var unsatisfied : array<Constraint?>
        out.determined_by = null
        out.walk_strength = g_abs_weakest
        out.stay = true
        var todo : array<Variable?>
        push(todo, out)
        var head = 0
        while (head < length(todo)) {
            var v = todo[head]
            head += 1
            for (c in v.constraints) {
                if (!c->is_satisfied()) {
                    push(unsatisfied, c)
                }
            }
            let determining_c = v.determined_by
            for (next_c in v.constraints) {
                if (next_c != determining_c && next_c->is_satisfied()) {
                    next_c->recalculate()
                    var next_out = next_c->get_output()
                    if (next_out != null) {
                        push(todo, next_out)
                    }
                }
            }
        }
        let un = length(unsatisfied)
        for (i in range(1, un)) {
            var key = unsatisfied[i]
            var j = i - 1
            while (j >= 0 && key.strength->stronger(unsatisfied[j].strength)) {
                unsatisfied[j + 1] = unsatisfied[j]
                j -= 1
            }
            unsatisfied[j + 1] = key
        }
        return <- unsatisfied
    }

    def change(var v : Variable?; new_value : int) {
        var edit_c = new EditConstraint(v, SYM_PREFERRED, unsafe(addr(self)))
        var edit_v : array<Constraint?>
        push(edit_v, edit_c)
        var plan = extract_plan_from_constraints(edit_v)
        for (_i in range(10)) {
            v.value = new_value
            plan->execute()
        }
        edit_c->destroy_constraint(unsafe(addr(self)))
    }
}

def chain_test(n : int) : int {
    var planner = new Planner()
    var prev : Variable?
    var first : Variable?
    var last : Variable?
    for (i in range(n + 1)) {
        var v = new Variable(0)
        if (prev != null) {
            new EqualityConstraint(prev, v, SYM_REQUIRED, planner)
        }
        if (i == 0) {
            first = v
        }
        if (i == n) {
            last = v
        }
        prev = v
    }
    if (first == null || last == null) { return -1; }
    new StayConstraint(last, SYM_STRONG_DEFAULT, planner)
    var edit_c = new EditConstraint(first, SYM_PREFERRED, planner)
    var edit_v : array<Constraint?>
    push(edit_v, edit_c)
    var plan = planner->extract_plan_from_constraints(edit_v)
    for (i in range(100)) {
        first.value = i
        plan->execute()
        if (last.value != i) {
            return -1
        }
    }
    edit_c->destroy_constraint(planner)
    return last.value
}

def projection_test(n : int) : int {
    var planner = new Planner()
    var dests : array<Variable?>
    var scale = new Variable(10)
    var offset = new Variable(1000)
    var src = new Variable(0)
    var dst = new Variable(0)
    for (i in range(n)) {
        src = new Variable(i)
        dst = new Variable(i)
        push(dests, dst)
        new StayConstraint(src, SYM_DEFAULT, planner)
        new ScaleConstraint(src, scale, offset, dst, SYM_REQUIRED, planner)
    }
    planner->change(src, 17)
    if (dst.value != 1170) { return -1; }
    planner->change(dst, 1050)
    if (src.value != 5) { return -1; }
    planner->change(scale, 5)
    for (i in range(n - 1)) {
        if (dests[i].value != i * 5 + 1000) { return -1; }
    }
    planner->change(offset, 2000)
    var sum = 0
    for (i in range(n - 1)) {
        let val = dests[i].value
        if (val != i * 5 + 2000) { return -1; }
        sum += val
    }
    sum += dests[n - 1].value
    return sum
}

def bench_main(inner : int) : int {
    if (g_abs_weakest == null) {
        g_abs_weakest = new Strength(SYM_ABSOLUTE_WEAKEST)
    }
    let n = inner < 2 ? 2 : inner
    let c = chain_test(n)
    if (c != 99) { return -1; }
    let p = projection_test(n)
    if (p == -1) { return -1; }
    return c * 31 + p + n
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"awfy-deltablue\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
