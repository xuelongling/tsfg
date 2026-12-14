<!-- SPDX-License-Identifier: MIT -->

# Phase 3 — 开发期目录树防抖、`BatchReloadTx` 帧末提交与 ECS `SoA+AoS` 原地热迁移（`S5`、`S6`）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
状态：in-progress（`S6` 已完成并通过全量验收；紧随落地 `S5`）
涉及仓库：`tcfg`（`dev`）

## 1. 切片 `S5`：递归目录树 80ms 防抖监听与 `BatchReloadTx` 帧末静止点原子热重载（ECP-0013 `M1`）

- [ ] **目录树防抖与逆向依赖扩展（`tooling/tsfgc/watch/workspace-watcher.zig`、`hot-reload-service.zig`、`workspace-build.zig`）**：
  - 将 `tsfgc watch`（原仅轮询单入口 `abs_watch`）与 `tsfgc build --watch`（原 75ms 全量读盘无静默期防抖）统一收口至递归工作区目录树监听器（Linux `inotify` / Windows `ReadDirectoryChangesW` + `(mtimeNs, size)` 快筛保底，自动捕获新增 `.ts` 文件与子项目 `tsfg.project.json`）。
  - 实现 **80ms 滑动静默窗口（Debounce Window）**：将 IDE `Save All` / `git switch` 多文件突发写盘聚合为单一 `batch_generation`，通过 `TSFGIPC1` `OpInvalidatePaths` 批量失效 `tsfg-frontend --serve-native` 缓存。
  - 构建模块逆向导入图（`callee -> callers`）：当被依赖模块的导出签名、闭包捕获布局、效果集或 `@component` 布局变化时，自动将传递上游调用方纳入本批次联合编译拓扑序。
- [ ] **`BatchReloadTx` 两阶段预检与 `tsfg_engine_commit_pending_hot_reload`（`runtime/hot-reload/{batch-publish,serve-rpc,manager}.zig`、`tooling/tsfgc/watch/module-tx.zig`、`runtime/c-abi/hot-reload-abi.zig`、`include/tsfg_runtime.h`）**：
  - 以单次批次 RPC `patch_batch_stage` / `patch_batch_native` 取代 `hot-reload-service.zig` 中的 `for (diff.changed)` 逐函数 RPC 循环：整批仅验证 `.tbc` **1 次**或 `openLibrary` `hot-dll`/`hot-so` **1 次**，共享同一份引用计数 `OwnedBcModule` 或 `NativePatchHandle`。
  - 正式接通 `tooling/tsfgc/watch/module-tx.zig` 与 `runtime/hot-reload/schema-migrate.zig`：契约兼容走 Fast-Path 批量切槽计划；契约/静态状态/`@component` 变更自动升级为按模块 DAG 拓扑序排列的 `Multi-Module Reload Plan`。
  - **All-or-Nothing 预检与暂存**：任一函数校验失败、符号缺失或组件字段不兼容，整批暂存立即丢弃并返回聚合诊断；预检通过则存入 `eng.hot.pending_batch`，**严禁在业务帧中途改写线上槽位**。
  - 暴露 `int32_t tsfg_engine_commit_pending_hot_reload(TsfgEngineHandle engine)`：在宿主帧末静止点（ECS workers 空闲、`cur_depth == 0`）单次加锁完成状态/组件列迁移、批量槽位原子翻页、拓扑迁移钩子调用与 `reclaimRetired()`。

## 2. 切片 `S6`：完整 `.tmeta` 组件字段反射与 `DynamicEcsWorld` 双层 `SoA+AoS` 原地热迁移（ECP-0013 `M2`，**Done**）

- [x] **补齐 `.tmeta` `@component` 字段反射（`compiler/core-ir/unified/bytecode/bc-encode-tbc.cpp`、`tooling/tsfgc/pkg-tmeta-policy.zig`）**：
  - `bc-encode-tbc.cpp`（915 LOC）完整序列化 `@component`/`@value`/`struct`/`@abi` 类型的 `fields`（`name`、`type`、`offset`、`size`、`align`、`fieldIndex`、`readonly`、`defaultVal`）、`stride`、`size`、`align`、`isComponent`、`componentId`、`numericTypeId`、`layoutHash` 与 `schemaHash` 至统一 `.tmeta`（`components` + `types`）。
  - `tooling/tsfgc/pkg-tmeta-policy.zig`（1,043 LOC）替换硬编码 `"types": []`，实现 JCS 规范化 `"types"` 提取、校验与组件 schema diff（`parseTmetaTypesAlloc`、`validateTmetaTypesAlloc`、`diffTmetaComponentSchemasAlloc`、`isSafeNumericWidening`）。
- [x] **`DynamicColumn` 双层 `SoA + AoS` 原地迁移器（`runtime/ecs/{schema-migrate,archetype-storage}.zig`）**：
  - 新建 `runtime/ecs/schema-migrate.zig`（993 LOC）并扩展 `runtime/ecs/archetype-storage.zig`（1,078 LOC）：分配前优先检查受影响 `DynamicChunk` 的 `hasActiveBorrows()` 并 fail-closed 返回 `error.ActiveChunkBorrow`；不兼容字段类型突变、重复字段、越界或 stripped 元数据均安全拒绝。
  - 两阶段 OOM 安全交换：先为全部受影响 `DynamicColumn`（含 `len == 0` 空 chunk）分配新 16B 对齐 SoA `field_buffers` **与**新 AoS `col.data`（`64 * new_stride`）及新 `field_specs`，完成拷贝、默认值/零值填充与安全数值拓宽（含规范静默 NaN），随后无回退原子切换并释放旧缓冲；任何 OOM 均 `errdefer` 全量回收保持旧世界零损坏零泄漏。
  - 提供 `.tmeta` JSON 桥接 `applyTmetaSchemaMigrations` / `applyBatchSchemaMigrations`，并注册 `runtime/ecs/schema-migrate.zig` 至 `runtime/build.zig` 与 `eng/build-inputs.json`（346 项）。

## 3. 验收门禁

1. [ ] **M1 并发防撕裂与 All-or-Nothing 验收**：跨 3 个模块、12 个相互调用函数的 60 FPS 多线程仿真热更测试——切换帧前后确定性帧 CRC32 严格符合整代版本序列（0 半帧混跑）；人为注入第 12 函数契约冲突时前 11 个函数保持 0 变动。
2. [x] **M2 10 万实体原地扩列验收**（`runtime/ecs/tests-s6-schema-migrate.zig`、`tests/ecs/s6-schema-migrate-e2e.test.mjs`）：`100,000` 存活实体跨 4 个原型 `1,564` chunks（含 `len == 0` 空 chunk）执行新增 2 非零默认字段 + 删除 1 字段 + 重排 + 无损数值拓宽，`EntityHandle` 与全部既有字段值 100% 保留，`countSoaPackedMismatches == 0`；穷举 `std.testing.FailingAllocator` OOM 回滚 0 损坏 0 泄漏；`tests/ecs/s6-schema-migrate-e2e.test.mjs` `2/2` pass（完整 `.tmeta` 反射与 RF-01 JCS 摘要校验通过）。
3. [ ] 全部修改生产文件 `<= 1,200` LOC，`tests/r00/{workspace-policy-cli,ecp-gate}.test.mjs` 全绿。
