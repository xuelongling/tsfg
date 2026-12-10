<!-- SPDX-License-Identifier: MIT -->

# Phase 2：ECS 表达力升级与 GPU Compute v2（E5、E6）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/full-product-evolution.md](../../../../spec/full-product-evolution.md)
状态：in_progress（`E5-FE + E6-FE` 已合入推送 `typescript` `origin/dev` @ `ed7bf049a4`；`E5-TCFG` 与 `E6-TCFG` 依赖已解锁）
前置条件：`E5-FE + E6-FE` 已合入 `typescript` `dev`；`E1`–`E2` 后端正并行收口
涉及仓库：`typescript`（`dev`，`E5-FE + E6-FE` 已合入 `ed7bf049a4`）、`tcfg`（`dev`）

## 1. 上游 `typescript` 前端扩展（E5-FE + E6-FE）

- **Owner / 检出**：`ts-frontend` / `typescript` 主检出 `dev`
- **行数护栏**：新建独立文件 `tsc/internal/tsfg/hir/ecs_gpu_v2.go`（及 `ecs_gpu_v2_test.go`），确保全部 `.go` 文件保持 `<= 1,500` LOC。
- **执行清单**（已完成并推送 `typescript` `origin/dev` @ `ed7bf049a4`）：
  - [x] `tsc/internal/tsfg/prelude/prelude.go`：
    - ECS v2：新增查询过滤标记 `With<T>`、`Without<T>`、`Changed<T>`（更新 `QueryRow<T>` 条件类型自动剔除纯过滤项，仅将 `Read<T>` / `Write<T>` 投影进 `for-of` 解构元组）与延迟结构变更句柄 `CommandBuffer`（`spawn`、`despawn`、`addComponent`、`removeComponent`）。
    - GPU v2：扩展 `@gpu_kernel({ workgroupSize: u32 | readonly [u32, u32, u32] })`，新增 `gpuLocalInvocationIdX/Y/Z`、`gpuWorkgroupIdX/Y/Z`、`gpuLocalInvocationIndex`、`WorkgroupShared<T>`、`declareWorkgroupShared<T>(count: u32)`、`gpuWorkgroupBarrier()`，以及 9 个 32 位整型原子算子（`gpuAtomicAdd/Sub/Min/Max/And/Or/Xor/Exchange/CompareExchange`）。
  - [x] `tsc/internal/tsfg/hir/ecs_gpu_v2.go` 与 `tsc/internal/tsfg/borrow/ecs_gpu_escape.go`：
    - 提取 `Query` 中的 `withComponents`、`withoutComponents`、`changedComponents` 元数据；禁止 `CommandBuffer` 句柄逃逸出 `@system` 函数（违者报 `r10-cmdbuf-escape`）；校验 `With`/`Without`/`Changed` 组件类型必须带有 `@component` 标记。
    - 校验 `@gpu_kernel` 3D 工作组乘积 `1 <= x * y * z <= 1024`（超限报 `r11-gpu-workgroup-size`）；静态累加单 Kernel 内 `declareWorkgroupShared` 字节总量，超过 `16,384` 字节报 `r11-gpu-shared-limit`；拒绝非编译期常量长度与逃逸；对非 `i32`/`u32` 目标调用 `gpuAtomic*` 报 `r11-gpu-atomic-type`。
  - [x] 验收：`go test -count=1 ./cmd/tsfg-frontend/... ./internal/tsfg/...` 全绿，重编 `tsfg-frontend.exe` 并推送 `typescript` `origin/dev`（`ed7bf049a4df39edfca6260d8bb49d0ea5dd2ef9`）。

## 2. 切片 E5：ECS 拓扑/脏版本查询过滤与并行确定性 `CommandBuffer`

- **Owner / 分支**：`e5-ecs-v2` / `feat/e5-ecs-v2`（工作树 `<worktrees-root>/e5-ecs-v2`，前置依赖 `E5-FE`）
- **执行清单**（`E5-TCFG` 已完成并合入推送 `tcfg` `origin/dev` @ `eac01583b5`；前奏 `tsfg-prelude.{d.ts,mjs}` 随 `E1-TCFG + E2-TCFG` 一并同步）：
  - [ ] `compiler/stdlib/tsfg-prelude.{d.ts,mjs}`：同步 `E5` + `E6` 双端前奏声明并通过 `module-graph-and-prelude-parity.test.mjs`（由已评审 `E1-TCFG + E2-TCFG` 切片合入收口）。
  - [x] `runtime/ecs/query-filters.zig`（新建）与 `runtime/ecs/{archetype-storage.zig,query-engine.zig}`、`compiler/ecs-query-compiler.mjs`、`compiler/core-ir/unified/ecs-v2-verify.{h,cpp}`：
    - Archetype 匹配加入 `required_mask`（`Read | Write | With | Changed`）与 `excluded_mask`（`Without`），冲突图构建忽略只作存在性判定的 `With`/`Without`；
    - `DynamicColumn` 维护单调 `last_changed_tick: u64`，仅在 `Write<T>` 系统运行或 S3 `applyComponentTweaks` 写入该列时递增；`Changed<T>` 在 Chunk 级 O(1) 比对 `last_changed_tick > system_last_seen_tick` 跳过未修改 Chunk。
  - [x] `runtime/ecs/command-buffer.zig` 与 `runtime/c-abi/ecs-abi.zig`（新建，接入 `work-stealing-pool.zig` 与 `include/tsfg_runtime.h`）：
    - 每 Worker 独立无锁命令缓冲队列记录结构变更命令及发源标识 `(system_idx, chunk_id, row_idx, local_seq)`；
    - Wave 屏障处按上述四元复合键全序归并执行 `spawn`/`despawn`/`addComponent`/`removeComponent`，维护实体 `Handle` 代数递增与双层列（SoA + AoS）一致性。
  - [x] 正反例验收：
    - `With`/`Without` 精确筛选混合 Archetype，`Changed<T>` 在静态参数未变帧跳过 100% 未脏 Chunk，S3 热调触发后下一帧立即命中 `Changed<T>`；
    - 1 线程与 8 线程并发随机分块调度 100 帧含大量并发 `spawn`/`despawn`/组件增删的仿真，最终世界快照字节与全部存活 `Handle` 代际 SHA-256 逐位一致；
    - 负例：`r10-cmdbuf-escape`、`r10-component-nonvalue`、对过期实体 `Handle` 执行 `addComponent` 安全幂等拒绝且零内存损坏；
    - `zig build test`（121/121）、`tsc --noEmit` 与 `tests/{ecs,hot-reload,core-ir}`（55/55）全绿，已重编主干 `tsfg-core-ir.exe` 与 Zig 运行时、合入推送 `tcfg` `origin/dev` 并回收工作树 `e5-ecs-v2`。

## 3. 切片 E6：GPU Compute v2 与 ECS↔Vulkan 零胶水批量桥接

- **Owner / 分支**：`e6-gpu-v2` / `feat/e6-gpu-v2`（工作树 `<worktrees-root>/e6-gpu-v2`，前置依赖 `E6-FE`，可与 `E5-TCFG` 并行）
- **执行清单**（已完成并合入推送 `tcfg` `origin/dev` @ `8c55378f74`）：
  - [x] `compiler/core-ir/unified/spirv/spirv-shared-atomics.{h,cpp}`（新建）与 `compiler/core-ir/unified-spirv.cpp`、`compiler/gpu-kernel-compiler.mjs`：
    - 发射 3D `ExecutionMode LocalSize(x, y, z)` 及 `LocalInvocationId`、`WorkgroupId`、`LocalInvocationIndex` BuiltIn 变量；
    - 发射 `StorageClass::Workgroup` 定长数组全局变量、`OpControlBarrier`（Workgroup 执行与内存栅栏）及 9 类 `OpAtomic*` 指令，通过 MLIR SPIR-V Verifier 严格校验。
  - [x] `runtime/gpu/{shared-atomics.zig,ecs-gpu-bridge.zig}`（新建）与 `runtime/gpu/{pipeline.zig,compute-dispatch.zig}`：
    - 支持 3D `vkCmdDispatch(groupCountX, groupCountY, groupCountZ)` 与多 Pass 间 `VkBufferMemoryBarrier`（`SHADER_WRITE_BIT -> SHADER_READ_BIT | SHADER_WRITE_BIT`）；
    - 实现 `DynamicEcsWorld` 指定 `@component` SoA 字段列到 Vulkan `StorageBuffer` 的批量上传、多 Kernel 串联执行与原子回写事务（回写时同步刷新 packed AoS 缓冲与 `last_changed_tick`；故障/OOM 时零部分写入回滚）。
  - [x] 正反例验收：
    - 在硬件 Vulkan 1.3 / 内置 Lavapipe 软件后端上运行：① 2D/3D 分块共享内存矩阵/邻域卷积与树状归约（含 `gpuWorkgroupBarrier`）、② 65,536 元素并行直方图/空间哈希桶计数（含 9 类 `gpuAtomic*`）、③ ECS 双 Pass `Pos/Vel` GPU 批处理回写，结果与 CPU Reference Oracle 严格一致；
    - 负例覆盖：`r11-gpu-shared-limit`（`> 16 KiB`）、`r11-gpu-workgroup-size`（`> 1024`）、`r11-gpu-atomic-type`（浮点/布尔/只读原子拒绝）及 `BorrowConflict`/`GpuOutOfMemory`/`DeviceLost` 回滚完好性；
    - `zig build test`（125/125）、`tsc --noEmit` 与 `tests/gpu/*.test.mjs`（9/9）全绿，已重编主干 `tsfg-core-ir.exe` 与 Zig 运行时、合入推送 `tcfg` `origin/dev` 并回收工作树 `e6-gpu-v2`。
