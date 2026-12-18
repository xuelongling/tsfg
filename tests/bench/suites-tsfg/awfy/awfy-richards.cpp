// SPDX-License-Identifier: MIT
#include "../../shims/harness-cpp.hpp"

#include <array>
#include <cstdint>
#include <memory>
#include <vector>

namespace {

constexpr int32_t IDLER = 0;
constexpr int32_t WORKER = 1;
constexpr int32_t HANDLER_A = 2;
constexpr int32_t HANDLER_B = 3;
constexpr int32_t DEVICE_A = 4;
constexpr int32_t DEVICE_B = 5;
constexpr int32_t NUM_TYPES = 6;

constexpr int32_t DEVICE_PACKET_KIND = 0;
constexpr int32_t WORK_PACKET_KIND = 1;
constexpr int32_t DATA_SIZE = 4;

struct Packet {
  Packet* link;
  int32_t identity;
  int32_t kind;
  int32_t datum;
  int32_t data[DATA_SIZE];

  Packet(Packet* l, int32_t id, int32_t k)
      : link(l), identity(id), kind(k), datum(0), data{0, 0, 0, 0} {}
};

static Packet* appendPacket(Packet* packet, Packet* queueHead) {
  packet->link = nullptr;
  if (queueHead == nullptr) return packet;
  Packet* mouse = queueHead;
  while (mouse->link != nullptr) {
    mouse = mouse->link;
  }
  mouse->link = packet;
  return queueHead;
}

class Scheduler;
class TaskControlBlock;

class TaskFn {
 public:
  virtual ~TaskFn() = default;
  virtual TaskControlBlock* run(Packet* work, Scheduler* scheduler) = 0;
};

class TaskControlBlock {
 public:
  TaskControlBlock* link;
  int32_t identity;
  int32_t priority;
  Packet* input;
  TaskFn* fn;
  bool packetPending;
  bool taskWaiting;
  bool taskHolding;

  TaskControlBlock(TaskControlBlock* l, int32_t id, int32_t prio, Packet* initQ,
                   bool pp, bool tw, bool th, TaskFn* f)
      : link(l),
        identity(id),
        priority(prio),
        input(initQ),
        fn(f),
        packetPending(pp),
        taskWaiting(tw),
        taskHolding(th) {}

  bool isTaskHoldingOrWaiting() const {
    return taskHolding || (!packetPending && taskWaiting);
  }

  bool isWaitingWithPacket() const {
    return packetPending && taskWaiting && !taskHolding;
  }

  void setRunning() {
    packetPending = false;
    taskWaiting = false;
    taskHolding = false;
  }

  void setPacketPending() {
    packetPending = true;
    taskWaiting = false;
    taskHolding = false;
  }

  TaskControlBlock* addInputAndCheckPriority(Packet* packet, TaskControlBlock* oldTask) {
    if (input == nullptr) {
      input = packet;
      packetPending = true;
      if (priority > oldTask->priority) return this;
    } else {
      input = appendPacket(packet, input);
    }
    return oldTask;
  }

  TaskControlBlock* runTask(Scheduler* scheduler) {
    Packet* message = nullptr;
    if (isWaitingWithPacket()) {
      message = input;
      if (message != nullptr) {
        input = message->link;
        if (input == nullptr) {
          setRunning();
        } else {
          setPacketPending();
        }
      }
    }
    return fn->run(message, scheduler);
  }
};

class Scheduler {
 public:
  TaskControlBlock* taskList = nullptr;
  TaskControlBlock* currentTask = nullptr;
  int32_t currentTaskIdentity = 0;
  std::array<TaskControlBlock*, NUM_TYPES> taskTable{};
  int32_t queuePacketCount = 0;
  int32_t holdCount = 0;

  std::vector<std::unique_ptr<Packet>> ownedPackets;
  std::vector<std::unique_ptr<TaskFn>> ownedFns;
  std::vector<std::unique_ptr<TaskControlBlock>> ownedTasks;

  Packet* makePacket(Packet* link, int32_t id, int32_t kind) {
    ownedPackets.push_back(std::make_unique<Packet>(link, id, kind));
    return ownedPackets.back().get();
  }

  template <typename T, typename... Args>
  TaskFn* makeFn(Args&&... args) {
    auto p = std::make_unique<T>(std::forward<Args>(args)...);
    TaskFn* raw = p.get();
    ownedFns.push_back(std::move(p));
    return raw;
  }

  void createTask(int32_t identity, int32_t priority, Packet* work,
                  bool pp, bool tw, bool th, TaskFn* fn) {
    auto t = std::make_unique<TaskControlBlock>(
        taskList, identity, priority, work, pp, tw, th, fn);
    TaskControlBlock* raw = t.get();
    ownedTasks.push_back(std::move(t));
    taskList = raw;
    taskTable[static_cast<size_t>(identity)] = raw;
  }

  TaskControlBlock* findTask(int32_t identity) {
    if (identity < 0 || identity >= NUM_TYPES) return nullptr;
    return taskTable[static_cast<size_t>(identity)];
  }

  TaskControlBlock* holdSelf() {
    holdCount += 1;
    if (currentTask == nullptr) return nullptr;
    currentTask->taskHolding = true;
    return currentTask->link;
  }

  TaskControlBlock* markWaiting() {
    if (currentTask == nullptr) return nullptr;
    currentTask->taskWaiting = true;
    return currentTask;
  }

  TaskControlBlock* queuePacket(Packet* packet) {
    TaskControlBlock* t = findTask(packet->identity);
    if (t == nullptr || currentTask == nullptr) return nullptr;
    queuePacketCount += 1;
    packet->link = nullptr;
    packet->identity = currentTaskIdentity;
    return t->addInputAndCheckPriority(packet, currentTask);
  }

  TaskControlBlock* release(int32_t identity) {
    TaskControlBlock* t = findTask(identity);
    if (t == nullptr || currentTask == nullptr) return nullptr;
    t->taskHolding = false;
    if (t->priority > currentTask->priority) return t;
    return currentTask;
  }

  void schedule() {
    currentTask = taskList;
    while (currentTask != nullptr) {
      if (currentTask->isTaskHoldingOrWaiting()) {
        currentTask = currentTask->link;
      } else {
        currentTaskIdentity = currentTask->identity;
        currentTask = currentTask->runTask(this);
      }
    }
  }

  bool start();
};

class IdleTaskFn : public TaskFn {
 public:
  int32_t control;
  int32_t count;

  IdleTaskFn(int32_t ctrl, int32_t cnt) : control(ctrl), count(cnt) {}

  TaskControlBlock* run(Packet* work, Scheduler* scheduler) override {
    (void)work;
    count -= 1;
    if (count == 0) return scheduler->holdSelf();
    if ((control & 1) == 0) {
      control = control >> 1;
      return scheduler->release(DEVICE_A);
    }
    control = (control >> 1) ^ 53256;
    return scheduler->release(DEVICE_B);
  }
};

class WorkerTaskFn : public TaskFn {
 public:
  int32_t destination = HANDLER_A;
  int32_t count = 0;

  TaskControlBlock* run(Packet* work, Scheduler* scheduler) override {
    if (work == nullptr) return scheduler->markWaiting();
    destination = (destination == HANDLER_A) ? HANDLER_B : HANDLER_A;
    work->identity = destination;
    work->datum = 0;
    for (int32_t i = 0; i < DATA_SIZE; ++i) {
      count += 1;
      if (count > 26) count = 1;
      work->data[i] = 65 + count - 1;
    }
    return scheduler->queuePacket(work);
  }
};

class HandlerTaskFn : public TaskFn {
 public:
  Packet* workIn = nullptr;
  Packet* deviceIn = nullptr;

  TaskControlBlock* run(Packet* work, Scheduler* scheduler) override {
    if (work != nullptr) {
      if (work->kind == WORK_PACKET_KIND) {
        workIn = appendPacket(work, workIn);
      } else {
        deviceIn = appendPacket(work, deviceIn);
      }
    }
    if (workIn != nullptr) {
      int32_t count = workIn->datum;
      if (count >= DATA_SIZE) {
        Packet* workPacket = workIn;
        workIn = workPacket->link;
        return scheduler->queuePacket(workPacket);
      }
      if (deviceIn != nullptr) {
        Packet* devPacket = deviceIn;
        deviceIn = devPacket->link;
        devPacket->datum = workIn->data[count];
        workIn->datum = count + 1;
        return scheduler->queuePacket(devPacket);
      }
    }
    return scheduler->markWaiting();
  }
};

class DeviceTaskFn : public TaskFn {
 public:
  Packet* pending = nullptr;

  TaskControlBlock* run(Packet* work, Scheduler* scheduler) override {
    Packet* functionWork = work;
    if (functionWork == nullptr) {
      if (pending == nullptr) return scheduler->markWaiting();
      functionWork = pending;
      pending = nullptr;
      return scheduler->queuePacket(functionWork);
    }
    pending = functionWork;
    return scheduler->holdSelf();
  }
};

bool Scheduler::start() {
  createTask(IDLER, 0, nullptr, false, false, false, makeFn<IdleTaskFn>(1, 10000));

  Packet* workQ = makePacket(nullptr, WORKER, WORK_PACKET_KIND);
  workQ = makePacket(workQ, WORKER, WORK_PACKET_KIND);
  createTask(WORKER, 1000, workQ, true, true, false, makeFn<WorkerTaskFn>());

  workQ = makePacket(nullptr, DEVICE_A, DEVICE_PACKET_KIND);
  workQ = makePacket(workQ, DEVICE_A, DEVICE_PACKET_KIND);
  workQ = makePacket(workQ, DEVICE_A, DEVICE_PACKET_KIND);
  createTask(HANDLER_A, 2000, workQ, true, true, false, makeFn<HandlerTaskFn>());

  workQ = makePacket(nullptr, DEVICE_B, DEVICE_PACKET_KIND);
  workQ = makePacket(workQ, DEVICE_B, DEVICE_PACKET_KIND);
  workQ = makePacket(workQ, DEVICE_B, DEVICE_PACKET_KIND);
  createTask(HANDLER_B, 3000, workQ, true, true, false, makeFn<HandlerTaskFn>());

  createTask(DEVICE_A, 4000, nullptr, false, true, false, makeFn<DeviceTaskFn>());
  createTask(DEVICE_B, 5000, nullptr, false, true, false, makeFn<DeviceTaskFn>());

  schedule();
  return queuePacketCount == 23246 && holdCount == 9297;
}

}  // namespace

static int32_t bench_main(int32_t inner) {
  int32_t iters = inner < 1 ? 1 : inner;
  uint32_t checksum = 0;
  for (int32_t i = 0; i < iters; ++i) {
    Scheduler sched;
    if (!sched.start()) return -1;
    checksum += static_cast<uint32_t>(sched.queuePacketCount) * 31u +
                static_cast<uint32_t>(sched.holdCount);
  }
  return static_cast<int32_t>(checksum);
}

TSFG_BENCH_MAIN(bench_main)
