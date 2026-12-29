// SPDX-License-Identifier: MIT
// @bench-id: awfy-richards
// @bench-suite: awfy
// @bench-default-inner: 1
options gen2

require strings

let IDLER = 0
let WORKER = 1
let HANDLER_A = 2
let HANDLER_B = 3
let DEVICE_A = 4
let DEVICE_B = 5
let NUM_TYPES = 6

let DEVICE_PACKET_KIND = 0
let WORK_PACKET_KIND = 1
let DATA_SIZE = 4

struct Packet {
    link : Packet?
    identity : int
    kind : int
    datum : int
    data : int[4]
}

def append_packet(var packet : Packet?; var queue_head : Packet?) : Packet? {
    packet.link = null
    if (queue_head == null) {
        return packet
    }
    var mouse = queue_head
    while (mouse.link != null) {
        mouse = mouse.link
    }
    mouse.link = packet
    return queue_head
}

class TaskFn {
    def abstract run(var work : Packet?; var scheduler : Scheduler?) : TaskControlBlock?
}

class IdleTaskFn : TaskFn {
    control : int
    count : int

    def IdleTaskFn(ctrl, cnt : int) {
        control = ctrl
        count = cnt
    }

    def override run(var work : Packet?; var scheduler : Scheduler?) : TaskControlBlock? {
        count -= 1
        if (count == 0) {
            return scheduler->hold_self()
        }
        if ((control & 1) == 0) {
            control >>= 1
            return scheduler->release(DEVICE_A)
        }
        control = (control >> 1) ^ 53256
        return scheduler->release(DEVICE_B)
    }
}

class WorkerTaskFn : TaskFn {
    destination : int = HANDLER_A
    count : int = 0

    def override run(var work : Packet?; var scheduler : Scheduler?) : TaskControlBlock? {
        if (work == null) {
            return scheduler->mark_waiting()
        }
        destination = destination == HANDLER_A ? HANDLER_B : HANDLER_A
        work.identity = destination
        work.datum = 0
        for (i in range(DATA_SIZE)) {
            count += 1
            if (count > 26) {
                count = 1
            }
            work.data[i] = 65 + count - 1
        }
        return scheduler->queue_packet(work)
    }
}

class HandlerTaskFn : TaskFn {
    work_in : Packet?
    device_in : Packet?

    def override run(var work : Packet?; var scheduler : Scheduler?) : TaskControlBlock? {
        if (work != null) {
            if (work.kind == WORK_PACKET_KIND) {
                work_in = append_packet(work, work_in)
            } else {
                device_in = append_packet(work, device_in)
            }
        }
        var wi = work_in
        if (wi != null) {
            let cnt = wi.datum
            if (cnt >= DATA_SIZE) {
                work_in = wi.link
                return scheduler->queue_packet(wi)
            }
            var di = device_in
            if (di != null) {
                device_in = di.link
                di.datum = wi.data[cnt]
                wi.datum = cnt + 1
                return scheduler->queue_packet(di)
            }
        }
        return scheduler->mark_waiting()
    }
}

class DeviceTaskFn : TaskFn {
    pending : Packet?

    def override run(var work : Packet?; var scheduler : Scheduler?) : TaskControlBlock? {
        var function_work = work
        if (function_work == null) {
            if (pending == null) {
                return scheduler->mark_waiting()
            }
            function_work = pending
            pending = null
            return scheduler->queue_packet(function_work)
        }
        pending = function_work
        return scheduler->hold_self()
    }
}

class TaskControlBlock {
    link : TaskControlBlock?
    identity : int
    priority : int
    input : Packet?
    fn : TaskFn?
    packet_pending : bool
    task_waiting : bool
    task_holding : bool

    def TaskControlBlock(var lnk : TaskControlBlock?; id, prio : int; var init_wq : Packet?; pp, tw, th : bool; var f : TaskFn?) {
        link = lnk
        identity = id
        priority = prio
        input = init_wq
        packet_pending = pp
        task_waiting = tw
        task_holding = th
        fn = f
    }

    def is_task_holding_or_waiting() : bool {
        return task_holding || (!packet_pending && task_waiting)
    }

    def is_waiting_with_packet() : bool {
        return packet_pending && task_waiting && !task_holding
    }

    def set_running() {
        packet_pending = false
        task_waiting = false
        task_holding = false
    }

    def set_packet_pending() {
        packet_pending = true
        task_waiting = false
        task_holding = false
    }

    def add_input_and_check_priority(var packet : Packet?; var old_task : TaskControlBlock?) : TaskControlBlock? {
        if (input == null) {
            input = packet
            packet_pending = true
            if (priority > old_task.priority) {
                return unsafe(addr(self))
            }
        } else {
            input = append_packet(packet, input)
        }
        return old_task
    }

    def run_task(var scheduler : Scheduler?) : TaskControlBlock? {
        var msg : Packet?
        if (is_waiting_with_packet()) {
            msg = input
            if (msg != null) {
                input = msg.link
                if (input == null) {
                    set_running()
                } else {
                    set_packet_pending()
                }
            }
        }
        return fn->run(msg, scheduler)
    }
}

class Scheduler {
    task_list : TaskControlBlock?
    current_task : TaskControlBlock?
    current_task_identity : int = 0
    task_table : TaskControlBlock? [6]
    queue_packet_count : int = 0
    hold_count : int = 0

    def create_task(id, prio : int; var work : Packet?; pp, tw, th : bool; var f : TaskFn?) {
        var t = new TaskControlBlock(task_list, id, prio, work, pp, tw, th, f)
        task_list = t
        task_table[id] = t
    }

    def find_task(id : int) : TaskControlBlock? {
        if (id < 0 || id >= NUM_TYPES) {
            return null
        }
        return task_table[id]
    }

    def hold_self() : TaskControlBlock? {
        hold_count += 1
        var cur = current_task
        if (cur == null) {
            return null
        }
        cur.task_holding = true
        return cur.link
    }

    def mark_waiting() : TaskControlBlock? {
        var cur = current_task
        if (cur == null) {
            return null
        }
        cur.task_waiting = true
        return cur
    }

    def queue_packet(var packet : Packet?) : TaskControlBlock? {
        var t = find_task(packet.identity)
        var cur = current_task
        if (t == null || cur == null) {
            return null
        }
        queue_packet_count += 1
        packet.link = null
        packet.identity = current_task_identity
        return t->add_input_and_check_priority(packet, cur)
    }

    def release(id : int) : TaskControlBlock? {
        var t = find_task(id)
        var cur = current_task
        if (t == null || cur == null) {
            return null
        }
        t.task_holding = false
        if (t.priority > cur.priority) {
            return t
        }
        return cur
    }

    def schedule() {
        var cur = task_list
        while (cur != null) {
            current_task = cur
            if (cur->is_task_holding_or_waiting()) {
                cur = cur.link
            } else {
                current_task_identity = cur.identity
                cur = cur->run_task(unsafe(addr(self)))
            }
        }
        current_task = null
    }

    def start() : bool {
        create_task(IDLER, 0, null, false, false, false, new IdleTaskFn(1, 10000))

        var work_q = new Packet(link = null, identity = WORKER, kind = WORK_PACKET_KIND)
        work_q = new Packet(link = work_q, identity = WORKER, kind = WORK_PACKET_KIND)
        create_task(WORKER, 1000, work_q, true, true, false, new WorkerTaskFn())

        work_q = new Packet(link = null, identity = DEVICE_A, kind = DEVICE_PACKET_KIND)
        work_q = new Packet(link = work_q, identity = DEVICE_A, kind = DEVICE_PACKET_KIND)
        work_q = new Packet(link = work_q, identity = DEVICE_A, kind = DEVICE_PACKET_KIND)
        create_task(HANDLER_A, 2000, work_q, true, true, false, new HandlerTaskFn())

        work_q = new Packet(link = null, identity = DEVICE_B, kind = DEVICE_PACKET_KIND)
        work_q = new Packet(link = work_q, identity = DEVICE_B, kind = DEVICE_PACKET_KIND)
        work_q = new Packet(link = work_q, identity = DEVICE_B, kind = DEVICE_PACKET_KIND)
        create_task(HANDLER_B, 3000, work_q, true, true, false, new HandlerTaskFn())

        create_task(DEVICE_A, 4000, null, false, true, false, new DeviceTaskFn())
        create_task(DEVICE_B, 5000, null, false, true, false, new DeviceTaskFn())

        schedule()
        return queue_packet_count == 23246 && hold_count == 9297
    }
}

def bench_main(inner : int) : int {
    let iters = inner > 0 ? inner : 1
    var checksum = 0
    for (_i in range(iters)) {
        var sched = new Scheduler()
        if (!sched->start()) {
            return -1
        }
        checksum += sched.queue_packet_count * 31 + sched.hold_count
    }
    return checksum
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
    print("\{\"engine\":\"dascript-interp\",\"id\":\"awfy-richards\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}
