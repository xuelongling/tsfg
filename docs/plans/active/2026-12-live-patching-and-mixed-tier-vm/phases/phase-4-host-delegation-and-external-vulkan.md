<!-- SPDX-License-Identifier: MIT -->

# Phase 4 — 宿主线程池委托、外部 Vulkan 1.3 零拷贝桥接与 W5 物理 GPU 门禁（`S7`、`S8`）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
状态：planned（前置依赖：Phase 1 `S1`；可与 Phase 2/3 并行推进）
涉及仓库：`tcfg`（`dev`）

## 1. 切片 `S7`：宿主并行波 `TsfgJobDispatcherDesc` 委托与确定性重放（`ECP: none`）

- [ ] **C-ABI 与双后端 `JobBackend` 抽象（`include/tsfg_runtime.h`、`runtime/c-abi/host-delegation-abi.zig`、`runtime/ecs/{work-stealing-pool,query-engine}.zig`）**：
  - 在 `include/tsfg_runtime.h` 新增带 `uint32_t struct_size` 首字段的 `TsfgAllocatorDesc`（可选引擎级自定义分配器，在分配 `TsfgEngine` 前按值捕获）与 `TsfgJobDispatcherDesc`（`max_worker_slots` `1..256`、`host_user_data`、`dispatch_and_wait`），暴露 `tsfg_engine_set_job_dispatcher(eng, desc)`（传 `NULL` 无缝切回内置 `WorkStealingJobSystem` / `PersistentThreadPool`）。
  - 按 `max_worker_slots` 预分配固定 `ValueArena` 数组（16B 对齐）与 64B 对齐 `PaddedWorkerBuffer`（`WaveCommandQueue`）。
  - 在宿主回调跳板内保存原线程 TLS、绑定 `tls_current_worker_arena = &arenas[worker_slot]` 与 `tls_current_worker_id = worker_slot` 并重置帧内 Scratch 水位，退出时恢复 TLS；同步修复 `query-engine.zig:947` 单 worker 确定性循环漏绑 `tls_current_worker_arena` 的存量问题。
  - 并行波屏障处沿用 `CommandKey(system_idx, chunk_id, row_idx, local_seq)` 四元组排序重放实体 `spawn`/`despawn`/组件变更，确保乱序宿主线程窃取不影响最终世界字节流。

## 2. 切片 `S8`：外部 Vulkan 1.3 借用模式、零拷贝 `VkBuffer` 与 W5 物理 GPU 认证（ECP-0013 `M3`）

- [ ] **借用宿主 Vulkan 上下文与外部缓冲导入（`include/tsfg_runtime.h`、`runtime/c-abi/host-delegation-abi.zig`、`runtime/gpu/{external-device,compute-dispatch,ecs-gpu-bridge,types}.zig`）**：
  - 为 `VulkanGpuDevice` 增加 `owns_loader`、`owns_instance`、`owns_device` 所有权位：
    - 借用模式（`tsfg_engine_bind_external_vulkan`）直接通过宿主传入的 `vkGetInstanceProcAddr` + `vk_instance` + `vk_physical_device` + `vk_device` + `vk_queue` + `queue_family_index` 解析设备函数表（复用 `vk.loadDeviceFns`），**绝不修改进程级 `VK_ICD_FILENAMES` 环境变量**，且 `deinit()` 仅销毁 `tsfg` 自建池与管线缓存，绝不调用 `vkDestroyDevice` / `vkDestroyInstance`。
    - 支持可选宿主队列互斥钩子（`lock_queue` / `unlock_queue`），防止与宿主渲染提交并发使用同一 `VkQueue`。
  - 实现 `tsfg_gpu_import_external_buffer`：将宿主已分配的 `VkBuffer`（偏移 + 字节长度 + 读写标志）零拷贝包装为无自有 `VkDeviceMemory` 的外部 `BoundBuffer`，可直接绑定至 `@gpu_kernel` 多趟计算管线与 `EcsColumnSlot`，消除 CPU 回读中转。
- [ ] **W5 多厂商真实物理 GPU 验收套件（`runtime/gpu/tests.zig`、`tests/`）**：
  - 保留无头 Mesa Lavapipe 作为默认 CI 必过门禁；建立针对物理 Vulkan 1.3 驱动的一致性验收测试集（`WorkgroupShared` 边界对齐、`gpuWorkgroupBarrier()` 内存可见性、`gpuAtomicAdd` 并发归约、外部 `VkBuffer` 零拷贝读写往返），支持在 NVIDIA / AMD / Intel 物理显卡环境一键输出硬件认证报告。

## 3. 验收门禁

1. 编写 C++20 模拟宿主测试：注入自定义 8 线程乱序工作池（`TsfgJobDispatcherDesc`）执行 100,000 实体 60 帧仿真（含并发 `CommandBuffer` 实体生成与销毁），60 帧 `tsfg_ecs_world_digest` 与内置 `WorkStealingJobSystem`（1/4/8 线程）**100% 逐位一致**。
2. 编写外部 Vulkan 借用与 `VkBuffer` 零拷贝导入测试：验证 `@gpu_kernel` 直接在宿主 `VkBuffer` 上原地完成计算且引擎销毁后宿主 `VkDevice` 保持存活可用（0 验证层错误、0 句柄误销毁）。
3. 6 平台 `eng/build-runtime-matrix.mjs` 交叉编译 `libtsfg_runtime.a` 100% 通过（验证零静态 Vulkan Loader 外部符号依赖），全部触达生产文件 `<= 1,200` LOC。
