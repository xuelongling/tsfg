<!-- SPDX-License-Identifier: MIT -->

# Phase 1：`tcfg` 单仓正交核心切片并行落地（S1、S3、S4）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md)
状态：done（S1、S3、S4 全部独立评审通过、合入 `tcfg` `origin/dev` 并回收工作树）
涉及仓库：`tcfg`（各切片独立分支从 `b727f30` 切出，逐项合入并推送 `origin/dev`）

## 1. 切片 S1：受纪元保护的值平面帧/批次线性暂存区

- **Owner / 分支**：`s1-arena` / `feat/jai-s1-arena`（工作树 `<worktrees-root>/s1-arena`）
- **核心改动范围**：
  - `runtime/core/values.zig`（必要时拆分 `runtime/core/scratch-arena.zig` 并经 `runtime/core/values.zig` 与 `runtime/tsfg-core-runtime.zig` 重导出）：`ScratchSlotMeta`、`ArenaMark`、`ScratchSpan`、`ValueArena` 的 `mark` / `rewindToMark` / `reset` / `allocScratchSpan` / `scratchSpanGet` / `scratchSpanSet` 及父子作用域代数隔离。
  - `include/tsfg_runtime.h`、`runtime/c-abi/engine.zig`、`runtime/tsfg-runtime.zig`：保持 `TSFG_RUNTIME_ABI_VERSION = 1u`，追加 `TsfgArenaMark`、`TsfgScratchSpan`、8 个 `tsfg_rt_arena_*` 导出函数及 `TsfgHostApi` 尾部扩展指针。
  - `runtime/ecs/work-stealing-pool.zig`：`PersistentThreadPool` 每 Worker 独立 `ValueArena`（默认 64 KiB），批次入口无锁 `reset()`。
  - 回归测试：`runtime/c-abi/tests.zig`、`runtime/ecs/tests.zig`、`tests/abi/scratch-arena.test.mjs`。
- **任务与验收检查表**：
  - [x] 10,000 次 `tsfg_rt_arena_alloc_span` + 读写 + `reset` 后 `GenGc` 分配增量为 `0` 且 `used_bytes == 0`
  - [x] 嵌套 `m1 -> s1 -> m2 -> s2 -> rewind(m2) -> s3` 后 `s1` 有效、`s2` 稳定触发 `TSFG_TRAP_SPAN_EXPIRED`
  - [x] 负例覆盖：`TSFG_TRAP_SPAN_EXPIRED`（过期 mark/span）、`TSFG_TRAP_INVALID_HANDLE`（受管引用 tag/值）、`TSFG_TRAP_SPAN_READONLY`、`TSFG_TRAP_BOUNDS`、`TSFG_TRAP_OOM`
  - [x] 4 线程 `PersistentThreadPool` 256 Chunks 暂存计算与标量 Oracle 按位一致
  - [x] `zig build test`（`runtime/`，77/77 PASS）与 `node --test tests/abi/*.test.mjs tests/vm/*.test.mjs tests/ecs/*.test.mjs`（51/51 PASS）及 `tsc --noEmit` 全绿
  - [x] `@verifier [verified]`（#18，`25105dd`）后合入 `tcfg` `dev`（`3a5fc80`）、推送 `origin/dev`、更新 `progress.md` 并回收工作树

## 2. 切片 S3：`.tmeta` 双层列零胶水实时参数热调与 `--strip-reflection`

- **Owner / 分支**：`s3-tmeta-tweak` / `feat/jai-s3-tmeta-tweak`（工作树 `<worktrees-root>/s3-tmeta-tweak`）
- **核心改动范围**：
  - `runtime/ecs/archetype-storage.zig`（若接近 1,100 LOC 则拆入 `runtime/ecs/tweak-tx.zig` 并同步 `eng/build-inputs.json` 与 SDK 打包脚本）：`DynamicEcsWorld.applyComponentTweaks` 两阶段事务（阶段 A 排序加锁 + 全量校验 + 零字节回滚；阶段 B 写 `field_buffers[field_idx]` 并 `syncRowToPacked(row)`）。
  - `runtime/ecs/query-engine.zig` 与 `compiler/ecs-query-compiler.mjs`：固化按 `componentId` + `fieldIndex`（`0..N-1`）绑定 SoA 列，零运行时私有字段名依赖。
  - `runtime/tsfg-runtime-cli.zig`（`--serve` JSON-RPC `"method": "tweak_components"`）、`tooling/compiler-service/live-reload-session.mjs`（`applyTmetaTweak`）、`tooling/cli/{args,commands}.mjs`（`tsfgc service --tweak-file` 与 `tsfgc build --strip-reflection`）。
  - `compiler/protocols.mjs`、`tooling/project/{manifest,packager}.mjs`：`emitTmetaArtifact(spec, { reflectionMode: 'full' | 'stripped' })` 与 `tsfg.project.json` `"reflection"` 配置，保持 `contracts/tmeta.schema.json` 零改动。
  - 回归测试：`runtime/ecs/tests.zig`、`tests/hot-reload/*.test.mjs`、`tests/ecs/*.test.mjs`、`tests/release/*.test.mjs`。
- **任务与验收检查表**：
  - [x] 1,024 实体运行态热调 `Velocity` 后 `field_buffers` 与 `col.data` 逐字节同步，SIMD VM 与向量化 AOT 均读到新值
  - [x] 批量热调负例（未知组件 `r09-tweak-unknown-component`、未知字段 `r09-tweak-unknown-field`、越界/类型错 `r09-tweak-type-range`、过期实体 `r01-t-invalid-handle`、列借用冲突 `r01-t-borrow-conflict`、剥离元数据 `r09-tweak-stripped-metadata`）全批零字节写入回滚
  - [x] 双目录 `tsfgc build --strip-reflection` 产物满足 RF-01 逐字节一致、零私有字段名残留且正常调度 ECS Queries
  - [x] `zig build test`（`runtime/`，83/83 PASS）与 `node --test tests/hot-reload/*.test.mjs tests/ecs/*.test.mjs tests/release/s3-strip-reflection.test.mjs tests/abi/protocols-and-rf01.test.mjs tests/abi/scratch-arena.test.mjs`（39/39 PASS）及 `tsc --noEmit` 全绿
  - [x] `@verifier [verified]`（#24，`9a1498f`）后合入 `tcfg` `dev`（`a75dcfc`）、推送 `origin/dev`、更新 `progress.md` 并回收工作树

## 3. 切片 S4：原生补丁极速链接通道与五段式编译耗时分账

- **Owner / 分支**：`s4-fast-aot` / `feat/jai-s4-fast-aot`（工作树 `<worktrees-root>/s4-fast-aot`）
- **核心改动范围**：
  - `compiler/core-ir/{unified-pipeline,unified-mlir-aot}.cpp`、`compiler/core-ir/unified/aot/{aot-module-ctx,aot-llvm-emit}.cpp`：新增 `--emit-only-fn-ids=<id1,id2,...>`，完整解析冻结全模块 `fn_id`、闭包捕获布局与全局变量 `slotIndex`，仅发射目标函数及其内层闭包，兄弟函数经 `tsfg_rt_call_hot` 间接调用，`--opt=O0` 保留严格 IEEE-754、Fuel、`TsfgAotShadowFrame` 与全部 Trap。
  - `compiler/aot/{driver,link-windows}.mjs`、`tooling/compiler-service/compiler-service.mjs`、`tooling/cli/{args,commands}.mjs`：开发态 `--fast-dev` / `--fast-link` / `fastDevLink: true` 通道（`/DEBUG:NONE /INCREMENTAL:NO /OPT:NOREF /OPT:NOICF`），正式发布与 `repro-check` 显式拒绝 `--fast-dev`；`--timings` 五段单调时钟分账 `{ frontendSnapshot, hirCoreIr, bytecodeEmit, mlirLlvmCodegen, lldLink, total }` 仅写入侧车/RPC 响应。
  - 回归测试：`tests/aot/*.test.mjs`、`tests/hot-reload/*.test.mjs`、`tests/release/*.test.mjs`。
- **任务与验收检查表**：
  - [x] 20 函数含跨函数全局变量模块单函数 `--emit-only-fn-ids` + `fastDevLink` 补丁结果与全量 AOT 及 VM 100% 一致
  - [x] 开关 `--timings` 前后 `.tbc`/`.tmeta`/`.tsfgabi`/`.tpkg` SHA-256 逐字节一致，侧车输出 6 项非负耗时
  - [x] 正式发布打包与 `repro-check` 确定性拒绝 `--fast-dev`
  - [x] 重编 `tsfg-core-ir.exe` 后 `node --test tests/aot/*.test.mjs tests/hot-reload/*.test.mjs tests/release/s3-strip-reflection.test.mjs tests/abi/scratch-arena.test.mjs`（41/41 PASS）及 `tsc --noEmit` 全绿
  - [x] `@verifier [verified]`（#25，`ed44398`）后合入 `tcfg` `dev`（`a193772`）、推送 `origin/dev`、更新 `progress.md` 并回收工作树与临时构建目录

## 4. 共享文件集成协调点

`S3` 与 `S4` 在 `tooling/cli/{args,commands}.mjs` 与 `tooling/project/{manifest,packager}.mjs` 存在交叉触达；若 `S1`/`S3`/`S4` 新增生产源码文件，还将在 `eng/build-inputs.json` 与 `eng/build-{windows,linux}-sdk.mjs` 存在交集。所有跨切片合入由 `integrator` 在 `tcfg` `dev` 顺序合并，每次合并后执行对应切片回归测试与 `pnpm run typecheck` 再推送 `origin/dev`。
