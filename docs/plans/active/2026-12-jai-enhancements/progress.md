<!-- SPDX-License-Identifier: MIT -->

# Jai 工程特性吸收与安全增强（S1–S5）— 实时进度看板

专项方案：[plan.md](plan.md)
权威规格：[docs/spec/jai-inspired-enhancements.md](../../../spec/jai-inspired-enhancements.md)
状态：**in-progress（Phase 0 完成，Wave A 并行实施中）**
最后更新：2026-12-09

## 1. 阶段与切片进度总览

| 阶段 / 切片 | 负责角色 | 状态 | 涉及仓库与分支 | Commit OID | 验证与集成状态 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Phase 0：Vibecoding 立项与规格校准 | `integrator` | done | `tcfg` (`dev`) | 本次立项提交 | 基线 `tcfg` `b727f30`、`typescript` `6fb9e1c1db`；策略核验通过 |
| Phase 1 / `S1`：纪元保护值平面暂存区 | `s1-arena` → `verifier` → `integrator` | in-progress | `tcfg` (`feat/jai-s1-arena` → `dev`) | pending | 独立工作树实现中 |
| Phase 1 / `S3`：`.tmeta` 双层列热调与反射裁剪 | `s3-tmeta-tweak` → `verifier` → `integrator` | in-progress | `tcfg` (`feat/jai-s3-tmeta-tweak` → `dev`) | pending | 独立工作树实现中 |
| Phase 1 / `S4`：固定 `fn_id` 极速原生链接与五段耗时 | `s4-fast-aot` → `verifier` → `integrator` | in-progress | `tcfg` (`feat/jai-s4-fast-aot` → `dev`) | pending | 独立工作树实现中 |
| Phase 2 / `S2-FE + S5-FE`：Go 前端效果门禁与安全守卫 | `ts-frontend` → `verifier` | in-progress | `typescript` (`dev`) | pending | `typescript` 主工作树实现中 |
| Phase 2 / `S2-TCFG`：项目效果策略、Prelude 同步与热更上界 | Wave B author → `verifier` → `integrator` | pending | `tcfg` (`dev`) | pending | 等待 `ts-frontend` 验证通过 |
| Phase 2 / `S5-TCFG`：`assertNever`、单位步长边界消除与双后端差分 | Wave B author → `verifier` → `integrator` | pending | `tcfg` (`dev`) | pending | 等待 `S2` 与 `S4` 落地 |
| Phase 3：SDK 文档、代码地图、全量门禁与归档 | `integrator` | pending | `tcfg` (`dev`) | pending | 等待 S1–S5 全部合入 `origin/dev` |

## 2. 活跃工作树登记与回收规则

> 说明：下表以 `<worktrees-root>` 指代位于本仓外的隔离工作树父目录 `tsfg-worktrees/`，避免在受版本管理文档中写入本机盘符绝对路径。

| 仓库 | 工作树标识 | 分支 | Owner | 切片 | BASE OID | 当前状态 | 回收条件与执行方式 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `tcfg` | `<worktrees-root>/s1-arena` | `feat/jai-s1-arena` | `s1-arena` | `S1` | `b727f30` | active | `@verifier [verified]` 且合入 `tcfg` `origin/dev` 核验后，由 `integrator` 执行 `git worktree remove`（禁用 `--force`）并核验目录已移除 |
| `tcfg` | `<worktrees-root>/s3-tmeta-tweak` | `feat/jai-s3-tmeta-tweak` | `s3-tmeta-tweak` | `S3` | `b727f30` | active | `@verifier [verified]` 且合入 `tcfg` `origin/dev` 核验后，由 `integrator` 执行 `git worktree remove`（禁用 `--force`）并核验目录已移除 |
| `tcfg` | `<worktrees-root>/s4-fast-aot` | `feat/jai-s4-fast-aot` | `s4-fast-aot` | `S4` | `b727f30` | active | `@verifier [verified]` 且合入 `tcfg` `origin/dev` 核验后，由 `integrator` 执行 `git worktree remove`（禁用 `--force`）并核验目录已移除；同步回收临时 `s4-core-ir-build` 构建物 |
| `typescript` | 现有主检出（非附加 worktree） | `dev` | `ts-frontend` | `S2-FE + S5-FE` | `6fb9e1c1db` | active | 独占开发，验收推送后保留主检出、仅回收临时 staged `tsfg-frontend-jai.exe` |

## 3. 关键治理指标追踪

| 指标 | 基线（Phase 0） | 当前值 | 目标红线 |
| :--- | :--- | :--- | :--- |
| `tcfg` 生产文件最大行数 | `1,183` (`unified-verify.cpp`) | `1,183` | `<= 1,200` |
| `tcfg` 测试文件最大行数 | `1,356` (`run-deep-areas.mjs`) | `1,356` | `<= 1,500` |
| `typescript` `.go` 文件最大行数 | `1,457` 生产 / `1,246` 测试 | `1,457` / `1,246` | `<= 1,500` |
| `contracts/` 注册契约变更 | 0 改动（9 族 26 文件） | 0 改动 | `ECP: none`（零变更） |
| `S1` 暂存区 10,000 次循环 GC 增量 | pending | pending | `0` |
| `S2` `@no_gc` 1,000 次循环 GC 增量 | pending | pending | `0` |
| `S3` / `S4` RF-01 双目录确定性 | pending | pending | 逐字节一致 |

## 4. 集成日志与下一会话接力入口

- **2026-12-09（Phase 0）**：校准 `docs/spec/jai-inspired-enhancements.md` 中 `typescript` 分支标记（`r03-unified` → `dev`），建立本专项计划中心并在 `docs/plans/README.md`、`docs/plans/active/README.md` 登记。
- **当前接力点**：等待 `s1-arena`、`s3-tmeta-tweak`、`s4-fast-aot` 与 `ts-frontend` 完成 Wave A 实现并经 `@verifier` 独立评审后，按 `[verified]` 通知顺序集成至 `tcfg` `dev` 并推送 `origin/dev`。
