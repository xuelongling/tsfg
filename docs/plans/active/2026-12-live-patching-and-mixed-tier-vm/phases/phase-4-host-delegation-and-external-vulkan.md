<!-- SPDX-License-Identifier: MIT -->

# Phase 4 — 宿主线程池委托、外部 Vulkan 1.3 零拷贝桥接与 W5 物理 GPU 门禁（`S7`、`S8`）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
状态：in-progress（`S7` 已完成并通过全量 Zig/C++20 验收；`S8` 待推进）
涉及仓库：`tcfg`（`dev`）

## 1. 切片 `S7`：宿主并行波 `TsfgJobDispatcherDesc` 委托与确定性重放（`ECP: none`，**Done**）

- [x] **C-ABI 与双后端 `JobBackend` 抽象（`include/tsfg_runtime.h`、`runtime/core/{host-types,host-allocator}.zig`、`runtime/c-abi/{engine,host-delegation-abi}.zig`、`runtime/ecs/{work-stealing-pool,query-engine,job-dispatcher}.zig`）**：
  - 在 `include/tsfg_runtime.h`（`651` LOC）与 `runtime/core/host-types.zig`（`527` LOC，含 comptime 64-bit 尺寸/对齐/偏移断言）新增 `TSFG_MAX_JOB_WORKER_SLOTS`、`TsfgAllocatorDesc`、`TsfgParallelRangeFn`、`TsfgDispatchAndWaitFn`、`TsfgJobDispatcherDesc`、`TsfgBatchTaskFn`、`TsfgEcsChunkView`、`TsfgEcsChunkKernelFn` 及 5 个导出 C-ABI 符号：`tsfg_engine_create_with_allocator`、`tsfg_engine_set_allocator`、`tsfg_engine_set_job_dispatcher`、`tsfg_engine_dispatch_parallel`、`tsfg_ecs_dispatch_chunk_wave`（传 `NULL` 无缝切回内置 `WorkStealingJobSystem`）。
  - 新建 `runtime/core/host-allocator.zig`（`258` LOC）：实现 Zig 0.16 `std.mem.Allocator` 桥接、对齐强制、可选 `realloc`/`remap` 与零泄漏 `createSelf`/`destroySelf`。
  - 新建 `runtime/ecs/job-dispatcher.zig`（`314` LOC）与 `runtime/c-abi/host-delegation-abi.zig`（`335` LOC）：按 `max_worker_slots`（`1..256` 校验）预分配每槽 `ValueArena`；跳板内严格校验 `worker_slot`/`batch_index` 边界并通过 RAII `WorkerTlsGuard` 绑定与 `defer` 恢复 `tls_current_worker_arena`/`tls_current_worker_id` 及重置 Scratch 水位；同步修复 `query-engine.zig:947` 单 worker 确定性路径漏绑 `tls_current_worker_arena` 的存量缺陷。
  - 并行波屏障处沿用 `CommandKey(system_idx, chunk_id, row_idx, local_seq)` 四元组排序重放实体 `spawn`/`despawn`/组件变更，确保乱序宿主线程窃取不影响最终世界字节流。
  - 同步将 `runtime/c-abi/host-delegation-abi.zig`、`runtime/core/host-allocator.zig` 与 `runtime/ecs/job-dispatcher.zig` 注册至 `eng/build-inputs.json`（`340` 项），并在 `tooling/tsfgc/build.zig` 对齐 `runtime/build.zig` 的 POSIX x86_64 `.use_llvm` 配置。
- [x] **`S7` 验证记录**：
  - `runtime/` `zig build test -j1`：**`291/291` pass**（含 `runtime/ecs/tests-s7-host-jobs.zig` 813 LOC）；`tooling/tsfgc/` `zig build test -j1`：**`24/24` pass**。
  - `runtime/` `zig build -Dtarget=x86_64-linux-gnu --release=safe -j1`：`9/9` steps pass，`nm` 验证 `libtsfg_runtime.a` 导出 **`157`** 个 `tsfg_*` 符号（全部 5 个 S7 新符号与 152 个存量符号 100% 完整）。
  - 独立 C++20 宿主压测（`g++ -std=c++20 -O2 -Wall -Wextra -Werror -pthread -Iinclude tests/ecs/s7-host-job-delegation.cpp runtime/zig-out/lib/libtsfg_runtime.a`）：8 线程乱序 `std::thread` 宿主池 + 自定义追踪对齐分配器执行 100,000 实体 x 60 帧仿真（`replayed = 86,714`、`staleRejected = 3,335`、`hostDispatches = 60`、`allocCalls == freeCalls == 12,691`、`reallocCalls = 1,231`、0 泄漏、峰值 `9,280,086 B`），最终世界 SHA-256 摘要 `4cb035536d632e3e3f119f855df0f99478d056ff02230e58dd4428747dd306f9` 与内置 `WorkStealingJobSystem`（1/4/8 线程）**100% 逐位一致**。
  - 全部 S7 生产文件 `<= 1,084` LOC（最大 `query-engine.zig` 1,084、`engine.zig` 925），测试文件 `<= 813` LOC；`eng/build-source-policy.mjs`、`tests/r00/ecp-gate.test.mjs` 与 `tests/r00/workspace-policy-cli.test.mjs` 0 错误。

## 2. 切片 `S8`：外部 Vulkan 1.3 借用模式、零拷贝 `VkBuffer` 与 W5 物理 GPU 认证（ECP-0013 `M3`）

- [ ] **借用宿主 Vulkan 上下文与外部缓冲导入（`include/tsfg_runtime.h`、`runtime/c-abi/host-delegation-abi.zig`、`runtime/gpu/{external-device,compute-dispatch,ecs-gpu-bridge,types}.zig`）**：
  - 为 `VulkanGpuDevice` 增加 `owns_loader`、`owns_instance`、`owns_device` 所有权位：
    - 借用模式（`tsfg_engine_bind_external_vulkan`）直接通过宿主传入的 `vkGetInstanceProcAddr` + `vk_instance` + `vk_physical_device` + `vk_device` + `vk_queue` + `queue_family_index` 解析设备函数表（复用 `vk.loadDeviceFns`），**绝不修改进程级 `VK_ICD_FILENAMES` 环境变量**，且 `deinit()` 仅销毁 `tsfg` 自建池与管线缓存，绝不调用 `vkDestroyDevice` / `vkDestroyInstance`。
    - 支持可选宿主队列互斥钩子（`lock_queue` / `unlock_queue`），防止与宿主渲染提交并发使用同一 `VkQueue`。
  - 实现 `tsfg_gpu_import_external_buffer`：将宿主已分配的 `VkBuffer`（偏移 + 字节长度 + 读写标志）零拷贝包装为无自有 `VkDeviceMemory` 的外部 `BoundBuffer`，可直接绑定至 `@gpu_kernel` 多趟计算管线与 `EcsColumnSlot`，消除 CPU 回读中转。
- [ ] **W5 多厂商真实物理 GPU 验收套件（`runtime/gpu/tests.zig`、`tests/`）**：
  - 保留无头 Mesa Lavapipe 作为默认 CI 必过门禁；建立针对物理 Vulkan 1.3 驱动的一致性验收测试集（`WorkgroupShared` 边界对齐、`gpuWorkgroupBarrier()` 内存可见性、`gpuAtomicAdd` 并发归约、外部 `VkBuffer` 零拷贝读写往返），支持在 NVIDIA / AMD / Intel 物理显卡环境一键输出硬件认证报告。

## 3. 验收门禁

1. [x] 编写 C++20 模拟宿主测试（`tests/ecs/s7-host-job-delegation.cpp`）：注入自定义 8 线程乱序工作池（`TsfgJobDispatcherDesc`）与自定义追踪分配器（`TsfgAllocatorDesc`）执行 100,000 实体 60 帧仿真（含并发 `CommandBuffer` 实体生成与销毁），60 帧 `tsfg_ecs_world_digest`（`4cb035536d632e3e3f119f855df0f99478d056ff02230e58dd4428747dd306f9`）与内置 `WorkStealingJobSystem`（1/4/8 线程）**100% 逐位一致**，0 内存泄漏。
2. [ ] 编写外部 Vulkan 借用与 `VkBuffer` 零拷贝导入测试：验证 `@gpu_kernel` 直接在宿主 `VkBuffer` 上原地完成计算且引擎销毁后宿主 `VkDevice` 保持存活可用（0 验证层错误、0 句柄误销毁）。
3. [ ] 6 平台 `eng/build-runtime-matrix.mjs` 交叉编译 `libtsfg_runtime.a` 100% 通过（验证零静态 Vulkan Loader 外部符号依赖），全部触达生产文件 `<= 1,200` LOC。
