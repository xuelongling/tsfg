<!-- SPDX-License-Identifier: MIT -->

# Phase 3 — 开发期目录树防抖、`BatchReloadTx` 帧末提交与 ECS `SoA+AoS` 原地热迁移（`S5`、`S6`）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
状态：done（`S6` 已于 `1221684020438cc381f563d6734aeae49924a8fb` 落地；`S5` 已完成并通过全量单测、联动迁移与 E2E 验收）
涉及仓库：`tcfg`（`dev`）

## 1. 切片 `S5`：递归目录树 80ms 防抖监听与 `BatchReloadTx` 帧末静止点原子热重载（ECP-0013 `M1`，**Done**）

- [x] **目录树防抖与逆向依赖扩展（`tooling/tsfgc/watch/{workspace-watcher,reverse-import-graph,ecs-schema-diff,module-tx,hot-reload-service}.zig`、`args*.zig`）**：
  - `workspace-watcher.zig`（784 LOC）：实现递归工作区 `DirectoryTreeWatcher`（`(mtime, size)` 快筛 + racily-clean SHA-256 哈希）与默认 `80ms` 滑动 `DebounceWindow`（支持 `--debounce-ms` 与 `--migrate-schema` 参数），将多文件突发写盘聚合为单一 `BatchReloadTx`。
  - 新建 `reverse-import-graph.zig`（349 LOC）与 `ecs-schema-diff.zig`（398 LOC）：解析相对 TS `import`/`export` 边构建传递 callee-first 拓扑序 `ReverseImportGraph`，并基于 `.tmeta` 执行 `@component` schema 分类（`unchanged`/`migratable`/`breaking`）。
- [x] **`BatchReloadTx` 两阶段预检与 `tsfg_engine_commit_pending_hot_reload`（`include/tsfg_runtime.h`、`runtime/core/host-types.zig`、`runtime/c-abi/{engine,hot-reload-abi}.zig`、`runtime/hot-reload/{batch-publish,serve-rpc,manager,types}.zig`、`runtime/vm/patch-manager.zig`、`runtime/tsfg-runtime-cli.zig`）**：
  - `hot-reload-service.zig`（1,063 LOC）彻底移除逐函数 `for (diff.changed)` RPC 循环，以单次 `patch_batch_stage` + `commit_pending_hot_reload` 与 `patch_batch_native` 取代；整批仅验证 `.tbc` **1 次**（共享引用计数 `OwnedBcModule`）或 `openLibrary` **1 次**（共享引用计数 `NativePatchHandle`）。
  - 新建 `runtime/hot-reload/batch-publish.zig`（944 LOC）、`runtime/hot-reload/serve-rpc.zig`（696 LOC）与 `runtime/c-abi/hot-reload-abi.zig`（316 LOC）：实现 All-or-Nothing 预检暂存 `pending_batch`、零锁单次原子读 `tsfg_engine_has_pending_hot_reload`、帧末静止点校验（AOT/VM/统一调用深度 + 宿主作业池 + `DynamicEcsWorld.hasAnyActiveBorrows`）与 S6 `applyTmetaSchemaMigrations` 联动提交，导出 4 个新 C-ABI 符号：`tsfg_engine_has_pending_hot_reload`、`tsfg_engine_stage_batch_reload`、`tsfg_engine_commit_pending_hot_reload`、`tsfg_engine_discard_pending_hot_reload`。
  - 同步将 3 个运行时生产文件注册至 `runtime/build.zig`，5 个 S5 生产文件注册至 `eng/build-inputs.json`（351 项）。

## 2. 切片 `S6`：完整 `.tmeta` 组件字段反射与 `DynamicEcsWorld` 双层 `SoA+AoS` 原地热迁移（ECP-0013 `M2`，**Done**）

- [x] **补齐 `.tmeta` `@component` 字段反射（`compiler/core-ir/unified/bytecode/bc-encode-tbc.cpp`、`tooling/tsfgc/pkg-tmeta-policy.zig`）**：
  - `bc-encode-tbc.cpp`（915 LOC）完整序列化 `@component`/`@value`/`struct`/`@abi` 类型的 `fields`（`name`、`type`、`offset`、`size`、`align`、`fieldIndex`、`readonly`、`defaultVal`）、`stride`、`size`、`align`、`isComponent`、`componentId`、`numericTypeId`、`layoutHash` 与 `schemaHash` 至统一 `.tmeta`（`components` + `types`）。
  - `tooling/tsfgc/pkg-tmeta-policy.zig`（1,043 LOC）替换硬编码 `"types": []`，实现 JCS 规范化 `"types"` 提取、校验与组件 schema diff（`parseTmetaTypesAlloc`、`validateTmetaTypesAlloc`、`diffTmetaComponentSchemasAlloc`、`isSafeNumericWidening`）。
- [x] **`DynamicColumn` 双层 `SoA + AoS` 原地迁移器（`runtime/ecs/{schema-migrate,archetype-storage}.zig`）**：
  - 新建 `runtime/ecs/schema-migrate.zig`（993 LOC）并扩展 `runtime/ecs/archetype-storage.zig`（1,078 LOC）：分配前优先检查受影响 `DynamicChunk` 的 `hasActiveBorrows()` 并 fail-closed 返回 `error.ActiveChunkBorrow`；不兼容字段类型突变、重复字段、越界或 stripped 元数据均安全拒绝。
  - 两阶段 OOM 安全交换：先为全部受影响 `DynamicColumn`（含 `len == 0` 空 chunk）分配新 16B 对齐 SoA `field_buffers` **与**新 AoS `col.data`（`64 * new_stride`）及新 `field_specs`，完成拷贝、默认值/零值填充与安全数值拓宽（含规范静默 NaN），随后无回退原子切换并释放旧缓冲；任何 OOM 均 `errdefer` 全量回收保持旧世界零损坏零泄漏。
  - 提供 `.tmeta` JSON 桥接 `applyTmetaSchemaMigrations` / `applyBatchSchemaMigrations`，并注册 `runtime/ecs/schema-migrate.zig` 至 `runtime/build.zig` 与 `eng/build-inputs.json`（346 项）。

## 3. 验收门禁（Phase 3 全量通过）

1. [x] **M1 并发防撕裂与 All-or-Nothing 验收**（`runtime/hot-reload/tests-s5-batch.zig`、`tests/hot-reload/s5-batch-hot-reload.test.mjs`）：`runtime/` `zig build test -j1` **`582/582` pass**（含 15 函数单次 `.tbc` 校验共享句柄、3 模块 12 函数 60 FPS 零半帧撕裂、第 12 函数契约冲突前 11 函数 0 变动回滚、非静止态/ECS 活跃借用 `-7` 拒绝、S5+S6 联动 `Velocity` 实时迁移及 60 轮 0 泄漏压测）；`tooling/tsfgc/` `zig build test -j1` **`34/34` pass**；`tests/hot-reload/s5-batch-hot-reload.test.mjs` **`3/3` pass**（含 `tsfg-runtime --serve` 12 函数批次提交/回滚与 `tsfgc watch` 多文件目录树防抖聚合）。
2. [x] **M2 10 万实体原地扩列验收**（`runtime/ecs/tests-s6-schema-migrate.zig`、`tests/ecs/s6-schema-migrate-e2e.test.mjs`）：`100,000` 存活实体跨 4 个原型 `1,564` chunks（含 `len == 0` 空 chunk）执行新增 2 非零默认字段 + 删除 1 字段 + 重排 + 无损数值拓宽，`EntityHandle` 与全部既有字段值 100% 保留，`countSoaPackedMismatches == 0`；穷举 `std.testing.FailingAllocator` OOM 回滚 0 损坏 0 泄漏；`tests/ecs/s6-schema-migrate-e2e.test.mjs` **`2/2` pass**（完整 `.tmeta` 反射与 RF-01 JCS 摘要校验通过）；`tests/cross-tier/mixed-tier-e2e.test.mjs` **`3/3` pass** 无回归。
3. [x] **符号、行数与 R00 门禁**：`libtsfg_runtime.a` 导出 **`166`** `tsfg_*` 符号（4 个 S5 新符号全部在 `TsfgHostApi` 前声明并 100% 导出）；全部触达生产文件 `<= 1,078` LOC（最大 `archetype-storage.zig` 1,078、`hot-reload-service.zig` 1,063），测试文件 `<= 1,174` LOC；`eng/build-source-policy.mjs`、`eng/ecp-gate.mjs` 与 `tests/r00/{workspace-policy-cli,ecp-gate}.test.mjs` 0 错误。
