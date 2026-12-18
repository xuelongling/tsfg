// SPDX-License-Identifier: MIT
// @bench-id: awfy-richards
// @bench-suite: awfy
// @bench-default-inner: 1
// @bench-fuel: 500000000

const IDLER: i32 = 0;
const WORKER: i32 = 1;
const HANDLER_A: i32 = 2;
const HANDLER_B: i32 = 3;
const DEVICE_A: i32 = 4;
const DEVICE_B: i32 = 5;
const NUM_TYPES: i32 = 6;

const DEVICE_PACKET_KIND: i32 = 0;
const WORK_PACKET_KIND: i32 = 1;
const DATA_SIZE: i32 = 4;

class Packet {
  link: Packet | null;
  identity: i32;
  kind: i32;
  datum: i32;
  data: i32[];

  constructor(link: Packet | null, identity: i32, kind: i32) {
    this.link = link;
    this.identity = identity;
    this.kind = kind;
    this.datum = 0;
    this.data = [0, 0, 0, 0];
  }
}

function appendPacket(packet: Packet, queueHead: Packet | null): Packet {
  packet.link = null;
  if (queueHead === null) {
    return packet;
  }
  let mouse: Packet = queueHead;
  while (mouse.link !== null) {
    mouse = mouse.link;
  }
  mouse.link = packet;
  return queueHead;
}

class TaskFn {
  run(work: Packet | null, scheduler: Scheduler): TaskControlBlock | null {
    return null;
  }
}

class IdleTaskFn extends TaskFn {
  control: i32;
  count: i32;

  constructor(control: i32, count: i32) {
    super();
    this.control = control;
    this.count = count;
  }

  override run(work: Packet | null, scheduler: Scheduler): TaskControlBlock | null {
    this.count = this.count - 1;
    if (this.count === 0) {
      return scheduler.holdSelf();
    }
    if ((this.control & 1) === 0) {
      this.control = this.control >> 1;
      return scheduler.release(DEVICE_A);
    }
    this.control = (this.control >> 1) ^ 53256;
    return scheduler.release(DEVICE_B);
  }
}

class WorkerTaskFn extends TaskFn {
  destination: i32;
  count: i32;

  constructor() {
    super();
    this.destination = HANDLER_A;
    this.count = 0;
  }

  override run(work: Packet | null, scheduler: Scheduler): TaskControlBlock | null {
    if (work === null) {
      return scheduler.markWaiting();
    }
    this.destination = this.destination === HANDLER_A ? HANDLER_B : HANDLER_A;
    work.identity = this.destination;
    work.datum = 0;
    for (let i: i32 = 0; i < DATA_SIZE; i = i + 1) {
      this.count = this.count + 1;
      if (this.count > 26) {
        this.count = 1;
      }
      work.data[i] = 65 + this.count - 1;
    }
    return scheduler.queuePacket(work);
  }
}

class HandlerTaskFn extends TaskFn {
  workIn: Packet | null;
  deviceIn: Packet | null;

  constructor() {
    super();
    this.workIn = null;
    this.deviceIn = null;
  }

  override run(work: Packet | null, scheduler: Scheduler): TaskControlBlock | null {
    if (work !== null) {
      if (work.kind === WORK_PACKET_KIND) {
        this.workIn = appendPacket(work, this.workIn);
      } else {
        this.deviceIn = appendPacket(work, this.deviceIn);
      }
    }
    const wi: Packet | null = this.workIn;
    if (wi !== null) {
      const count: i32 = wi.datum;
      if (count >= DATA_SIZE) {
        this.workIn = wi.link;
        return scheduler.queuePacket(wi);
      }
      const di: Packet | null = this.deviceIn;
      if (di !== null) {
        this.deviceIn = di.link;
        di.datum = wi.data[count];
        wi.datum = count + 1;
        return scheduler.queuePacket(di);
      }
    }
    return scheduler.markWaiting();
  }
}

class DeviceTaskFn extends TaskFn {
  pending: Packet | null;

  constructor() {
    super();
    this.pending = null;
  }

  override run(work: Packet | null, scheduler: Scheduler): TaskControlBlock | null {
    let functionWork: Packet | null = work;
    if (functionWork === null) {
      if (this.pending === null) {
        return scheduler.markWaiting();
      }
      functionWork = this.pending;
      this.pending = null;
      return scheduler.queuePacket(functionWork);
    }
    this.pending = functionWork;
    return scheduler.holdSelf();
  }
}

class TaskControlBlock {
  link: TaskControlBlock | null;
  identity: i32;
  priority: i32;
  input: Packet | null;
  fn: TaskFn;
  packetPending: bool;
  taskWaiting: bool;
  taskHolding: bool;

  constructor(
    link: TaskControlBlock | null,
    identity: i32,
    priority: i32,
    initialWorkQueue: Packet | null,
    packetPending: bool,
    taskWaiting: bool,
    taskHolding: bool,
    fn: TaskFn,
  ) {
    this.link = link;
    this.identity = identity;
    this.priority = priority;
    this.input = initialWorkQueue;
    this.packetPending = packetPending;
    this.taskWaiting = taskWaiting;
    this.taskHolding = taskHolding;
    this.fn = fn;
  }

  isTaskHoldingOrWaiting(): bool {
    return this.taskHolding || (!this.packetPending && this.taskWaiting);
  }

  isWaitingWithPacket(): bool {
    return this.packetPending && this.taskWaiting && !this.taskHolding;
  }

  setRunning(): void {
    this.packetPending = false;
    this.taskWaiting = false;
    this.taskHolding = false;
  }

  setPacketPending(): void {
    this.packetPending = true;
    this.taskWaiting = false;
    this.taskHolding = false;
  }

  addInputAndCheckPriority(packet: Packet, oldTask: TaskControlBlock): TaskControlBlock {
    if (this.input === null) {
      this.input = packet;
      this.packetPending = true;
      if (this.priority > oldTask.priority) {
        return this;
      }
    } else {
      this.input = appendPacket(packet, this.input);
    }
    return oldTask;
  }

  runTask(scheduler: Scheduler): TaskControlBlock | null {
    let message: Packet | null = null;
    if (this.isWaitingWithPacket()) {
      message = this.input;
      if (message !== null) {
        this.input = message.link;
        if (this.input === null) {
          this.setRunning();
        } else {
          this.setPacketPending();
        }
      }
    }
    return this.fn.run(message, scheduler);
  }
}

class Scheduler {
  taskList: TaskControlBlock | null;
  currentTask: TaskControlBlock | null;
  currentTaskIdentity: i32;
  taskTable: (TaskControlBlock | null)[];
  queuePacketCount: i32;
  holdCount: i32;

  constructor() {
    this.taskList = null;
    this.currentTask = null;
    this.currentTaskIdentity = 0;
    this.taskTable = [null, null, null, null, null, null];
    this.queuePacketCount = 0;
    this.holdCount = 0;
  }

  createTask(
    identity: i32,
    priority: i32,
    work: Packet | null,
    packetPending: bool,
    taskWaiting: bool,
    taskHolding: bool,
    fn: TaskFn,
  ): void {
    const t: TaskControlBlock = new TaskControlBlock(
      this.taskList,
      identity,
      priority,
      work,
      packetPending,
      taskWaiting,
      taskHolding,
      fn,
    );
    this.taskList = t;
    this.taskTable[identity] = t;
  }

  findTask(identity: i32): TaskControlBlock | null {
    if (identity < 0 || identity >= NUM_TYPES) {
      return null;
    }
    return this.taskTable[identity];
  }

  holdSelf(): TaskControlBlock | null {
    this.holdCount = this.holdCount + 1;
    const cur: TaskControlBlock | null = this.currentTask;
    if (cur === null) {
      return null;
    }
    cur.taskHolding = true;
    return cur.link;
  }

  markWaiting(): TaskControlBlock | null {
    const cur: TaskControlBlock | null = this.currentTask;
    if (cur === null) {
      return null;
    }
    cur.taskWaiting = true;
    return cur;
  }

  queuePacket(packet: Packet): TaskControlBlock | null {
    const t: TaskControlBlock | null = this.findTask(packet.identity);
    const cur: TaskControlBlock | null = this.currentTask;
    if (t === null || cur === null) {
      return null;
    }
    this.queuePacketCount = this.queuePacketCount + 1;
    packet.link = null;
    packet.identity = this.currentTaskIdentity;
    return t.addInputAndCheckPriority(packet, cur);
  }

  release(identity: i32): TaskControlBlock | null {
    const t: TaskControlBlock | null = this.findTask(identity);
    const cur: TaskControlBlock | null = this.currentTask;
    if (t === null || cur === null) {
      return null;
    }
    t.taskHolding = false;
    if (t.priority > cur.priority) {
      return t;
    }
    return cur;
  }

  schedule(): void {
    let cur: TaskControlBlock | null = this.taskList;
    while (cur !== null) {
      this.currentTask = cur;
      if (cur.isTaskHoldingOrWaiting()) {
        cur = cur.link;
      } else {
        this.currentTaskIdentity = cur.identity;
        cur = cur.runTask(this);
      }
    }
    this.currentTask = null;
  }

  start(): bool {
    this.createTask(IDLER, 0, null, false, false, false, new IdleTaskFn(1, 10000));

    let workQ: Packet | null = new Packet(null, WORKER, WORK_PACKET_KIND);
    workQ = new Packet(workQ, WORKER, WORK_PACKET_KIND);
    this.createTask(WORKER, 1000, workQ, true, true, false, new WorkerTaskFn());

    workQ = new Packet(null, DEVICE_A, DEVICE_PACKET_KIND);
    workQ = new Packet(workQ, DEVICE_A, DEVICE_PACKET_KIND);
    workQ = new Packet(workQ, DEVICE_A, DEVICE_PACKET_KIND);
    this.createTask(HANDLER_A, 2000, workQ, true, true, false, new HandlerTaskFn());

    workQ = new Packet(null, DEVICE_B, DEVICE_PACKET_KIND);
    workQ = new Packet(workQ, DEVICE_B, DEVICE_PACKET_KIND);
    workQ = new Packet(workQ, DEVICE_B, DEVICE_PACKET_KIND);
    this.createTask(HANDLER_B, 3000, workQ, true, true, false, new HandlerTaskFn());

    this.createTask(DEVICE_A, 4000, null, false, true, false, new DeviceTaskFn());
    this.createTask(DEVICE_B, 5000, null, false, true, false, new DeviceTaskFn());

    this.schedule();
    return this.queuePacketCount === 23246 && this.holdCount === 9297;
  }
}

export function main(inner: i32): i32 {
  const iters: i32 = inner < 1 ? 1 : inner;
  let checksum: i32 = 0;
  for (let i: i32 = 0; i < iters; i = i + 1) {
    const sched: Scheduler = new Scheduler();
    if (!sched.start()) {
      return -1;
    }
    checksum = wrapI32(checksum + sched.queuePacketCount * 31 + sched.holdCount);
  }
  return checksum;
}
