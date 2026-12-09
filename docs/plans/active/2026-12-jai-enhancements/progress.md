<!-- SPDX-License-Identifier: MIT -->

# Jai 工程特性吸收与安全增强（S1–S5）— 实时进度看板

专项方案：[plan.md](plan.md)
权威规格：[docs/spec/jai-inspired-enhancements.md](../../../spec/jai-inspired-enhancements.md)
状态：**in-progress（Phase 0–2 全部切片 S1–S5 已合入 `origin/dev`，进入 Phase 3 文档刷新、全量门禁与归档）**
最后更新：2026-12-09

## 1. 阶段与切片进度总览

| 阶段 / 切片 | 负责角色 | 状态 | 涉及仓库与分支 | Commit OID | 验证与集成状态 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Phase 0：Vibecoding 立项与规格校准 | `integrator` | done | `tcfg` (`dev`) | `99b4a9b` | 已推送 `origin/dev`；R00 53/53 pass (1 skip) |
| Phase 1 / `S1`：纪元保护值平面暂存区 | `s1-arena` → `verifier` → `integrator` | done | `tcfg` (`feat/jai-s1-arena` → `dev`) | `25105dd` / `3a5fc80` | `@verifier` #18 通过；`zig build test` 77/77、ABI/VM/ECS 51/51、`tsc` 0 err；已推送 `origin/dev` |
| Phase 1 / `S3`：`.tmeta` 双层列热调与反射裁剪 | `s3-tmeta-tweak` → `verifier` → `integrator` | done | `tcfg` (`feat/jai-s3-tmeta-tweak` → `dev`) | `9a1498f` / `a75dcfc` | `@verifier` #24 通过；`zig build test` 83/83、hot-reload/ECS/release/ABI 39/39、`tsc` 0 err；已推送 `origin/dev` |
| Phase 1 / `S4`：固定 `fn_id` 极速原生链接与五段耗时 | `s4-fast-aot` → `verifier` → `integrator` | done | `tcfg` (`feat/jai-s4-fast-aot` → `dev`) | `ed44398` / `a193772` | `@verifier` #25 通过；AOT/hot-reload/S3/S1 41/41、`tsc` 0 err；已推送 `origin/dev` |
| Phase 2 / `S2-FE + S5-FE`：Go 前端效果门禁与安全守卫 | `ts-frontend` → `verifier` | done | `typescript` (`dev`) | `3ed5f9c` | `@verifier` #10 通过；7/7 Go 测试包全绿；已推送 `typescript` `origin/dev` (#16) |
| Phase 2 / `S2-TCFG` + `S5-TCFG`：Wave B `tcfg` 侧联动 | `s2-s5-tcfg` → `verifier` → `integrator` | done | `tcfg` (`feat/jai-s2-s5-tcfg` → `dev`) | `aaf9a13` / `c46ab97` | `@verifier` #38 通过；S1–S5 组合回归 28/28、`tsc` 0 err；已推送 `origin/dev` |
| Phase 3：SDK 文档、代码地图、全量门禁与归档 | `integrator` | in-progress | `tcfg` (`dev`) | pending | 刷新 SDK 文档/代码地图并执行全量 DoD 门禁 |

## 2. 活跃工作树登记与回收规则

> 说明：下表以 `<worktrees-root>` 指代位于本仓外的隔离工作树父目录 `tsfg-worktrees/`，避免在受版本管理文档中写入本机盘符绝对路径。

| 仓库 | 工作树标识 | 分支 | Owner | 切片 | BASE OID | 当前状态 | 回收条件与执行方式 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `tcfg` | `<worktrees-root>/s1-arena` | `feat/jai-s1-arena` | `s1-arena` | `S1` | `b727f30` | removed | 已合入 `3a5fc80` 推送并移除工作树与分支 |
| `tcfg` | `<worktrees-root>/s3-tmeta-tweak` | `feat/jai-s3-tmeta-tweak` | `s3-tmeta-tweak` | `S3` | `b727f30` | removed | 已合入 `a75dcfc` 推送并移除工作树与分支 |
| `tcfg` | `<worktrees-root>/s4-fast-aot` | `feat/jai-s4-fast-aot` | `s4-fast-aot` | `S4` | `b727f30` | removed | 已合入 `a193772` 推送并移除工作树、分支与临时构建物 |
| `tcfg` | `<worktrees-root>/s2-s5-tcfg` | `feat/jai-s2-s5-tcfg` | `s2-s5-tcfg` | `S2-TCFG + S5-TCFG` | `0ac58a7` | retired（随本轮集成回收） | 已合入 `c46ab97` 并推送 `origin/dev`，经 `git worktree remove`（无 `--force`）及 `git branch -d` 回收，同步清理临时 `s2s5-core-ir-build` 与 staged 前端副本 |
| `typescript` | 现有主检出（非附加 worktree） | `dev` | `ts-frontend` | `S2-FE + S5-FE` | `6fb9e1c1db` | done（主检出保留） | 已验收并推送 `3ed5f9c` 至 `typescript` `origin/dev`；临时 staged 前端二进制于 Phase 3 收口后回收 |

## 3. 关键治理指标追踪

| 指标 | 基线（Phase 0） | 当前值 | 目标红线 |
| :--- | :--- | :--- | :--- |
| `tcfg` 生产文件最大行数 | `1,183` (`unified-verify.cpp`) | `1,183`（`live-reload-session.mjs` / `unified-verify.cpp`） | `<= 1,200` |
| `tcfg` 测试文件最大行数 | `1,356` (`run-deep-areas.mjs`) | `1,356` | `<= 1,500` |
| `typescript` `.go` 文件最大行数 | `1,457` 生产 / `1,246` 测试 | `1,457` / `1,246` | `<= 1,500` |
| `contracts/` 注册契约变更 | 0 改动（9 族 26 文件） | 0 改动 | `ECP: none`（零变更） |
| `S1` 暂存区 10,000 次循环 GC 增量 | pending | **`0`**（`25105dd` / `3a5fc80` 实测） | `0` |
| `S2` `@no_gc` 1,000 次循环 GC 增量 | pending | **`0`**（VM & AOT 双后端 `c46ab97` 实测） | `0` |
| `S3` / `S4` RF-01 双目录确定性 | pending | **`S3` & `S4` 逐字节一致**（`a75dcfc` / `a193772` 实测） | 逐字节一致 |

## 4. 集成日志与下一会话接力入口

- **2026-12-09（Phase 0，`99b4a9b`）**：校准 `docs/spec/jai-inspired-enhancements.md` 中 `typescript` 分支标记（`r03-unified` → `dev`），建立本专项计划中心并在 `docs/plans/README.md`、`docs/plans/active/README.md` 登记，推送 `origin/dev`。
- **2026-12-09（Phase 2 `ts-frontend`，`typescript` `3ed5f9c`）**：完成 S2+S5 Go 前端实现（23 files，max 1,457 LOC，7/7 Go 测试包全绿），经 `@verifier` #10 通过并推送 `typescript` `origin/dev`。
- **2026-12-09（Phase 1 `S1`，`tcfg` `25105dd` → `3a5fc80`）**：合入受纪元保护的值平面暂存区与 per-worker `ValueArena`；集成后 `tsc --noEmit` 0 err、`zig build test` 77/77 PASS、ABI/VM/ECS 51/51 PASS（含 10,000 次循环 0 GC 增量与全套 C11/PE 导出断言）；推送 `origin/dev` 并回收 `s1-arena` 工作树。
- **2026-12-09（Phase 1 `S3`，`tcfg` `9a1498f` → `a75dcfc`）**：合入 `.tmeta` 双层列原子热调、`--serve` JSON-RPC `tweak_components`、`--tweak-file` 与 `--strip-reflection`（仅解 `runtime/ecs/tests.zig` 1 处测试合并）；集成后 `tsc --noEmit` 0 err、`zig build test` 83/83 PASS、hot-reload/ECS/release/ABI 39/39 PASS；推送 `origin/dev` 并回收 `s3-tmeta-tweak` 工作树。
- **2026-12-09（Phase 1 `S4`，`tcfg` `ed44398` → `a193772`）**：合入 `--emit-only-fn-ids` 固定槽局部 AOT 发射、`--fast-dev`/`--fast-link` 快速开发链接与发布守卫、以及五段单调时钟 `timingsMs` 侧车（完成 `tooling/cli/{args,commands}.mjs` 与 `tooling/project/build-cache.mjs` 3 处 S3+S4 共用文件整合）；集成后 `tsc --noEmit` 0 err、AOT/hot-reload/S3/S1 41/41 PASS；推送 `origin/dev` 并回收 `s4-fast-aot` 工作树与临时构建目录。至此 Phase 1（S1、S3、S4）全量收口。
- **2026-12-09（Phase 2 Wave B `S2+S5`，`tcfg` `aaf9a13` → `c46ab97`）**：零冲突合入双端 Prelude 同步、`effectPolicies` 与 `.tpkg` 跨包效果契约、热更效果上界守卫、`assertNever`（VM+AOT `r01-t-narrow`）、单位步长 `+1` 静态循环边界消除与 `Query` 行视图防逃逸；同步更新开发二进制并用默认路径跑通 S1–S5 组合回归 28/28 PASS 与 `tsc --noEmit` 0 err；推送 `origin/dev` 并回收 `s2-s5-tcfg` 工作树。至此 Phase 2（S2、S5 双仓）全量收口。
- **当前接力点**：执行 Phase 3（更新 `docs/sdk/` 与子系统 `README.md`、运行全量 DoD 门禁并归档计划至 `docs/plans/archive/2026-12-jai-enhancements/`）。
